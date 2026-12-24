// Branch target buffer (instantiated by Queue when ENABLE_BTB = 1).
//
// Keyed by fetch-window start address (windows start at any halfword after a
// redirect). A hit means "the window at this address ends in a taken branch;
// fetch target next". The lookup runs from the registered prefetch_pc (the
// window whose data is arriving), so it is a flop -> compare -> select into
// the next request, parallel to the existing prefetch inputs.
//
// The BTB is only a fetch-steering hint: Queue verifies every window in the
// staging stage against the real prediction and corrects a mismatch. Each
// entry also records which slot was taken (and whether slot 0 was a leading
// partial): with a full-address key, the same slot is the same instruction,
// so a matching slot means a matching direct target without an address
// compare. Entries are written at commit, once the target is known:
//   taken direct branch/jump      write (key, target)
//   taken return (RAS-predicted)  write (key, return kind, no target)
//   hit but not taken             invalidate
// A return-kind hit steers fetch to the RAS top: the BTB marks where a
// return is, the RAS supplies its target. Other JALRs are never written.
// clear (FENCE/FENCE.I retire) drops every entry: slot verification trusts the
// stored target, so code changed in place must not keep a stale one.
module BTB
    import Parameters::*;
    import DerivedParameters::*;
#(
    parameter int unsigned SLOT_W = $clog2(FETCH_WORDS*2)
)(
    input logic clk,
    input logic reset,

    // Lookup
    input fetch_pc_t lookup_pc [2], // independent ports
    output logic hit [2],
    output fetch_pc_t target [2],
    output logic hit_return [2], // the entry is a return: target comes from the RAS
    output logic [SLOT_W-1:0] slot [2], // the entry's taken slot
    output logic partial [2],           // slot 0 was a leading partial when learned

    // Update at commit
    input logic write,
    input logic invalidate,
    input fetch_pc_t update_pc,
    input fetch_pc_t update_target,
    input logic update_return,
    input logic [SLOT_W-1:0] update_slot,
    input logic update_partial,
    input logic clear
);
    if (BTB_ENTRIES < 2 || (BTB_ENTRIES & (BTB_ENTRIES - 1)) != 0) begin : bad_btb_entries
        $fatal(1, "BTB: BTB_ENTRIES (%0d) must be a power of two >= 2", BTB_ENTRIES);
    end
    localparam int unsigned IDX_W = $clog2(BTB_ENTRIES);

    // Valid bits are LUT RAM like the rest of the entry, not flops behind an
    // ENTRIES:1 select: reset and clear walk through them, one a cycle, and no
    // lookup hits until the walk is done.
    (* ram_style = "distributed" *) logic valid [BTB_ENTRIES];
    logic sweeping;
    logic [IDX_W-1:0] sweep_index;
    // Key = the PC bits above the index (the index bits match by construction,
    // bit 0 is always 0), so the hit compare is TAG_W bits wide.
    localparam int unsigned TAG_LO = IDX_W + 1;
    localparam int unsigned TAG_W = FETCH_PC_WIDTH > TAG_LO ? FETCH_PC_WIDTH - TAG_LO : 1;
    function automatic logic [TAG_W-1:0] tag_of(input fetch_pc_t pc);
        return FETCH_PC_WIDTH > TAG_LO ? TAG_W'(32'(pc) >> TAG_LO) : '0;
    endfunction
    logic [TAG_W-1:0] key [BTB_ENTRIES];
    fetch_pc_t destination [BTB_ENTRIES];
    logic is_return [BTB_ENTRIES];
    logic [SLOT_W-1:0] taken_slot [BTB_ENTRIES];
    logic taken_partial [BTB_ENTRIES];

    // Halfword-granular index (bit 0 of a fetch PC is always 0).
    function automatic logic [IDX_W-1:0] index_of(input fetch_pc_t pc);
        return IDX_W'(32'(pc) >> 1);
    endfunction

    // Full-key compare: no aliasing, so a hit is wrong only when the path into
    // the window changed its contents' meaning (verification catches that).
    for (genvar p = 0; p < 2; p++) begin : lookup_port
        logic [IDX_W-1:0] lookup_index;
        assign lookup_index = index_of(lookup_pc[p]);
        assign hit[p] = !sweeping && valid[lookup_index] && key[lookup_index] == tag_of(lookup_pc[p]);
        assign target[p] = destination[lookup_index];
        assign hit_return[p] = is_return[lookup_index];
        assign slot[p] = taken_slot[lookup_index];
        assign partial[p] = taken_partial[lookup_index];
    end

    logic [IDX_W-1:0] update_index;
    assign update_index = index_of(update_pc);
    // Entry data (LUTRAM): no reset term on its write enable.
    always_ff @(posedge clk) begin
        if (write) begin
            key[update_index] <= tag_of(update_pc);
            destination[update_index] <= update_target;
            is_return[update_index] <= update_return;
            taken_slot[update_index] <= update_slot;
            taken_partial[update_index] <= update_partial;
        end
    end
    // An invalidate needs no key compare: the window hit this entry when it was
    // fetched, and dropping one replaced since only costs a hint.
    wire valid_write = sweeping || write || invalidate;
    wire [IDX_W-1:0] valid_index = sweeping ? sweep_index : update_index;
    always_ff @(posedge clk) begin
        if (valid_write) valid[valid_index] <= write && !sweeping;
        if (reset || clear) begin
            sweeping <= 1'b1;
            sweep_index <= '0;
        end else if (sweeping) begin
            sweep_index <= sweep_index + 1'b1;
            sweeping <= sweep_index != '1;
        end
    end
endmodule
