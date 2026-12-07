module GShare
    import Parameters::*;
    import DerivedParameters::*;
    import Enumerations::*;
    import Definitions::*;
(
    // Standard Inputs
    input logic clk,
    input logic reset,

    // Preditiction Handshake (potential optimization here not to pass every pc, since information density is high)
    input Definitions::BranchInput_ branch_input [FETCH_WORDS*2-1:0],
    output Definitions::BranchOutput_ branch_output [FETCH_WORDS*2-1:0],
    output logic [GSHARE_GHR_DEPTH-1:0] branch_pht_index [FETCH_WORDS*2-1:0],

    // Early PHT read (see below), from the Queue.
    input fetch_pc_t lookup_pc [FETCH_WORDS*2-1:0],
    input logic [31:0] request_pc, // this cycle's fetch request (RAM address; GSHARE_PHT_BRAM)
    input logic lookup_capture,  // the arriving window enters staging
    input logic partial_capture, // the staging window transfers leaving a partial
    input logic use_partial,     // slot 0 of the staging window is that partial

    // Training Data (registered in BackendTop; valid fires once per resolved
    // conditional branch)
    input logic train_valid [BRU_LANE_COUNT-1:0],
    input logic train_taken [BRU_LANE_COUNT-1:0],
    input logic [AGE_WIDTH-1:0] train_age [BRU_LANE_COUNT-1:0],
    input logic [GSHARE_GHR_DEPTH-1:0] train_pht [BRU_LANE_COUNT-1:0]
);

    // Register Definitions
    logic [GSHARE_GHR_DEPTH-1:0] ghr;

    // GSHARE_PHT_DEPTH = 2^GSHARE_GHR_DEPTH (DerivedParameters): the index is
    // as wide as the history, so the LUT version XORs the full GHR unfolded.
    localparam int unsigned PHT_W = GSHARE_GHR_DEPTH;
    localparam int unsigned SLOTS = FETCH_WORDS * 2;
    // GSHARE_PHT_BRAM index = {row, pos}: pos = the halfword's position in its
    // aligned SLOTS-halfword group, row = that group's address XOR history.
    localparam int unsigned POS_W = $unsigned($clog2(SLOTS));
    localparam int unsigned ROW_W = PHT_W > POS_W ? PHT_W - POS_W : 1;

    // The GHR shift needs at least 2 bits; 20 bits (1M entries) is a sanity cap.
    if (GSHARE_GHR_DEPTH < 2 || GSHARE_GHR_DEPTH > 20) begin : bad_ghr_depth
        $fatal(1, "GShare: GSHARE_GHR_DEPTH (%0d) must be 2..20", GSHARE_GHR_DEPTH);
    end

    // BRAM banks by slot position: needs a power-of-two slot count and at least
    // one row bit beside the position bits.
    if (GSHARE_PHT_BRAM && ((SLOTS & (SLOTS - 1)) != 0 || GSHARE_GHR_DEPTH <= POS_W)) begin : bad_bram_pht
        $fatal(1, "GShare: GSHARE_PHT_BRAM needs FETCH_WORDS a power of two and GSHARE_GHR_DEPTH > log2(2 * FETCH_WORDS)");
    end

    function automatic logic [PHT_W-1:0] fold_ghr(input logic [GSHARE_GHR_DEPTH-1:0] history);
        fold_ghr = '0;
        for (int unsigned b = 0; b < GSHARE_GHR_DEPTH; b++)
            fold_ghr[b % PHT_W] ^= history[b];
    endfunction
    function automatic logic [ROW_W-1:0] fold_row(input logic [GSHARE_GHR_DEPTH-1:0] history);
        fold_row = '0;
        for (int unsigned b = 0; b < GSHARE_GHR_DEPTH; b++)
            fold_row[b % ROW_W] ^= history[b];
    endfunction
    // fold_row of the GHR, registered alongside it (no added history lag), so
    // the BRAM read address is one XOR on the request address.
    logic [ROW_W-1:0] history_row;

    // Target decode only (shared with the static predictor, no direction logic).
    fetch_pc_t target_pc [FETCH_WORDS*2-1:0];
    logic target_wrapped [FETCH_WORDS*2-1:0];
    for (genvar i = 0; i < FETCH_WORDS*2; i++) begin : targets
        BranchTarget target (
            .branch_input(branch_input[i]),
            .redirect_pc(target_pc[i]),
            .target_wrapped(target_wrapped[i])
        );
    end

    // Early PHT read (timing). The table is read one cycle before the window is
    // predicted, from the address of the window whose data is arriving
    // (lookup_pc[i] = that address + 2i), and the index and counter MSB are
    // registered with the data (lookup_capture = Queue fetch_accept). The
    // staging cycle then sees only flops for the direction, not the index XOR
    // and the PHT read mux. A slot-0 partial (32-bit instruction continued
    // from the previous window) has the PC of that window's last slot, so its
    // early read is captured when that window transfers (partial_capture).
    // The history is one cycle older than at the staging cycle; the GHR is
    // already updated at resolution, so this only adds one cycle of lag.
    logic [PHT_W-1:0] early_index [FETCH_WORDS*2];
    logic early_taken [FETCH_WORDS*2];
    logic [PHT_W-1:0] partial_index;
    logic partial_taken;

    // Training write port (selected below), shared by both storage styles.
    logic write_valid;
    logic [PHT_W-1:0] write_index;
    logic [1:0] write_value;
    // Training stage-A inputs and the stored counter they read (raw: before
    // forwarding from pending writes).
    logic sa_valid [BRU_LANE_COUNT], sa_taken [BRU_LANE_COUNT];
    logic [PHT_W-1:0] sa_index [BRU_LANE_COUNT];
    logic [1:0] sa_stored [BRU_LANE_COUNT];
    logic sa_stored_fwd [BRU_LANE_COUNT];   // GSHARE_PHT_BRAM: last cycle's write overrides
    logic [1:0] sa_stored_fwd_value [BRU_LANE_COUNT];
    int unsigned oldest_index;

    if (!GSHARE_PHT_BRAM) begin : lut_pht
        // Distributed (LUT) RAM: one write port per cycle, asynchronous reads
        // (synthesis replicates it per read port). No reset: it starts weakly
        // not-taken from its initial value, which only affects warm-up.
        (* ram_style = "distributed" *) logic [1:0] pht [GSHARE_PHT_DEPTH-1:0];
        initial for (int unsigned i = 0; i < GSHARE_PHT_DEPTH; i++) pht[i] = 2'b01;
        logic [PHT_W-1:0] history;
        assign history = fold_ghr(ghr);
        always_ff @(posedge clk)
            if (lookup_capture)
                for (int unsigned i = 0; i < FETCH_WORDS*2; i++) begin
                    early_index[i] <= PHT_W'(lookup_pc[i][PHT_W:1]) ^ history;
                    early_taken[i] <= pht[PHT_W'(lookup_pc[i][PHT_W:1]) ^ history][1];
                end
        // Training reads the table combinationally in stage A.
        for (genvar i = 0; i < BRU_LANE_COUNT; i++) begin : stage_a_in
            assign sa_valid[i] = train_valid[i] && (ENABLE_SQUASHED_TRAINING || i == oldest_index);
            assign sa_taken[i] = train_taken[i];
            assign sa_index[i] = train_pht[i];
            assign sa_stored[i] = pht[train_pht[i]];
            assign sa_stored_fwd[i] = 1'b0;
            assign sa_stored_fwd_value[i] = 'x;
        end
        always_ff @(posedge clk)
            if (write_valid) pht[write_index] <= write_value;
    end else begin : bram_pht
        // Block RAM, synchronous reads only (timing):
        // - Fetch copy: SLOTS banks, bank b holding position b of every row. All
        //   banks read the same row, addressed by this cycle's fetch request
        //   (request_pc, the RAM address) XOR history_row, so the counters
        //   arrive with the fetch data, in the cycle the LUT version reads its
        //   table. The read data goes only through the slot-position select
        //   (a flop-driven 1-of-SLOTS mux) into early_taken. The request
        //   address sees one XOR, beside the fetch RAM's own row adder.
        //   A window's slot past the end of its aligned group (unaligned
        //   windows) reads its position in the window's base row: a different
        //   entry than the same PC fetched in an aligned window. The index is
        //   carried with the branch and trained as read, so this only costs
        //   some table capacity (no adder on the request address).
        // - Training copies: one full table per BRU lane, read with train_pht
        //   (a BackendTop flop), so training gains one stage. Same writes as
        //   the fetch copy, so the copies stay identical.
        // Read-during-write on one address is not relied on: a fetch read is
        // a prediction hint, and a training read is overridden by the write
        // that committed on the same edge (sa_stored_fwd).
        localparam int unsigned ROWS = 1 << ROW_W;
        logic [1:0] fetch_counter [SLOTS];
        logic [ROW_W-1:0] request_row, response_row;
        logic [POS_W-1:0] response_pos;
        assign request_row = ROW_W'(request_pc[POS_W+1 +: ROW_W]) ^ history_row;
        for (genvar b = 0; b < SLOTS; b++) begin : fetch_bank
            (* ram_style = "block" *) logic [1:0] bank [ROWS];
            initial for (int unsigned r = 0; r < ROWS; r++) bank[r] = 2'b01;
            always_ff @(posedge clk) begin
                if (write_valid && write_index[POS_W-1:0] == POS_W'(b))
                    bank[write_index[PHT_W-1:POS_W]] <= write_value;
                fetch_counter[b] <= bank[request_row];
            end
        end
        always_ff @(posedge clk) begin
            response_row <= request_row;
            response_pos <= request_pc[POS_W:1];
        end
        always_ff @(posedge clk)
            if (lookup_capture)
                for (int unsigned i = 0; i < SLOTS; i++) begin
                    early_index[i] <= {response_row, POS_W'(response_pos + i)};
                    early_taken[i] <= fetch_counter[POS_W'(response_pos + i)][1];
                end

        logic w_prev_valid;
        logic [PHT_W-1:0] w_prev_index;
        logic [1:0] w_prev_value;
        always_ff @(posedge clk) begin
            w_prev_valid <= write_valid;
            w_prev_index <= write_index;
            w_prev_value <= write_value;
        end
        for (genvar i = 0; i < BRU_LANE_COUNT; i++) begin : train_copy
            (* ram_style = "block" *) logic [1:0] copy [GSHARE_PHT_DEPTH];
            initial for (int unsigned r = 0; r < GSHARE_PHT_DEPTH; r++) copy[r] = 2'b01;
            logic [1:0] stored;
            always_ff @(posedge clk) begin
                if (write_valid) copy[write_index] <= write_value;
                stored <= copy[train_pht[i]];
            end
            always_ff @(posedge clk) begin
                sa_valid[i] <= train_valid[i] && (ENABLE_SQUASHED_TRAINING || i == oldest_index);
                sa_taken[i] <= train_taken[i];
                sa_index[i] <= train_pht[i];
            end
            assign sa_stored[i] = stored;
            assign sa_stored_fwd[i] = w_prev_valid && w_prev_index == sa_index[i];
            assign sa_stored_fwd_value[i] = w_prev_value;
        end
    end

    always_ff @(posedge clk) begin
        if (partial_capture) begin
            partial_index <= early_index[FETCH_WORDS*2-1];
            partial_taken <= early_taken[FETCH_WORDS*2-1];
        end
    end

    always_comb begin
        logic jump, counter_taken;
        for (int unsigned i = 0; i < FETCH_WORDS*2; i++) begin
            if (i == 0 && use_partial) begin
                branch_pht_index[i] = partial_index;
                counter_taken = partial_taken;
            end else begin
                branch_pht_index[i] = early_index[i];
                counter_taken = early_taken[i];
            end
            // JAL is opcode bit 3; C.J/C.JAL have funct3[2] (bit 14) clear.
            jump = branch_input[i].bp_compressed ? !branch_input[i].bp_instruction[14]
                                                 : branch_input[i].bp_instruction[3];
            branch_output[i].bp_redirect_pc = target_pc[i];
            branch_output[i].bp_target_wrapped = target_wrapped[i];
            branch_output[i].bp_valid = branch_input[i].bp_branch;
            branch_output[i].bp_taken = branch_input[i].bp_branch && (jump || counter_taken);
        end
    end

    // Registered Reset
    logic reset_reg;
    always_ff @(posedge clk) begin
        reset_reg <= reset;
    end

    // PHT Writes. Stage A selects the training lanes and reads their old
    // counters into flops; stage B computes the saturated values. The PHT is
    // LUT RAM, so it takes ONE write per cycle: updates go through a short
    // write queue (WQ) in age order and the oldest is written each cycle. A
    // stage-A read takes the newest pending value of its entry (queue, then
    // stage B), so no update is lost to the queue. If more than WQ updates are
    // waiting the newest are dropped (a training hint, never a correctness
    // issue). Same-cycle lanes on one entry: the higher lane is newer.
    localparam int unsigned WQ = 2;
    // GSHARE_PHT_BRAM adds one stage before A (the synchronous training read).
    logic a_valid [BRU_LANE_COUNT], a_taken [BRU_LANE_COUNT];
    logic [PHT_W-1:0] a_index [BRU_LANE_COUNT];
    logic [1:0] a_old [BRU_LANE_COUNT], b_new [BRU_LANE_COUNT];
    logic wq_valid [WQ];
    logic [PHT_W-1:0] wq_index [WQ];
    logic [1:0] wq_value [WQ];
    // The stored counter enters stage A through one 2:1 select: the forwarded
    // value (pending writes, all from flops) is resolved beside the read.
    always_comb
        for (int unsigned j = 0; j < BRU_LANE_COUNT; j++)
            b_new[j] = a_taken[j] ? (a_old[j] == 2'b11 ? 2'b11 : a_old[j] + 2'd1)
                                  : (a_old[j] == 2'b00 ? 2'b00 : a_old[j] - 2'd1);
    always_comb begin
        logic oldest_valid;
        oldest_index = 0;
        oldest_valid = 1'b0;
        for (int unsigned i = 0; i < BRU_LANE_COUNT; i++)
            if (train_valid[i] && (!oldest_valid || train_age[i] < train_age[oldest_index])) begin
                oldest_index = i;
                oldest_valid = 1'b1;
            end
    end
    for (genvar i = 0; i < BRU_LANE_COUNT; i++) begin : train_stage_a
        logic fwd;
        logic [1:0] fwd_value, old;
        // Newest pending value of the entry, oldest first: the write that
        // committed last edge (BRAM only), the queue, then stage B.
        always_comb begin
            fwd = sa_stored_fwd[i];
            fwd_value = sa_stored_fwd_value[i];
            for (int unsigned q = 0; q < WQ; q++)
                if (wq_valid[q] && wq_index[q] == sa_index[i]) begin
                    fwd = 1'b1;
                    fwd_value = wq_value[q];
                end
            for (int unsigned j = 0; j < BRU_LANE_COUNT; j++)
                if (a_valid[j] && a_index[j] == sa_index[i]) begin
                    fwd = 1'b1;
                    fwd_value = b_new[j];
                end
            old = fwd ? fwd_value : sa_stored[i];
        end
        always_ff @(posedge clk) begin
            a_valid[i] <= !reset_reg && sa_valid[i];
            a_taken[i] <= sa_taken[i];
            a_index[i] <= sa_index[i];
            a_old[i] <= old;
        end
    end
    // Pending updates oldest first: the queue, then this cycle's stage B lanes.
    localparam int unsigned CANDIDATES = WQ + BRU_LANE_COUNT;
    logic c_valid [CANDIDATES];
    logic [PHT_W-1:0] c_index [CANDIDATES];
    logic [1:0] c_value [CANDIDATES];
    always_comb begin
        for (int unsigned q = 0; q < WQ; q++) begin
            c_valid[q] = wq_valid[q];
            c_index[q] = wq_index[q];
            c_value[q] = wq_value[q];
        end
        for (int unsigned j = 0; j < BRU_LANE_COUNT; j++) begin
            c_valid[WQ + j] = a_valid[j];
            c_index[WQ + j] = a_index[j];
            c_value[WQ + j] = b_new[j];
        end
    end
    // Write the oldest pending update; the next WQ wait in the queue.
    logic next_valid [WQ];
    logic [PHT_W-1:0] next_index [WQ];
    logic [1:0] next_value [WQ];
    always_comb begin
        int unsigned taken;
        write_valid = 1'b0;
        write_index = 'x;
        write_value = 'x;
        for (int unsigned q = 0; q < WQ; q++) begin
            next_valid[q] = 1'b0;
            next_index[q] = 'x;
            next_value[q] = 'x;
        end
        taken = 0;
        for (int unsigned c = 0; c < CANDIDATES; c++) begin
            if (c_valid[c]) begin
                if (!write_valid) begin
                    write_valid = 1'b1;
                    write_index = c_index[c];
                    write_value = c_value[c];
                end else if (taken < WQ) begin
                    next_valid[taken] = 1'b1;
                    next_index[taken] = c_index[c];
                    next_value[taken] = c_value[c];
                    taken++;
                end
            end
        end
    end
    for (genvar q = 0; q < WQ; q++) begin : write_queue
        always_ff @(posedge clk) begin
            wq_valid[q] <= !reset_reg && next_valid[q];
            wq_index[q] <= next_index[q];
            wq_value[q] <= next_value[q];
        end
    end
    // GHT Writes
    if (ENABLE_SQUASHED_TRAINING) begin : ghr_all
        // Every trained branch shifts in, oldest first, so the history follows
        // program order regardless of how branches paired at resolution.
        // Ages are distinct within a cycle; one pass per age keeps it a small
        // fixed mux chain on a register that is off the prediction path.
        always_ff @(posedge clk) begin
            logic [GSHARE_GHR_DEPTH-1:0] next;
            next = ghr;
            for (int unsigned age = 0; age < 2**AGE_WIDTH; age++)
                for (int unsigned i = 0; i < BRU_LANE_COUNT; i++)
                    if (train_valid[i] && train_age[i] == AGE_WIDTH'(age))
                        next = {next[GSHARE_GHR_DEPTH-2:0], train_taken[i]};
            ghr <= next;
            history_row <= fold_row(next);
        end
    end else begin : ghr_oldest
        always_ff @(posedge clk) begin
            int unsigned oldest_index;
            logic oldest_valid;
            oldest_index = '0;
            oldest_valid = 1'b0;
            for (int unsigned i = 0; i < BRU_LANE_COUNT; i++) begin
                if (train_valid[i] &&
                    (!oldest_valid || train_age[i] < train_age[oldest_index])) begin
                    oldest_index = i;
                    oldest_valid = 1'b1;
                end
            end
            if (train_valid[oldest_index]) begin
                ghr <= {ghr[GSHARE_GHR_DEPTH-2:0], train_taken[oldest_index]};
                history_row <= fold_row({ghr[GSHARE_GHR_DEPTH-2:0], train_taken[oldest_index]});
            end else begin
                ghr <= ghr;
                history_row <= fold_row(ghr);
            end
        end
    end

endmodule
