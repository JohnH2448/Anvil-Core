module MemoryLane
    import Parameters::*;
    import DerivedParameters::*;
    import Enumerations::*;
    import Definitions::*;
#(
    parameter unsigned IS_MEMORY = 1,
    parameter unsigned IS_FLOAT = 1,
    parameter unsigned IS_ATOMIC = 1,
    parameter unsigned LANE_ID = 0 // 0 is first
)(

    // Standard Inputs
    input logic clk,
    input logic reset,

    // Data From Issuer
    input DecoderPacket_ decoder_packet,
    input IssuerPacket_ issuer_packet,
    input logic accept,
    input logic recovery_flush, // Applies to the frontend-registered input.

    // Integer Forwarding Inputs
    input logic [31:0] forward_data [TOTAL_LANE_COUNT-1:0][EXECUTION_UNROLL:0], // used by all valid int forward points
    input logic forward_ready [TOTAL_LANE_COUNT-1:0][EXECUTION_UNROLL:0], // tie all non iterative/memory points to 1 in top
    // Early word forward (ENABLE_EARLY_WORD_FORWARD): forward_early marks the
    // forward point whose word-load response is on early_data this cycle. The
    // response enters each operand at the last mux level (timing).
    input logic forward_early [TOTAL_LANE_COUNT-1:0][EXECUTION_UNROLL:0],
    input logic [31:0] early_data,

    // Forwarding Outputs
    output logic [31:0] forward_data_out [EXECUTION_UNROLL:0],
    output logic forward_ready_out [EXECUTION_UNROLL:0],
    output logic forward_early_out [EXECUTION_UNROLL:0], // early load data on early_data_out
    output logic [31:0] early_data_out, // response_data, formatted with ENABLE_EARLY_SUBWORD_FORWARD

    // Bypass Inputs
    input logic [31:0] bypass_data [TOTAL_LANE_COUNT-1:0],

    // Bypass Outputs
    output logic [31:0] bypass_data_out,

    // Redirect Inputs
    input logic redirect_taken [TOTAL_LANE_COUNT-1:0],
    input logic [AGE_WIDTH-1:0] redirect_age [TOTAL_LANE_COUNT-1:0],

    // Redirect Outputs
    output logic redirect_taken_out,
    output logic [AGE_WIDTH-1:0] redirect_age_out,
    output logic [31:0] redirect_pc_out,

    // Stall Controls
    // Kept separate so BackendTop's single stall OR takes every term directly.
    output logic iteration_stall_out, // Registered structural hold.
    input logic stall, // top needs to or all outs and pass an in

    // Result Broadcast
    output logic [31:0] result_data,
    output logic [4:0] result_destination,
    output logic [AGE_WIDTH-1:0] result_age,
    output logic result_ready,
    // Valid final-slot instruction still waiting on its result. Older pending
    // work holds back writeback-time trap assertion for a younger trap.
    output logic result_pending,
    output logic result_valid, // Valid final-slot instruction (for retire counting).
    output logic result_trap,
    // AGU fault, delivered through the LSU and classified here from the
    // slot's own size and offset: misaligned load/store if the access was
    // misaligned, otherwise load/store access fault (out of range).
    output TrapType_ result_trap_type,
    output logic [31:0] result_pc,

    // Register File Read Ports
    output logic [4:0] reg_address_1,
    output logic [4:0] reg_address_2,
    input logic [31:0] read_data_1,
    input logic [31:0] read_data_2,

    // LSU enqueues this AGU result on pipeline advance.
    output logic request_valid,
    output logic request_candidate, // request_valid before redirect squash.
    // A valid load in the AGU stage, from flops only (LSU direct-send decision).
    output logic request_early,
    // A valid memory op in the AGU stage, from flops only (LSU entry write
    // enable; the counted push still uses request_candidate).
    output logic request_present,
    output logic [AGE_WIDTH-1:0] request_age,
    output logic [31:0] request_address, request_data,
    output logic [3:0] request_mask,
    output logic request_write,
    output logic [1:0] request_size, // MemorySize_
    // AGU-detected fault (misaligned or out of range) on a live request (after
    // the same-cycle redirect squash). The request completes here with a trap
    // and is never pending; the LSU locks against younger check-ins.
    output logic request_fault,

    // Completion from the LSU: a load response. Posted stores and faulting
    // requests get no completion.
    input logic wb_trap, cancel_checkin,
    input logic response_valid,
    input logic [31:0] response_data
);
    // Reset Register
    logic reset_reg;
    always_ff @(posedge clk) begin
        if (reset) begin
            reset_reg <= 1'b1;
        end else begin
            reset_reg <= 1'b0;
        end
    end


    logic reset_active;
    assign reset_active = reset || reset_reg;
    DecoderPacket_ decoder_payload [1:0];
    IssuerPacket_ issuer_payload [1:0];
    logic valid_payload [1:0];
    logic operand_present;
    logic operand_stall, any_redirect, stage_2_flush;

    always_comb begin
        any_redirect = 1'b0;
        stage_2_flush = 1'b0;
        foreach (redirect_taken[i]) begin
            any_redirect |= redirect_taken[i];
            stage_2_flush |= redirect_taken[i] && redirect_age[i] < issuer_payload[1].input_age;
        end
    end

    // Issue only accepts operations this lane supports, so presence is the accept
    // flop alone. This keeps the packet decode out of operand_present and stall.
    wire input_valid = accept;
    assign decoder_payload[0] = decoder_packet;
    assign issuer_payload[0] = issuer_packet;
    assign operand_present = input_valid;
    assign valid_payload[0] = operand_present && !any_redirect && !recovery_flush;

    // A writeback trap clears every valid bit on its edge, stall or not.
    always_ff @(posedge clk) begin
        if (reset_active || wb_trap) valid_payload[1] <= 0;
        else if (!stall) valid_payload[1] <= valid_payload[0];
        if (!stall) begin
            decoder_payload[1] <= decoder_payload[0];
            issuer_payload[1] <= issuer_payload[0];
        end
    end

    // Forwarding Decision and Stall Logic
    // Registered forwarding comes only from integer and memory lanes at indices
    // 1..EXECUTION_UNROLL. Index 0 is bypass. Serial lane 0 never forwards, by
    // design, to limit routing. Floating lanes forward only among themselves.
    // At unroll 1 the index field is ignored, so each source is a lane-select only.
    logic [31:0] forward_data_1;
    logic [31:0] forward_data_2;
    logic forward_ready_1, forward_ready_2;
    logic forward_early_1, forward_early_2;
    always_comb begin
        forward_data_1 = 'x;
        forward_data_2 = 'x;
        forward_ready_1 = 1'bx; // Unmatched is structurally impossible.
        forward_ready_2 = 1'bx;
        forward_early_1 = 1'bx;
        forward_early_2 = 1'bx;
        for (int lane = 1; lane <= INTEGER_LANE_COUNT + MEMORY_LANE_COUNT; lane++) begin
            for (int index = 1; index <= EXECUTION_UNROLL; index++) begin
                if (issuer_payload[0].forward_lane_1 == LANE_WIDTH'(lane) &&
                    (EXECUTION_UNROLL == 1 || issuer_payload[0].forward_index_1 == UNROLL_WIDTH'(index))) begin
                    forward_data_1 = forward_data[lane][index];
                    forward_ready_1 = forward_ready[lane][index];
                    forward_early_1 = forward_early[lane][index];
                end
                if (issuer_payload[0].forward_lane_2 == LANE_WIDTH'(lane) &&
                    (EXECUTION_UNROLL == 1 || issuer_payload[0].forward_index_2 == UNROLL_WIDTH'(index))) begin
                    forward_data_2 = forward_data[lane][index];
                    forward_ready_2 = forward_ready[lane][index];
                    forward_early_2 = forward_early[lane][index];
                end
            end
        end
    end
    always_comb begin
        operand_stall =
            (decoder_payload[0].common.rs1_valid &&
             !issuer_payload[0].read_reg_file_1 &&
             !(ENABLE_BYPASS && issuer_payload[0].use_bypass_1) &&
             !forward_ready_1) ||
            (decoder_payload[0].common.rs2_valid &&
             !issuer_payload[0].read_reg_file_2 &&
             !(ENABLE_BYPASS && issuer_payload[0].use_bypass_2) &&
             !forward_ready_2);
    end

    // Bypass Data Selection
    logic [31:0] bypass_data_1;
    logic [31:0] bypass_data_2;
    if (ENABLE_BYPASS) begin : gen_bypass_selection
        always_comb begin
            // Integer lanes with an ALU only, as in IntegerLane.
            bypass_data_1 = 'x;
            bypass_data_2 = 'x;
            for (int lane = 1; lane <= INTEGER_LANE_COUNT; lane++)
                if (EFFECTIVE_INTEGER_CAPS[lane-1][0]) begin
                    if (issuer_payload[0].forward_lane_1 == LANE_WIDTH'(lane)) bypass_data_1 = bypass_data[lane];
                    if (issuer_payload[0].forward_lane_2 == LANE_WIDTH'(lane)) bypass_data_2 = bypass_data[lane];
                end
        end
    end else begin : gen_no_bypass_selection
        assign bypass_data_1 = 'x;
        assign bypass_data_2 = 'x;
    end

    // Register File Read Stage
    logic [31:0] file_data_1;
    logic [31:0] file_data_2;
    always_comb begin
        reg_address_1 = decoder_payload[0].common.rs1;
        reg_address_2 = decoder_payload[0].common.rs2;
        file_data_1 = read_data_1;
        file_data_2 = read_data_2;
    end

    // Source Muxing
    logic [31:0] temp_source_1;
    logic [31:0] temp_source_2;
    // Same order as IntegerLane: the x0/unused zero applies to the RF/forward
    // value only, and rs*_valid joins the (flop-only) bypass and early selects
    // instead of masking the data after them, so the late bypass and early
    // words each pass a single 2:1.
    logic [31:0] early_source_1, early_source_2;
    logic take_bypass_1, take_bypass_2, take_early_1, take_early_2;
    always_comb begin
        early_source_1 = issuer_payload[0].read_reg_file_1 ? file_data_1 : forward_data_1;
        early_source_2 = issuer_payload[0].read_reg_file_2 ? file_data_2 : forward_data_2;
        // Invalid integer sources represent x0 or an unused operand. Decode
        // leaves their register numbers unspecified; neither may read garbage.
        if (!decoder_payload[0].common.rs1_valid) early_source_1 = '0;
        if (!decoder_payload[0].common.rs2_valid) early_source_2 = '0;
        take_bypass_1 = ENABLE_BYPASS && issuer_payload[0].use_bypass_1 != '0 &&
            decoder_payload[0].common.rs1_valid;
        take_bypass_2 = ENABLE_BYPASS && issuer_payload[0].use_bypass_2 != '0 &&
            decoder_payload[0].common.rs2_valid;
        // Early word forward enters last (select from flops only).
        take_early_1 = ENABLE_EARLY_WORD_FORWARD && forward_early_1 && decoder_payload[0].common.rs1_valid &&
            !issuer_payload[0].read_reg_file_1 && !(ENABLE_BYPASS && issuer_payload[0].use_bypass_1 != '0);
        take_early_2 = ENABLE_EARLY_WORD_FORWARD && forward_early_2 && decoder_payload[0].common.rs2_valid &&
            !issuer_payload[0].read_reg_file_2 && !(ENABLE_BYPASS && issuer_payload[0].use_bypass_2 != '0);
        temp_source_1 = take_early_1 ? early_data : take_bypass_1 ? bypass_data_1 : early_source_1;
        temp_source_2 = take_early_2 ? early_data : take_bypass_2 ? bypass_data_2 : early_source_2;
    end

    // Operand Selection Stage
    logic [31:0] source_1;
    logic [31:0] source_2;
    always_ff @(posedge clk) begin
        if (!stall) begin
            source_1 <= temp_source_1;
            source_2 <= temp_source_2;
        end
    end


    // AGU. Stage 1 operands produce a registered bus request in execution slot 1.
    typedef struct packed {
        logic valid, done, canceled, trap, store, rd_valid, sign_extend;
        logic ready; // Registered forwarding readiness of this slot.
        logic pending; // Registered valid && !done.
        MemorySize_ size;
        logic [4:0] rd;
        logic [AGE_WIDTH-1:0] age;
        logic [1:0] offset;
        logic [31:0] data;
        logic [31:0] pc; // For trap entry (mepc).
    } Slot;
    logic [31:0] effective_address;
    // AGU fault check: misaligned for its size (reserved size encoding
    // included) or a lower-half (RAM) word above MAX_MEMORY_ADDRESS. The
    // device half (address[31]) has no range check (devices alias). Every
    // architectural memory trap is known here, so stores can be posted.
    logic agu_fault;
    Slot agu;
    Slot slots [EXECUTION_UNROLL:1];
    localparam bit FORMATTED = ENABLE_FORMATTED_LOADS && ENABLE_EARLY_WORD_FORWARD && ENABLE_EARLY_SUBWORD_FORWARD;
    // Slots hold the raw response word; loads are formatted (byte shift, sign or
    // zero extension) when a slot is read, from its registered offset, size and
    // sign_extend.
    function automatic logic [31:0] load_format(input Slot slot);
        logic [31:0] shifted;
        if (FORMATTED) return slot.data;
        shifted = slot.data >> {slot.offset, 3'b000};
        case (slot.size)
            MEM_BYTE: return {{24{slot.sign_extend && shifted[7]}}, shifted[7:0]};
            MEM_HALF: return {{16{slot.sign_extend && shifted[15]}}, shifted[15:0]};
            MEM_WORD: return shifted;
            default: return 'x;
        endcase
    endfunction
    Slot updated [EXECUTION_UNROLL:1];
    always_comb begin
        effective_address = source_1 + decoder_payload[1].common.immediate;
        agu.size = decoder_payload[1].memory.size;
        agu.store = decoder_payload[1].memory.operation == MEM_STORE;
        // Memory traps are detected and completed here (agu_fault): a faulting
        // request is never pending, and the LSU locks against younger check-ins
        // until the trap. Decode never routes a frontend-trapped instruction to
        // a memory lane.
        agu.trap = agu_fault;
        agu.valid = valid_payload[1] && !stage_2_flush;
        agu.offset = effective_address[1:0];
        // Defensive: a request presented during the LSU check-in lock is
        // canceled (a trap flush clears every older slot on the same edge).
        // A store is posted: it completes
        // once it enters the LSU, without waiting for its bus response (the bus
        // has no errors). A faulting request completes here with its trap.
        agu.done = cancel_checkin || agu.store || agu_fault;
        agu.canceled = cancel_checkin;
        agu.ready = 1'b0;
        agu.pending = 1'b0;
        agu.data = 'x; // filled by the response
        agu.age = issuer_payload[1].input_age;
        agu.pc = decoder_payload[1].common.pc;
        agu.rd = decoder_payload[1].common.rd;
        agu.rd_valid = decoder_payload[1].common.rd_valid;
        agu.sign_extend = decoder_payload[1].memory.sign_extend;
    end

    always_comb begin
        logic misaligned;
        misaligned = 1'b1;
        unique case (agu.size)
            MEM_BYTE: misaligned = 1'b0;
            MEM_HALF: misaligned = effective_address[0];
            MEM_WORD: misaligned = effective_address[1:0] != 2'b00;
        endcase
        agu_fault = misaligned || (!FULL_ADDRESS_SPACE && !effective_address[31] &&
            effective_address[30:2] > MAX_MEMORY_ADDRESS[30:2]);
    end
    assign request_fault = agu_fault && agu.valid;

    assign request_valid = agu.valid && !agu_fault;
    // Independent of the same-cycle redirect. Redirect kills only the youngest
    // part of a group, so surviving candidates keep their candidate rank.
    // Pre-squash (flops only). An AGU fault is retracted like a same-cycle
    // squash: request_valid (pending) excludes it, so the LSU counts it in
    // squashed and removes it next cycle; it is never sendable meanwhile.
    assign request_candidate = valid_payload[1];
    // Any load may be sent directly (flops only). A direct send never reaches
    // a device: the crossbar gates device enables on request_direct, and the
    // LSU drops (absorbs and resends from the queue) a direct send whose
    // address is in the device half. A faulting direct load reads RAM at
    // most, which has no side effect; its response is discarded.
    assign request_present = valid_payload[1];
    assign request_early = valid_payload[1] &&
        decoder_payload[1].memory.operation != MEM_STORE;
    assign request_age = agu.age;
    // Full byte address plus size.
    assign request_address = effective_address;
    assign request_size = agu.size;
    assign request_data = source_2 << {agu.offset, 3'b000};
    assign request_write = agu.store;
    always_comb begin
        case (agu.size)
            MEM_BYTE: request_mask = 4'b0001 << agu.offset;
            MEM_HALF: request_mask = 4'b0011 << agu.offset;
            MEM_WORD: request_mask = 4'b1111;
            default: request_mask = 'x;
        endcase
    end

    // Responses are ordered. The oldest unfinished slot in this lane owns its next response.
    logic [EXECUTION_UNROLL:0] older_pending;
    assign older_pending[EXECUTION_UNROLL] = 1'b0;
    // Complete the current owner before shifting it, including under global stall.
    assign forward_data_out[0] = 'x;
    assign forward_ready_out[0] = 1'b0;
    assign forward_early_out[0] = 1'b0;
    for (genvar i = 1; i <= EXECUTION_UNROLL; i++) begin : execution
        wire pending = slots[i].valid && !slots[i].done;
        assign older_pending[i-1] = older_pending[i] || pending;
        always_comb begin
            updated[i] = slots[i];
            if (response_valid && pending && !older_pending[i]) begin
                updated[i].done = 1'b1;
                // Raw word, formatted at the slot's readers, or with
                // ENABLE_FORMATTED_LOADS the early formatter's value.
                updated[i].data = FORMATTED ? early_data_out : response_data;
            end
        end
        Slot incoming, next_slot;
        if (i == 1) assign incoming = agu;
        else assign incoming = updated[i-1];
        // Readiness is computed from the next slot state so consumers see a flop.
        // Both candidates are evaluated first; late global stall only selects.
        always_comb begin
            Slot held, shifted_in;
            held = updated[i];
            shifted_in = incoming;
            // A faulted load still reads ready (garbage
            // data) so speculative consumers never deadlock before the trap
            // reaches writeback. Only the RF write excludes traps.
            held.ready = held.valid && held.done && !held.store && held.rd_valid;
            shifted_in.ready = shifted_in.valid && shifted_in.done && !shifted_in.store &&
                shifted_in.rd_valid;
            held.pending = held.valid && !held.done;
            shifted_in.pending = shifted_in.valid && !shifted_in.done;
            next_slot = stall ? held : shifted_in;
        end
        // Only the control bits are cleared; the data fields load freely.
        always_ff @(posedge clk) begin
            slots[i] <= next_slot;
            if (reset_active || wb_trap) begin
                slots[i].valid <= 1'b0;
                slots[i].ready <= 1'b0;
                slots[i].pending <= 1'b0;
            end
        end
        // Loads forward from the registered slot: the bus response is latched
        // raw first, keeping BRAM/crossbar output and the formatting off the
        // same path. With ENABLE_EARLY_WORD_FORWARD, a word load (offset 0,
        // no formatting) is also ready the cycle its response arrives, one
        // cycle before its slot: forward_early_out flags it, and consumers take
        // early_data at their last operand mux level: the raw bus word, or with
        // ENABLE_EARLY_SUBWORD_FORWARD any load's formatted value (below). A
        // faulting load is done from the AGU, so it is never pending here.
        assign forward_data_out[i] = load_format(slots[i]);
        if (ENABLE_EARLY_WORD_FORWARD) begin : early_forward
            // No store or rd_valid term: a pending slot is never a store
            // (stores are done from the AGU), and only a consumer of this
            // slot's rd ever selects it, so a load without rd is don't-care.
            wire early_word = response_valid && pending && !older_pending[i] &&
                (ENABLE_EARLY_SUBWORD_FORWARD || slots[i].size == MEM_WORD);
            assign forward_early_out[i] = early_word;
            assign forward_ready_out[i] = slots[i].ready || early_word;
        end else begin : slot_forward
            assign forward_early_out[i] = 1'b0;
            assign forward_ready_out[i] = slots[i].ready;
        end
    end

    // Early data. The response belongs to the oldest pending slot; its offset,
    // size and sign are flops, so every select here is settled before the data
    // arrives. Same value as load_format of the slot that latches it.
    if (ENABLE_EARLY_WORD_FORWARD && ENABLE_EARLY_SUBWORD_FORWARD) begin : early_format
        logic [1:0] low_byte, sign_byte;
        logic word, half, fill, sign;
        always_comb begin
            low_byte = 'x;
            sign_byte = 'x;
            word = 1'bx;
            half = 1'bx;
            fill = 1'bx;
            for (int unsigned i = 1; i <= EXECUTION_UNROLL; i++)
                if (slots[i].valid && !slots[i].done) begin // last match = oldest
                    low_byte = slots[i].offset;
                    word = slots[i].size == MEM_WORD;
                    half = slots[i].size == MEM_HALF;
                    sign_byte = {slots[i].offset[1], slots[i].offset[0] || half};
                    fill = slots[i].sign_extend && !word;
                end
            sign = response_data[{sign_byte, 3'b111}];
            early_data_out[7:0] = response_data[{low_byte, 3'b000} +: 8];
            early_data_out[15:8] = word || half ?
                (low_byte[1] ? response_data[31:24] : response_data[15:8]) : {8{fill && sign}};
            early_data_out[31:16] = word ? response_data[31:16] : {16{fill && sign}};
        end
    end else begin : early_raw
        assign early_data_out = response_data;
    end

    Slot last;
    assign last = slots[EXECUTION_UNROLL];
    // Operand waits are no longer formed here: Issue precomputes per-slot watch
    // bits and BackendTop combines them with forward_ready. The equivalent local
    // condition is operand_present && operand_stall.
    // Unfinished memory operation at the final slot, as a direct flop.
    assign iteration_stall_out = last.pending;
    assign result_data = load_format(last);
    assign result_destination = last.rd;
    assign result_age = last.age;
    assign result_pending = last.pending;
    assign result_valid = last.valid && !last.canceled;
    wire last_misaligned = (last.size == MEM_HALF && last.offset[0]) ||
        (last.size == MEM_WORD && last.offset != 2'b00);
    assign result_trap_type = last_misaligned ? (last.store ? MISALIGNED_STORE : MISALIGNED_LOAD) :
        (last.store ? STORE_ACCESS_FAULT : LOAD_ACCESS_FAULT);
    assign result_pc = last.pc;
    // A faulting request is done from the AGU on; done is kept in the term for
    // canceled check-ins.
    assign result_trap = last.valid && last.done && !last.canceled && last.trap;
    // A completed load with rd and no trap.
    assign result_ready = last.ready && !last.canceled && !last.trap;
    assign bypass_data_out = 'x;
    assign redirect_taken_out = 1'b0;
    assign redirect_age_out = 'x;
    assign redirect_pc_out = 'x;
endmodule
