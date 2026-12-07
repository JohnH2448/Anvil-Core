// Integer register file: 31 x 32-bit, WRITE_PORTS write ports, READ_PORTS
// asynchronous read ports.
//
// Built for distributed (LUT) RAM instead of flops plus 32:1 read muxes. A LUT
// RAM has one write port, so each write port owns a bank. The banks are
// XOR-coded (LaForest et al., "Multi-Ported Memories for FPGAs via XOR",
// FPGA 2012): a register's value is the XOR of its entries in every bank,
//
//     value(r) = bank_0[r] ^ bank_1[r] ^ ... ^ bank_{N-1}[r]
//
// and write port w stores its data XOR the other banks' entries at its own
// address, so after the edge the XOR of all banks equals the written data:
//
//     bank_w[a] <= data ^ (XOR of bank_v[a], v != w)
//
// Read path (timing): index -> LUT-RAM read of every bank -> XOR (one LUT per
// bit for two banks) -> operand mux. There is no live-value table lookup and
// no bank-select fanout. Synthesis replicates each bank per read port (one
// write, many asynchronous reads), which LUT RAM supports directly; each bank
// also carries one extra read replica per other write port, read at that
// port's write address.
//
// Invariant: XOR over the banks of r equals r's architectural value. A write
// changes only its own bank's entry, to exactly the value that makes the XOR
// equal the data; unwritten registers keep every entry. Writes to different
// registers on one edge are independent: each port reads the other banks at
// its own address, and those entries do not change on that edge. Holds from
// any initial bank contents (registers other than x0 are unspecified at reset).
//
// Requirements on the writer:
// - At most one port writes a given register per edge. Two ports writing the
//   same register would store d0 ^ d1 ^ old. Backend writeback guarantees it:
//   the WAW rule drops every older writer's write_en, not just its data, so
//   only the youngest surviving writer of an rd writes.
// - x0 is never written: write_en requires rd_valid, which Decode clears for
//   integer x0 (RegisterSlice rd_written). No compare here (it would sit in
//   the write-enable cone); an x0 write would be harmless anyway, since x0 is
//   never read from the RF. Its entries are never defined, so
//   x0 does not read zero here: every consumer zeroes an x0 operand itself
//   (rs*_valid is false for x0, and each lane's operand mux forces zero from
//   that registered flag), which keeps a zero-compare and its 32-bit fanout
//   off the read path.
module IntegerFile
    import Parameters::*;
    import DerivedParameters::*;
#(
    parameter unsigned READ_PORTS = 2,
    parameter unsigned WRITE_PORTS = 1
)(
    // Standard Inputs
    input logic clk,

    // Read Signals
    input logic [4:0] read_addr [READ_PORTS-1:0],
    output logic [31:0] read_data [READ_PORTS-1:0],

    // Write Signals
    input logic [4:0] write_addr [WRITE_PORTS-1:0],
    input logic [31:0] write_data [WRITE_PORTS-1:0],
    input logic write_en [WRITE_PORTS-1:0]
);
    // bank_data[w][r]: bank w at read port r's address.
    // cross_data[w][p]: bank w at write port p's address (p != w; unused for p == w).
    logic [31:0] bank_data [WRITE_PORTS][READ_PORTS];
    logic [31:0] cross_data [WRITE_PORTS][WRITE_PORTS];
    logic [31:0] stored_data [WRITE_PORTS];

    // Write data: the port's data XOR every other bank at its write address.
    always_comb begin
        for (int unsigned w = 0; w < WRITE_PORTS; w++) begin
            stored_data[w] = write_data[w];
            for (int unsigned v = 0; v < WRITE_PORTS; v++)
                if (v != w) stored_data[w] ^= cross_data[v][w];
        end
    end

    for (genvar w = 0; w < WRITE_PORTS; w++) begin : banks
        (* ram_style = "distributed" *) logic [31:0] bank [32];
        always_ff @(posedge clk)
            if (write_en[w]) bank[write_addr[w]] <= stored_data[w];
        for (genvar r = 0; r < READ_PORTS; r++) begin : reads
            assign bank_data[w][r] = bank[read_addr[r]];
        end
        for (genvar p = 0; p < WRITE_PORTS; p++) begin : cross_reads
            if (p != w) begin : other_port
                assign cross_data[w][p] = bank[write_addr[p]];
            end else begin : own_port
                assign cross_data[w][p] = '0;
            end
        end
    end

    // Read: XOR of every bank.
    always_comb begin
        for (int unsigned r = 0; r < READ_PORTS; r++) begin
            read_data[r] = '0;
            for (int unsigned w = 0; w < WRITE_PORTS; w++)
                read_data[r] ^= bank_data[w][r];
        end
    end
endmodule
