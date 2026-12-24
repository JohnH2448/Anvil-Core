module CoreTop
    import Parameters::*;
    import DerivedParameters::*;
    import Definitions::*;
(
    input logic clk, reset,

    // Instruction fetch port to the shared RAM (via the system Crossbar).
    // One request per cycle, response next cycle; fetch_valid low = not served.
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

    // Interrupt sources from outside the core. timer_pending/software_pending
    // are the CLINT levels behind mip.MTIP/mip.MSIP; an INT_EXTERNAL level on
    // interrupt/interrupt_type drives mip.MEIP through one register.
    input logic timer_pending, software_pending,
    input logic interrupt,
    input Enumerations::InterruptType_ interrupt_type,
    // CLINT mtime, read by the time/timeh CSRs.
    input logic [63:0] time_value,

    // Ordered integer data-memory bus. Stores also receive a response. No
    // errors: memory traps are detected in the AGU.
    output logic request_valid, request_write,
    output logic request_direct, // direct send: crossbar blocks devices
    // Store-side request view (queue head only): RAM write enables.
    output logic request_store,
    output logic [31:0] request_write_address,
    output logic [31:0] request_direct_address, // D$ parallel tag lookup
    output logic [31:0] request_address, request_data,
    output logic [3:0] request_mask,
    output logic [1:0] request_size, // MemorySize_
    input logic request_ready,
    input logic store_ready,
    input logic direct_hit,
    input logic response_valid,
    input logic response_miss, // D$: direct send missed (0 without caches)
    input logic [31:0] response_data,
    output logic response_ready,
    // Memory side still busy (D$ store FIFO): FENCE/FENCE.I wait. Registered.
    input logic memory_busy,
    // FENCE.I retire (with its refetch redirect): flushes the I$.
    output logic fence_i
);
    DecoderPacket_ decoder_packet [TOTAL_LANE_COUNT-1:0];
    IssuerPacket_ issuer_packet [TOTAL_LANE_COUNT-1:0];
    logic accept_vector [TOTAL_LANE_COUNT-1:0];
    logic watch [TOTAL_LANE_COUNT-1:0][EXECUTION_UNROLL:0];
    logic [4:0] slot_rs1 [ISSUE_WIDTH-1:0], slot_rs2 [ISSUE_WIDTH-1:0], slot_rd [ISSUE_WIDTH-1:0]; // registered per-slot RF read addresses
    logic stall, redirect_fetch, redirect_taken;
    logic [AGE_WIDTH-1:0] redirect_slot;
    logic redirect_advanced, redirect_trap, redirect_fence;
    logic [31:0] redirect_pc, redirect_row_next;
    // Redirect target above the trimmed fetch PC range (device half, or RAM
    // beyond MAX_MEMORY_ADDRESS). The frontend only sees this fault bit.
    wire redirect_fault = (redirect_pc >> FETCH_PC_WIDTH) != '0;
    Enumerations::TrapType_ interrupt_request;
    // GShare training: BackendTop flops straight into the predictor.
    logic train_valid [BRU_LANE_COUNT-1:0], train_taken [BRU_LANE_COUNT-1:0];
    logic [AGE_WIDTH-1:0] train_age [BRU_LANE_COUNT-1:0];
    logic [PHT_INDEX_W-1:0] train_pht [BRU_LANE_COUNT-1:0];
    fetch_pc_t return_target [TOTAL_LANE_COUNT-1:0]; // RAS state per lane packet, from the window table
    logic [RAS_SNAP_W-1:0] return_snapshot [TOTAL_LANE_COUNT-1:0];
    logic [RAS_RESTORE_W-1:0] redirect_ras; // RAS repair, with the registered redirect

    assign fence_i = redirect_fence;

    FrontendTop frontend (
        .clk, .reset,
        .fetch_request, .fetch_address, .fetch_row_next, .fetch_predecode, .fetch_data, .fetch_valid, .fetch_replay, .fetch_replay_pc, .stall,
        .redirect_fetch, .redirect_taken, .redirect_pc, .redirect_row_next, .redirect_fault, .redirect_slot, .redirect_advanced, .redirect_trap, .redirect_fence, .interrupt_request,
        .train_valid, .train_taken, .train_age, .train_pht, .redirect_ras, .return_target, .return_snapshot,
        .decoder_packet, .issuer_packet, .accept_vector, .watch, .slot_rs1, .slot_rs2, .slot_rd
    );

    BackendTop backend (
        .clk, .reset, .external_stall(1'b0), .memory_busy, .stall,
        .decoder_packet, .issuer_packet, .accept_vector, .watch, .slot_rs1, .slot_rs2, .slot_rd,
        .redirect_fetch, .redirect_taken, .redirect_pc, .redirect_row_next, .redirect_slot, .redirect_advanced, .redirect_trap, .redirect_fence, .result_trap(), .trap(),
        .train_valid, .train_taken, .train_age, .train_pht, .redirect_ras, .return_target, .return_snapshot,
        .interrupt, .interrupt_type, .interrupt_request, .time_value, .timer_pending, .software_pending,
        .request_valid, .request_write, .request_direct, .request_store, .request_write_address,
        .request_direct_address, .response_miss, .request_address, .request_data,
        .request_mask, .request_size, .request_ready, .store_ready, .direct_hit, .response_valid,
        .response_data, .response_ready
    );
endmodule

// redirect needs to hit the first staging reg and pc first, then next
// cycle everything else works off the latched bit