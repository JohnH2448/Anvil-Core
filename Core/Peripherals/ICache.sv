// ICache: direct-mapped, read-only instruction cache with next-line prefetch and
// refills that do not block hits (ENABLE_CACHES = 1).
//
// Core side matches RAM.sv's fetch port: FETCH_WORDS words starting at the
// requested halfword, the cycle after the request. The data array is
// word-interleaved into banks exactly like RAM.sv. fetch_valid is the registered
// request, so a miss is served as garbage and found in the response cycle from
// registered tags. It becomes replay one cycle later: the fetch queue drops the
// garbage window from staging and refetches replay_pc, without touching older
// packets (Queue.sv). A window can span two lines; both tags are read, and the
// first missing line is refilled first.
//
// One refill engine (active, refill_line). A missed line is a demand refill:
// fetch waits (busy). A prefetch leaves fetch running; a miss meanwhile either
// joins it (same line) or waits for it to end and then refills (queued_miss).
//
// Valid bits are part of the tag words (block RAM), not flops behind a LINES:1
// select; reset and flush (FENCE.I retire, after the D$ store FIFO drained)
// clear them with a sweep, and fetch waits for it.
//
// Overlap rules, since fetches run beside a refill:
// - The replaced line is invalidated when its refill starts, before its first
//   word can arrive.
// - The new tag is written with the last word, so a fetch that reads it valid
//   reads complete data.
// - A fetch that reads a tag on the edge it is written counts as a miss: the
//   RAM's output is undefined then.
// Prefetches stay below MAX_MEMORY_ADDRESS. Tags hold only the bits below
// MEMORY_ADDRESS_BITS (fetch PCs above it fault in the frontend).
//
// fetch_row_next is the bank row after fetch_address's, and
// each word carries its halfwords' predecode (36 bits, the block RAM's width).
module ICache
    import Parameters::*;
    import DerivedParameters::*;
    import Definitions::halfword_predecode;
(
    input logic clk,
    input logic reset,

    input logic fetch_enable,
    input logic [31:0] fetch_address,
    input logic [31:0] fetch_row_next,
    output logic [FETCH_WORDS*2-1:0][1:0] fetch_predecode,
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
    wire [29:0] row0 = word0 >> BANK_W;
    wire [29:0] row1 = 30'(fetch_row_next);
    wire [BANK_W:0] last_bank = (BANK_W+1)'(word0[BANK_W-1:0]) + (BANK_W+1)'(WINDOW - 1);
    assign word1 = 30'({last_bank[BANK_W] ? row1 : row0, last_bank[BANK_W-1:0]});

    logic [TAG_W:0] tags [LINES]; // {valid, tag}; synchronous reads (address pins only)
    logic [TAG_W:0] tag0_q, tag1_q;
    logic tag_write, tag_write_q;
    logic [IDX_W-1:0] tag_index, tag_index_q;
    logic [TAG_W:0] tag_value;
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
    wire hit0 = tag0_q == {1'b1, tag_of(word0_q)} && !(tag_write_q && tag_index_q == word0_q[OFF_W +: IDX_W]);
    wire hit1 = tag1_q == {1'b1, tag_of(word1_q)} && !(tag_write_q && tag_index_q == word1_q[OFF_W +: IDX_W]);
    wire miss = fetch_valid && !(hit0 && hit1);

    // ------------------------------------------------------------ refill
    typedef logic [29-OFF_W:0] Line; // word address >> OFF_W
    localparam Line LAST_LINE = Line'(MAX_MEMORY_ADDRESS >> (2 + OFF_W));
    logic active, busy, queued_miss, discard, requesting;
    logic sweeping;
    logic [IDX_W-1:0] sweep;
    Line refill_line, queued_line;
    logic [OFF_W-1:0] req_count, resp_count;
    wire last_resp = active && ext_resp_valid && resp_count == OFF_W'(CACHE_LINE_WORDS - 1);
    wire Line miss_line = hit0 ? word1_q[29:OFF_W] : word0_q[29:OFF_W];

    // Prefetch candidate: the line after a missed one, loaded when its refill
    // ends. Its presence is looked up into flops; the lookup is used only while
    // the candidate and the arrays held still. A candidate is loaded only here, so
    // the load itself says it changed (timing: no line compare behind the memory
    // response).
    Line candidate;
    wire Line next_candidate = refill_line + 1'b1;
    wire candidate_moves = ENABLE_ICACHE_PREFETCH && last_resp && busy && !queued_miss;
    logic start_prefetch;
    logic candidate_valid, candidate_checked;
    logic [TAG_W:0] candidate_tag;
    wire arrays_change = miss || flush || tag_write;
    always_ff @(posedge clk) begin
        if (candidate_moves) candidate <= next_candidate;
        candidate_checked <= !candidate_moves && candidate_valid && !arrays_change;
        candidate_tag <= tags[candidate[IDX_W-1:0]];
        if (reset || flush) candidate_valid <= 1'b0;
        else if (candidate_moves) candidate_valid <= next_candidate <= LAST_LINE;
        else if (start_prefetch) candidate_valid <= 1'b0;
    end
    assign start_prefetch = candidate_checked && candidate_tag != {1'b1, tag_of({candidate, OFF_W'(0)})} &&
        candidate_valid && !active && !busy && !miss && !flush && !sweeping;
    wire start_demand = miss && !active;
    wire start_queued = queued_miss && !active && !sweeping;
    wire start = start_prefetch || start_demand || start_queued;
    wire Line start_line = start_queued ? queued_line : miss ? miss_line : candidate;

    // The replaced line is invalidated the cycle after its refill starts, from
    // refill_line (timing: start_line comes from the tag compare). The first
    // refill word is written later than that, and until then the old line is intact.
    logic start_q;
    always_ff @(posedge clk) start_q <= !reset && start;

    assign tag_write = sweeping || start_q || (last_resp && !discard && !flush);
    assign tag_index = sweeping ? sweep : refill_line[IDX_W-1:0];
    assign tag_value = sweeping || start_q ? '0 : {1'b1, tag_of({refill_line, OFF_W'(0)})};

    assign ext_req_valid = requesting;
    assign ext_req_address = {refill_line, req_count, 2'b00};

    always_ff @(posedge clk) begin
        if (reset) begin
            sweeping <= 1'b1;
            sweep <= '0;
            active <= 1'b0;
            busy <= 1'b0;
            queued_miss <= 1'b0;
            requesting <= 1'b0;
            discard <= 1'b0;
            fetch_valid <= 1'b0;
            replay <= 1'b0;
        end else begin
            fetch_valid <= fetch_enable && !busy && !miss && !flush && !sweeping;
            replay <= miss;
            sweep <= sweep + 1'b1;
            if (sweep == IDX_W'(LINES - 1)) sweeping <= 1'b0;
            if (requesting && ext_req_ready && req_count == OFF_W'(CACHE_LINE_WORDS - 1))
                requesting <= 1'b0;
            if (last_resp) begin
                active <= 1'b0;
                if (!queued_miss) busy <= 1'b0;
            end
            if (miss) begin
                busy <= 1'b1;
                // A prefetch of the same line answers the miss, unless it ends in
                // this very cycle (busy would never clear).
                queued_miss <= active && (miss_line != refill_line || last_resp);
            end
            if (start) begin
                active <= 1'b1;
                requesting <= 1'b1;
                discard <= 1'b0;
                queued_miss <= 1'b0;
            end
            if (flush) begin
                sweeping <= 1'b1;
                sweep <= '0;
                discard <= 1'b1;
            end
        end
    end

    always_ff @(posedge clk) begin
        if (miss) begin
            queued_line <= miss_line;
            replay_pc <= address_q;
        end
        if (start) begin
            refill_line <= start_line;
            req_count <= '0;
            resp_count <= '0;
        end else begin
            if (requesting && ext_req_ready) req_count <= req_count + 1'b1;
            if (active && ext_resp_valid) resp_count <= resp_count + 1'b1;
        end
        // One write port: sweep, start_q (invalidate the replaced line), or the
        // finished line. A start and a finish never meet (active).
        if (tag_write) tags[tag_index] <= tag_value;
        tag_write_q <= tag_write;
        tag_index_q <= tag_index;
    end

    // ------------------------------------------------------------ data
    wire [29:0] fill_word = {refill_line, resp_count};
    wire [BANK_W-1:0] fill_bank = fill_word[BANK_W-1:0];
    wire [ROW_W-1:0] fill_row = ROW_W'(fill_word >> BANK_W);

    localparam int unsigned CODE_W = 4;
    wire [32+CODE_W-1:0] fill_data = (32+CODE_W)'({halfword_predecode(ext_resp_data[31:16]), halfword_predecode(ext_resp_data[15:0]), ext_resp_data});
    logic [32+CODE_W-1:0] bank_output [BANKS];
    for (genvar b = 0; b < BANKS; b++) begin : bank
        (* ram_style = "block" *) logic [32+CODE_W-1:0] memory [ROWS];
        logic [ROW_W-1:0] row;
        assign row = ROW_W'(BANK_W'(b) < word0[BANK_W-1:0] ? row1 : row0);
        // Port A: fetch read. Port B: refill write.
        always_ff @(posedge clk) begin
            if (fetch_enable) bank_output[b] <= memory[row];
        end
        always_ff @(posedge clk) begin
            if (active && ext_resp_valid && fill_bank == BANK_W'(b)) memory[fill_row] <= fill_data;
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
    logic [WINDOW*2-1:0][1:0] codes;
    always_comb begin
        for (int k = 0; k < WINDOW; k++)
            window[k*32 +: 32] = bank_output[BANK_W'(bank_q + BANK_W'(k))][31:0];
        codes = '0;
        for (int k = 0; k < WINDOW; k++)
            codes[k*2 +: 2] = 4'(bank_output[BANK_W'(bank_q + BANK_W'(k))] >> 32);
        fetch_predecode = halfword_q ? codes[1 +: FETCH_WORDS*2] : codes[0 +: FETCH_WORDS*2];
        fetch_data = halfword_q ? window[16 +: FETCH_WORDS*32] : window[0 +: FETCH_WORDS*32];
    end
endmodule
