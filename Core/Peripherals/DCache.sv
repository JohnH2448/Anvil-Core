// DCache: direct-mapped, write-through data cache with a store FIFO
// (ENABLE_CACHES = 1). Plan: Docs/CACHES.md.
//
// Core side: the LSU bus (valid/ready, in-order responses, every request
// answered, stores included).
//
// Direct send: the LSU's keep/absorb logic expects a direct load's response
// the next cycle. Every direct send is answered the next cycle; on a miss or
// a device-half address response_miss (a flop) is set, nothing else happens
// (no refill, no device op, request_ready unchanged), and the LSU resends the
// load from its queue, where it misses normally. Timing: the tags are read
// twice, with the raw direct address and with the queue head address, and the
// hit is selected by request_direct after the compares, so the LSU's direct
// select never sits in front of a tag read. The data BRAM address uses the
// muxed request_address, as RAM.sv.
//   address[31] = 0  cached
//   address[31] = 1  device: passed through, one at a time, never cached
//
// Hits: one request per cycle, response the next cycle. The tag (LUT RAM,
// async read on request_address) is compared in the request cycle and only
// flops consume the result (response_valid, request_ready, valid bits), so
// the compare never reaches the global stall combinationally.
//
// Stores (RAM half): written into the data BRAM at their index unconditionally
// (byte enables) and pushed into the store FIFO; answered the next cycle. On a
// tag mismatch the line's valid flop is cleared (lines are never dirty, so
// nothing is lost). Cost: a store miss evicts the line at its index.
// request_ready drops while the FIFO is full.
//
// Load miss: request_ready drops (flop), the FIFO drains completely (refill
// ordering: an older queued store may target the line), then the line is read
// word by word, the requested word is captured and answered from a register.
//
// External bus: one outstanding transaction. Priority, decided from flops
// with a bubble between transactions: device op, store drain, refill word
// (refill only with an empty FIFO). Device ops may overtake queued memory
// stores (no DMA, non-coherent by design).
//
// memory_busy (registered): FIFO not empty or any op in flight. The backend
// holds FENCE/FENCE.I until it is low, so memory is current before the I$
// flush.
module DCache
    import Parameters::*;
    import DerivedParameters::*;
(
    input logic clk,
    input logic reset,

    input logic request_valid,
    input logic request_write,
    input logic request_direct, // LSU direct send (a load; never stalls here)
    input logic [31:0] request_address, // = direct ? direct : queue address
    input logic [31:0] request_queue_address,
    input logic [31:0] request_direct_address,
    input logic [31:0] request_wdata,
    input logic [3:0] request_mask,
    output logic request_ready,
    output logic response_valid,
    output logic response_miss, // direct send missed: garbage, LSU resends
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
    localparam int unsigned WORDS = DCACHE_BYTES / 4;
    localparam int unsigned WORD_W = $clog2(WORDS);
    localparam int unsigned OFF_W = $clog2(CACHE_LINE_WORDS);
    localparam int unsigned LINES = WORDS / CACHE_LINE_WORDS;
    localparam int unsigned IDX_W = $clog2(LINES);
    // Tags hold only the bits below MEMORY_ADDRESS_BITS: RAM-half addresses
    // above MAX_MEMORY_ADDRESS fault in the AGU and never complete here.
    localparam int TAG_BITS = int'(MEMORY_ADDRESS_BITS) - 2 - int'(OFF_W) - int'(IDX_W);
    localparam int unsigned TAG_W = TAG_BITS > 0 ? TAG_BITS : 1;
    localparam int unsigned DEPTH = STORE_FIFO_DEPTH;
    localparam int unsigned PTR_W = DEPTH > 1 ? $clog2(DEPTH) : 1;
    localparam int unsigned CNT_W = $clog2(DEPTH + 1);

    initial begin
        if (DCACHE_BYTES != (1 << $clog2(DCACHE_BYTES)) || LINES < 2)
            $fatal(1, "DCache: DCACHE_BYTES must be a power of two with at least two lines");
        if (DEPTH < 1)
            $fatal(1, "DCache: STORE_FIFO_DEPTH must be at least 1");
    end

    typedef enum logic [1:0] {OP_DRAIN, OP_DEVICE, OP_FILL} Op_;

    function automatic logic [TAG_W-1:0] tag_of(input logic [29:0] w);
        return TAG_BITS > 0 ? TAG_W'(w >> (OFF_W + IDX_W)) : '0;
    endfunction

    // ------------------------------------------------------------ request decode
    wire [29:0] word = request_address[31:2];   // data index (muxed)
    wire [29:0] qword = request_queue_address[31:2];
    wire [29:0] dword = request_direct_address[31:2];
    wire [IDX_W-1:0] idx = qword[OFF_W +: IDX_W]; // queue path: state updates
    wire accept = request_valid && request_ready;
    wire is_device = request_direct ? request_direct_address[31] : request_queue_address[31];

    logic [TAG_W-1:0] tags [LINES]; // LUT RAM, two async reads
    logic [LINES-1:0] valid;
    // Store miss: the line's valid bit is cleared one edge later (timing: the
    // tag compare does not drive the per-line clear decode). Until then hits
    // on that index are blocked (one index compare against flops, parallel to
    // the tag compare).
    logic clear_pending;
    logic [IDX_W-1:0] clear_idx;
    wire [IDX_W-1:0] didx = dword[OFF_W +: IDX_W];
    wire hit_queue = valid[idx] && tags[idx] == tag_of(qword) && !(clear_pending && clear_idx == idx);
    wire hit_direct = valid[didx] && tags[didx] == tag_of(dword) && !(clear_pending && clear_idx == didx);
    wire hit = request_direct ? hit_direct : hit_queue;

    // Direct sends: hit -> normal hit; otherwise a next-cycle miss response.
    wire direct_drop = accept && request_direct && (is_device || !hit);
    wire queued = accept && !request_direct;
    wire push = queued && !is_device && request_write;
    wire load_hit = accept && !is_device && !request_write && hit;
    wire load_miss = queued && !is_device && !request_write && !hit;

    // ------------------------------------------------------------ state
    logic [31:0] fifo_address [DEPTH];
    logic [31:0] fifo_data [DEPTH];
    logic [3:0] fifo_mask [DEPTH];
    logic [PTR_W-1:0] head, tail;
    logic [CNT_W-1:0] count;

    logic device_pending, miss_pending;
    logic device_write;
    logic [31:0] device_address, device_wdata;
    logic [3:0] device_mask;
    logic [29-OFF_W:0] miss_line;
    logic [OFF_W-1:0] miss_offset, fill_count;

    logic ext_out; // accepted by the crossbar, response outstanding
    Op_ op;

    wire ext_done = ext_out && ext_resp_valid;
    wire pop = ext_done && op == OP_DRAIN;
    wire device_done = ext_done && op == OP_DEVICE;
    wire fill_write = ext_done && op == OP_FILL;
    wire fill_done = fill_write && fill_count == OFF_W'(CACHE_LINE_WORDS - 1);

    wire [CNT_W-1:0] count_next = count + CNT_W'(push) - CNT_W'(pop);
    wire device_next = (device_pending && !device_done) || (queued && is_device);
    wire miss_next = (miss_pending && !fill_done) || load_miss;

    function automatic logic [PTR_W-1:0] bump(input logic [PTR_W-1:0] p);
        return (32'(p) == DEPTH - 1) ? '0 : p + 1'b1;
    endfunction

    // ------------------------------------------------------------ control
    logic response_from_ram;
    logic [31:0] response_hold;

    always_ff @(posedge clk) begin
        if (reset) begin
            request_ready <= 1'b1;
            response_valid <= 1'b0;
            response_miss <= 1'b0;
            valid <= '0;
            head <= '0;
            tail <= '0;
            count <= '0;
            device_pending <= 1'b0;
            miss_pending <= 1'b0;
            ext_req_valid <= 1'b0;
            ext_out <= 1'b0;
            memory_busy <= 1'b0;
            clear_pending <= 1'b0;
        end else begin
            request_ready <= !device_next && !miss_next && 32'(count_next) < DEPTH;
            response_valid <= push || load_hit || direct_drop || device_done || fill_done;
            response_miss <= direct_drop;
            memory_busy <= push || count != 0 || ext_req_valid || ext_out || device_pending || miss_pending;
            count <= count_next;
            device_pending <= device_next;
            miss_pending <= miss_next;
            if (push) tail <= bump(tail);
            if (pop) head <= bump(head);
            clear_pending <= push && !hit_queue;
            if (clear_pending) valid[clear_idx] <= 1'b0;
            if (fill_done) valid[miss_line[IDX_W-1:0]] <= 1'b1;

            // External engine: one transaction at a time, issued from flops.
            if (ext_req_valid && ext_req_ready) begin
                ext_req_valid <= 1'b0;
                ext_out <= 1'b1;
            end
            if (ext_done) ext_out <= 1'b0;
            if (!ext_req_valid && !ext_out &&
                (device_pending || count != 0 || miss_pending))
                ext_req_valid <= 1'b1;
        end
    end

    always_ff @(posedge clk) begin
        clear_idx <= idx;
        if (push) begin
            fifo_address[tail] <= request_queue_address;
            fifo_data[tail] <= request_wdata;
            fifo_mask[tail] <= request_mask;
        end
        if (queued && is_device) begin
            device_write <= request_write;
            device_address <= request_queue_address;
            device_wdata <= request_wdata;
            device_mask <= request_mask;
        end
        if (load_miss) begin
            miss_line <= qword[29:OFF_W];
            miss_offset <= qword[OFF_W-1:0];
            fill_count <= '0;
        end
        if (fill_write) fill_count <= fill_count + 1'b1;
        if (fill_write && fill_count == miss_offset) response_hold <= ext_resp_data;
        if (device_done) response_hold <= ext_resp_data;
        response_from_ram <= load_hit;
        if (fill_done) tags[miss_line[IDX_W-1:0]] <= tag_of({miss_line, OFF_W'(0)});

        // Next transaction (same priority as the issue condition above).
        if (!ext_req_valid && !ext_out) begin
            if (device_pending) begin
                op <= OP_DEVICE;
                ext_req_write <= device_write;
                ext_req_address <= device_address;
                ext_req_wdata <= device_wdata;
                ext_req_mask <= device_mask;
            end else if (count != 0) begin
                op <= OP_DRAIN;
                ext_req_write <= 1'b1;
                ext_req_address <= fifo_address[head];
                ext_req_wdata <= fifo_data[head];
                ext_req_mask <= fifo_mask[head];
            end else begin
                op <= OP_FILL;
                ext_req_write <= 1'b0;
                ext_req_address <= {miss_line, fill_count, 2'b00};
                ext_req_wdata <= 'x;
                ext_req_mask <= 'x;
            end
        end
    end

    // ------------------------------------------------------------ data array
    // Port A: core (read every cycle, store write). Port B: refill write.
    (* ram_style = "block" *) logic [31:0] memory [WORDS];
    logic [31:0] ram_output;
    wire [WORD_W-1:0] core_word = word[WORD_W-1:0];
    wire [WORD_W-1:0] fill_word = WORD_W'({miss_line, fill_count});
    always_ff @(posedge clk) begin
        ram_output <= memory[core_word];
        if (push)
            for (int i = 0; i < 4; i++)
                if (request_mask[i]) memory[core_word][8*i +: 8] <= request_wdata[8*i +: 8];
    end
    always_ff @(posedge clk) begin
        if (fill_write) memory[fill_word] <= ext_resp_data;
    end

    assign response_data = response_from_ram ? ram_output : response_hold;
endmodule
