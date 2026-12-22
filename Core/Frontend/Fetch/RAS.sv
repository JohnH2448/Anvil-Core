// Return address stack (instantiated by FetchTop when ENABLE_RAS = 1).
//
// Read (prediction stage, combinational): per fetch slot, flags whether the
// slot is a JALR-class instruction and whether it is a return, and offers the
// registered top of stack. FetchTop overrides the direction predictor for
// JALR-class slots: a return predicts taken to the top when the stack is not
// empty; every other JALR predicts not taken (target unknown, the BRU
// redirects).
//
// Update (Queue commit): at the edge a prediction window commits to the FIFO,
// the first RAS event among its kept slots is applied. The event is decided
// when the window enters the prediction register (stage_transfer) and held in
// flops until it commits (timing: no decode or adder before the stack write).
// Kept slots stop at the
// first taken prediction, so a call (JAL/JALR with rd = x1/x5, C.JAL, C.JALR)
// or a predicted return ends the window unless it is an unpredicted JALR.
//   call                  push PC + length
//   predicted return      pop
//   unpredicted JALR      freeze (after its push, if it is a call)
// Freeze holds the stack until the next redirect. An unpredicted JALR always
// redirects in the BRU (predicted not taken, actually taken), so everything
// fetched behind it is wrong path and must not touch the stack.
//
// No repair on conditional mispredicts: wrong-path calls/returns behind a
// mispredicted branch can corrupt the stack. That costs only predictions,
// since the BRU checks every predicted return.
module RAS
    import Parameters::*;
    import DerivedParameters::*;
(
    input logic clk,
    input logic reset,
    input logic redirect_taken,

    // Prediction-stage slots (bp_branch doubles as slot valid).
    input Definitions::BranchInput_ branch_input [FETCH_SLOTS-1:0],
    output logic slot_jalr [FETCH_SLOTS-1:0],
    output logic slot_return [FETCH_SLOTS-1:0],
    output logic top_valid,
    output fetch_pc_t top, // registered top, or the forwarded pending push
    output logic [31:0] top_row_next, // fetch_row_after(top)

    // Commit of the prediction register into the FIFO (its event was captured
    // at stage_transfer).
    input logic commit,

    // FORWARD_PUSH: the staging window as it transfers into the prediction
    // register (its kept slots), and whether that register holds a window.
    input logic stage_transfer,
    input logic stage_keep [FETCH_SLOTS-1:0],
    input logic prediction_valid,
    // ENABLE_FAST_FETCH: PC + 2*(i+1) of the staging window, and whether its
    // slot 0 completes the previous window's last halfword.
    input logic use_partial,
    input fetch_pc_t next_pc [FETCH_SLOTS:0],

    // Repair (RAS_REPAIR_ON). snapshot = {pointer, count} before the committing
    // window's update; Queue stores it with the window's instructions. restore
    // arrives with the registered branch redirect ({enable, pop, snapshot}) and
    // is applied on redirect_taken, with the rest of the frontend flush.
    output logic [RAS_SNAP_W-1:0] snapshot,
    input logic [RAS_RESTORE_W-1:0] restore
);
    // With the BTB, a correctly steered call keeps its target window behind it,
    // so that window is predicted before the call commits its push. Forward
    // the pending push from the prediction register to the read.
    localparam bit FORWARD_PUSH = ENABLE_BTB;
    if (RAS_DEPTH < 2 || (RAS_DEPTH & (RAS_DEPTH - 1)) != 0) begin : bad_ras_depth
        $fatal(1, "RAS: RAS_DEPTH (%0d) must be a power of two >= 2", RAS_DEPTH);
    end
    localparam int unsigned PTR_W = $clog2(RAS_DEPTH);

    // ---------------------------------------------------------------- decode
    function automatic logic is_link(input logic [4:0] r);
        return r == 5'd1 || r == 5'd5;
    endfunction

    typedef struct packed {
        logic call, ret, jalr;
    } Kind_;

    function automatic Kind_ classify(input logic [31:0] ins, input logic compressed);
        Kind_ k;
        logic [15:0] c;
        logic jal32, jalr32, cj_r;
        c = ins[15:0];
        jal32 = !compressed && ins[6:0] == 7'b1101111;
        jalr32 = !compressed && ins[6:0] == 7'b1100111;
        // C.JR (c[12]=0) and C.JALR (c[12]=1): rs2 = 0, rs1 != 0.
        cj_r = compressed && c[1:0] == 2'b10 && c[15:13] == 3'b100 && c[6:2] == 5'd0 && c[11:7] != 5'd0;
        k.jalr = jalr32 || cj_r;
        k.call = ((jal32 || jalr32) && is_link(ins[11:7])) ||
            (compressed && c[1:0] == 2'b01 && c[15:13] == 3'b001) || // C.JAL (RV32, links x1)
            (cj_r && c[12]);                                         // C.JALR (links x1)
        k.ret = (jalr32 && ins[11:7] == 5'd0 && is_link(ins[19:15])) ||
            (cj_r && !c[12] && is_link(c[11:7]));
        return k;
    endfunction

    for (genvar i = 0; i < FETCH_SLOTS; i++) begin : read_slots
        Kind_ kind;
        assign kind = classify(branch_input[i].bp_instruction, branch_input[i].bp_compressed);
        assign slot_jalr[i] = kind.jalr;
        assign slot_return[i] = kind.ret;
    end

    // ---------------------------------------------------------------- state
    fetch_pc_t stack [RAS_DEPTH];
    logic [PTR_W-1:0] pointer; // next free entry; top is pointer - 1
    logic [PTR_W:0] count;     // saturates at RAS_DEPTH (overflow overwrites the oldest)
    logic frozen;
    // The top is kept in its own register, so the prediction read is a flop.
    fetch_pc_t top_reg;
    logic pending_push; // the window in the prediction register will push

    // First RAS event in the committing window, from the flops captured when
    // it entered the prediction register (below).
    logic push, pop, freeze;
    fetch_pc_t push_value;
    logic pending_q, pending_pop_q, pending_freeze_q;
    fetch_pc_t pending_value;
    always_comb begin
        push = commit && !frozen && pending_q;
        pop = commit && !frozen && pending_pop_q;
        freeze = commit && !frozen && pending_freeze_q;
        push_value = pending_value;
    end
    // Window event, registered when the window enters the prediction register:
    // the first RAS event among its kept slots. The same flops drive the
    // forwarded push (FORWARD_PUSH) and the commit update. The window held in
    // the prediction register is always the one last captured here.
    // Timing: the value does not wait on keep (the direction predictions).
    // Kept slots end at the first predicted-taken slot, so the first RAS event
    // among the valid slots is either the first kept event (stage_keep set on
    // it) or follows a taken non-RAS branch, in which case no event is kept
    // and the value is unused. Only the 1-bit push flag reads stage_keep, and
    // the PC + length sums are formed per slot ahead of the select.
    // A return is predicted taken exactly when top_valid (FetchTop's override),
    // read in this same staging cycle, so the pop matches the committed taken
    // bit. A JALR that is not a predicted return freezes (after its push, if
    // it is a call).
    logic staged_call, staged_pop, staged_freeze;
    fetch_pc_t staged_value;
    fetch_pc_t slot_next [FETCH_SLOTS];
    for (genvar i = 0; i < FETCH_SLOTS; i++) begin : staged_sums
        if (ENABLE_FAST_FETCH) assign slot_next[i] = branch_input[i].bp_compressed || (i == 0 && use_partial) ? next_pc[i] : next_pc[i+1];
        else assign slot_next[i] = fetch_pc_t'(32'(branch_input[i].bp_pc) +
            (branch_input[i].bp_compressed ? 32'd2 : 32'd4));
    end
    always_comb begin
        logic done;
        Kind_ k;
        staged_call = 1'b0;
        staged_pop = 1'b0;
        staged_freeze = 1'b0;
        staged_value = 'x;
        done = 1'b0;
        for (int unsigned i = 0; i < FETCH_SLOTS; i++) begin
            k = classify(branch_input[i].bp_instruction, branch_input[i].bp_compressed);
            if (!done && branch_input[i].bp_branch && (k.call || k.ret || k.jalr)) begin
                done = 1'b1;
                staged_call = k.call && stage_keep[i];
                staged_pop = k.ret && top_valid && stage_keep[i];
                staged_freeze = k.jalr && !(k.ret && top_valid) && stage_keep[i];
                staged_value = slot_next[i];
            end
        end
    end
    always_ff @(posedge clk) begin
        if (stage_transfer) begin
            pending_q <= staged_call;
            pending_pop_q <= staged_pop;
            pending_freeze_q <= staged_freeze;
            pending_value <= staged_value;
        end
    end
    assign pending_push = pending_q && prediction_valid && !frozen;
    assign top_valid = count != '0 || (FORWARD_PUSH && pending_push);
    assign top = (FORWARD_PUSH && pending_push) ? pending_value : top_reg;
    assign top_row_next = (FORWARD_PUSH && pending_push) ? fetch_row_after(32'(pending_value)) : fetch_row_after(32'(top_reg));

    // Repair. The restore is a pointer/count load from registered redirect
    // state. top_reg is reloaded from the stack one cycle later (reload), so
    // the stack-index mux is not behind the redirect selector; nothing can read
    // the top in that cycle because the flush just emptied staging/prediction.
    // Entries survive pops, so only wrong-path pushes can leave stale values.
    logic restore_now, restore_pop, reload;
    logic [PTR_W-1:0] restore_pointer;
    logic [PTR_W:0] restore_count;
    if (RAS_REPAIR_ON) begin : repair
        assign snapshot = {pointer, count};
        assign restore_now = redirect_taken && restore[RAS_RESTORE_W-1];
        assign restore_pop = restore[RAS_RESTORE_W-2];
        assign {restore_pointer, restore_count} = restore[RAS_SNAP_W-1:0];
        always_ff @(posedge clk) begin
            reload <= !reset && restore_now;
        end
    end else begin : no_repair
        assign snapshot = '0;
        assign restore_now = 1'b0;
        assign restore_pop = 1'b0;
        assign restore_pointer = '0;
        assign restore_count = '0;
        assign reload = 1'b0;
    end

    always_ff @(posedge clk) begin
        if (reset) begin
            pointer <= '0;
            count <= '0;
            frozen <= 1'b0;
        end else if (redirect_taken) begin
            frozen <= 1'b0;
            if (restore_now) begin
                // A mispredicted RAS return keeps its own pop.
                if (restore_pop && restore_count != '0) begin
                    pointer <= restore_pointer - 1'b1;
                    count <= restore_count - 1'b1;
                end else begin
                    pointer <= restore_pointer;
                    count <= restore_count;
                end
            end
        end else begin
            if (reload) top_reg <= stack[pointer - 1'b1]; // repair: one cycle after the restore
            if (freeze) frozen <= 1'b1;
            if (push) begin
                // A call never pops in the same event (C.JALR ra is treated as a call).
                stack[pointer] <= push_value;
                top_reg <= push_value;
                pointer <= pointer + 1'b1;
                if (count != (PTR_W+1)'(RAS_DEPTH)) count <= count + 1'b1;
            end else if (pop && count != '0) begin
                top_reg <= stack[pointer - PTR_W'(2)];
                pointer <= pointer - 1'b1;
                count <= count - 1'b1;
            end
        end
    end
endmodule
