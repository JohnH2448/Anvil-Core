// ICache: direct-mapped, read-only instruction cache (ENABLE_CACHES = 1).
// Plan: Docs/CACHES.md.
//
// Core side matches RAM.sv's fetch port: FETCH_WORDS words starting at the
// requested halfword, the cycle after the request. The data array is
// word-interleaved into BANKS banks exactly like RAM.sv (a window of
// FETCH_WORDS+1 words hits distinct banks).
//
// Timing: fetch_address only reaches RAM address pins (data banks and the two
// tag reads, all synchronous), exactly as in bare mode. fetch_valid is the
// registered request (like Crossbar.sv), so a miss is served as garbage and
// discovered in the response cycle by comparing registered tags with the
// registered address. The miss is registered and becomes replay (one cycle
// later): the fetch queue drops the garbage window from staging and refetches
// replay_pc, without touching older packets (Queue.sv). fetch_valid stays low
// while the line refills, so the queue retries until it hits.
//
// A window can span two lines; both tags are read. The missing line (first,
// else second) is refilled one word at a time over the single external bus.
// Tags hold only the bits below MEMORY_ADDRESS_BITS (fetch PCs above it
// fault in the frontend).
//
// flush (FENCE.I retire, after the D$ store FIFO drained via memory_busy)
// clears every valid flop. A refill in flight during a flush is not marked
// valid (it may have read pre-drain memory).
module ICache
    import Parameters::*;
    import DerivedParameters::*;
(
    input logic clk,
    input logic reset,

    input logic fetch_enable,
    input logic [31:0] fetch_address,
    output logic [FETCH_WORDS*32-1:0] fetch_data,
    output logic fetch_valid,
    // Registered: the window served last cycle missed; refetch replay_pc.
    output logic replay,
    output logic [31:0] replay_pc,

    input logic flush,

    output logic ext_req_valid,
    input logic ext_req_ready,
    output logic [31:0] ext_req_address,
    input logic ext_resp_valid,
    input logic [31:0] ext_resp_data
);
    localparam int unsigned WINDOW = FETCH_WORDS + 1;
    localparam int unsigned BANKS = 1 << $clog2(WINDOW);
    localparam int unsigned BANK_W = $clog2(BANKS);
    localparam int unsigned WORDS = ICACHE_BYTES / 4;
    localparam int unsigned ROWS = WORDS / BANKS;
    localparam int unsigned ROW_W = $clog2(ROWS);
    localparam int unsigned OFF_W = $clog2(CACHE_LINE_WORDS);
    localparam int unsigned LINES = WORDS / CACHE_LINE_WORDS;
    localparam int unsigned IDX_W = $clog2(LINES);
    localparam int TAG_BITS = int'(MEMORY_ADDRESS_BITS) - 2 - int'(OFF_W) - int'(IDX_W);
    localparam int unsigned TAG_W = TAG_BITS > 0 ? TAG_BITS : 1;

    initial begin
        if (ICACHE_BYTES != (1 << $clog2(ICACHE_BYTES)) || CACHE_LINE_WORDS != (1 << $clog2(CACHE_LINE_WORDS)))
            $fatal(1, "ICache: ICACHE_BYTES and CACHE_LINE_WORDS must be powers of two");
        if (CACHE_LINE_WORDS < WINDOW || LINES < 2)
            $fatal(1, "ICache: need CACHE_LINE_WORDS >= FETCH_WORDS+1 and at least two lines");
    end

    function automatic logic [TAG_W-1:0] tag_of(input logic [29:0] w);
        return TAG_BITS > 0 ? TAG_W'(w >> (OFF_W + IDX_W)) : '0;
    endfunction

    // ------------------------------------------------------------ request cycle
    logic [29:0] word0, word1;
    assign word0 = fetch_address[31:2];
    assign word1 = word0 + 30'(WINDOW - 1);

    logic [TAG_W-1:0] tags [LINES]; // synchronous reads (address pins only)
    logic [LINES-1:0] valid;
    logic [TAG_W-1:0] tag0_q, tag1_q;
    logic [29:0] word0_q, word1_q;
    logic [31:0] address_q;
    always_ff @(posedge clk) begin
        if (fetch_enable) begin
            tag0_q <= tags[word0[OFF_W +: IDX_W]];
            tag1_q <= tags[word1[OFF_W +: IDX_W]];
            word0_q <= word0;
            word1_q <= word1;
            address_q <= fetch_address;
        end
    end

    // ------------------------------------------------------------ response cycle
    // Inputs are flops only.
    wire hit0 = valid[word0_q[OFF_W +: IDX_W]] && tag0_q == tag_of(word0_q);
    wire hit1 = valid[word1_q[OFF_W +: IDX_W]] && tag1_q == tag_of(word1_q);
    wire miss = fetch_valid && !(hit0 && hit1);

    // ------------------------------------------------------------ refill
    logic busy, discard, requesting;
    logic [29-OFF_W:0] refill_line; // word address >> OFF_W
    logic [OFF_W-1:0] req_count, resp_count;
    wire last_resp = busy && ext_resp_valid && resp_count == OFF_W'(CACHE_LINE_WORDS - 1);

    assign ext_req_valid = requesting;
    assign ext_req_address = {refill_line, req_count, 2'b00};

    always_ff @(posedge clk) begin
        if (reset) begin
            valid <= '0;
            busy <= 1'b0;
            requesting <= 1'b0;
            discard <= 1'b0;
            fetch_valid <= 1'b0;
            replay <= 1'b0;
        end else begin
            fetch_valid <= fetch_enable && !busy && !miss && !flush;
            replay <= miss;
            if (miss) begin
                busy <= 1'b1;
                requesting <= 1'b1;
                discard <= 1'b0;
            end
            if (requesting && ext_req_ready && req_count == OFF_W'(CACHE_LINE_WORDS - 1))
                requesting <= 1'b0;
            if (last_resp) begin
                busy <= 1'b0;
                if (!discard && !flush) valid[refill_line[IDX_W-1:0]] <= 1'b1;
            end
            if (flush) begin
                valid <= '0;
                discard <= 1'b1;
            end
        end
    end

    always_ff @(posedge clk) begin
        if (miss) begin
            refill_line <= hit0 ? word1_q[29:OFF_W] : word0_q[29:OFF_W];
            replay_pc <= address_q;
            req_count <= '0;
            resp_count <= '0;
        end else begin
            if (requesting && ext_req_ready) req_count <= req_count + 1'b1;
            if (busy && ext_resp_valid) resp_count <= resp_count + 1'b1;
        end
        if (last_resp) tags[refill_line[IDX_W-1:0]] <= tag_of({refill_line, OFF_W'(0)});
    end

    // ------------------------------------------------------------ data
    wire [29:0] fill_word = {refill_line, resp_count};
    wire [BANK_W-1:0] fill_bank = fill_word[BANK_W-1:0];
    wire [ROW_W-1:0] fill_row = ROW_W'(fill_word >> BANK_W);

    logic [31:0] bank_output [BANKS];
    for (genvar b = 0; b < BANKS; b++) begin : bank
        (* ram_style = "block" *) logic [31:0] memory [ROWS];
        logic [BANK_W-1:0] offset;
        logic [29:0] index;
        logic [ROW_W-1:0] row;
        assign offset = BANK_W'(b) - word0[BANK_W-1:0];
        assign index = word0 + 30'(offset);
        assign row = ROW_W'(index >> BANK_W);
        // Port A: fetch read. Port B: refill write.
        always_ff @(posedge clk) begin
            if (fetch_enable) bank_output[b] <= memory[row];
        end
        always_ff @(posedge clk) begin
            if (busy && ext_resp_valid && fill_bank == BANK_W'(b)) memory[fill_row] <= ext_resp_data;
        end
    end

    logic [BANK_W-1:0] bank_q;
    logic halfword_q;
    always_ff @(posedge clk) begin
        if (fetch_enable) begin
            bank_q <= word0[BANK_W-1:0];
            halfword_q <= fetch_address[1];
        end
    end

    logic [WINDOW*32-1:0] window;
    always_comb begin
        for (int k = 0; k < WINDOW; k++)
            window[k*32 +: 32] = bank_output[BANK_W'(bank_q + BANK_W'(k))];
        fetch_data = halfword_q ? window[16 +: FETCH_WORDS*32] : window[0 +: FETCH_WORDS*32];
    end
endmodule
