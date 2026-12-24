module FetchTop
    import Parameters::*;
    import DerivedParameters::*;
    import Enumerations::*;
(

    // Standard Inputs
    input logic clk,
    input logic reset,

    // Instruction fetch port to the shared RAM (via the system Crossbar).
    // One request per cycle; the response arrives the next cycle. A cycle
    // with fetch_valid low means the request was not served and Fetch
    // re-requests the same address.
    output logic fetch_request,
    output logic [31:0] fetch_address,
    // I$ row after fetch_address's, and the I$'s stored
    // {branch, compressed} per halfword.
    output logic [31:0] fetch_row_next,
    input logic [FETCH_WORDS*2-1:0][1:0] fetch_predecode,
    input logic [FETCH_WORDS*32-1:0] fetch_data,
    input logic fetch_valid,
    // I$ miss replay (cached mode; 0 otherwise): registered, one cycle after
    // the missed window was served. Refetch fetch_replay_pc.
    input logic fetch_replay,
    input logic [31:0] fetch_replay_pc,

    // Redirect Inputs
    input logic [31:0] redirect_pc,
    input logic [31:0] redirect_row_next,
    // redirect_pc lies outside the trimmed fetch PC range: every fetch until
    // the next redirect is tagged INST_ACCESS_FAULT (sampled with redirect_fetch).
    input logic redirect_fault,
    input logic redirect_fetch, // Registered recovery launch; pulses with redirect_taken.
    input logic redirect_taken, // Registered recovery pulse.
    input logic redirect_fence, // FENCE/FENCE.I retire: clears the BTB.

    // Output to Decode Stage
    output logic [31:0] serve_data_reg [ISSUE_WIDTH-1:0],
    output logic [4:0] serve_rs1 [ISSUE_WIDTH-1:0],
    output logic [4:0] serve_rs2 [ISSUE_WIDTH-1:0],
    output logic [4:0] serve_rd [ISSUE_WIDTH-1:0],
    output logic [4:0] serve_rs3 [ISSUE_WIDTH-1:0],
    output logic serve_rs1_float [ISSUE_WIDTH-1:0],
    output logic serve_rs2_float [ISSUE_WIDTH-1:0],
    output logic serve_rs3_float [ISSUE_WIDTH-1:0],
    output logic serve_rd_float [ISSUE_WIDTH-1:0],
    output logic serve_rs1_used [ISSUE_WIDTH-1:0],
    output logic serve_rs2_used [ISSUE_WIDTH-1:0],
    output logic serve_rd_written [ISSUE_WIDTH-1:0],
    output logic [$bits(DecodeCapability_)-1:0] serve_capability [ISSUE_WIDTH-1:0],
    output logic [6:0] serve_immediate_upper_select [ISSUE_WIDTH-1:0],
    output logic serve_fp_consumer [ISSUE_WIDTH-1:0],
    output TrapType_ serve_trap [ISSUE_WIDTH-1:0],
    output fetch_pc_t serve_pc_reg [ISSUE_WIDTH-1:0],
    output logic serve_valid_reg [ISSUE_WIDTH-1:0],
    output logic serve_c_reg [ISSUE_WIDTH-1:0],
    output logic serve_taken_reg [ISSUE_WIDTH-1:0],
    output logic [PREDICT_TAG_W-1:0] serve_pht_reg [ISSUE_WIDTH-1:0],
    output logic [WINDOW_ID_W-1:0] serve_window_reg [ISSUE_WIDTH-1:0],
    // RAS state of a lane's fetch window (its BRU check and repair), read by the
    // window number of the operand-stage packet.
    input logic [WINDOW_ID_W-1:0] branch_window [TOTAL_LANE_COUNT-1:0],
    output fetch_pc_t return_target [TOTAL_LANE_COUNT-1:0],
    output logic [RAS_SNAP_W-1:0] return_snapshot [TOTAL_LANE_COUNT-1:0],
    // RAS repair: {enable, pop, snapshot} with the registered branch redirect.
    input logic [RAS_RESTORE_W-1:0] redirect_ras,

    // GShare training (registered, fires once per resolved conditional branch).
    // Unused when ENABLE_GSHARE = 0.
    input logic train_valid [BRU_LANE_COUNT-1:0],
    input logic train_taken [BRU_LANE_COUNT-1:0],
    input logic [AGE_WIDTH-1:0] train_age [BRU_LANE_COUNT-1:0],
    input logic [PHT_INDEX_W-1:0] train_pht [BRU_LANE_COUNT-1:0],

    // Consumption from Decode Stage
    input logic stall,
    input logic [$clog2(ISSUE_WIDTH+1)-1:0] serve_normal_count
);

    Definitions::BranchInput_ branch_input [FETCH_WORDS*2-1:0];
    Definitions::BranchOutput_ branch_output [FETCH_WORDS*2-1:0]; // to the Queue (after the RAS override)
    Definitions::BranchOutput_ raw_output [FETCH_WORDS*2-1:0];    // direction predictor
    logic ras_commit;
    fetch_pc_t early_lookup_pc [FETCH_WORDS*2-1:0];
    logic early_lookup_capture, early_partial_capture, early_use_partial;
    logic ras_stage_transfer, ras_prediction_valid;
    logic ras_stage_keep [FETCH_WORDS*2-1:0];
    logic [RAS_SNAP_W-1:0] ras_snapshot;
    fetch_pc_t ras_next_pc [FETCH_WORDS*2:0]; // staging window PC + 2*(i+1)
    logic [31:0] ras_top_row_next;
    fetch_pc_t ras_top; // RAS top for return-kind BTB steers
    logic [PREDICT_TAG_W-1:0] branch_pht_index [FETCH_WORDS*2-1:0];
    logic [WINDOW_ID_W-1:0] accept_window, staging_window, prediction_window;
    logic [31:0] req_address;
    logic req_valid;
    assign fetch_request = req_valid;
    assign fetch_address = req_address;

    Queue queue (
        .clk(clk),
        .reset(reset),
        .ras_top(ras_top),
        .ras_top_row_next,

        .redirect_fetch(redirect_fetch),
        .redirect_pc(redirect_pc),
        .redirect_row_next,
        .redirect_fault(redirect_fault),
        .redirect_taken(redirect_taken),
        .redirect_fence(redirect_fence),

        .req_address(req_address),
        .req_row_next(fetch_row_next),
        .req_valid(req_valid),

        .fetch_data(fetch_data),
        .fetch_predecode(fetch_predecode),
        .ras_next_pc,
        .fetch_valid(fetch_valid),
        .fetch_replay(fetch_replay),
        .fetch_replay_pc(fetch_replay_pc),

        .serve_data_reg(serve_data_reg),
        .serve_rs1(serve_rs1),
        .serve_rs2(serve_rs2),
        .serve_rd(serve_rd),
        .serve_rs3(serve_rs3),
        .serve_rs1_float(serve_rs1_float),
        .serve_rs2_float(serve_rs2_float),
        .serve_rs3_float(serve_rs3_float),
        .serve_rd_float(serve_rd_float),
        .serve_rs1_used(serve_rs1_used),
        .serve_rs2_used(serve_rs2_used),
        .serve_rd_written(serve_rd_written),
        .serve_capability(serve_capability),
        .serve_immediate_upper_select(serve_immediate_upper_select),
        .serve_fp_consumer(serve_fp_consumer),
        .serve_trap(serve_trap),
        .serve_pc_reg(serve_pc_reg),
        .serve_valid_reg(serve_valid_reg),
        .serve_c_reg(serve_c_reg),
        .serve_taken_reg(serve_taken_reg),
        .serve_pht_reg(serve_pht_reg),
        .serve_window_reg(serve_window_reg),
        .accept_window, .staging_window, .prediction_window,
        .ras_commit,
        .early_lookup_pc, .early_lookup_capture, .early_partial_capture, .early_use_partial,
        .ras_stage_transfer, .ras_prediction_valid, .ras_stage_keep,

        .branch_input(branch_input),
        .branch_output(branch_output),
        .branch_pht_index(branch_pht_index),

        .stall(stall),
        .serve_normal_count(serve_normal_count)
    );

    // Direction predictor: GShare, or the static BTFNT per slot. The PHT index
    // is a constant zero without GShare, so its carried bit is removed.
    if (ENABLE_GSHARE && ENABLE_TAGE) begin : tage_predictor
        Tage tage (
            .clk(clk),
            .reset(reset),
            .branch_input(branch_input),
            .branch_output(raw_output),
            .branch_pht_index(branch_pht_index),
            .request_pc(req_address),
            .lookup_capture(early_lookup_capture),
            .partial_capture(early_partial_capture),
            .use_partial(early_use_partial),
            .accept_window,
            .train_valid(train_valid),
            .train_taken(train_taken),
            .train_age(train_age),
            .train_pht(train_pht)
        );
    end else if (ENABLE_GSHARE) begin : gshare_predictor
        GShare gshare (
            .clk(clk),
            .reset(reset),
            .branch_input(branch_input),
            .branch_output(raw_output),
            .branch_pht_index(branch_pht_index),
            .lookup_pc(early_lookup_pc),
            .request_pc(req_address),
            .lookup_capture(early_lookup_capture),
            .partial_capture(early_partial_capture),
            .use_partial(early_use_partial),
            .train_valid(train_valid),
            .train_taken(train_taken),
            .train_age(train_age),
            .train_pht(train_pht)
        );
    end else begin : static_predictors
        for (genvar i = 0; i < FETCH_WORDS*2; i++) begin : predictors
            Predictor predictor (
                .clk(clk),
                .reset(reset),
                .branch_input(branch_input[i]),
                .branch_output(raw_output[i])
            );
            assign branch_pht_index[i] = '0;
        end
    end

    // Return address stack: overrides the direction predictor for JALR-class
    // slots. A return predicts taken to the top of stack (a flop) when the
    // stack is not empty; any other JALR predicts not taken. One 2:1 select
    // after the predictor, in parallel decode from the staging data.
    if (ENABLE_RAS) begin : return_stack
        logic slot_jalr [FETCH_WORDS*2-1:0], slot_return [FETCH_WORDS*2-1:0];
        logic top_valid;
        fetch_pc_t top;
        RAS ras (
            .clk(clk),
            .reset(reset),
            .redirect_taken(redirect_taken),
            .branch_input(branch_input),
            .slot_jalr(slot_jalr),
            .slot_return(slot_return),
            .top_valid(top_valid),
            .top(top),
            .top_row_next(ras_top_row_next),
            .commit(ras_commit),
            .stage_transfer(ras_stage_transfer),
            .stage_keep(ras_stage_keep),
            .prediction_valid(ras_prediction_valid),
            .use_partial(early_use_partial),
            .next_pc(ras_next_pc),
            .snapshot(ras_snapshot),
            .restore(redirect_ras)
        );
        assign ras_top = top;
        // Per-window RAS state: the top a return in the window was predicted to
        // (written as the window leaves staging, where it was predicted), and the
        // pointer/count before the window's own update (written as it commits).
        (* ram_style = "distributed" *) fetch_pc_t target_memory [1 << WINDOW_ID_W];
        (* ram_style = "distributed" *) logic [RAS_SNAP_W-1:0] snapshot_memory [1 << WINDOW_ID_W];
        always_ff @(posedge clk) begin
            if (ras_stage_transfer) target_memory[staging_window] <= top;
            if (ras_commit) snapshot_memory[prediction_window] <= ras_snapshot;
        end
        for (genvar l = 0; l < TOTAL_LANE_COUNT; l++) begin : window_read
            if (l >= 1 && l <= INTEGER_LANE_COUNT && EFFECTIVE_INTEGER_CAPS[l >= 1 && l <= INTEGER_LANE_COUNT ? l-1 : 0][1]) begin : branch_lane
                assign return_target[l] = target_memory[branch_window[l]];
                assign return_snapshot[l] = snapshot_memory[branch_window[l]];
            end else begin : other_lane
                assign return_target[l] = 'x;
                assign return_snapshot[l] = 'x;
            end
        end
        always_comb begin
            for (int unsigned i = 0; i < FETCH_WORDS*2; i++) begin
                branch_output[i] = raw_output[i];
                if (slot_jalr[i]) begin
                    branch_output[i].bp_taken = branch_input[i].bp_branch && slot_return[i] && top_valid;
                    branch_output[i].bp_redirect_pc = top;
                    branch_output[i].bp_target_wrapped = 1'b0; // a pushed return address is in range
                end
            end
        end
    end else begin : no_return_stack
        assign branch_output = raw_output;
        assign ras_snapshot = '0;
        assign ras_top = '0;
        assign ras_top_row_next = '0;
        assign return_target = '{default: 'x};
        assign return_snapshot = '{default: 'x};
    end


endmodule
