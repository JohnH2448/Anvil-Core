// Tage: tagged geometric-history conditional branch predictor (ENABLE_TAGE).
// A base table plus TAGE_TABLES tagged tables of increasing history length, all
// distributed RAM, read with the fetch request; one bank per halfword position.
//
// The prediction is the longest match that is not a new, unproven entry, else
// the base table: one flat priority select. The whole lookup is stored once per
// fetch window; a branch carries its window number and slot, and everything
// training needs is read back and derived when it trains.
module Tage
    import Parameters::*;
    import DerivedParameters::*;
    import Enumerations::*;
    import Definitions::*;
(
    input logic clk,
    input logic reset,

    input Definitions::BranchInput_ branch_input [FETCH_WORDS*2-1:0],
    output Definitions::BranchOutput_ branch_output [FETCH_WORDS*2-1:0],
    output logic [PREDICT_TAG_W-1:0] branch_pht_index [FETCH_WORDS*2-1:0],

    input logic [31:0] request_pc, // this cycle's fetch request
    input logic lookup_capture,    // the window requested last cycle enters staging
    input logic partial_capture,   // the staging window transfers leaving a partial
    input logic use_partial,       // slot 0 of the staging window is that partial
    input logic [WINDOW_ID_W-1:0] accept_window, // number of the window entering staging

    // Training (registered in BackendTop, once per resolved conditional branch)
    input logic train_valid [BRU_LANE_COUNT-1:0],
    input logic train_taken [BRU_LANE_COUNT-1:0],
    input logic [AGE_WIDTH-1:0] train_age [BRU_LANE_COUNT-1:0],
    input logic [PHT_INDEX_W-1:0] train_pht [BRU_LANE_COUNT-1:0]
);
    localparam int unsigned SLOTS = FETCH_WORDS * 2;
    localparam int unsigned TABLES = TAGE_TABLES;
    localparam int unsigned POS_W = $clog2(SLOTS);  // halfword position in its aligned group (bank)
    localparam int unsigned ROW_W = $clog2(TAGE_ENTRIES) - POS_W;
    localparam int unsigned BASE_ROW_W = $clog2(TAGE_BASE_ENTRIES) - POS_W;
    localparam int unsigned TAG_W = TAGE_TAG_WIDTH;
    localparam int unsigned HISTORY_W = TAGE_HISTORY[TABLES-1];

    if ((SLOTS & (SLOTS - 1)) != 0 || TAGE_ENTRIES < 2 * SLOTS || (TAGE_ENTRIES & (TAGE_ENTRIES - 1)) != 0 ||
        TAGE_BASE_ENTRIES < 2 * SLOTS || (TAGE_BASE_ENTRIES & (TAGE_BASE_ENTRIES - 1)) != 0 || TAG_W <= POS_W || TAG_W < 3)
    begin : bad_parameters
        $fatal(1, "Tage: table sizes and FETCH_WORDS must be powers of two, at least two rows per bank, TAGE_TAG_WIDTH >= 3 and above the position bits");
    end
    // XOR-fold of the newest `length` outcomes.
    function automatic logic [ROW_W-1:0] fold_row(input logic [HISTORY_W-1:0] history, input int unsigned length);
        fold_row = '0;
        for (int unsigned b = 0; b < length; b++) fold_row[b % ROW_W] ^= history[b];
    endfunction
    // Two folds of different widths, so equal rows rarely mean equal tags.
    function automatic logic [TAG_W-1:0] fold_tag(input logic [HISTORY_W-1:0] history, input int unsigned length);
        fold_tag = '0;
        for (int unsigned b = 0; b < length; b++) begin
            fold_tag[b % TAG_W] ^= history[b];
            fold_tag[(b % (TAG_W - 1)) + 1] ^= history[b];
        end
    endfunction
    function automatic logic [2:0] bump3(input logic [2:0] value, input logic up);
        return up ? (value == 3'd7 ? value : value + 3'd1) : (value == 3'd0 ? value : value - 3'd1);
    endfunction
    function automatic logic [1:0] bump2(input logic [1:0] value, input logic up);
        return up ? (value == 2'd3 ? value : value + 2'd1) : (value == 2'd0 ? value : value - 2'd1);
    endfunction

    logic reset_reg;
    always_ff @(posedge clk) reset_reg <= reset;

    // ------------------------------------------------------------ History
    // Resolved outcomes in program order (as in GShare). The folds are
    // registered alongside it, with no added lag.
    logic [BRU_LANE_COUNT-1:0] valid;
    always_comb
        for (int unsigned i = 0; i < BRU_LANE_COUNT; i++) begin
            valid[i] = train_valid[i];
            if (!ENABLE_SQUASHED_TRAINING)
                for (int unsigned j = 0; j < BRU_LANE_COUNT; j++)
                    if (j != i && train_valid[j] && train_age[j] < train_age[i]) valid[i] = 1'b0;
        end
    logic [HISTORY_W-1:0] history, history_next;
    logic [ROW_W-1:0] history_row [TABLES];
    logic [TAG_W-1:0] history_tag [TABLES];
    always_comb begin
        history_next = history;
        for (int unsigned age = 0; age < 2**AGE_WIDTH; age++)
            for (int unsigned i = 0; i < BRU_LANE_COUNT; i++)
                if (valid[i] && train_age[i] == AGE_WIDTH'(age))
                    history_next = {history_next[HISTORY_W-2:0], train_taken[i]};
    end
    always_ff @(posedge clk) begin
        history <= reset_reg ? '0 : history_next;
        for (int unsigned t = 0; t < TABLES; t++) begin
            history_row[t] <= fold_row(history_next, TAGE_HISTORY[t]);
            history_tag[t] <= fold_tag(history_next, TAGE_HISTORY[t]);
        end
    end

    // ------------------------------------------------------------ Request
    // Everything is a function of the request's aligned group. A slot past the
    // end of the group (unaligned window) keeps the group's row: another entry
    // than the same PC fetched in an aligned window, trained where it was read
    // (as in GShare's block RAM table). Its tag has the top bit flipped, so it
    // does not match the group's own instruction at that position.
    logic [31:0] group;
    assign group = request_pc >> (POS_W + 1);
    logic [TABLES-1:0][ROW_W-1:0] row, row_next;
    always_comb
        for (int unsigned t = 0; t < TABLES; t++)
            row_next[t] = ROW_W'(group) ^ ROW_W'(group >> (ROW_W - t)) ^ history_row[t];
    logic [TABLES-1:0][TAG_W-1:0] tag;     // expected tag of bank 0; bank b XORs b into the low bits
    logic [BASE_ROW_W-1:0] base_row;
    logic [POS_W-1:0] base_position;
    logic [SLOTS-1:0] wrapped;             // bank b holds a slot past the end of the group
    always_ff @(posedge clk) begin
        for (int unsigned t = 0; t < TABLES; t++) begin
            row[t] <= row_next[t];
            tag[t] <= {(TAG_W - POS_W)'(group), POS_W'(0)} ^ history_tag[t];
        end
        base_row <= BASE_ROW_W'(group);
        base_position <= request_pc[POS_W:1];
        for (int unsigned b = 0; b < SLOTS; b++) wrapped[b] <= POS_W'(b) < request_pc[POS_W:1];
    end

    // ------------------------------------------------------------ Tables
    // Write ports, registered in Training. decay: write the useful count only.
    logic write_valid [TABLES], write_decay [TABLES];
    logic [ROW_W-1:0] write_row [TABLES];
    logic [POS_W-1:0] write_position [TABLES];
    logic [TAG_W-1:0] write_tag [TABLES];
    logic [2:0] write_counter [TABLES];
    logic [1:0] write_useful [TABLES];
    logic base_write_valid;
    logic [BASE_ROW_W-1:0] base_write_row;
    logic [POS_W-1:0] base_write_position;
    logic [1:0] base_write_value;
    // Training stage 2 (below): each lane's rows, and the counters stored there.
    logic [TABLES-1:0][ROW_W-1:0] train_row [BRU_LANE_COUNT];
    logic [TABLES-1:0][SLOTS-1:0][2:0] stored_counter [BRU_LANE_COUNT];

    // Per-bank lookup results.
    logic [SLOTS-1:0][TABLES-1:0][1:0] bank_useful;
    logic [SLOTS-1:0][2*TABLES+2:0] bank_result; // {hit, direction, base_counter, predicted}
    for (genvar b = 0; b < SLOTS; b++) begin : bank
        logic [TABLES-1:0] hit;
        logic [TABLES-1:0][2:0] counter;
        // Own copy of the row per bank (timing: one flop would drive every bank).
        (* keep = "true" *) logic [TABLES-1:0][ROW_W-1:0] bank_row;
        always_ff @(posedge clk) bank_row <= row_next;
        logic [1:0] base_counter;
        for (genvar t = 0; t < TABLES; t++) begin : tagged_table
            // Three memories: useful decay does not know the entry's tag, and
            // only the counters need training read ports. No reset: empty
            // (tag valid bit 0, useful 0) from the initial value.
            (* ram_style = "distributed" *) logic [TAG_W:0] tag_memory [1 << ROW_W];
            (* ram_style = "distributed" *) logic [2:0] counter_memory [1 << ROW_W];
            (* ram_style = "distributed" *) logic [1:0] useful_memory [1 << ROW_W];
            initial for (int unsigned r = 0; r < (1 << ROW_W); r++) begin
                tag_memory[r] = '0;
                counter_memory[r] = '0;
                useful_memory[r] = '0;
            end
            assign hit[t] = tag_memory[bank_row[t]] == {1'b1, tag[t] ^ {wrapped[b], (TAG_W-1)'(b)}};
            assign counter[t] = counter_memory[bank_row[t]];
            assign bank_useful[b][t] = useful_memory[bank_row[t]];
            for (genvar l = 0; l < BRU_LANE_COUNT; l++) begin : train_read
                assign stored_counter[l][t][b] = counter_memory[train_row[l][t]];
            end
            always_ff @(posedge clk)
                if (write_valid[t] && write_position[t] == POS_W'(b)) begin
                    useful_memory[write_row[t]] <= write_useful[t];
                    if (!write_decay[t]) begin
                        tag_memory[write_row[t]] <= {1'b1, write_tag[t]};
                        counter_memory[write_row[t]] <= write_counter[t];
                    end
                end
        end
        (* ram_style = "distributed" *) logic [1:0] base_memory [1 << BASE_ROW_W];
        initial for (int unsigned r = 0; r < (1 << BASE_ROW_W); r++) base_memory[r] = 2'b01;
        assign base_counter = base_memory[base_row];
        always_ff @(posedge clk)
            if (base_write_valid && base_write_position == POS_W'(b))
                base_memory[base_write_row] <= base_write_value;

        // The longest proven match predicts. confident/direction are one level
        // behind the RAMs; the select is flat over them.
        logic [TABLES-1:0] confident, direction, select;
        logic predicted;
        always_comb begin
            for (int unsigned t = 0; t < TABLES; t++) begin
                direction[t] = counter[t][2];
                confident[t] = hit[t] && !(bank_useful[b][t] == 2'd0 && (counter[t] == 3'd3 || counter[t] == 3'd4));
            end
            predicted = base_counter[1] && confident == '0;
            for (int unsigned t = 0; t < TABLES; t++) begin
                select[t] = confident[t] && (confident >> (t + 1)) == '0;
                predicted |= select[t] && direction[t];
            end
        end
        assign bank_result[b] = {hit, direction, base_counter, predicted};
    end

    // ------------------------------------------------------------ Window table
    // One entry per window entering staging, by its number.
    localparam int unsigned RESULT_W = 2*TABLES + 3;
    localparam int unsigned WINDOW_BITS = TABLES * (ROW_W + TAG_W) + BASE_ROW_W + POS_W + SLOTS * TABLES * 2;
    (* ram_style = "distributed" *) logic [WINDOW_BITS-1:0] window_memory [1 << WINDOW_ID_W];
    always_ff @(posedge clk)
        if (lookup_capture) window_memory[accept_window] <= {row, tag, base_row, base_position, bank_useful};
    // The results end the lookup path, so they are registered and written a cycle
    // later (timing). They are read back much later, when a branch trains.
    (* ram_style = "distributed" *) logic [SLOTS*RESULT_W-1:0] result_memory [1 << WINDOW_ID_W];
    logic [SLOTS-1:0][RESULT_W-1:0] result_q;
    logic [WINDOW_ID_W-1:0] result_window_q;
    logic result_write_q;
    always_ff @(posedge clk) begin
        result_write_q <= lookup_capture;
        result_window_q <= accept_window;
        result_q <= bank_result;
        if (result_write_q) result_memory[result_window_q] <= result_q;
    end

    // ------------------------------------------------------------ Staging
    logic early [SLOTS], partial; // predicted direction per slot
    for (genvar i = 0; i < SLOTS; i++) begin : slot
        logic [POS_W-1:0] position;
        assign position = base_position + POS_W'(i);
        always_ff @(posedge clk)
            if (lookup_capture) early[i] <= bank_result[position][0];
    end
    // A slot-0 partial has the PC of the previous window's last slot.
    always_ff @(posedge clk)
        if (partial_capture) partial <= early[SLOTS-1];

    fetch_pc_t target_pc [FETCH_WORDS*2-1:0];
    logic target_wrapped [FETCH_WORDS*2-1:0];
    for (genvar i = 0; i < SLOTS; i++) begin : targets
        BranchTarget target (
            .branch_input(branch_input[i]),
            .redirect_pc(target_pc[i]),
            .target_wrapped(target_wrapped[i])
        );
    end
    always_comb
        for (int unsigned i = 0; i < SLOTS; i++) begin
            logic jump;
            branch_pht_index[i] = {i == 0 && use_partial, POS_W'(i)};
            // JAL is opcode bit 3; C.J/C.JAL have funct3[2] (bit 14) clear.
            jump = branch_input[i].bp_compressed ? !branch_input[i].bp_instruction[14]
                                                 : branch_input[i].bp_instruction[3];
            branch_output[i].bp_redirect_pc = target_pc[i];
            branch_output[i].bp_target_wrapped = target_wrapped[i];
            branch_output[i].bp_valid = branch_input[i].bp_branch;
            branch_output[i].bp_taken = branch_input[i].bp_branch && (jump || (i == 0 && use_partial ? partial : early[i]));
        end

    // ------------------------------------------------------------ Training
    // Stage 1 reads the window table; stage 2 reads the counters, computes the
    // updates and registers the write ports. One write per table per cycle: when
    // two branches want the same table the lower lane wins and the other update
    // is dropped.
    // - The provider's counter moves toward the outcome; its useful count moves
    //   when provider and alternate disagree.
    // - A mispredict allocates in the first longer table whose entry is not
    //   useful; if there is none, all longer entries lose one useful count.
    logic [BRU_LANE_COUNT-1:0] request_valid [TABLES], request_decay [TABLES];
    logic [BRU_LANE_COUNT-1:0][2:0] request_counter [TABLES];
    logic [BRU_LANE_COUNT-1:0][1:0] request_useful [TABLES];
    logic [BRU_LANE_COUNT-1:0] lane_valid;
    logic [TABLES-1:0][TAG_W-1:0] train_tag [BRU_LANE_COUNT];
    logic [BASE_ROW_W-1:0] train_base_row [BRU_LANE_COUNT];
    logic [POS_W-1:0] train_position [BRU_LANE_COUNT];
    logic [1:0] train_base_value [BRU_LANE_COUNT];
    logic train_wrapped [BRU_LANE_COUNT];
    for (genvar i = 0; i < BRU_LANE_COUNT; i++) begin : train_lane
        logic taken;
        logic [TABLES-1:0][1:0] useful;
        logic [TABLES-1:0] provider, longer, free, allocate;
        logic [1:0] base_counter;
        logic direction, alternate, predicted, mispredict;
        logic [TABLES-1:0] hits, directions;
        // A partial was looked up as the last slot of the window before.
        logic from_previous, carried_predicted;
        logic [WINDOW_ID_W-1:0] carried_window, lookup_window;
        logic [POS_W-1:0] carried_slot, lookup_position, start_position;
        logic [1:0] carried_base;
        logic [TABLES-1:0][ROW_W-1:0] stored_row;
        logic [TABLES-1:0][TAG_W-1:0] stored_tag;
        logic [BASE_ROW_W-1:0] stored_base_row;
        logic [SLOTS-1:0][TABLES-1:0][1:0] stored_useful;
        logic [SLOTS-1:0][RESULT_W-1:0] stored_result;
        assign {carried_window, from_previous, carried_slot} = train_pht[i];
        assign lookup_window = carried_window - WINDOW_ID_W'(from_previous);
        assign {stored_row, stored_tag, stored_base_row, start_position, stored_useful} = window_memory[lookup_window];
        assign stored_result = result_memory[lookup_window];
        assign lookup_position = start_position + (from_previous ? POS_W'(SLOTS - 1) : carried_slot);
        assign {hits, directions, carried_base, carried_predicted} = stored_result[lookup_position];
        always_ff @(posedge clk) begin
            lane_valid[i] <= valid[i] && !reset_reg;
            taken <= train_taken[i];
            train_row[i] <= stored_row;
            train_tag[i] <= stored_tag;
            train_base_row[i] <= stored_base_row;
            useful <= stored_useful[lookup_position];
            train_wrapped[i] <= lookup_position < start_position;
            train_position[i] <= lookup_position;
            base_counter <= carried_base;
            predicted <= carried_predicted;
            // Longest match provides; alternate is the direction without it.
            provider <= '0;
            direction <= carried_base[1];
            alternate <= carried_base[1];
            for (int unsigned t = 0; t < TABLES; t++)
                if (hits[t]) begin
                    provider <= TABLES'(1) << t;
                    direction <= directions[t];
                    alternate <= carried_base[1];
                    for (int unsigned u = 0; u < t; u++) if (hits[u]) alternate <= directions[u];
                end
        end
        assign mispredict = predicted != taken;
        assign train_base_value[i] = bump2(base_counter, taken);
        for (genvar t = 0; t < TABLES; t++) begin : table_request
            // Tables with a longer history than the provider.
            assign longer[t] = (provider >> t) == '0;
            assign free[t] = longer[t] && useful[t] == 2'd0;
            assign allocate[t] = free[t] && (free & ((TABLES'(1) << t) - TABLES'(1))) == '0;
            assign request_decay[t][i] = !provider[t] && !allocate[t];
            assign request_valid[t][i] = lane_valid[i] &&
                (provider[t] || (mispredict && (allocate[t] || (longer[t] && free == '0))));
            assign request_counter[t][i] = provider[t] ? bump3(stored_counter[i][t][train_position[i]], taken) :
                                           taken ? 3'd4 : 3'd3;
            assign request_useful[t][i] = provider[t] ?
                (direction == alternate ? useful[t] : bump2(useful[t], direction == taken)) :
                allocate[t] ? 2'd0 : useful[t] - 2'd1;
        end
    end
    localparam int unsigned LANE_W = BRU_LANE_COUNT > 1 ? $clog2(BRU_LANE_COUNT) : 1;
    function automatic logic [LANE_W-1:0] lowest(input logic [BRU_LANE_COUNT-1:0] requests);
        lowest = '0;
        for (int unsigned i = BRU_LANE_COUNT; i-- > 0;)
            if (requests[i]) lowest = LANE_W'(i);
    endfunction
    for (genvar t = 0; t < TABLES; t++) begin : table_write
        logic [LANE_W-1:0] lane;
        assign lane = lowest(request_valid[t]);
        always_ff @(posedge clk) begin
            write_valid[t] <= |request_valid[t] && !reset_reg;
            write_decay[t] <= request_decay[t][lane];
            write_row[t] <= train_row[lane][t];
            write_position[t] <= train_position[lane];
            write_tag[t] <= train_tag[lane][t] ^ {train_wrapped[lane], (TAG_W-1)'(train_position[lane])};
            write_counter[t] <= request_counter[t][lane];
            write_useful[t] <= request_useful[t][lane];
        end
    end
    logic [LANE_W-1:0] base_lane;
    assign base_lane = lowest(lane_valid);
    always_ff @(posedge clk) begin
        base_write_valid <= |lane_valid && !reset_reg;
        base_write_row <= train_base_row[base_lane];
        base_write_position <= train_position[base_lane];
        base_write_value <= train_base_value[base_lane];
    end
endmodule
