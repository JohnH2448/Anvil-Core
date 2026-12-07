// ExternalMemory: optional main-memory model for SystemTop's external bus
// (cached mode). Not instantiated by the core: the sim harnesses use it, and
// an FPGA design may too (inferred BRAM). MAX_MEMORY_ADDRESS + 1 bytes,
// loaded from HEX_FILE; addresses wrap (no range check). Always ready,
// response the cycle after acceptance, writes answered.
module ExternalMemory
    import Parameters::*;
#(
    parameter string HEX_FILE = ""
) (
    input logic clk,
    input logic reset,
    input logic req_valid,
    output logic req_ready,
    input logic req_write,
    input logic [31:0] req_address,
    input logic [31:0] req_wdata,
    input logic [3:0] req_mask,
    output logic resp_valid,
    output logic [31:0] resp_data
);
    localparam int unsigned WORDS = (MAX_MEMORY_ADDRESS + 1) / 4;
    localparam int unsigned ROW_W = $clog2(WORDS);

    (* ram_style = "block" *) logic [31:0] memory [WORDS];
    initial begin
        for (int unsigned i = 0; i < WORDS; i++) memory[i] = '0;
        if (HEX_FILE != "") $readmemh(HEX_FILE, memory, 0, WORDS - 1);
    end

    wire [ROW_W-1:0] row = req_address[2 +: ROW_W];
    logic [31:0] read_q;
    always_ff @(posedge clk) begin
        if (req_valid) begin
            read_q <= memory[row];
            if (req_write)
                for (int i = 0; i < 4; i++)
                    if (req_mask[i]) memory[row][8*i +: 8] <= req_wdata[8*i +: 8];
        end
    end

    always_ff @(posedge clk) begin
        if (reset) resp_valid <= 1'b0;
        else resp_valid <= req_valid;
    end
    assign req_ready = 1'b1;
    assign resp_data = read_q;
endmodule
