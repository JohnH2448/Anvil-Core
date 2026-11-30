// System top: CoreTop plus the data-side peripherals.
//   [0, MAX_MEMORY_ADDRESS]  RAM
//   0x8000_0000              CLINT (address[31] = 1, address[8] = 0)
//   0x8000_0100              UART  (address[31] = 1, address[8] = 1)
// Instructions and data share the RAM. Each RAM bank is dual-ported (fetch on
// one port, data on the other), so they never conflict. Execution starts at
// RESET_VECTOR = 0, which is word 0 of HEX_FILE.
//
// Interrupts: the CLINT's timer and software levels drive mip.MTIP/mip.MSIP
// directly (spec level semantics: software clears them at the CLINT by
// writing mtimecmp or msip). No device drives the external interrupt yet
// (tied off below).
//
// Reset: the external reset is stretched by a small FSM into a registered
// internal reset, held while reset is high and for RESET_CYCLES clocks after
// it falls. Every block below uses the internal reset. Assert the external
// reset at power-up: the FSM itself has no power-on init (FPGA agnostic).
module SystemTop
    import Parameters::*;
    import DerivedParameters::*;
    import Enumerations::*;
#(
    parameter HEX_FILE = "Core/Frontend/Fetch/program.hex" // Word 0 = address 0.
)(
    input logic clk, reset,
    output logic uart_tx,
    input logic uart_rx // Idles high.
);
    // Reset stretch: internal reset for RESET_CYCLES clocks after reset falls.
    localparam int unsigned RESET_CYCLES = 5;
    logic [2:0] reset_count;
    logic system_reset;
    always_ff @(posedge clk) begin
        if (reset) reset_count <= '0;
        else if (reset_count != 3'(RESET_CYCLES)) reset_count <= reset_count + 1'b1;
        system_reset <= reset || reset_count != 3'(RESET_CYCLES);
    end

    logic request_valid, request_write, request_direct, request_ready, request_store;
    logic [31:0] request_address, request_data, request_write_address;
    logic [3:0] request_mask;
    logic [1:0] request_size;
    logic response_valid, response_ready;
    logic [31:0] response_data;

    logic interrupt, timer_pending, software_pending;
    InterruptType_ interrupt_type;
    logic [63:0] mtime;

    logic fetch_request, fetch_valid, ram_fetch_enable;
    logic [31:0] fetch_address, ram_fetch_address;
    logic [FETCH_WORDS*32-1:0] fetch_data, ram_fetch_data;

    CoreTop core (
        .clk, .reset(system_reset),
        .fetch_request, .fetch_address, .fetch_data, .fetch_valid, .interrupt, .interrupt_type, .time_value(mtime),
        .timer_pending, .software_pending,
        .request_valid, .request_write, .request_direct, .request_store, .request_write_address,
        .request_address, .request_data,
        .request_mask, .request_size, .request_ready, .response_valid,
        .response_data, .response_ready
    );

    // The request bus (write, address, data, mask) fans out to every target
    // unchanged; the Crossbar supplies only the per-target enables (devices
    // gated off for direct sends) and the response select.
    logic clint_enable, uart_enable, ram_data_enable, ram_data_store;
    logic [31:0] clint_rdata, uart_rdata, ram_data_rdata;

    Crossbar crossbar (
        .clk, .reset(system_reset),
        .request_valid, .request_direct, .request_address, .request_ready, .response_valid,
        .request_store, .request_write_address,
        .response_data, .response_ready,
        .fetch_request, .fetch_address, .fetch_data, .fetch_valid,
        .clint_enable, .clint_rdata,
        .uart_enable, .uart_rdata,
        .ram_data_enable, .ram_data_store, .ram_data_rdata,
        .ram_fetch_enable, .ram_fetch_address, .ram_fetch_data
    );

    CLINT clint (
        .clk, .reset(system_reset),
        .enable(clint_enable), .write(request_write), .address(request_address),
        .wdata(request_data), .mask(request_mask), .rdata(clint_rdata),
        .mtime, .timer_pending, .software_pending
    );

    UART uart (
        .clk, .reset(system_reset),
        .enable(uart_enable), .write(request_write), .address(request_address),
        .wdata(request_data), .mask(request_mask), .rdata(uart_rdata),
        .tx(uart_tx), .rx(uart_rx)
    );

    RAM #(.HEX_FILE(HEX_FILE)) ram (
        .clk,
        .data_enable(ram_data_enable), .data_address(request_address),
        .data_store(ram_data_store), .data_write_address(request_write_address),
        .data_wdata(request_data), .data_mask(request_mask), .data_rdata(ram_data_rdata),
        .fetch_enable(ram_fetch_enable), .fetch_address(ram_fetch_address), .fetch_data(ram_fetch_data)
    );

    // External interrupt: no source yet. A future device (e.g. a UART IRQ)
    // drives interrupt here, as one INT_EXTERNAL pulse per request.
    assign interrupt = 1'b0;
    assign interrupt_type = INT_EXTERNAL;
endmodule
