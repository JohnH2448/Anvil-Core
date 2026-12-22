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
// writing mtimecmp or msip). The UART's RX_READY level drives the external
// interrupt (mip.MEIP, one register stage; software clears it by reading
// RX_DATA).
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
    input logic uart_rx, // Idles high.

    // External memory bus (cached configuration only; ENABLE_CACHES = 0 leaves
    // it idle: mem_req_valid = 0, inputs ignored). Single 32-bit
    // words, in-order responses, writes answered too. ENABLE_PIPELINED_BUS: up to
    // MEMORY_OUTSTANDING requests may be accepted before their responses (a memory
    // that takes one at a time holds mem_req_ready low); otherwise one at a time. Nothing is
    // instantiated behind it: the integrator attaches memory (off-chip, or
    // inferred BRAM). Addresses are not
    // range checked here; the AGU's MAX_MEMORY_ADDRESS fault is the only check.
    output logic mem_req_valid,
    input logic mem_req_ready,
    output logic mem_req_write,
    output logic [31:0] mem_req_address,
    output logic [31:0] mem_req_wdata,
    output logic [3:0] mem_req_mask,
    input logic mem_resp_valid,
    input logic [31:0] mem_resp_data
);
    // Two memory modes (Parameters::ENABLE_CACHES):
    //   0  bare BRAM: RAM (size MAX_MEMORY_ADDRESS, loaded from HEX_FILE) +
    //      Crossbar, as before caches. The mem_* bus is idle.
    //   1  cached: an I$, a D$ and their crossbar (streaming versions by
    //      parameter); all memory is behind the mem_*
    //      bus. No RAM is instantiated and HEX_FILE is unused. Both configurations expose the
    // device request view (device_*) that CLINT/UART and the sim harnesses use.

    // Reset stretch: internal reset for RESET_CYCLES clocks after reset falls.
    localparam int unsigned RESET_CYCLES = 5;
    logic [2:0] reset_count;
    logic system_reset;
    always_ff @(posedge clk) begin
        if (reset) reset_count <= '0;
        else if (reset_count != 3'(RESET_CYCLES)) reset_count <= reset_count + 1'b1;
        system_reset <= reset || reset_count != 3'(RESET_CYCLES);
    end

    logic request_valid, request_write, request_direct, request_ready, request_store, store_ready, direct_hit;
    logic [31:0] request_address, request_data, request_write_address, request_direct_address;
    logic response_miss;
    logic [3:0] request_mask;
    logic [1:0] request_size;
    logic response_valid, response_ready;
    logic [31:0] response_data;

    logic interrupt, timer_pending, software_pending, uart_rx_irq;
    InterruptType_ interrupt_type;
    logic [63:0] mtime;

    logic fetch_request, fetch_valid, ram_fetch_enable, fetch_replay;
    logic [31:0] fetch_replay_pc;
    logic [31:0] fetch_address, ram_fetch_address;
    logic [31:0] fetch_row_next;
    logic [FETCH_WORDS*2-1:0][1:0] fetch_predecode;
    logic [FETCH_WORDS*32-1:0] fetch_data, ram_fetch_data;

    CoreTop core (
        .clk, .reset(system_reset),
        .fetch_request, .fetch_address, .fetch_row_next, .fetch_predecode, .fetch_data, .fetch_valid, .fetch_replay, .fetch_replay_pc, .interrupt, .interrupt_type, .time_value(mtime),
        .timer_pending, .software_pending,
        .request_valid, .request_write, .request_direct, .request_store, .request_write_address,
        .request_direct_address, .response_miss, .request_address, .request_data,
        .request_mask, .request_size, .request_ready, .store_ready, .direct_hit, .response_valid,
        .response_data, .response_ready, .memory_busy, .fence_i
    );

    logic memory_busy, fence_i;
    logic clint_enable, uart_enable, device_write;
    logic [31:0] clint_rdata, uart_rdata, device_address, device_wdata;
    logic [3:0] device_mask;

    if (!ENABLE_CACHES) begin : uncached
        assign store_ready = 1'b1;
        assign direct_hit = 1'b0; // unused
        assign fetch_predecode = '0; // unused
        // The request bus fans out to every target unchanged; the Crossbar
        // supplies only the per-target enables (devices gated off for direct
        // sends) and the response select.
        logic ram_data_enable, ram_data_store;
        logic [31:0] ram_data_rdata;
        assign memory_busy = 1'b0;
        assign response_miss = 1'b0;
        assign fetch_replay = 1'b0;
        assign fetch_replay_pc = 'x;
        assign mem_req_valid = 1'b0;
        assign mem_req_write = 'x;
        assign mem_req_address = 'x;
        assign mem_req_wdata = 'x;
        assign mem_req_mask = 'x;
        assign device_write = request_write;
        assign device_address = request_address;
        assign device_wdata = request_data;
        assign device_mask = request_mask;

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

        RAM #(.HEX_FILE(HEX_FILE)) ram (
            .clk,
            .data_enable(ram_data_enable), .data_address(request_address),
            .data_store(ram_data_store), .data_write_address(request_write_address),
            .data_wdata(request_data), .data_mask(request_mask), .data_rdata(ram_data_rdata),
            .fetch_enable(ram_fetch_enable), .fetch_address(ram_fetch_address), .fetch_data(ram_fetch_data)
        );
    end else begin : cached
        logic i_req_valid, i_req_ready, i_resp_valid;
        logic [31:0] i_req_address, i_resp_data;
        logic d_req_valid, d_req_ready, d_req_write, d_resp_valid;
        logic [31:0] d_req_address, d_req_wdata, d_resp_data;
        logic [3:0] d_req_mask;

        if (ENABLE_STREAM_ICACHE) begin : stream_icache
            ICacheStream icache (
                .clk, .reset(system_reset),
                .fetch_enable(fetch_request), .fetch_address, .fetch_row_next, .fetch_predecode, .fetch_data, .fetch_valid,
                .replay(fetch_replay), .replay_pc(fetch_replay_pc),
                .flush(fence_i),
                .ext_req_valid(i_req_valid), .ext_req_ready(i_req_ready), .ext_req_address(i_req_address),
                .ext_resp_valid(i_resp_valid), .ext_resp_data(i_resp_data)
            );
        end else begin : simple_icache
            assign fetch_predecode = '0; // unused
            ICache icache (
                .clk, .reset(system_reset),
                .fetch_enable(fetch_request), .fetch_address, .fetch_data, .fetch_valid,
                .replay(fetch_replay), .replay_pc(fetch_replay_pc),
                .flush(fence_i),
                .ext_req_valid(i_req_valid), .ext_req_ready(i_req_ready), .ext_req_address(i_req_address),
                .ext_resp_valid(i_resp_valid), .ext_resp_data(i_resp_data)
            );
        end

        if (ENABLE_STREAM_DCACHE) begin : stream_dcache
            DCacheStream dcache (
                .clk, .reset(system_reset),
                .request_valid, .request_write, .request_direct, .request_address,
                .request_queue_address(request_write_address), .request_direct_address,
                .request_wdata(request_data),
                .request_mask, .request_ready, .store_valid(request_store), .store_ready, .direct_hit, .response_valid, .response_miss, .response_data,
                .memory_busy,
                .ext_req_valid(d_req_valid), .ext_req_ready(d_req_ready), .ext_req_write(d_req_write),
                .ext_req_address(d_req_address), .ext_req_wdata(d_req_wdata), .ext_req_mask(d_req_mask),
                .ext_resp_valid(d_resp_valid), .ext_resp_data(d_resp_data)
            );
        end else begin : simple_dcache
            assign store_ready = 1'b0; // unused
            assign direct_hit = 1'b0; // unused
            DCache dcache (
                .clk, .reset(system_reset),
                .request_valid, .request_write, .request_direct, .request_address,
                .request_queue_address(request_write_address), .request_direct_address,
                .request_wdata(request_data),
                .request_mask, .request_ready, .response_valid, .response_miss, .response_data,
                .memory_busy,
                .ext_req_valid(d_req_valid), .ext_req_ready(d_req_ready), .ext_req_write(d_req_write),
                .ext_req_address(d_req_address), .ext_req_wdata(d_req_wdata), .ext_req_mask(d_req_mask),
                .ext_resp_valid(d_resp_valid), .ext_resp_data(d_resp_data)
            );
        end

        if (ENABLE_PIPELINED_BUS) begin : pipelined_bus
            PipelinedCrossbar crossbar (
                .clk, .reset(system_reset),
                .i_req_valid, .i_req_ready, .i_req_address, .i_resp_valid, .i_resp_data,
                .d_req_valid, .d_req_ready, .d_req_write, .d_req_address, .d_req_wdata, .d_req_mask,
                .d_resp_valid, .d_resp_data,
                .device_write, .device_address, .device_wdata, .device_mask,
                .clint_enable, .clint_rdata, .uart_enable, .uart_rdata,
                .mem_req_valid, .mem_req_ready, .mem_req_write, .mem_req_address, .mem_req_wdata,
                .mem_req_mask, .mem_resp_valid, .mem_resp_data
            );
        end else begin : single_bus
            CachedCrossbar crossbar (
                .clk, .reset(system_reset),
                .i_req_valid, .i_req_ready, .i_req_address, .i_resp_valid, .i_resp_data,
                .d_req_valid, .d_req_ready, .d_req_write, .d_req_address, .d_req_wdata, .d_req_mask,
                .d_resp_valid, .d_resp_data,
                .device_write, .device_address, .device_wdata, .device_mask,
                .clint_enable, .clint_rdata, .uart_enable, .uart_rdata,
                .mem_req_valid, .mem_req_ready, .mem_req_write, .mem_req_address, .mem_req_wdata,
                .mem_req_mask, .mem_resp_valid, .mem_resp_data
            );
        end
    end

    CLINT clint (
        .clk, .reset(system_reset),
        .enable(clint_enable), .write(device_write), .address(device_address),
        .wdata(device_wdata), .mask(device_mask), .rdata(clint_rdata),
        .mtime, .timer_pending, .software_pending
    );

    UART uart (
        .clk, .reset(system_reset),
        .enable(uart_enable), .write(device_write), .address(device_address),
        .wdata(device_wdata), .mask(device_mask), .rdata(uart_rdata),
        .tx(uart_tx), .rx(uart_rx),
        .rx_irq(uart_rx_irq)
    );

    // External interrupt: INT_EXTERNAL level while a UART byte is waiting.
    assign interrupt = uart_rx_irq;
    assign interrupt_type = INT_EXTERNAL;
endmodule
