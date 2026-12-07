// Board top for the Colorlight i9+ (XC7A50T-FGG484, 25 MHz oscillator on K4).
// Vendor-specific by design: lives outside Core/, which stays FPGA agnostic.
// SystemTop is instantiated unchanged.
//
// Ports: the oscillator plus the UART pins.
// Clock: an MMCM turns 25 MHz into a 100 MHz core clock
//   (VCO = 25 MHz x 40 = 1000 MHz, inside the 600-1200 MHz range of every
//   7-series speed grade; 1000 MHz / 10 = 100 MHz).
// Reset: held until the MMCM locks; SystemTop's reset FSM then stretches it
// by 5 core cycles (no external reset pin). The synchronizer starts from the
// FPGA's configuration-time init, so reset is asserted from configuration.
module ArtixTop (
    input wire clk_25, // oscillator, pin K4
    input wire uart_rx, // idles high
    output wire uart_tx
);
    // ------------------------------------------------------------ clock
    wire clk_fb, clk_100_raw, locked, clk;
    MMCME2_BASE #(
        .CLKIN1_PERIOD(40.000), // 25 MHz
        .DIVCLK_DIVIDE(1),
        .CLKFBOUT_MULT_F(40.000), // VCO 1000 MHz
        .CLKOUT0_DIVIDE_F(10.000) // 100 MHz
    ) mmcm (
        .CLKIN1(clk_25),
        .CLKFBIN(clk_fb), .CLKFBOUT(clk_fb), // internal feedback: no phase
                                             // alignment needed to the pin
        .CLKOUT0(clk_100_raw),
        .LOCKED(locked),
        .RST(1'b0), .PWRDWN(1'b0),
        .CLKFBOUTB(), .CLKOUT0B(), .CLKOUT1(), .CLKOUT1B(), .CLKOUT2(),
        .CLKOUT2B(), .CLKOUT3(), .CLKOUT3B(), .CLKOUT4(), .CLKOUT5(), .CLKOUT6()
    );
    BUFG clock_buffer (.I(clk_100_raw), .O(clk));

    // ------------------------------------------------------------ reset
    // LOCKED is asynchronous to clk: synchronize it before use.
    logic [1:0] locked_sync = '0;
    always_ff @(posedge clk) locked_sync <= {locked_sync[0], locked};

    wire reset = !locked_sync[1];

    SystemTop system (
        .clk, .reset,
        .uart_tx, .uart_rx,
        // Bare BRAM mode: external memory bus unused.
        .mem_req_valid(), .mem_req_ready(1'b0), .mem_req_write(), .mem_req_address(),
        .mem_req_wdata(), .mem_req_mask(), .mem_resp_valid(1'b0), .mem_resp_data('0)
    );
endmodule
