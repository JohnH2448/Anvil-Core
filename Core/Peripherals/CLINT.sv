// Small CLINT (core-local interruptor) for one hart. Register semantics follow
// the RISC-V ACLINT MTIMER/MSWI devices; the offsets are compacted to fit the
// device window below the UART:
//   0x00  msip         bit 0 = machine software interrupt pending (R/W)
//   0x08  mtimecmp     low 32 bits  (R/W)
//   0x0C  mtimecmph    high 32 bits (R/W)
//   0x10  mtime        low 32 bits  (R/W)
//   0x14  mtimeh       high 32 bits (R/W)
// Other offsets read zero and ignore writes. Writes honor the byte mask. Only
// address[4:2] is decoded, so the registers alias across the CLINT region.
//
// mtime counts every clock (the timebase is the core clock). The timer is
// pending while mtime >= mtimecmp. mtimecmp resets to all ones, so the timer
// cannot fire until software programs it (the spec leaves the reset value
// unspecified). msip resets to zero.
//
// Bus interface: every bus input is registered unconditionally on arrival, and
// a write takes effect from those registers one cycle later. The read data is
// broadcast unconditionally from the registered offset, so it is valid in the
// cycle after the access (the Crossbar selects it then). Only the registered
// enable qualifies writes.
module CLINT
    import Parameters::*;
    import DerivedParameters::*;
(
    input logic clk, reset,

    input logic enable, write,
    input logic [31:0] address, wdata,
    input logic [3:0] mask,
    output logic [31:0] rdata,

    output logic [63:0] mtime,
    output logic timer_pending, // Registered mtime >= mtimecmp.
    output logic software_pending // msip
);
    logic [63:0] mtimecmp;
    logic msip;

    function automatic logic [31:0] merge(input logic [31:0] old, input logic [31:0] value,
                                          input logic [3:0] byte_mask);
        logic [31:0] result;
        for (int b = 0; b < 4; b++)
            result[8*b +: 8] = byte_mask[b] ? value[8*b +: 8] : old[8*b +: 8];
        return result;
    endfunction

    // Registered bus inputs (no reset: the core holds the bus idle in reset,
    // and the state below resets with priority over writes).
    logic bus_enable, bus_write;
    logic [2:0] bus_offset;
    logic [31:0] bus_wdata;
    logic [3:0] bus_mask;
    always_ff @(posedge clk) begin
        bus_enable <= enable;
        bus_write <= write;
        bus_offset <= address[4:2];
        bus_wdata <= wdata;
        bus_mask <= mask;
    end
    wire store = bus_enable && bus_write;

    always_comb begin
        unique case (bus_offset)
            3'd0: rdata = {31'd0, msip};
            3'd2: rdata = mtimecmp[31:0];
            3'd3: rdata = mtimecmp[63:32];
            3'd4: rdata = mtime[31:0];
            3'd5: rdata = mtime[63:32];
            3'd1, 3'd6, 3'd7: rdata = '0;
        endcase
    end

    always_ff @(posedge clk) begin
        if (reset) begin
            msip <= 1'b0;
            mtimecmp <= '1;
            mtime <= '0;
            timer_pending <= 1'b0;
        end else begin
            // A write to one half of mtime replaces that half for this cycle.
            if (store && bus_offset == 3'd4) mtime[31:0] <= merge(mtime[31:0], bus_wdata, bus_mask);
            else if (store && bus_offset == 3'd5) mtime[63:32] <= merge(mtime[63:32], bus_wdata, bus_mask);
            else mtime <= mtime + 64'd1;
            if (store && bus_offset == 3'd0 && bus_mask[0]) msip <= bus_wdata[0];
            if (store && bus_offset == 3'd2) mtimecmp[31:0] <= merge(mtimecmp[31:0], bus_wdata, bus_mask);
            if (store && bus_offset == 3'd3) mtimecmp[63:32] <= merge(mtimecmp[63:32], bus_wdata, bus_mask);
            // Registered so the 64-bit compare is not on the interrupt path.
            timer_pending <= mtime >= mtimecmp;
        end
    end
    assign software_pending = msip;
endmodule
