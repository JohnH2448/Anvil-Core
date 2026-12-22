module Queue
    import Parameters::*;
    import DerivedParameters::*;
    import Definitions::*;
    import Enumerations::*;
(

    // Standard Inputs
    input logic clk,
    input logic reset,

    // Redirect Inputs
    input logic [31:0] redirect_pc,
    input logic [31:0] redirect_row_next, // ENABLE_FAST_FETCH: fetch_row_after(redirect_pc)
    // redirect_pc lies outside the trimmed fetch PC range: every fetch until
    // the next redirect is tagged INST_ACCESS_FAULT (sampled with redirect_fetch).
    input logic redirect_fault,
    // RAS top (registered top or forwarded pending push), for return-kind
    // BTB steers. Unused without the RAS.
    input fetch_pc_t ras_top,
    input logic [31:0] ras_top_row_next, // fetch_row_after(ras_top)
    input logic redirect_fetch, // Registered recovery launch; pulses with redirect_taken.
    input logic redirect_taken, // Registered recovery pulse.
    // FENCE/FENCE.I retire (with its redirect): clears the BTB.
    input logic redirect_fence,

    // Memory Request
    output logic [31:0] req_address,
    output logic [31:0] req_row_next, // ENABLE_FAST_FETCH: next I$ row (address >> ROW_SHIFT) + 1
    output logic req_valid,
    output logic req_ready,

    // Memory Response
    input logic [FETCH_WORDS*32-1:0] fetch_data,
    input logic [FETCH_WORDS*2-1:0][1:0] fetch_predecode,
    output fetch_pc_t ras_next_pc [FETCH_WORDS*2:0],
    input logic fetch_valid,
    // I$ miss replay (cached mode; 0 otherwise): registered, one cycle after
    // the missed window was served. Refetch fetch_replay_pc.
    input logic fetch_replay,
    input logic [31:0] fetch_replay_pc,

    // Linear Instruction Outputs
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
    output logic serve_branch_reg [ISSUE_WIDTH-1:0],
    output logic [PHT_INDEX_W-1:0] serve_pht_reg [ISSUE_WIDTH-1:0],
    output logic [RAS_TARGET_W-1:0] serve_ras_reg [ISSUE_WIDTH-1:0], // predicted return target (0 when off)
    output logic [RAS_SNAP_W-1:0] serve_snap_reg [ISSUE_WIDTH-1:0], // RAS repair snapshot (0 when off)

    // Branch Preditor Communication
    output BranchInput_ branch_input [FETCH_WORDS*2-1:0],
    input BranchOutput_ branch_output [FETCH_WORDS*2-1:0],
    input logic [PHT_INDEX_W-1:0] branch_pht_index [FETCH_WORDS*2-1:0], // GShare index, captured with the result

    // RAS update: the prediction window committing to the FIFO this edge.
    input logic [RAS_SNAP_W-1:0] ras_snapshot, // RAS state before the committing window (repair)
    // GShare early PHT read: the arriving window's slot PCs, its capture into
    // staging, and partial-instruction capture/use for slot 0.
    output fetch_pc_t early_lookup_pc [FETCH_WORDS*2-1:0],
    output logic early_lookup_capture, early_partial_capture, early_use_partial,
    // RAS pending-push capture: the staging window as it transfers.
    output logic ras_stage_transfer, ras_prediction_valid,
    output logic ras_stage_keep [FETCH_WORDS*2-1:0],
    output logic ras_commit,

    // Global backend stall. Applied only as the final select of serve, FIFO
    // pointer and real_pc next state, never inside their arithmetic.
    input logic stall,
    // Stall-free count of consecutive serve lanes Decode consumes from lane zero.
    input logic [$clog2(ISSUE_WIDTH+1)-1:0] serve_normal_count
);

    // Normal-case PC consumption. Reset and flush are early (registered or
    // external) and stay inside; stall selects between this and holding real_pc.
    // Do not rely on redirect propagating through upstream consumption logic.
    logic reset_reg; // Registered below (Registers External Reset Signal).
    logic [$clog2(ISSUE_WIDTH+1)-1:0] serve_consumed_active;
    assign serve_consumed_active = (reset || reset_reg || redirect_taken) ? '0 : serve_normal_count;

    // Derived Constants
    localparam unsigned FIFO_INDEX_W = $clog2(FETCH_FIFO_WORDS);
    localparam unsigned PUSH_COUNT_W = $clog2(FETCH_SLOTS + 1);
    localparam unsigned SERVE_COUNT_W = $clog2(ISSUE_WIDTH + 1);

    // FIFO Power of Two Check
    if (!(FETCH_FIFO_WORDS > 0 && (FETCH_FIFO_WORDS & (FETCH_FIFO_WORDS - 1)) == 0)) begin : invalid_fifo_words
        initial $error("FETCH_FIFO_WORDS must be a power of 2");
    end

    // Identifies 32-Bit Word Branches
    function automatic logic is_branch32(input logic [15:0] low_half);
        is_branch32 = (low_half[6:0] == 7'b1100011) ||
            (low_half[6:0] == 7'b1101111);
    endfunction

    // Identifies 16-Bit Word Branches
    function automatic logic is_branch16(input logic [15:0] half_word);
        is_branch16 = (half_word[1:0] == 2'b01) &&
            ((half_word[15:13] == 3'b101) ||
             (half_word[15:13] == 3'b001) ||
             (half_word[15:13] == 3'b110) ||
             (half_word[15:13] == 3'b111));
    endfunction

    // RAS: JALR, C.JR and C.JALR are marked as branches so the prediction stage
    // sees them (from the low halfword, like is_branch32).
    function automatic logic is_jalr(input logic [15:0] h);
        is_jalr = h[6:0] == 7'b1100111 ||
            (h[1:0] == 2'b10 && h[15:13] == 3'b100 && h[6:2] == 5'd0 && h[11:7] != 5'd0);
    endfunction

    // Calculates Cannonical Next PC Delta from Instruction Data
    function automatic logic [31:0] pc_step(
        input logic [31:0] instruction, input logic compressed, input logic taken);
        begin
            pc_step = compressed ? 32'd2 : 32'd4;
            if (taken) begin
                if (compressed) begin
                    if (instruction[15:14] == 2'b11)
                        pc_step = {{23{instruction[12]}}, instruction[12], instruction[6:5],
                            instruction[2], instruction[11:10], instruction[4:3], 1'b0};
                    else
                        pc_step = {{20{instruction[12]}}, instruction[12], instruction[8],
                            instruction[10:9], instruction[6], instruction[7], instruction[2],
                            instruction[11], instruction[5:3], 1'b0};
                end else if (instruction[6:0] == 7'b1101111)
                    pc_step = {{11{instruction[31]}}, instruction[31], instruction[19:12],
                        instruction[20], instruction[30:21], 1'b0};
                else
                    pc_step = {{19{instruction[31]}}, instruction[31], instruction[7],
                        instruction[30:25], instruction[11:8], 1'b0};
            end
        end
    endfunction

    localparam bit STORED_PREDECODE = ENABLE_FAST_FETCH && ENABLE_CACHES && ENABLE_STREAM_ICACHE;
    // Fetch Address and Response Tracking
    fetch_pc_t prefetch_pc;
    fetch_pc_t prefetch_pc_next;
    fetch_pc_t steered_pc_next; // prefetch_pc_next without a redirect or reset
    // prefetch_pc + one window, registered with prefetch_pc (timing: the
    // sequential candidate of prefetch_pc_next is a flop, not an adder ahead
    // of the BTB lookup).
    fetch_pc_t prefetch_seq;
    fetch_pc_t response_pc_reg;

    // Registered Fetch Staging and Predecode
    logic [FETCH_WORDS*32-1:0] fetch_staging_reg;
    fetch_pc_t fetch_staging_pc;
    fetch_pc_t fetch_lane_pc [FETCH_SLOTS-1:0];
    logic staging_occupied;
    wire fetch_staging_reg_valid = staging_occupied && !redirect_fetch;
    logic [FETCH_SLOTS-1:0] fetch_branch_reg;
    logic [FETCH_SLOTS-1:0] fetch_c_reg;
    // Staging window PC + 2*(i+1): the RAS picks a call's return address here.
    fetch_pc_t fetch_window_end [1:0];
    always_comb begin
        for (int unsigned i = 0; i < FETCH_SLOTS - 1; i++) ras_next_pc[i] = fetch_lane_pc[i+1];
        ras_next_pc[FETCH_SLOTS-1] = fetch_window_end[0];
        ras_next_pc[FETCH_SLOTS] = fetch_window_end[1];
    end

    // Registered Partial-Instruction Recovery
    logic tail_partial;
    logic [15:0] partial_half_reg;
    fetch_pc_t partial_pc_reg;
    logic partial_branch_reg;

    // Combinational Instruction Reconstruction
    logic [(FETCH_SLOTS+1)*16-1:0] packet_half_window;
    logic packet_start [FETCH_SLOTS-1:0];
    logic [31:0] packet_data [FETCH_SLOTS-1:0];
    fetch_pc_t packet_pc [FETCH_SLOTS-1:0];
    logic packet_valid [FETCH_SLOTS-1:0];
    logic packet_c [FETCH_SLOTS-1:0];
    logic packet_branch [FETCH_SLOTS-1:0];
    logic packet_new_partial;
    logic [15:0] packet_partial_half;
    fetch_pc_t packet_partial_pc;
    logic [PUSH_COUNT_W-1:0] stage_push_count;
    // Valid instructions in the staging window, ignoring predictions: an upper
    // bound on stage_push_count with no direction-predictor dependency.
    logic [PUSH_COUNT_W-1:0] stage_valid_count;

    logic [4:0] packet_rs1 [FETCH_SLOTS-1:0];
    logic [4:0] packet_rs2 [FETCH_SLOTS-1:0];
    logic [4:0] packet_rd [FETCH_SLOTS-1:0];
    logic [4:0] packet_rs3 [FETCH_SLOTS-1:0];
    logic packet_rs1_float [FETCH_SLOTS-1:0];
    logic packet_rs2_float [FETCH_SLOTS-1:0];
    logic packet_rs3_float [FETCH_SLOTS-1:0];
    logic packet_rd_float [FETCH_SLOTS-1:0];
    logic packet_rs1_used [FETCH_SLOTS-1:0];
    logic packet_reads_rs2 [FETCH_SLOTS-1:0];
    logic packet_rd_written [FETCH_SLOTS-1:0];
    DecodeCapability_ packet_capability [FETCH_SLOTS-1:0];
    logic [4:0] prediction_rs1 [FETCH_SLOTS-1:0];
    logic [4:0] prediction_rs2 [FETCH_SLOTS-1:0];
    logic [4:0] prediction_rd [FETCH_SLOTS-1:0];
    logic [4:0] prediction_rs3 [FETCH_SLOTS-1:0];
    logic prediction_rs1_float [FETCH_SLOTS-1:0];
    logic prediction_rs2_float [FETCH_SLOTS-1:0];
    logic prediction_rs3_float [FETCH_SLOTS-1:0];
    logic prediction_rd_float [FETCH_SLOTS-1:0];
    logic prediction_rs1_used [FETCH_SLOTS-1:0];
    logic prediction_reads_rs2 [FETCH_SLOTS-1:0];
    logic prediction_rd_written [FETCH_SLOTS-1:0];
    logic [$bits(DecodeCapability_)-1:0] prediction_capability [FETCH_SLOTS-1:0];
    logic [4:0] fifo_rs1 [FETCH_FIFO_WORDS-1:0];
    logic [4:0] fifo_rs2 [FETCH_FIFO_WORDS-1:0];
    logic [4:0] fifo_rd [FETCH_FIFO_WORDS-1:0];
    logic [4:0] fifo_rs3 [FETCH_FIFO_WORDS-1:0];
    logic fifo_rs1_float [FETCH_FIFO_WORDS-1:0];
    logic fifo_rs2_float [FETCH_FIFO_WORDS-1:0];
    logic fifo_rs3_float [FETCH_FIFO_WORDS-1:0];
    logic fifo_rd_float [FETCH_FIFO_WORDS-1:0];
    logic fifo_rs1_used [FETCH_FIFO_WORDS-1:0];
    logic fifo_rs2_used [FETCH_FIFO_WORDS-1:0];
    logic fifo_rd_written [FETCH_FIFO_WORDS-1:0];
    logic fifo_fp_consumer [FETCH_FIFO_WORDS-1:0];
    logic [6:0] prediction_immediate_upper_select [FETCH_SLOTS-1:0];
    logic [6:0] fifo_immediate_upper_select [FETCH_FIFO_WORDS-1:0];
    BranchInput_ prediction_payload [FETCH_SLOTS-1:0];
    for (genvar lane = 0; lane < FETCH_SLOTS; lane++) begin : immediate_predecode
        ImmediateUpperPredecode format_decode (
            .instruction(prediction_payload[lane].bp_instruction),
            .is_compressed(prediction_payload[lane].bp_compressed),
            .upper_select(prediction_immediate_upper_select[lane])
        );
    end
    logic [$bits(DecodeCapability_)-1:0] fifo_capability [FETCH_FIFO_WORDS-1:0];
    for (genvar lane = 0; lane < FETCH_SLOTS; lane++) begin : predecode_sources
        RegisterSlice register_slice (
            .instruction(packet_data[lane]),
            .is_compressed(packet_c[lane]),
            .rs1(packet_rs1[lane]),
            .rs2(packet_rs2[lane]),
            .rd(packet_rd[lane]),
            .rs3(packet_rs3[lane]),
            .rs1_float(packet_rs1_float[lane]),
            .rs2_float(packet_rs2_float[lane]),
            .rs3_float(packet_rs3_float[lane]),
            .rd_float(packet_rd_float[lane]),
            .rs1_used(packet_rs1_used[lane]),
            .reads_rs2(packet_reads_rs2[lane]),
            .rd_written(packet_rd_written[lane]),
            .capability(packet_capability[lane])
        );
    end

    // Registered Prediction Result Stage
    logic prediction_stage_valid;
    logic stage_keep [FETCH_SLOTS];
    logic [PUSH_COUNT_W-1:0] stage_offset [FETCH_SLOTS];
    logic [FIFO_INDEX_W-1:0] prediction_write_slot [FETCH_SLOTS];
    fetch_pc_t prediction_pc;
    TrapType_ packet_system_trap [FETCH_SLOTS-1:0];
    TrapType_ prediction_system_trap [FETCH_SLOTS-1:0];
    for (genvar lane = 0; lane < FETCH_SLOTS; lane++) begin : system_trap_predecode
        SystemTrapPredecode system_decode (
            .instruction(branch_input[lane].bp_instruction),
            .trap(packet_system_trap[lane])
        );
    end
    BranchOutput_ prediction_result [FETCH_SLOTS-1:0];
    logic [PHT_INDEX_W-1:0] prediction_pht [FETCH_SLOTS-1:0];
    logic [PUSH_COUNT_W-1:0] packet_push_count;

    // Combinational Predicted-Path Selection
    logic [FETCH_SLOTS-1:0] packet_lane_taken;
    logic packet_keep [FETCH_SLOTS-1:0];
    logic packet_taken;
    logic packet_fix;      // commit-time fetch correction (== packet_taken without the BTB)
    logic stage_any_taken; // the staging window has a taken prediction
    fetch_pc_t stage_taken_pc; // its target (first taken kept slot)

    // BTB steering state, carried with the window from fetch to prediction.
    localparam int unsigned SLOT_W = $clog2(FETCH_SLOTS);
    logic fetch_moves;
    fetch_pc_t moved_pc;
    logic btb_hit, btb_steer, btb_return, btb_partial;
    fetch_pc_t btb_target, steer_target;
    logic [SLOT_W-1:0] btb_slot;
    logic staging_btb_return, staging_btb_partial, prediction_partial;
    logic [SLOT_W-1:0] staging_btb_slot;
    logic stage_slot_match; // first taken slot == the steering entry's slot
    // A return-kind hit steers to the RAS top. The prediction stage verifies
    // it against the real RAS prediction like any other steer.
    assign steer_target = (ENABLE_RAS && btb_return) ? ras_top : btb_target;
    logic staging_btb_hit, prediction_btb_hit;
    fetch_pc_t staging_btb_target, prediction_btb_target;
    logic [31:0] packet_redirect_pc;

    // Pipeline Transfer Controls
    logic fetch_accept;
    logic stage_transfer;
    logic packet_commit;

    // Registered FIFO Contents
    logic [31:0] fifo_data [FETCH_FIFO_WORDS-1:0];
    fetch_pc_t fifo_pc [FETCH_FIFO_WORDS-1:0];
    logic fifo_c [FETCH_FIFO_WORDS-1:0];
    logic fifo_branch [FETCH_FIFO_WORDS-1:0];
    logic fifo_evaluated [FETCH_FIFO_WORDS-1:0];
    logic fifo_pc_wrapped [FETCH_FIFO_WORDS-1:0];
    logic fifo_taken [FETCH_FIFO_WORDS-1:0];
    logic [PHT_INDEX_W-1:0] fifo_pht [FETCH_FIFO_WORDS-1:0];
    logic [RAS_TARGET_W-1:0] fifo_ras [FETCH_FIFO_WORDS-1:0];
    logic [RAS_SNAP_W-1:0] fifo_snap [FETCH_FIFO_WORDS-1:0];

    // Selected FIFO State and Registered Tail/Admission
    logic [FIFO_INDEX_W:0] fifo_occipied_slots;
    logic [FIFO_INDEX_W:0] fifo_tail, fifo_tail_next;
    logic [FIFO_INDEX_W:0] fifo_head;
    logic fifo_full;
    logic fifo_empty;
    logic fifo_packet_room;

    localparam int unsigned TRAP_W = $bits(TrapType_);
    localparam int unsigned SERVE_ENTRY_W = FETCH_PC_WIDTH + 48 + 3 + 20 + $bits(DecodeCapability_) + TRAP_W
        + PHT_INDEX_W + RAS_TARGET_W + RAS_SNAP_W;
    // Combinational outcomes feed a single set of serve and FIFO state registers.
    logic [SERVE_ENTRY_W-1:0] serve_next [ISSUE_WIDTH][ISSUE_WIDTH+1];
    logic [FIFO_INDEX_W:0] head_next [ISSUE_WIDTH+1];
    logic [FIFO_INDEX_W:0] occupied_next [ISSUE_WIDTH+1];
    // Outcome chosen by the precomputed normal count, or consumed-zero on stall.
    logic [SERVE_ENTRY_W-1:0] serve_selected [ISSUE_WIDTH];
    logic [FIFO_INDEX_W:0] head_selected, occupied_selected;

    // Decode-Consumption PC Tracking
    logic [31:0] real_pc;
    logic [31:0] consumed_pc_step;

    // Registers External Reset Signal
    always_ff @(posedge clk) begin
        reset_reg <= reset;
    end

    // Calculates True PC Delta from Serve Consumption
    always_comb begin
        consumed_pc_step = '0;
        for (int unsigned i = 0; i < ISSUE_WIDTH; i++) begin
            if (serve_valid_reg[i] && (i < $unsigned(int'(serve_consumed_active))))
                consumed_pc_step = consumed_pc_step +
                    pc_step(serve_data_reg[i], serve_c_reg[i], serve_taken_reg[i]);
        end
    end

    // Forms Instruction Packets From Staging Register + Handles Partial Instructions
    always_comb begin
        packet_half_window = {16'b0, fetch_staging_reg};
        packet_new_partial = 1'b0;
        packet_partial_half = '0;
        packet_partial_pc = '0;
        // Constructs Every Possible Packet
        for (int unsigned i = 0; i < FETCH_SLOTS; i++) begin
            packet_data[i] = fetch_c_reg[i] ?
                {16'b0, packet_half_window[i*16 +: 16]} 
                : packet_half_window[i*16 +: 32];
            packet_pc[i] = fetch_lane_pc[i];
            packet_valid[i] = 1'b0;
            packet_c[i] = fetch_c_reg[i];
            packet_branch[i] = fetch_branch_reg[i];
            packet_start[i] = 1'b0;
        end
        // Determines First Instruction Boundary
        packet_start[0] = !tail_partial;
        packet_start[1] = tail_partial || fetch_c_reg[0];
        // Creates All Subsequent Instruction Boundaries
        for (int unsigned i = 2; i < FETCH_SLOTS; i++) begin
            packet_start[i] =
                (packet_start[i-2] && !fetch_c_reg[i-2]) ||
                (packet_start[i-1] && fetch_c_reg[i-1]);
        end
        // Forms New Word from Prior Partial Register Data if Applicable
        if (tail_partial) begin
            packet_data[0] = {fetch_staging_reg[15:0], partial_half_reg};
            packet_pc[0] = partial_pc_reg;
            packet_valid[0] = 1'b1;
            packet_c[0] = 1'b0;
            packet_branch[0] = partial_branch_reg;
        end
        // Identifies Final Valid Packets and Forms New Partial Word if Applicable
        for (int unsigned i = 0; i < FETCH_SLOTS; i++) begin
            if (packet_start[i]) begin
                if (!fetch_c_reg[i] && i == FETCH_SLOTS-1) begin
                    packet_new_partial = 1'b1;
                    packet_partial_half = packet_half_window[i*16 +: 16];
                    packet_partial_pc = fetch_lane_pc[i];
                end else begin
                    packet_valid[i] = 1'b1;
                end
            end
        end
    end

    // Feeds Branch Predictor and Flushes Instructions Past First Taken Prediction
    always_comb begin
        packet_redirect_pc = '0;
        for (int unsigned i = 0; i < FETCH_SLOTS; i++) begin
            // Operates on Fetch Staging Registered Data
            branch_input[i] = '{
                bp_pc: packet_pc[i],
                bp_instruction: packet_data[i],
                bp_compressed: packet_c[i],
                bp_branch: packet_valid[i] && packet_branch[i]
            };
            // Operates on Prediction Register Latched Data
            packet_lane_taken[i] = packet_keep[i] && prediction_payload[i].bp_branch &&
                prediction_result[i].bp_valid && prediction_result[i].bp_taken;
            packet_redirect_pc = packet_redirect_pc |
                ({32{packet_lane_taken[i]}} & prediction_result[i].bp_redirect_pc);
        end
        // Operates on Prediction Register Latched Data
        packet_taken = prediction_stage_valid && |packet_lane_taken;
    end

    // Commit-time fetch correction. Without the BTB, every taken prediction
    // refetches its target. With the BTB, the window already steered fetch;
    // correct when the steer disagrees with the real prediction, decided
    // without address compares (timing):
    //   direction  BTB hit != any taken prediction (refetch the taken target
    //              or the sequential window; an equal address only costs a
    //              harmless refetch)
    //   both taken the first taken slot must be the entry's slot (with the
    //              same leading-partial state). The key is the full window
    //              address, so the same slot is the same instruction and a
    //              direct target matches. A return-kind entry also needs the
    //              RAS top it steered to (staging_btb_target) to equal the
    //              current top, which the return predicts (both flops).
    // Code changed in place is covered by the BTB clear on FENCE/FENCE.I.
    // Timing: the decision is made in the staging cycle (from the staging
    // window's predictions) and registered with the window as prediction_fix /
    // prediction_fix_pc, so the commit-time prefetch select reads flops only.
    logic stage_fix, prediction_fix;
    fetch_pc_t stage_fix_pc, prediction_fix_pc;
    fetch_pc_t stage_sequential;
    logic stage_return_moved;
    always_comb begin
        stage_sequential = fetch_pc_t'(32'(fetch_staging_pc) + FETCH_WORDS * 4);
        stage_return_moved = ENABLE_RAS && staging_btb_return && staging_btb_target != ras_top;
    end
    always_comb begin
        stage_fix_pc = stage_any_taken ? stage_taken_pc : stage_sequential;
        if (ENABLE_BTB)
            stage_fix = staging_btb_hit != stage_any_taken ||
                (staging_btb_hit && stage_any_taken &&
                 (!stage_slot_match || staging_btb_partial != tail_partial || stage_return_moved));
        else
            stage_fix = stage_any_taken;
    end
    assign packet_fix = prediction_stage_valid && prediction_fix;

    // BTB: looked up from the registered prefetch_pc (the arriving window),
    // written at commit from the prediction register once the target is known.
    if (ENABLE_BTB) begin : btb_table
        logic taken_jalr, write, invalidate;
        logic [SLOT_W-1:0] taken_slot;
        always_comb begin
            taken_jalr = 1'b0;
            taken_slot = '0;
            for (int unsigned i = 0; i < FETCH_SLOTS; i++)
                if (packet_lane_taken[i]) begin
                    taken_jalr = is_jalr(prediction_payload[i].bp_instruction[15:0]);
                    taken_slot = SLOT_W'(i);
                end
            // The only JALR predicted taken is a RAS return, so a taken JALR
            // writes a return-kind entry (no target: fetch steers to the RAS
            // top). Indirect JALRs are never taken here and never write.
            write = packet_commit && packet_taken && (!taken_jalr || ENABLE_RAS);
            invalidate = packet_commit && prediction_btb_hit && !packet_taken;
        end
        // Timing: look up the address being requested now (prefetch_pc_next) and
        // register the result, so the steer next cycle (when that address is
        // prefetch_pc) reads flops instead of the table and key compare. A write
        // in the same cycle is seen one lookup later (costs only a prediction).
        // ENABLE_FAST_FETCH: while the fetch address holds, so do the results
        // (timing: the arriving window's valid then drives no table address).
        logic lookup_hit, lookup_hold;
        assign lookup_hold = ENABLE_FAST_FETCH && !redirect_fetch && !fetch_moves;
        // ENABLE_FAST_FETCH: port 1 looks up a redirect's target, port 0 every
        // other source; redirect_fetch then picks the result, not the address.
        fetch_pc_t redirect_target, port_target [2];
        logic port_hit [2], port_return [2], port_partial [2], port;
        logic [SLOT_W-1:0] port_slot [2];
        assign redirect_target = fetch_pc_t'(redirect_pc);
        assign port = ENABLE_FAST_FETCH && redirect_fetch;
        assign lookup_hit = port_hit[port];
        assign lookup_target = port_target[port];
        assign lookup_return = port_return[port];
        assign lookup_slot = port_slot[port];
        assign lookup_partial = port_partial[port];
        fetch_pc_t lookup_target;
        logic lookup_return, lookup_partial;
        logic [SLOT_W-1:0] lookup_slot;
        always_ff @(posedge clk) begin
            // A FENCE.I redirect reads the table in the cycle it is cleared: drop that
            // hit, its target may be stale (slot verification would trust it).
            if (reset || reset_reg || redirect_fence) btb_hit <= 1'b0;
            else if (!lookup_hold) btb_hit <= lookup_hit;
            if (!lookup_hold) begin
                btb_target <= lookup_target;
                btb_return <= lookup_return;
                btb_slot <= lookup_slot;
                btb_partial <= lookup_partial;
            end
        end
        BTB btb (
            .clk(clk),
            .reset(reset || reset_reg),
            .lookup_pc(ENABLE_FAST_FETCH ? '{moved_pc, redirect_target} : '{prefetch_pc_next, prefetch_pc_next}),
            .hit(port_hit),
            .target(port_target),
            .hit_return(port_return),
            .slot(port_slot),
            .partial(port_partial),
            .write(write),
            .invalidate(invalidate),
            .update_pc(prediction_pc),
            .update_target(fetch_pc_t'(packet_redirect_pc)),
            .update_return(taken_jalr),
            .update_slot(taken_slot),
            .update_partial(prediction_partial),
            .clear(redirect_fence)
        );
    end else begin : no_btb_table
        assign btb_hit = 1'b0;
        assign btb_target = '0;
        assign btb_return = 1'b0;
        assign btb_slot = '0;
        assign btb_partial = 1'b0;
    end

    // Popcounts Valid Instructions to Check Into FIFO
    always_comb begin
        logic earlier_taken;
        earlier_taken = 1'b0;
        stage_any_taken = 1'b0;
        stage_taken_pc = 'x;
        stage_slot_match = 1'b0;
        stage_push_count = '0;
        stage_valid_count = '0;
        for (int unsigned i = 0; i < FETCH_SLOTS; i++) begin
            stage_keep[i] = packet_valid[i] && !earlier_taken;
            stage_offset[i] = stage_push_count;
            stage_push_count += PUSH_COUNT_W'(stage_keep[i]);
            stage_valid_count += PUSH_COUNT_W'(packet_valid[i]);
            if (!earlier_taken && packet_valid[i] && packet_branch[i] &&
                branch_output[i].bp_valid && branch_output[i].bp_taken)
                begin
                    stage_taken_pc = branch_output[i].bp_redirect_pc;
                    stage_slot_match = staging_btb_slot == SLOT_W'(i);
                end
            earlier_taken |= packet_valid[i] && packet_branch[i] &&
                branch_output[i].bp_valid && branch_output[i].bp_taken;
            stage_any_taken = earlier_taken;
        end
    end

    // Packet Check-In Data to FIFO is Valid
    assign packet_commit = prediction_stage_valid && fifo_packet_room && !redirect_taken;

    assign early_lookup_capture = fetch_accept;
    assign early_partial_capture = stage_transfer && packet_new_partial &&
        !(reset || reset_reg || redirect_taken || (!ENABLE_BTB && packet_commit && packet_taken));
    assign early_use_partial = tail_partial;
    assign ras_stage_transfer = stage_transfer;
    assign ras_prediction_valid = prediction_stage_valid;
    always_comb foreach (ras_stage_keep[i]) ras_stage_keep[i] = stage_keep[i];
    always_comb
        for (int unsigned i = 0; i < FETCH_SLOTS; i++)
            early_lookup_pc[i] = fetch_pc_t'(32'(response_pc_reg) + i*2);

    // RAS update: the committing window's event was captured at stage_transfer.
    assign ras_commit = packet_commit;

    // I$ miss replay: the window accepted last cycle was garbage. Acts only if
    // that window was accepted (it is then in staging, younger than anything
    // in the prediction stage or FIFO): staging is dropped and fetch restarts
    // at fetch_replay_pc. Lowest priority: a backend redirect or a packet fix
    // this cycle already discards staging. If the window was not accepted the
    // queue is re-requesting it anyway.
    logic replay_armed;
    always_ff @(posedge clk) replay_armed <= fetch_accept;
    wire replay = fetch_replay && replay_armed;

    // Staging Register to Prediction Register Transfer Gate Bit
    assign stage_transfer = fetch_staging_reg_valid &&
        (!prediction_stage_valid || packet_commit) &&
        !(packet_commit && packet_fix) && !redirect_taken && !replay;

    // Staging Register Acceptance Gate Bit
    assign fetch_accept = fetch_valid &&
        (!fetch_staging_reg_valid || stage_transfer) &&
        !(packet_commit && packet_fix) && !redirect_fetch && !replay;

    // ENABLE_FAST_FETCH: the I$ row after the requested one is selected with the
    // address; each source adds its own one first.
    localparam int unsigned ROW_SHIFT = FETCH_ROW_SHIFT;
    logic [31:0] prefetch_row_next, prefetch_seq_row_next, seq_row_carry;
    assign seq_row_carry = (32'(prefetch_pc_next) % (32'd1 << ROW_SHIFT) + FETCH_WORDS * 4) >> ROW_SHIFT;
    always_ff @(posedge clk) begin
        prefetch_row_next <= req_row_next;
        prefetch_seq_row_next <= req_row_next + seq_row_carry;
    end

    // The next address when the fetch address moves, whichever source moves it.
    assign fetch_moves = (packet_commit && packet_fix) || replay || (fetch_valid &&
        (!fetch_staging_reg_valid || !prediction_stage_valid || packet_commit));
    assign moved_pc = packet_commit && packet_fix ? prediction_fix_pc :
        replay ? fetch_pc_t'(fetch_replay_pc) : btb_hit ? steer_target : prefetch_seq;

    // Calculates Next Address For Prefetching
    always_comb begin
        logic advance;
        advance = fetch_valid &&
            (!fetch_staging_reg_valid || !prediction_stage_valid || packet_commit);
        steered_pc_next = prefetch_pc;
        req_row_next = prefetch_row_next;
        if (packet_commit && packet_fix) begin
            // Registered in the staging cycle: the taken target, or (BTB steered
            // away wrongly) the sequential window.
            steered_pc_next = prediction_fix_pc;
            req_row_next = fetch_row_after(32'(prediction_fix_pc));
        end else if (replay) begin
            steered_pc_next = fetch_pc_t'(fetch_replay_pc);
            req_row_next = fetch_row_after(32'(fetch_pc_t'(fetch_replay_pc)));
        end else if (advance) begin
            // BTB: the arriving window (prefetch_pc) ends in a taken branch.
            steered_pc_next = btb_hit ? steer_target :
                prefetch_seq;
            req_row_next = !btb_hit ? prefetch_seq_row_next :
                ENABLE_RAS && btb_return ? ras_top_row_next : fetch_row_after(32'(btb_target));
        end
        prefetch_pc_next = steered_pc_next;
        if (reset || reset_reg) begin
            prefetch_pc_next = fetch_pc_t'(RESET_VECTOR);
            req_row_next = fetch_row_after(32'(fetch_pc_t'(RESET_VECTOR)));
        end else if (redirect_fetch) begin
            prefetch_pc_next = fetch_pc_t'(redirect_pc);
            req_row_next = redirect_row_next;
        end
    end
    // The BTB steered this cycle's request (captured with the window's data).
    assign btb_steer = btb_hit && !(reset || reset_reg) && !redirect_fetch &&
        !(packet_commit && packet_fix) && !replay &&
        fetch_valid &&
        (!fetch_staging_reg_valid || !prediction_stage_valid || packet_commit);

    // Tie Into External Facing Signals
    assign req_address = prefetch_pc_next;
    assign req_valid = !reset && !reset_reg;
    assign req_ready = fetch_accept;

    // Registers PC State and Accepted Fetch Data
    always_ff @(posedge clk) begin
        if (reset || reset_reg) begin
            real_pc <= RESET_VECTOR;
            prefetch_pc <= fetch_pc_t'(RESET_VECTOR);
            prefetch_seq <= fetch_pc_t'(RESET_VECTOR + FETCH_WORDS * 4);
            response_pc_reg <= fetch_pc_t'(RESET_VECTOR);
            fetch_staging_pc <= fetch_pc_t'(RESET_VECTOR);
            staging_occupied <= 1'b0; // fetch_staging_reg/branch/c are payload
            for (int unsigned i = 0; i < FETCH_SLOTS; i++) fetch_lane_pc[i] <= fetch_pc_t'(RESET_VECTOR + i*2);
        end else begin
            // Tracks Memory Response Address and Consumed Instruction PC
            response_pc_reg <= req_address;
            prefetch_pc <= prefetch_pc_next;
            prefetch_seq <= fetch_pc_t'(32'(prefetch_pc_next) + FETCH_WORDS * 4);
            if (redirect_fetch) real_pc <= redirect_pc;
            else if (!stall) real_pc <= real_pc + consumed_pc_step;
            // Redirects Discard Younger Staging Data
            if (redirect_fetch || (packet_commit && packet_fix) || replay) begin
                staging_occupied <= 1'b0;
            end else if (fetch_accept) begin
                fetch_staging_reg <= fetch_data;
                // Predecodes Each Halfword Before Instruction Boundary Resolution
                for (int unsigned i = 0; i < FETCH_SLOTS; i++) begin
                    fetch_lane_pc[i] <= fetch_pc_t'(32'(response_pc_reg) + i*2);
                    fetch_c_reg[i] <= STORED_PREDECODE ? fetch_predecode[i][0] : fetch_data[i*16 +: 2] != 2'b11;
                    fetch_branch_reg[i] <= STORED_PREDECODE ? fetch_predecode[i][1] : is_branch16(fetch_data[i*16 +: 16]) || (ENABLE_RAS && is_jalr(fetch_data[i*16 +: 16])) ||
                        is_branch32(fetch_data[i*16 +: 16]);
                end
                fetch_staging_pc <= response_pc_reg;
                fetch_window_end[0] <= fetch_pc_t'(32'(response_pc_reg) + FETCH_SLOTS*2);
                fetch_window_end[1] <= fetch_pc_t'(32'(response_pc_reg) + FETCH_SLOTS*2 + 2);
                staging_btb_hit <= btb_steer;
                staging_btb_target <= steer_target;
                staging_btb_return <= btb_return;
                staging_btb_slot <= btb_slot;
                staging_btb_partial <= btb_partial;
                staging_occupied <= 1'b1;
            end else if (stage_transfer) begin
                // Clears Staging Valid When Transferred Without Replacement
                staging_occupied <= 1'b0;
            end
        end
    end

    // Registers Prediction Results and Supports Same-Cycle Drain and Refill
    always_ff @(posedge clk) begin
        // Without the BTB a taken commit flushes the prediction register and
        // partial. With it, a fix commits normally (stage_transfer is blocked)
        // and keeps the partial: a sequential fix resumes into its second half.
        if (reset || reset_reg || redirect_taken || (!ENABLE_BTB && packet_commit && packet_taken)) begin
            prediction_stage_valid <= 1'b0;
            prediction_pc <= 'x;
            packet_push_count <= '0;
            for (int unsigned i = 0; i < FETCH_SLOTS; i++) begin
                prediction_rs1[i] <= 'x;
                prediction_rd[i] <= 'x;
                prediction_rs3[i] <= 'x;
                prediction_rs1_float[i] <= 'x;
                prediction_rs2_float[i] <= 'x;
                prediction_rs3_float[i] <= 'x;
                prediction_rd_float[i] <= 'x;
                prediction_rs1_used[i] <= 'x;
                prediction_reads_rs2[i] <= 'x;
                prediction_rd_written[i] <= 'x;
                prediction_capability[i] <= 'x;
                prediction_rs2[i] <= 'x;
                prediction_payload[i] <= 'x;
                prediction_system_trap[i] <= TrapType_'('x);
                prediction_result[i] <= 'x;
                packet_keep[i] <= 1'b0;
            end
            tail_partial <= 1'b0;
            partial_half_reg <= 'x;
            partial_pc_reg <= 'x;
            partial_branch_reg <= 1'b0;
        end else begin
            if (stage_transfer) begin
                // Latches Reconstructed Instructions and Parallel Predictions
                prediction_stage_valid <= 1'b1;
                prediction_pc <= fetch_staging_pc;
                prediction_btb_hit <= staging_btb_hit;
                prediction_fix <= stage_fix;
                prediction_fix_pc <= stage_fix_pc;
                prediction_btb_target <= staging_btb_target;
                // This window's leading-partial state (tail_partial updates on
                // this edge), stored with its BTB entry at commit.
                prediction_partial <= tail_partial;
                packet_push_count <= stage_push_count;
                for (int unsigned i = 0; i < FETCH_SLOTS; i++) begin
                    prediction_rs1[i] <= packet_rs1[i];
                    prediction_rd[i] <= packet_rd[i];
                    prediction_rs3[i] <= packet_rs3[i];
                    prediction_rs1_float[i] <= packet_rs1_float[i];
                    prediction_rs2_float[i] <= packet_rs2_float[i];
                    prediction_rs3_float[i] <= packet_rs3_float[i];
                    prediction_rd_float[i] <= packet_rd_float[i];
                    prediction_rs1_used[i] <= packet_rs1_used[i];
                    prediction_reads_rs2[i] <= packet_reads_rs2[i];
                    prediction_rd_written[i] <= packet_rd_written[i];
                    prediction_capability[i] <= packet_capability[i];
                    prediction_rs2[i] <= packet_rs2[i];
                    prediction_payload[i] <= branch_input[i];
                    prediction_system_trap[i] <= packet_system_trap[i];
                    prediction_result[i] <= branch_output[i];
                    prediction_pht[i] <= branch_pht_index[i];
                    packet_keep[i] <= stage_keep[i];
                    // Only the offset within the window: the FIFO base is added at
                    // commit from the tail register (timing: keeps the commit and
                    // push-count logic out of the staging path).
                    prediction_write_slot[i] <= FIFO_INDEX_W'(stage_offset[i]);
                end
                // Saves Trailing Partial Data for the Next Reconstructed Packet
                // Reconstruction Can Be Ahead of Prediction; Redirects Clear Both
                // BTB: a correct steer keeps the target window behind this one,
                // so a partial after a taken branch must be dropped here, not
                // at commit (it is past the branch, never executed).
                tail_partial <= packet_new_partial && !(ENABLE_BTB && stage_any_taken);
                if (packet_new_partial) begin
                    partial_half_reg <= packet_partial_half;
                    partial_pc_reg <= packet_partial_pc;
                    partial_branch_reg <= fetch_branch_reg[FETCH_SLOTS-1];
                end
            end else if (packet_commit) begin
                // Clears Prediction Valid When Committed Without Replacement
                prediction_stage_valid <= 1'b0;
            end
        end
    end

    // Legality runs after prediction capture, in parallel with FIFO admission.
    // The same commit/keep/index as the instruction captures its result.
    logic prediction_pc_wrapped [FETCH_SLOTS];
    TrapType_ prediction_trap [FETCH_SLOTS];
    TrapType_ fifo_trap [FETCH_FIFO_WORDS];
    // Set by a redirect whose target is outside the trimmed PC range, cleared by
    // the next redirect (the fault's own trap entry). Windows fetched meanwhile
    // are garbage aliases; every instruction in them faults, and the oldest one
    // traps. Windows in flight at the redirect are flushed by it.
    logic fetch_fault;
    always_ff @(posedge clk) begin
        if (reset || reset_reg) fetch_fault <= 1'b0;
        else if (redirect_fetch) fetch_fault <= redirect_fault;
    end
    for (genvar lane = 0; lane < FETCH_SLOTS; lane++) begin : prediction_legality
        // Wraps are legal when memory is the full address space.
        assign prediction_pc_wrapped[lane] = !FULL_ADDRESS_SPACE && (fetch_fault ||
            (packet_lane_taken[lane] ? prediction_result[lane].bp_target_wrapped :
            (fetch_pc_t'(~prediction_payload[lane].bp_pc) <
             (prediction_payload[lane].bp_compressed ? 32'd2 : 32'd4))));
        if (ENABLE_FAST_FETCH && ENABLE_FIFO_BYPASS) begin : staged
            // Checked in the staging cycle and captured with the instruction: a
            // bypassed window goes from here to serve in one cycle.
            TrapType_ staged_trap, trap_q;
            InstructionLegality legality (
                .instruction(packet_data[lane]),
                .is_compressed(packet_c[lane]),
                .system_trap_in(packet_system_trap[lane]),
                .trap(staged_trap)
            );
            always_ff @(posedge clk) if (stage_transfer) trap_q <= staged_trap;
            assign prediction_trap[lane] = trap_q;
        end else begin : captured
            InstructionLegality legality (
                .instruction(prediction_payload[lane].bp_instruction),
                .is_compressed(prediction_payload[lane].bp_compressed),
                .system_trap_in(prediction_system_trap[lane]),
                .trap(prediction_trap[lane])
            );
        end
    end

    // Compacts Kept Prediction Lanes Into FIFO Entries Through First Taken Branch
    always_ff @(posedge clk) begin
        if (!reset && !reset_reg && !redirect_taken && packet_commit) begin
            for (int unsigned i = 0; i < FETCH_SLOTS; i++) begin
                logic [FIFO_INDEX_W-1:0] index;
                // fifo_tail is this window's base: every older window has committed.
                index = fifo_tail[FIFO_INDEX_W-1:0] + prediction_write_slot[i];
                if (packet_keep[i]) begin
                    fifo_rs1[index] <= prediction_rs1[i];
                    fifo_rd[index] <= prediction_rd[i];
                    fifo_rs3[index] <= prediction_rs3[i];
                    fifo_rs1_float[index] <= prediction_rs1_float[i];
                    fifo_rs2_float[index] <= prediction_rs2_float[i];
                    fifo_rs3_float[index] <= prediction_rs3_float[i];
                    fifo_rd_float[index] <= prediction_rd_float[i];
                    fifo_rs1_used[index] <= prediction_rs1_used[i];
                    fifo_rs2_used[index] <= prediction_reads_rs2[i] && (prediction_rs2_float[i] || prediction_rs2[i] != 0);
                    fifo_rd_written[index] <= prediction_rd_written[i];
                    fifo_fp_consumer[index] <= SUPPORT_FLOAT &&
                        (prediction_capability[i] inside {CAP_FP_F, CAP_FP_CONVERT});
                    fifo_immediate_upper_select[index] <= prediction_immediate_upper_select[i];
                    fifo_capability[index] <= prediction_capability[i];
                    fifo_rs2[index] <= prediction_rs2[i];
                    fifo_data[index] <= prediction_payload[i].bp_instruction;
                    fifo_trap[index] <= prediction_trap[i];
                    fifo_pc[index] <= prediction_payload[i].bp_pc;
                    fifo_c[index] <= prediction_payload[i].bp_compressed;
                    fifo_branch[index] <= prediction_payload[i].bp_branch;
                    fifo_evaluated[index] <= 1'b1;
                    fifo_taken[index] <= packet_lane_taken[i];
                    fifo_pht[index] <= prediction_pht[i];
                    fifo_ras[index] <= ENABLE_RAS ? RAS_TARGET_W'(prediction_result[i].bp_redirect_pc) : '0;
                    fifo_snap[index] <= ras_snapshot; // the same for every instruction of the window
                    fifo_pc_wrapped[index] <= prediction_pc_wrapped[i];
                end
            end
        end
    end

    // Read registered FIFO head offsets once for all combinational outcomes.
    logic [SERVE_ENTRY_W-1:0] fifo_candidate [ISSUE_WIDTH];
    logic [SERVE_ENTRY_W-1:0] retained_candidate [ISSUE_WIDTH];
    logic [FIFO_INDEX_W:0] push_count;
    logic [FIFO_INDEX_W:0] occupied_after_push;
    assign push_count = packet_commit ? (FIFO_INDEX_W+1)'(packet_push_count) : '0;
    assign fifo_tail_next = fifo_tail + push_count;
    assign occupied_after_push = fifo_occipied_slots + push_count;

    assign fifo_full = fifo_occipied_slots == (FIFO_INDEX_W+1)'(FETCH_FIFO_WORDS);
    assign fifo_empty = fifo_occipied_slots == '0;

    // FIFO bypass: with nothing queued, the committing window's kept lanes are
    // offered to serve directly. They are still written to the FIFO; the head
    // just advances past the ones taken, so the pointers need no special case.
    wire bypass_fifo = ENABLE_FIFO_BYPASS && fifo_empty;
    wire [FIFO_INDEX_W:0] pull_available = bypass_fifo ? push_count : fifo_occipied_slots;
    logic [SERVE_ENTRY_W-1:0] window_entry [FETCH_SLOTS];
    logic [SERVE_ENTRY_W-1:0] window_candidate [ISSUE_WIDTH];
    for (genvar i = 0; i < FETCH_SLOTS; i++) begin : window_entries
        wire TrapType_ window_trap = prediction_pc_wrapped[i] ? INST_ACCESS_FAULT : prediction_trap[i];
        wire window_fp = SUPPORT_FLOAT && (prediction_capability[i] inside {CAP_FP_F, CAP_FP_CONVERT});
        wire window_rs2 = prediction_reads_rs2[i] && (prediction_rs2_float[i] || prediction_rs2[i] != 0);
        wire [RAS_TARGET_W-1:0] window_ras = ENABLE_RAS ? RAS_TARGET_W'(prediction_result[i].bp_redirect_pc) : '0;
        assign window_entry[i] = {1'b1, ras_snapshot, window_ras, prediction_pht[i], prediction_payload[i].bp_compressed, packet_lane_taken[i],
            prediction_payload[i].bp_branch, prediction_payload[i].bp_instruction, prediction_payload[i].bp_pc, window_fp, prediction_immediate_upper_select[i],
            prediction_rs1[i], prediction_rs2[i], prediction_rd[i], prediction_rs3[i], prediction_rs1_float[i], prediction_rs2_float[i], prediction_rs3_float[i], prediction_rd_float[i], prediction_rs1_used[i], window_rs2, prediction_rd_written[i], prediction_capability[i], window_trap};
    end
    always_comb
        for (int unsigned lane = 0; lane < ISSUE_WIDTH; lane++) begin
            window_candidate[lane] = '0;
            for (int unsigned i = lane; i < FETCH_SLOTS; i++)
                window_candidate[lane] |= window_entry[i] & {SERVE_ENTRY_W{packet_keep[i] && prediction_write_slot[i] == FIFO_INDEX_W'(lane)}};
        end

    for (genvar lane = 0; lane < ISSUE_WIDTH; lane++) begin : serve_lanes
        logic [FIFO_INDEX_W-1:0] read_index;
        assign read_index = fifo_head[FIFO_INDEX_W-1:0] + FIFO_INDEX_W'(lane);
        wire TrapType_ pop_trap = fifo_pc_wrapped[read_index] ? INST_ACCESS_FAULT : fifo_trap[read_index];
        assign fifo_candidate[lane] = {1'b1, fifo_snap[read_index], fifo_ras[read_index], fifo_pht[read_index], fifo_c[read_index], fifo_taken[read_index],
            fifo_branch[read_index], fifo_data[read_index], fifo_pc[read_index], fifo_fp_consumer[read_index], fifo_immediate_upper_select[read_index],
            fifo_rs1[read_index], fifo_rs2[read_index], fifo_rd[read_index], fifo_rs3[read_index], fifo_rs1_float[read_index], fifo_rs2_float[read_index], fifo_rs3_float[read_index], fifo_rd_float[read_index], fifo_rs1_used[read_index], fifo_rs2_used[read_index], fifo_rd_written[read_index], fifo_capability[read_index], pop_trap};
        assign retained_candidate[lane] = {serve_valid_reg[lane], serve_snap_reg[lane], serve_ras_reg[lane], serve_pht_reg[lane], serve_c_reg[lane],
            serve_taken_reg[lane], serve_branch_reg[lane], serve_data_reg[lane], serve_pc_reg[lane], serve_fp_consumer[lane], serve_immediate_upper_select[lane],
            serve_rs1[lane], serve_rs2[lane], serve_rd[lane], serve_rs3[lane], serve_rs1_float[lane], serve_rs2_float[lane], serve_rs3_float[lane], serve_rd_float[lane], serve_rs1_used[lane], serve_rs2_used[lane], serve_rd_written[lane], serve_capability[lane], serve_trap[lane]};
        always_ff @(posedge clk) begin
            if (reset || reset_reg || redirect_taken)
                serve_valid_reg[lane] <= 1'b0;
            else
                serve_valid_reg[lane] <= serve_selected[lane][SERVE_ENTRY_W-1];
            {serve_snap_reg[lane], serve_ras_reg[lane], serve_pht_reg[lane], serve_c_reg[lane], serve_taken_reg[lane], serve_branch_reg[lane],
             serve_data_reg[lane], serve_pc_reg[lane],
             serve_fp_consumer[lane], serve_immediate_upper_select[lane],
             serve_rs1[lane], serve_rs2[lane], serve_rd[lane], serve_rs3[lane],
             serve_rs1_float[lane], serve_rs2_float[lane], serve_rs3_float[lane], serve_rd_float[lane],
             serve_rs1_used[lane], serve_rs2_used[lane], serve_rd_written[lane],
             serve_capability[lane], serve_trap[lane]} <=
                serve_selected[lane][SERVE_ENTRY_W-2:0];
        end
    end

    for (genvar consumed = 0; consumed <= ISSUE_WIDTH; consumed++) begin : serve_outcomes
        logic [SERVE_COUNT_W-1:0] keep_count;
        logic [SERVE_COUNT_W-1:0] pull_count;
        logic [SERVE_ENTRY_W-1:0] next_window [ISSUE_WIDTH];

        always_comb begin
            keep_count = '0;
            for (int unsigned lane = consumed; lane < ISSUE_WIDTH; lane++)
                keep_count += SERVE_COUNT_W'(serve_valid_reg[lane]);
        end
        // Only entries already in the FIFO can be pulled. Same-edge pushes
        // become available next cycle, just as with the original serve register,
        // unless the FIFO is empty and ENABLE_FIFO_BYPASS offers them directly.
        assign pull_count =
            ($unsigned(int'(pull_available)) < (ISSUE_WIDTH - $unsigned(int'(keep_count))))
            ? SERVE_COUNT_W'(pull_available)
            : SERVE_COUNT_W'(ISSUE_WIDTH - $unsigned(int'(keep_count)));

        for (genvar lane = 0; lane < ISSUE_WIDTH; lane++) begin : window_lanes
            logic [SERVE_ENTRY_W-1:0] retained;
            assign serve_next[lane][consumed] = next_window[lane];
            // Generate-time bounds keep every elaborated source index valid.
            if (lane + consumed < ISSUE_WIDTH) begin : retained_source
                assign retained = retained_candidate[lane + consumed];
            end else begin : no_retained_source
                assign retained = {1'b0, {(SERVE_ENTRY_W-1){1'bx}}};
            end
            always_comb begin
                next_window[lane] = {1'b0, {(SERVE_ENTRY_W-1){1'bx}}};
                if (lane < int'(keep_count)) begin
                    // Legal windows have a contiguous prefix of valid entries.
                    next_window[lane] = retained;
                end else begin
                    for (int unsigned source = 0; source <= lane; source++) begin
                        if (keep_count == SERVE_COUNT_W'(lane - source) &&
                            pull_available > (FIFO_INDEX_W+1)'(source))
                            next_window[lane] = bypass_fifo ? window_candidate[source] : fifo_candidate[source];
                    end
                end
            end
        end

        assign head_next[consumed] = fifo_head + (FIFO_INDEX_W+1)'(pull_count);
        assign occupied_next[consumed] = occupied_after_push -
            (FIFO_INDEX_W+1)'(pull_count);
    end

    // Precomputed normal pop, then stall as the late select. A stalled cycle
    // takes the consumed-zero outcome, which can still refill empty serve slots,
    // so this is a 2:1 between outcomes rather than a hold.
    always_comb begin
        for (int unsigned lane = 0; lane < ISSUE_WIDTH; lane++)
            serve_selected[lane] = stall ? serve_next[lane][0] : serve_next[lane][serve_normal_count];
        head_selected = stall ? head_next[0] : head_next[serve_normal_count];
        occupied_selected = stall ? occupied_next[0] : occupied_next[serve_normal_count];
    end

    always_ff @(posedge clk) begin
        if (reset || reset_reg || redirect_taken) begin
            fifo_head <= '0;
            fifo_occipied_slots <= '0;
        end else begin
            fifo_head <= head_selected;
            fifo_occipied_slots <= occupied_selected;
        end
    end

    // Tail and admission use committed pushes.
    // Tail and admission do not
    // depend on this cycle's pulls; admission deliberately gives no pop credit.
    always_ff @(posedge clk) begin
        if (reset || reset_reg || redirect_taken) begin
            fifo_tail <= '0;
            fifo_packet_room <= 1'b1;
        end else begin
            fifo_tail <= fifo_tail_next;
            if (packet_commit && packet_fix) begin
                fifo_packet_room <= 1'b1;
            end else begin
                fifo_packet_room <= ((FIFO_INDEX_W+1)'(FETCH_FIFO_WORDS) - occupied_after_push) >= (stage_transfer ?
                    // Conservative bound (timing): no predictor on the room path.
                    (FIFO_INDEX_W+1)'(stage_valid_count) :
                    (FIFO_INDEX_W+1)'(packet_push_count));
            end
        end
    end
endmodule

// Need to change vector widths to cleaner style instead of the CONST:0 form currently
// being used

// definitely consider removing a staging register if timing can't get 250+

// Wire redirects direct onto address bus when possible.
