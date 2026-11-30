// Crossbar: routes the core's data bus and fetch port to the CLINT, the UART
// and the shared instruction/data RAM.
//   address[31] = 0                 RAM   (data and fetch), [0, MAX_MEMORY_ADDRESS]
//   address[31] = 1, address[8] = 0 CLINT (data only), base 0x8000_0000
//   address[31] = 1, address[8] = 1 UART  (data only), base 0x8000_0100
// The region decode is two address bits, no compares.
//
// The request bus (write, address, wdata, mask) is not routed through here:
// SystemTop fans it out to every target unchanged. The crossbar only:
//   - decodes the region into one enable per target,
//   - remembers which target owes the next response, and muxes it.
// Targets see the whole address. A device decodes only its offset bits, so it
// aliases across its region.
//
// Fetch needs no arbitration: every RAM bank is dual-ported (port A fetch,
// port B data), so the fetch port passes straight through.
//
// The bus never reports errors and performs no fault checks: the core detects
// every memory trap in the AGU and never queues a faulting access. The one
// exception is a direct-send load (request_direct), which leaves before its
// AGU checks resolve. Device enables are gated off for it, so it reads RAM at
// most and has no side effect. A device-half direct send enables nothing; it
// still gets a (garbage) response, which the LSU discards and resends.
//
// Timing structure:
//   - The region decode (address bits 31 and 8) drives the target enables
//     and the registered response select. Devices register their enables on
//     arrival.
//   - No response backpressure: every target answers in the cycle after its
//     request, and the LSU accepts a response whenever one is owed. So
//     request_ready is constant and the response is the selected target's
//     output in that cycle, with no hold register. A simulation check guards
//     the assumption.
module Crossbar
    import Parameters::*;
    import DerivedParameters::*;
    import Enumerations::*;
(
    input logic clk, reset,

    // Core data bus (request fields other than valid go straight to targets)
    input logic request_valid,
    input logic request_direct, // direct send: never enable a device
    input logic [31:0] request_address,
    // Store-side view (LSU queue head): request_valid && request_write, and
    // its address. Decoded separately so the RAM write enables never see the
    // direct-send address select.
    input logic request_store,
    input logic [31:0] request_write_address,
    output logic request_ready,
    output logic response_valid,
    output logic [31:0] response_data,
    input logic response_ready,

    // Core fetch port (one request per cycle, response next cycle)
    input logic fetch_request,
    input logic [31:0] fetch_address,
    output logic [FETCH_WORDS*32-1:0] fetch_data,
    output logic fetch_valid,

    // Target enables and read data
    output logic clint_enable,
    input logic [31:0] clint_rdata,
    output logic uart_enable,
    input logic [31:0] uart_rdata,
    output logic ram_data_enable,
    output logic ram_data_store, // a store to RAM (write enables only)
    input logic [31:0] ram_data_rdata,
    output logic ram_fetch_enable,
    output logic [31:0] ram_fetch_address,
    input logic [FETCH_WORDS*32-1:0] ram_fetch_data
);
    // ------------------------------------------------------------ data decode
    logic to_ram, to_clint, to_uart;
    always_comb begin
        to_ram = !request_address[31];
        to_uart = request_address[31] && request_address[8];
        to_clint = request_address[31] && !request_address[8];
    end

    assign request_ready = 1'b1;
    assign clint_enable = request_valid && !request_direct && to_clint;
    assign uart_enable = request_valid && !request_direct && to_uart;
    // One address bit: a device access must not touch the RAM (its truncated
    // row index would alias real RAM).
    assign ram_data_enable = request_valid && to_ram;
    assign ram_data_store = request_store && !request_write_address[31];

    // ------------------------------------------------------------ fetch
    assign ram_fetch_enable = fetch_request;
    assign ram_fetch_address = fetch_address;

    always_ff @(posedge clk) begin
        if (reset) fetch_valid <= 1'b0;
        else fetch_valid <= ram_fetch_enable;
    end
    assign fetch_data = ram_fetch_data;

    // ------------------------------------------------------------ data response
    // The only state: who answers in the next cycle. Every target broadcasts
    // its read data unconditionally; this mux picks the owner.
    logic from_ram, from_uart;
    always_ff @(posedge clk) begin
        if (reset) response_valid <= 1'b0;
        else response_valid <= request_valid;
        from_ram <= to_ram;
        from_uart <= to_uart;
    end
    assign response_data = from_ram ? ram_data_rdata : from_uart ? uart_rdata : clint_rdata;

    // synthesis translate_off
    always @(posedge clk)
        if (!reset && response_valid && !response_ready)
            $error("Crossbar: response not accepted in its cycle (no hold register)");
    // synthesis translate_on
endmodule
