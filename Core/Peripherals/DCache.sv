// DCache: write-through data cache with a store FIFO, 1 or 2 ways, for a pipelined
// external bus (ENABLE_CACHES = 1).
//
// Core side: the LSU bus. Every accepted request is answered in order (stores
// taken on the store port are not). A direct send is always answered the next
// cycle; when it did not hit, or is a device address, response_miss is set,
// nothing else happens, and the LSU resends the load from its queue. The tags are
// read with the raw direct address and with the queue head address and selected
// after the compares (timing: the direct select never fronts a tag read).
//   address[31] = 0  cached
//   address[31] = 1  device: passed through, one at a time, never cached
//
// - Requests stream: a store or refill word every cycle if memory takes it.
// - A missed load is answered by the first word back (the refill starts at it
//   and wraps). While the rest arrives, hits are still served: direct sends as
//   usual, queued requests after a registered hit check. Anything that does not
//   hit waits for the refill, so nothing can touch the arriving line.
// - Valid bits sit with the tags in LUT RAM (cleared by a sweep after reset),
//   not in flops behind a LINES:1 select.
// - A store writes the data array only on a hit. The hit comes from the queue
//   head's address (a flop), never from the AGU. Lines are never dirty.
// - Two ways: both data RAMs are read and the hit way selects after them, in the
//   same LUT that already picks between RAM and the held response.
//
// Bus order: queued stores leave before a refill or device access starts, and no
// store is sent while a refill is open. So a response belongs to a store while
// stores_out != 0, otherwise to the refill or device access.
//
// memory_busy (registered): FIFO not empty or anything in flight. The backend
// holds FENCE/FENCE.I until it is low, so memory is current before the I$ flush.
module DCache
    import Parameters::*;
    import DerivedParameters::*;
(
    input logic clk,
    input logic reset,

    input logic request_valid,
    input logic request_write,
    input logic request_direct,
    input logic [31:0] request_address, // = direct ? direct : queue address
    input logic [31:0] request_queue_address,
    input logic [31:0] request_direct_address,
    input logic [31:0] request_wdata,
    input logic [3:0] request_mask,
    output logic request_ready,
    // STORE_PORT_ON: queued stores arrive here, beside a load request
    // (request_write unused), and get no response.
    input logic store_valid,
    output logic store_ready,
    output logic direct_hit, // combinational: this cycle's direct request will hit
    output logic response_valid,
    output logic response_miss,
    output logic [31:0] response_data,

    output logic memory_busy,

    output logic ext_req_valid,
    input logic ext_req_ready,
    output logic ext_req_write,
    output logic [31:0] ext_req_address,
    output logic [31:0] ext_req_wdata,
    output logic [3:0] ext_req_mask,
    input logic ext_resp_valid,
    input logic [31:0] ext_resp_data
);
    localparam int unsigned WAYS = DCACHE_WAYS;
    localparam int unsigned WORDS = DCACHE_BYTES / 4 / WAYS; // per way
    localparam int unsigned WORD_W = $clog2(WORDS);
    localparam int unsigned OFF_W = $clog2(CACHE_LINE_WORDS);
    localparam int unsigned SETS = WORDS / CACHE_LINE_WORDS;
    localparam int unsigned IDX_W = $clog2(SETS);
    localparam int TAG_BITS = int'(MEMORY_ADDRESS_BITS) - 2 - int'(OFF_W) - int'(IDX_W);
    localparam int unsigned TAG_W = TAG_BITS > 0 ? TAG_BITS : 1;
    localparam int unsigned DEPTH = STORE_FIFO_DEPTH;
    localparam int unsigned PTR_W = DEPTH > 1 ? $clog2(DEPTH) : 1;
    localparam int unsigned CNT_W = $clog2(DEPTH + 1);
    localparam int unsigned OUT_W = $clog2(MEMORY_OUTSTANDING + 1);
    if (!(WAYS inside {1, 2}) || WORDS != (1 << WORD_W) || SETS < 2 || DEPTH < 1) begin : bad_parameters
        $fatal(1, "DCache: DCACHE_WAYS must be 1 or 2, DCACHE_BYTES a power of two with two or more sets, STORE_FIFO_DEPTH at least 1");
    end

    function automatic logic [TAG_W-1:0] tag_of(input logic [29:0] w);
        return TAG_BITS > 0 ? TAG_W'(w >> (OFF_W + IDX_W)) : '0;
    endfunction
    function automatic logic [PTR_W-1:0] bump(input logic [PTR_W-1:0] p);
        return (32'(p) == DEPTH - 1) ? '0 : p + 1'b1;
    endfunction

    // ------------------------------------------------------------ lookup
    wire [29:0] word = request_address[31:2];
    wire [29:0] qword = request_queue_address[31:2];
    wire [29:0] dword = request_direct_address[31:2];
    wire [IDX_W-1:0] qidx = qword[OFF_W +: IDX_W];
    wire [IDX_W-1:0] didx = dword[OFF_W +: IDX_W];
    wire q_device = request_queue_address[31];
    logic [WAYS-1:0] q_way, d_way;
    logic [WAYS-1:0] tag_write;
    logic [IDX_W-1:0] tag_index;
    logic [TAG_W:0] tag_value;
    for (genvar w = 0; w < WAYS; w++) begin : tag_way
        (* ram_style = "distributed" *) logic [TAG_W:0] tags [SETS]; // {valid, tag}
        wire [TAG_W:0] q_entry = tags[qidx];
        wire [TAG_W:0] d_entry = tags[didx];
        assign q_way[w] = q_entry == {1'b1, tag_of(qword)};
        assign d_way[w] = d_entry == {1'b1, tag_of(dword)};
        always_ff @(posedge clk) if (tag_write[w]) tags[tag_index] <= tag_value;
    end
    wire q_hit = |q_way && !q_device;
    wire d_hit = |d_way && !request_direct_address[31];

    // ------------------------------------------------------------ accept
    // open: nothing pending. under: a refill is past its first word.
    logic open, under, queue_hit_q;
    assign request_ready = open || (under && (request_direct || queue_hit_q));
    wire accept = request_valid && request_ready;
    wire direct = accept && request_direct;
    wire queued = accept && !request_direct;
    localparam bit SPLIT = STORE_PORT_ON;
    assign store_ready = open;
    wire queued_store = SPLIT ? store_valid && open : queued && request_write;
    wire push = queued_store && !q_device;
    wire queue_load = queued && !q_device && (SPLIT || !request_write);
    wire device_take = q_device && (queued || queued_store);
    // Same cycle, same word: the RAM read would race the store's write.
    wire race = SPLIT && store_valid && dword == qword;
    assign direct_hit = d_hit && !race;
    wire load_miss = queue_load && !q_hit;

    // ------------------------------------------------------------ state
    logic [31:0] fifo_address [DEPTH];
    logic [31:0] fifo_data [DEPTH];
    logic [3:0] fifo_mask [DEPTH];
    logic [PTR_W-1:0] head, tail;
    logic [CNT_W-1:0] count;
    logic [OUT_W-1:0] stores_out;

    logic device_pending, device_sent, device_write;
    logic [31:0] device_address, device_wdata;
    logic [3:0] device_mask;

    logic miss_pending, fill_started, fill_all_sent, clear_victim;
    logic [WAYS-1:0] victim;
    logic [29-OFF_W:0] miss_line;
    logic [OFF_W-1:0] miss_offset, sent_count, back_count;
    logic sweeping;
    logic [IDX_W-1:0] sweep;

    logic ext_is_store;
    wire slot_free = !ext_req_valid || ext_req_ready;
    wire send_store = slot_free && count != 0 && !fill_started;
    wire send_device = slot_free && count == 0 && device_pending && !device_sent;
    wire send_fill = slot_free && miss_pending && !fill_all_sent && (count == 0 || fill_started);
    wire send_first = slot_free && count == 0 && load_miss; // the missed word, a cycle early

    wire from_store = stores_out != 0;
    wire device_done = ext_resp_valid && !from_store && device_pending;
    wire fill_write = ext_resp_valid && !from_store && !device_pending;
    wire fill_first = fill_write && back_count == '0;
    wire fill_done = fill_write && back_count == OFF_W'(CACHE_LINE_WORDS - 1);

    wire [CNT_W-1:0] count_next = count + CNT_W'(push) - CNT_W'(send_store);
    wire device_next = (device_pending && !device_done) || device_take;
    wire miss_next = (miss_pending && !fill_done) || load_miss;
    wire room_next = 32'(count_next) < DEPTH;
    logic answered; // the open refill's first word is back

    assign tag_index = sweeping ? sweep : miss_line[IDX_W-1:0];
    assign tag_value = sweeping || clear_victim ? '0 : {1'b1, tag_of({miss_line, OFF_W'(0)})};
    assign tag_write = {WAYS{sweeping}} | (victim & {WAYS{clear_victim || fill_done}});

    always_ff @(posedge clk) begin
        if (reset) begin
            open <= 1'b0;
            under <= 1'b0;
            queue_hit_q <= 1'b0;
            sweeping <= 1'b1;
            sweep <= '0;
            response_valid <= 1'b0;
            response_miss <= 1'b0;
            head <= '0;
            tail <= '0;
            count <= '0;
            stores_out <= '0;
            device_pending <= 1'b0;
            device_sent <= 1'b0;
            miss_pending <= 1'b0;
            fill_started <= 1'b0;
            clear_victim <= 1'b0;
            answered <= 1'b0;
            ext_req_valid <= 1'b0;
            memory_busy <= 1'b0;
        end else begin
            sweep <= sweep + 1'b1;
            if (sweep == IDX_W'(SETS - 1)) sweeping <= 1'b0;
            open <= !sweeping && !device_next && !miss_next && room_next;
            under <= miss_pending && !fill_done && (answered || fill_first) && room_next;
            // The head stays put until it is accepted, so its hit can be reused.
            queue_hit_q <= miss_pending && request_valid && !request_direct && !accept && q_hit;
            response_valid <= (push && !SPLIT) || (queue_load && q_hit) || direct || (device_done && !(SPLIT && device_write)) || fill_first;
            response_miss <= direct && (!d_hit || race);
            memory_busy <= push || device_take || count != 0 || ext_req_valid || stores_out != 0 || device_pending || miss_pending;
            count <= count_next;
            if (push) tail <= bump(tail);
            if (send_store) head <= bump(head);
            stores_out <= stores_out + OUT_W'(ext_req_valid && ext_req_ready && ext_is_store) -
                OUT_W'(ext_resp_valid && from_store);
            device_pending <= device_next;
            device_sent <= device_pending && !device_done && (device_sent || send_device);
            miss_pending <= miss_next;
            clear_victim <= load_miss;
            answered <= miss_pending && !fill_done && (answered || fill_first);
            fill_started <= !fill_done && (fill_started || send_fill || send_first);
            if (slot_free) ext_req_valid <= send_store || send_device || send_fill || send_first;
        end
    end

    // ------------------------------------------------------------ replacement
    logic [WAYS-1:0] hit_way_q;
    if (WAYS == 2) begin : replacement
        // Not-most-recently-used: the bit names the way to replace.
        (* ram_style = "distributed" *) logic older [SETS];
        initial for (int i = 0; i < SETS; i++) older[i] = 1'b0;
        logic [IDX_W-1:0] used_index;
        logic used;
        always_ff @(posedge clk) begin
            used <= direct || queue_load;
            used_index <= request_direct ? didx : qidx;
            if (fill_done) older[miss_line[IDX_W-1:0]] <= victim[0];
            else if (used && |hit_way_q) older[used_index] <= hit_way_q[0];
            if (load_miss) victim <= older[qidx] ? 2'b10 : 2'b01;
        end
    end else begin : no_replacement
        assign victim = 1'b1;
    end

    // ------------------------------------------------------------ payload
    logic [31:0] response_hold;
    always_ff @(posedge clk) begin
        if (push) begin
            fifo_address[tail] <= request_queue_address;
            fifo_data[tail] <= request_wdata;
            fifo_mask[tail] <= request_mask;
        end
        if (device_take) begin
            device_write <= queued_store;
            device_address <= request_queue_address;
            device_wdata <= request_wdata;
            device_mask <= request_mask;
        end
        // Loaded every open cycle: only a miss keeps them (select from flops).
        if (open) begin
            miss_line <= qword[29:OFF_W];
            miss_offset <= qword[OFF_W-1:0];
        end
        if (!miss_pending) begin
            sent_count <= OFF_W'(send_first);
            fill_all_sent <= 1'b0;
            back_count <= '0;
        end else begin
            if (send_fill) begin
                sent_count <= sent_count + 1'b1;
                fill_all_sent <= sent_count == OFF_W'(CACHE_LINE_WORDS - 1);
            end
            if (fill_write) back_count <= back_count + 1'b1;
        end
        if (ext_resp_valid && !from_store && !answered) response_hold <= ext_resp_data;
        // One-hot response select: hit way, or none for the held word.
        hit_way_q <= request_direct ? d_way : q_way;
        if (!accept) hit_way_q <= '0;
        if (slot_free) begin
            ext_is_store <= send_store;
            ext_req_write <= send_store || (send_device && device_write);
            ext_req_address <= count != 0 && !fill_started ? fifo_address[head] :
                device_pending ? device_address :
                miss_pending ? {miss_line, miss_offset + sent_count, 2'b00} : {qword, 2'b00};
            ext_req_wdata <= count != 0 ? fifo_data[head] : device_wdata;
            ext_req_mask <= count != 0 ? fifo_mask[head] : device_mask;
        end
    end

    // ------------------------------------------------------------ data
    // Port A: core read, store write on a hit. Port B: refill write, and with
    // STORE_PORT_ON the store write too (stores wait for an open refill).
    wire [WORD_W-1:0] core_word = word[WORD_W-1:0];
    wire [OFF_W-1:0] back_offset = miss_offset + back_count;
    wire [WORD_W-1:0] fill_word = WORD_W'({miss_line, back_offset});
    logic [31:0] ram_output [WAYS];
    for (genvar w = 0; w < WAYS; w++) begin : data_way
        (* ram_style = "block" *) logic [31:0] memory [WORDS];
        if (SPLIT) begin : split_port
            always_ff @(posedge clk) ram_output[w] <= memory[core_word];
            wire [WORD_W-1:0] write_word = miss_pending ? fill_word : qword[WORD_W-1:0];
            wire [31:0] write_data = miss_pending ? ext_resp_data : request_wdata;
            wire [3:0] write_enable = miss_pending ? {4{fill_write && victim[w]}} : request_mask & {4{push && q_way[w]}};
            always_ff @(posedge clk)
                for (int i = 0; i < 4; i++)
                    if (write_enable[i]) memory[write_word][8*i +: 8] <= write_data[8*i +: 8];
        end else begin : shared_port
            always_ff @(posedge clk) begin
                ram_output[w] <= memory[core_word];
                if (push && q_way[w])
                    for (int i = 0; i < 4; i++)
                        if (request_mask[i]) memory[core_word][8*i +: 8] <= request_wdata[8*i +: 8];
            end
            always_ff @(posedge clk)
                if (fill_write && victim[w]) memory[fill_word] <= ext_resp_data;
        end
    end
    always_comb begin
        response_data = response_hold & {32{hit_way_q == '0}};
        for (int w = 0; w < WAYS; w++) response_data |= ram_output[w] & {32{hit_way_q[w]}};
    end
endmodule
