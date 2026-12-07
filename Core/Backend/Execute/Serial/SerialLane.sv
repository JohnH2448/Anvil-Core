// Sole serial lane (lane 0): CSR and SYSTEM instructions, plus every
// frontend-trapped memory instruction (Decode reroutes those here so the
// memory lane never carries a pre-bus trap). It is lockstep with every other
// lane and has the same stage numbering as IntegerLane (stage 0 operand latch,
// stage 1 first execution stage, final slot EXECUTION_UNROLL+1). It has no
// forwarding in or out, no bypass and no internal forwarding. Its only operand
// is rs1, read from the register file (Decode makes CSR consumers RF-only).
// Consumers of a serial result read the register file.
//
// CSR instructions (CSRRW/CSRRS/CSRRC and the immediate forms) read the old
// value at the final slot and write the new one on the edge the instruction
// retires. Only one serial instruction can be in a group and they stay in
// order, so a final-slot read always sees every older write.
//
// Flushing operations: traps, MRET and FENCE.I raise result_trap at the final
// slot, so BackendTop flushes the whole backend at writeback. MRET, FENCE
// and FENCE.I still retire. FENCE and FENCE.I refetch PC + 4, so every
// younger instruction executes after every older one has completed (Decode
// also stops admitting after them). Memory is already in order through one
// LSU; the drain is what orders CSR reads such as time (device input) and
// writeback-time effects against younger loads and stores. WFI is a no-op,
// which the spec permits.
//
// Trap entry and MRET run one cycle after writeback, from BackendTop's trap
// skid buffers (the trap_entry_* inputs). The trap edge has already flushed
// every lane, so no CSR instruction can commit in that cycle. That cycle
// writes mepc/mcause/mstatus/mip and drives trap_target, the frontend
// redirect PC, from flops only.
module SerialLane
    import Parameters::*;
    import DerivedParameters::*;
    import Enumerations::*;
    import Definitions::*;
(
    input logic clk,
    input logic reset,

    // Data From Issuer
    input DecoderPacket_ decoder_packet,
    input IssuerPacket_ issuer_packet,
    input logic accept,
    input logic recovery_flush, // Applies to the frontend-registered input.
    input logic trap_flush, // Writeback trap: clears every valid bit on this edge.

    // Redirect Inputs (kill younger work exactly like the other lanes)
    input logic redirect_taken [TOTAL_LANE_COUNT-1:0],
    input logic [AGE_WIDTH-1:0] redirect_age [TOTAL_LANE_COUNT-1:0],

    // Stall Controls
    output logic iteration_stall_out,
    input logic stall,

    // Register File Read Port (rs1 only)
    output logic [4:0] reg_address_1,
    input logic [31:0] read_data_1,

    // Retirement from BackendTop's writeback logic.
    // retire_edge: the final-slot group retires on this edge ((!stall || trap) && !reset).
    // retire_self: this lane's final-slot instruction retires if the edge fires
    //   (valid, not trapping, not killed by an older trap; MRET retires).
    // retire_count: final-slot instructions that retire if the edge fires.
    // retire_older: those of them older than this lane's instruction.
    input logic retire_edge, retire_self,
    input logic [RETIRE_WIDTH-1:0] retire_count, retire_older,
    // Older group members counted at issue (aligned with the issue packet).
    // For an instruction that retires, every older valid member retires too,
    // so the count carried to the final slot equals retire_older there, from
    // flops (timing: replaces the writeback-time popcount on the CSR path).
    input logic [RETIRE_WIDTH-1:0] issue_older,

    // CLINT mtime, mirrored read-only by the Zicntr time/timeh CSRs.
    input logic [63:0] time_value,

    // Interrupt sources (from outside CoreTop).
    // timer_pending/software_pending: CLINT levels, mirrored directly by
    //   mip.MTIP/mip.MSIP as the spec requires (cleared at the source by
    //   writing mtimecmp/msip, never by trap entry).
    // interrupt/interrupt_type: a pulse of type INT_EXTERNAL sets the sticky
    //   mip.MEIP, which trap entry clears. Other pulse types are ignored.
    input logic timer_pending, software_pending,
    input logic interrupt,
    input InterruptType_ interrupt_type,
    // Highest-priority pending and enabled interrupt (NONE if none), registered:
    // one cycle behind mip/mie/mstatus.MIE. Decode tags a valid instruction
    // with it; trap entry re-checks the live state, so a stale request costs
    // at most a refetch.
    output TrapType_ interrupt_request,

    // Trap skid stage (one cycle after the writeback trap edge).
    input logic trap_entry, // The skid holds a taken trap or MRET.
    input logic trap_entry_mret,
    input logic trap_entry_fence_i,
    input TrapType_ trap_entry_type,
    input logic [31:0] trap_entry_pc,
    // The same trap one cycle earlier, at the writeback trap edge (the skid's
    // inputs): used to register trap_target candidates ahead of the skid.
    input logic trap_edge_mret,
    input logic trap_edge_fence_i,
    input logic trap_edge_interrupt,
    input logic [31:0] trap_edge_pc,
    // Frontend redirect PC for the skid cycle: mtvec (trap), mepc (MRET),
    // PC + 4 (FENCE.I), or the instruction's own PC (an interrupt no longer
    // enabled: refetch).
    output logic [31:0] trap_target,

    // Result Broadcast (final slot)
    output logic [31:0] result_data,
    output logic [4:0] result_destination,
    output logic [AGE_WIDTH-1:0] result_age,
    output logic result_ready,
    output logic result_pending,
    output logic result_valid, // Valid final-slot instruction (for retire counting).
    output logic result_trap, // Trap, MRET or FENCE.I: all flush at writeback.
    output logic result_mret, // result_trap is an MRET (it retires).
    output logic result_fence_i, // result_trap is a FENCE or FENCE.I (it retires, refetches PC + 4).
    // Registered superset of "a valid FENCE/FENCE.I is in the final slot":
    // set when one was in the final slot or the stage before on the previous
    // cycle, cleared by a trap edge. BackendTop forms the drain stall from
    // this flop and the registered LSU busy flag.
    output logic fence_hold,
    output TrapType_ result_trap_type,
    output logic [31:0] result_pc
);
    // Width of the per-cycle retire counts.
    localparam int unsigned RETIRE_WIDTH = $clog2(ISSUE_WIDTH + 1);
    logic reset_reg;
    always_ff @(posedge clk) reset_reg <= reset;
    logic reset_active;
    assign reset_active = reset || reset_reg;

    localparam int unsigned LAST_EXECUTION_STAGE = EXECUTION_UNROLL + 1;

    DecoderPacket_ decoder_payload [LAST_EXECUTION_STAGE:0];
    IssuerPacket_ issuer_payload [LAST_EXECUTION_STAGE:0];
    logic valid_payload [LAST_EXECUTION_STAGE:0];
    logic [31:0] operand [LAST_EXECUTION_STAGE:1];
    logic [RETIRE_WIDTH-1:0] older_pipe [LAST_EXECUTION_STAGE:1]; // issue_older, carried
    logic trap_bit [LAST_EXECUTION_STAGE:1]; // result_trap condition, carried

    logic any_redirect, stage_2_flush;
    always_comb begin
        any_redirect = 1'b0;
        stage_2_flush = 1'b0;
        foreach (redirect_taken[i]) begin
            any_redirect |= redirect_taken[i];
            stage_2_flush |= redirect_taken[i] && redirect_age[i] < issuer_payload[1].input_age;
        end
    end

    assign decoder_payload[0] = decoder_packet;
    assign issuer_payload[0] = issuer_packet;
    assign valid_payload[0] = accept && !any_redirect && !recovery_flush;

    // Sole owner of validity; same kill point as IntegerLane (entry to stage 2).
    always_ff @(posedge clk) begin
        if (reset_active || trap_flush) begin
            for (int i = 1; i <= LAST_EXECUTION_STAGE; i++) valid_payload[i] <= 1'b0;
        end else if (!stall) begin
            valid_payload[1] <= valid_payload[0];
            valid_payload[2] <= valid_payload[1] && !stage_2_flush;
            for (int unsigned i = 3; i <= LAST_EXECUTION_STAGE; i++)
                valid_payload[i] <= valid_payload[i-1];
        end
    end

    // rs1 is always an RF read; an unused rs1 (immediate form, x0) reads zero.
    assign reg_address_1 = decoder_payload[0].common.rs1;
    always_ff @(posedge clk) begin
        if (!stall) begin
            operand[1] <= decoder_payload[0].common.rs1_valid ? read_data_1 : '0;
            older_pipe[1] <= issue_older;
            for (int unsigned i = 2; i <= LAST_EXECUTION_STAGE; i++) older_pipe[i] <= older_pipe[i-1];
            for (int unsigned i = 2; i <= LAST_EXECUTION_STAGE; i++) operand[i] <= operand[i-1];
            for (int unsigned i = 1; i <= LAST_EXECUTION_STAGE; i++) begin
                decoder_payload[i] <= decoder_payload[i-1];
                issuer_payload[i] <= issuer_payload[i-1];
            end
            // One carried flop for the writeback trap: trap_type != NONE, MRET
            // or FENCE/FENCE.I (no enum compares at writeback).
            trap_bit[1] <= decoder_payload[0].common.trap_type != NONE ||
                decoder_payload[0].system.operation inside {SYS_MRET, SYS_FENCE, SYS_FENCE_I};
            for (int unsigned i = 2; i <= LAST_EXECUTION_STAGE; i++) trap_bit[i] <= trap_bit[i-1];
        end
    end

    logic [RETIRE_WIDTH-1:0] carried_older;
    assign carried_older = older_pipe[LAST_EXECUTION_STAGE];
    // Final slot.
    DecoderPacket_ last;
    assign last = decoder_payload[LAST_EXECUTION_STAGE];

    // ---------------------------------------------------------------- CSRs
    // Decode raises ILLEGAL for every CSR address outside its whitelist, so
    // only implemented or read-only-zero CSRs reach this lane.
    // mstatus: only MIE (bit 3) and MPIE (bit 7) are stored. MPP (12:11) reads
    // as machine mode (2'b11) and FS (14:13) reads zero. Everything else is zero.
    // mie/mip: only MSI (bit 3), MTI (bit 7) and MEI (bit 11) exist.
    // mip is read-only to CSR instructions. MTIP and MSIP mirror the CLINT
    // levels. MEIP is set by an external pulse and cleared when taken.
    // mtvec: direct mode only (MODE, bits 1:0, reads zero).
    // mepc: bit 0 reads zero (IALIGN = 16 with C).
    // SOFTWARE CONTRACT: mtvec and mepc are not range-checked. Software must
    // only write RAM addresses (below MAX_MEMORY_ADDRESS) to them. An mtvec
    // outside RAM makes every trap fault at its own handler fetch and loop
    // forever; an mepc outside RAM faults on MRET. Out-of-range redirects
    // from branches and jumps are handled (INST_ACCESS_FAULT, see Core/Top.sv).
    // mcause: stored as written (WLRL); trap entry writes the standard codes.
    // misa: read-only constant.
    // mscratch is writable. FS is fixed Off, so FP CSRs have no storage.
    // Whitelisted read-only-zero CSRs map to ROZ_R: zero, writes discarded.
    localparam logic [31:0] MISA_VALUE = 32'h4000_0000 | // MXL = 1 (RV32)
        (32'(SUPPORT_ATOMIC != 0) << 0) | // A
        (32'(1) << 2) | // C
        (32'(SUPPORT_FLOAT != 0) << 5) | // F
        (32'(1) << 8) | // I
        (32'(SUPPORT_MUL != 0 && SUPPORT_DIV != 0) << 12); // M
    localparam int unsigned MSI = 3, MTI = 7, MEI = 11;

    logic mstatus_mie, mstatus_mpie;
    logic [2:0] mie_bits, mip_bits; // {MEI, MTI, MSI}
    logic external_pending;
    assign mip_bits = {external_pending, timer_pending, software_pending};
    logic [31:2] mtvec_base;
    logic [31:1] mepc_value;
    logic [31:0] mcause_value, mscratch_value;

    function automatic logic [31:0] spread(input logic [2:0] bits);
        logic [31:0] value;
        value = '0;
        value[MSI] = bits[0];
        value[MTI] = bits[1];
        value[MEI] = bits[2];
        return value;
    endfunction
    function automatic logic [2:0] gather(input logic [31:0] value);
        return {value[MEI], value[MTI], value[MSI]};
    endfunction

    // 64-bit counters. mcycle/mcycleh and minstret/minstreth (and their
    // read-only cycle/cycleh/instret/instreth aliases, mapped by Decode) are
    // the low and high halves.
    logic [63:0] cycle_counter, instret_counter;
    // Timing: retirements are added one cycle late. retire_q holds the last
    // edge's count; the architectural minstret is instret_counter + retire_q,
    // so the counter's own update sees registered inputs only.
    logic [RETIRE_WIDTH-1:0] retire_q;
    // Kept separate so synthesis selects after the adder: the late write value
    // then only passes a mux, instead of entering the increment's carry chain.
    (* keep = "true" *) logic [63:0] instret_increment;
    assign instret_increment = instret_counter + 64'(retire_q);

    // minstret as seen by this instruction: every older instruction retires
    // before it, including older members of its own group, which retire on
    // the same edge and are not in instret_counter yet.
    logic [63:0] instret_view;
    // Carry-select (timing): the upper bits are incremented from flops in
    // parallel with the small low add that takes the late retire_older; the
    // low carry only selects. retire_q + retire_older <= 2 * WRITERS, far below
    // 2**9, so at most one carry leaves the low part.
    localparam int unsigned VIEW_LOW = 9;
    logic [VIEW_LOW:0] view_low;
    logic [63-VIEW_LOW:0] view_high;
    // keep: stops synthesis re-merging the select into a ripple with the late
    // low carry as carry-in.
    (* keep = "true" *) logic [63-VIEW_LOW:0] view_high_plus;
    assign view_low = {1'b0, instret_counter[VIEW_LOW-1:0]} + (VIEW_LOW+1)'(retire_q) + (VIEW_LOW+1)'(carried_older);
    assign view_high = instret_counter[63:VIEW_LOW];
    assign view_high_plus = view_high + 1'b1;
    assign instret_view = {view_low[VIEW_LOW] ? view_high_plus : view_high, view_low[VIEW_LOW-1:0]};

    // minstret read (timing): a MINSTRET/MINSTRETH access holds the final slot
    // for one stall cycle, and its CSR read comes from instret_view_q, the view
    // registered on that cycle. Nothing retires on a stalled edge (retire_q
    // drains into instret_counter, older_pipe holds), so the registered view
    // equals the live one when the read is used. Keeps the view adder and
    // carry select off the RF write-data path.
    // view_wait_q is a flop (the iteration stall stays a bare flop): set as a
    // counter access enters the final slot, cleared by any stalled cycle. A
    // squashed entrant only costs a cycle.
    logic [63:0] instret_view_q;
    logic view_wait_q;
    always_ff @(posedge clk) begin
        instret_view_q <= instret_view;
        if (reset_active || trap_flush) view_wait_q <= 1'b0;
        else if (!stall) view_wait_q <= valid_payload[LAST_EXECUTION_STAGE-1] &&
            (decoder_payload[LAST_EXECUTION_STAGE-1].csr.index == MINSTRET_R ||
             decoder_payload[LAST_EXECUTION_STAGE-1].csr.index == MINSTRETH_R);
        else view_wait_q <= 1'b0;
    end

    // CSR select and write source, precomputed from the stage before the
    // final slot (static payload; the CSR execute stage is otherwise empty).
    // They follow the payload exactly: captured on the same !stall edges that
    // shift decoder_payload/operand into the final slot. csr_sel is one-hot
    // on the final slot's csr.index (all zero for a non-CSR op, whose index
    // is 'x: the if-compares leave it zero, as the old case did). CSR values
    // are still read live in the final slot, so writes and counters are
    // unaffected.
    localparam int unsigned CSR_SLOTS = 2 ** $bits(CSR_R);
    logic [CSR_SLOTS-1:0] csr_sel;
    logic [31:0] csr_source;
    always_ff @(posedge clk) begin
        if (!stall) begin
            for (int k = 0; k < CSR_SLOTS; k++)
                csr_sel[k] <= 1'b0;
            for (int k = 0; k < CSR_SLOTS; k++)
                if (decoder_payload[LAST_EXECUTION_STAGE-1].csr.index == CSR_R'(k)) csr_sel[k] <= 1'b1;
            csr_source <= decoder_payload[LAST_EXECUTION_STAGE-1].csr.use_immediate ?
                {27'd0, decoder_payload[LAST_EXECUTION_STAGE-1].common.immediate[4:0]} :
                operand[LAST_EXECUTION_STAGE-1];
        end
    end

    // One-hot AND-OR read: no index decode in the final slot.
    logic [31:0] csr_read, csr_write;
    always_comb begin
        logic [31:0] mstatus_read;
        mstatus_read = '0;
        mstatus_read[3] = mstatus_mie;
        mstatus_read[7] = mstatus_mpie;
        mstatus_read[12:11] = 2'b11;
        // FFLAGS/FRM/FCSR and ROZ read zero (FS is fixed Off and Decode traps
        // every FP CSR access), so they contribute nothing.
        csr_read = ({32{csr_sel[MSTATUS_R]}} & mstatus_read) |
            ({32{csr_sel[MTVEC_R]}} & {mtvec_base, 2'b00}) |
            ({32{csr_sel[MIP_R]}} & spread(mip_bits)) |
            ({32{csr_sel[MIE_R]}} & spread(mie_bits)) |
            ({32{csr_sel[MCYCLE_R]}} & cycle_counter[31:0]) |
            ({32{csr_sel[MCYCLEH_R]}} & cycle_counter[63:32]) |
            // Registered view (see view_wait_q): read after its one stall cycle.
            ({32{csr_sel[MINSTRET_R]}} & instret_view_q[31:0]) |
            ({32{csr_sel[MINSTRETH_R]}} & instret_view_q[63:32]) |
            ({32{csr_sel[MSCRATCH_R]}} & mscratch_value) |
            ({32{csr_sel[MEPC_R]}} & {mepc_value, 1'b0}) |
            ({32{csr_sel[MCAUSE_R]}} & mcause_value) |
            ({32{csr_sel[MISA_R]}} & MISA_VALUE) |
            ({32{csr_sel[TIME_R]}} & time_value[31:0]) |
            ({32{csr_sel[TIMEH_R]}} & time_value[63:32]);
        csr_write = 'x;
        unique case (last.csr.operation)
            CSR_RW: csr_write = csr_source;
            CSR_RS: csr_write = csr_read | csr_source;
            CSR_RC: csr_write = csr_read & ~csr_source;
            CSR_NONE: ;
        endcase
    end

    // A CSR write commits on the edge the instruction retires. Decode clears
    // write_enable for trapped packets and for CSRRS/CSRRC with rs1/uimm = 0.
    wire commit = retire_edge && retire_self;
    wire csr_commit = commit && last.csr.write_enable;
    function automatic logic writes(input CSR_R index);
        return csr_commit && csr_sel[index];
    endfunction

    // Trap entry from the skid. An interrupt is checked again against the
    // live mip/mie/mstatus.MIE (an older CSR write may have disabled it after
    // Decode tagged the instruction). If it is no longer enabled, nothing is
    // written and the instruction is refetched.
    logic [2:0] enabled;
    assign enabled = mstatus_mie ? mip_bits & mie_bits : 3'b000;
    TrapType_ interrupt_live;

    logic entry_interrupt, entry_still_enabled, take_trap, take_mret;
    logic [2:0] entry_bit;
    always_comb begin
        entry_bit = '0;
        unique case (interrupt_live)
            SOFTWARE_INTERRUPT: entry_bit = 3'b001;
            TIMER_INTERRUPT: entry_bit = 3'b010;
            EXTERNAL_INTERRUPT: entry_bit = 3'b100;
            NONE, ILLEGAL, MISALIGNED_STORE, MISALIGNED_LOAD, MISALIGNED_INST, ECALL, EBREAK,
            STORE_ACCESS_FAULT, LOAD_ACCESS_FAULT, INST_ACCESS_FAULT, BUS_FAULT: ;
        endcase
        entry_interrupt = trap_entry_type inside {SOFTWARE_INTERRUPT, TIMER_INTERRUPT, EXTERNAL_INTERRUPT};
        entry_still_enabled = |enabled;
        take_mret = trap_entry && trap_entry_mret;
        take_trap = trap_entry && !trap_entry_mret && !trap_entry_fence_i &&
            (!entry_interrupt || entry_still_enabled);
    end

    // mcause encoding. BUS_FAULT (unused: memory lanes report load/store access
    // faults) keeps custom exception code 24 (24-31 are
    // designated for custom use) until per-cause bus errors exist.
    logic [31:0] entry_cause;
    always_comb begin
        entry_cause = '0;
        unique case (entry_interrupt ? interrupt_live : trap_entry_type)
            MISALIGNED_INST: entry_cause = 32'd0;
            INST_ACCESS_FAULT: entry_cause = 32'd1;
            ILLEGAL: entry_cause = 32'd2;
            EBREAK: entry_cause = 32'd3;
            MISALIGNED_LOAD: entry_cause = 32'd4;
            LOAD_ACCESS_FAULT: entry_cause = 32'd5;
            MISALIGNED_STORE: entry_cause = 32'd6;
            STORE_ACCESS_FAULT: entry_cause = 32'd7;
            ECALL: entry_cause = 32'd11; // environment call from M-mode
            BUS_FAULT: entry_cause = 32'd24;
            SOFTWARE_INTERRUPT: entry_cause = 32'h8000_0003;
            TIMER_INTERRUPT: entry_cause = 32'h8000_0007;
            EXTERNAL_INTERRUPT: entry_cause = 32'h8000_000B;
            NONE: ;
        endcase
    end

    // Next-state values of mtvec/mepc (the CSR block below registers them).
    // Shared with the trap-target registers so a CSR write committing on the
    // trap edge (an older group member: csrw mtvec followed by a trapping
    // instruction) is already seen. A CSR write's value wins over trap entry,
    // as before.
    logic [31:2] mtvec_next;
    logic [31:1] mepc_next;
    always_comb begin
        mtvec_next = writes(MTVEC_R) ? csr_write[31:2] : mtvec_base;
        if (writes(MEPC_R)) mepc_next = csr_write[31:1];
        else if (take_trap)
            // An instruction access fault's PC is a trimmed alias of an
            // invalid address. mepc is WARL and may hold a different invalid
            // address instead: bit 31 is set (the device half is never
            // executable), so mepc never names a valid RAM PC for it.
            mepc_next = {trap_entry_pc[31] ||
                (!entry_interrupt && trap_entry_type == INST_ACCESS_FAULT), trap_entry_pc[30:1]};
        else mepc_next = mepc_value;
    end

    // Trap target, registered at the trap edge (timing): the skid cycle only
    // selects between two flops on the live interrupt re-check, so the target
    // select, the FENCE.I + 4 and the skid one-hot are off the redirect path
    // (redirect_pc feeds the BTB key and the RAM fetch-row adders).
    //   target_vector_q   MRET: mepc; FENCE.I: PC + 4; otherwise mtvec
    //   target_refetch_q  an interrupt entry: its own PC; otherwise the same
    //                     as target_vector_q (the select is then a no-op)
    // Exact at the skid: the backend is flushed at the trap edge, so nothing
    // commits a CSR in the skid cycle, and mtvec_next/mepc_next include the
    // write committing on the edge itself.
    // FENCE/FENCE.I only ever trap on this lane, so its refetch PC is this
    // lane's own final-slot PC + 4, from flops: the adder runs in parallel
    // with the trap-edge writer select instead of after it.
    logic [31:0] fence_target;
    assign fence_target = last.common.pc + 32'd4; // FENCE/FENCE.I are never compressed
    // The target registers are don't-care except on a trap edge, where
    // retire_edge is 1, so the mtvec bypass drops retire_edge (it carries the
    // global stall). MRET reads the mepc flop: MRET and a CSR write both need
    // the serial lane, so no CSR commits on an MRET edge, and take_trap is
    // false for MRET.
    logic [31:2] target_mtvec;
    assign target_mtvec = (retire_self && last.csr.write_enable && csr_sel[MTVEC_R]) ?
        csr_write[31:2] : mtvec_base;
    logic [31:0] target_vector_q, target_refetch_q;
    always_ff @(posedge clk) begin
        logic [31:0] vector;
        if (trap_edge_mret) vector = {mepc_value, 1'b0};
        else if (trap_edge_fence_i) vector = fence_target;
        else vector = {target_mtvec, 2'b00};
        target_vector_q <= vector;
        target_refetch_q <= trap_edge_interrupt ? trap_edge_pc : vector;
    end
    assign trap_target = entry_still_enabled ? target_vector_q : target_refetch_q;

    // Live request, standard priority: MEI, MSI, MTI. Trap entry uses it for
    // the entry bit and mcause.
    always_comb begin
        interrupt_live = NONE;
        if (enabled[1]) interrupt_live = TIMER_INTERRUPT;
        if (enabled[0]) interrupt_live = SOFTWARE_INTERRUPT;
        if (enabled[2]) interrupt_live = EXTERNAL_INTERRUPT;
    end

    // Registered copy to Decode: keeps the enable AND-reduce and the
    // backend-to-frontend route off Decode's serve-consumption/Queue-head path.
    // Safe one cycle stale: a request that is no longer enabled fails the
    // entry re-check (entry_still_enabled) and the instruction is refetched;
    // a newly enabled one is taken one cycle later.
    always_ff @(posedge clk) begin
        if (reset_active) interrupt_request <= NONE;
        else interrupt_request <= interrupt_live;
    end

    wire external_set = interrupt && interrupt_type == INT_EXTERNAL;

    always_ff @(posedge clk) begin
        if (reset_active) begin
            mstatus_mie <= 1'b0;
            mstatus_mpie <= 1'b0;
            mie_bits <= '0;
            external_pending <= 1'b0;
            // mtvec/mepc/mcause/mscratch are unspecified at reset (priv spec).
        end else begin
            // A new external pulse wins over the clear on entry. MTIP/MSIP
            // are levels and are not touched by trap entry.
            external_pending <= (external_pending && !(take_trap && entry_bit[2])) || external_set;
            mepc_value <= mepc_next; // trap entry or a CSR write (mepc_next)
            mtvec_base <= mtvec_next;
            if (take_trap) begin
                mcause_value <= entry_cause;
                mstatus_mpie <= mstatus_mie;
                mstatus_mie <= 1'b0;
            end else if (take_mret) begin
                mstatus_mie <= mstatus_mpie;
                mstatus_mpie <= 1'b1;
            end else if (writes(MSTATUS_R)) begin
                mstatus_mie <= csr_write[3];
                mstatus_mpie <= csr_write[7];
            end
            if (writes(MIE_R)) mie_bits <= gather(csr_write);
            if (writes(MCAUSE_R)) mcause_value <= csr_write;
            if (writes(MSCRATCH_R)) mscratch_value <= csr_write;
        end
    end

    // Counters (RISC-V Zicntr/privileged spec, RV32):
    // - mcycle counts every clock cycle (mcountinhibit is not implemented and
    //   reads zero, so counting is never inhibited).
    // - minstret counts retired instructions. A trapping instruction (ECALL,
    //   EBREAK, faults, interrupt-tagged) does not retire; instructions killed
    //   by an older trap or a redirect never reach retirement. MRET and
    //   FENCE.I retire.
    // - A CSR write takes effect after the writing instruction completes: the
    //   written half replaces the counter's value, the other half is kept.
    //   For minstret, writing either half suppresses the writing
    //   instruction's own increment: the next instruction reads exactly the
    //   written value (riscv-tests instret_overflow). Older members of the
    //   group count before the write lands; younger members count after it.
    //   For mcycle the write replaces that cycle's increment.
    logic [63:0] instret_base;
    logic [RETIRE_WIDTH-1:0] retire_after;
    always_comb begin
        // Older retirements, then the write (self not counted), then the
        // younger survivors.
        instret_base = instret_view;
        if (writes(MINSTRET_R)) instret_base[31:0] = csr_write;
        if (writes(MINSTRETH_R)) instret_base[63:32] = csr_write;
        retire_after = retire_count - carried_older - RETIRE_WIDTH'(1);
    end
    always_ff @(posedge clk) begin
        if (reset_active) begin
            cycle_counter <= '0;
            instret_counter <= '0;
            retire_q <= '0;
        end else begin
            if (writes(MCYCLE_R)) cycle_counter[31:0] <= csr_write;
            else if (writes(MCYCLEH_R)) cycle_counter[63:32] <= csr_write;
            else cycle_counter <= cycle_counter + 64'd1;
            if (writes(MINSTRET_R) || writes(MINSTRETH_R)) begin
                // The written value (pending older retirements are in the view),
                // then the younger survivors one cycle late.
                instret_counter <= instret_base;
                retire_q <= retire_after;
            end else begin
                instret_counter <= instret_increment;
                retire_q <= retire_edge ? retire_count : '0;
            end
        end
    end

    assign iteration_stall_out = view_wait_q;
    assign result_pending = 1'b0;
    assign result_valid = valid_payload[LAST_EXECUTION_STAGE];
    assign result_destination = last.common.rd;
    assign result_age = issuer_payload[LAST_EXECUTION_STAGE].input_age;
    assign result_data = csr_read;
    // read_enable is legality-qualified (trapped packets never write rd).
    assign result_ready = valid_payload[LAST_EXECUTION_STAGE] && last.csr.read_enable && last.common.rd_valid;
    // system.operation is legality-qualified, so a trapped packet is never MRET.
    assign result_mret = valid_payload[LAST_EXECUTION_STAGE] && last.system.operation == SYS_MRET;
    // fence_hold: a FENCE reaches the final slot only from the final slot or
    // the stage before, so (either of those last cycle, and no trap edge
    // since) covers every cycle a FENCE sits in the final slot. It may also
    // hold one cycle while the FENCE is still a stage early (accepted extra
    // stall cycle). No serial trap can sit behind a FENCE (Decode waits for
    // recovery after one), so the superset never blocks another serial trap.
    always_ff @(posedge clk) begin
        if (reset_active || trap_flush) fence_hold <= 1'b0;
        else fence_hold <=
            (valid_payload[LAST_EXECUTION_STAGE] &&
             last.system.operation inside {SYS_FENCE, SYS_FENCE_I}) ||
            (valid_payload[LAST_EXECUTION_STAGE-1] &&
             decoder_payload[LAST_EXECUTION_STAGE-1].system.operation inside {SYS_FENCE, SYS_FENCE_I});
    end
    assign result_fence_i = valid_payload[LAST_EXECUTION_STAGE] &&
        last.system.operation inside {SYS_FENCE, SYS_FENCE_I};
    assign result_trap = valid_payload[LAST_EXECUTION_STAGE] && trap_bit[LAST_EXECUTION_STAGE];
    assign result_trap_type = last.common.trap_type;
    assign result_pc = last.common.pc;
endmodule
