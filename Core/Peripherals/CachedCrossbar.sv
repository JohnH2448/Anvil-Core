// CachedCrossbar: system crossbar for ENABLE_CACHES = 1 (the uncached
// configuration keeps Crossbar.sv). Plan: Docs/CACHES.md.
//
// Two masters, each a single stream with one outstanding transaction (both
// caches issue from flops): the D$ wins, the I$ waits. All priority between
// kinds of traffic lives inside the caches. One transaction is in flight
// across the crossbar at a time; its owner and target are recorded and the
// response is routed back. Writes are answered too.
//   address[31] = 0                  external memory bus
//   address[31] = 1, address[8] = 0  CLINT (answers next cycle)
//   address[31] = 1, address[8] = 1  UART  (answers next cycle)
module CachedCrossbar (
    input logic clk,
    input logic reset,

    input logic i_req_valid,
    output logic i_req_ready,
    input logic [31:0] i_req_address,
    output logic i_resp_valid,
    output logic [31:0] i_resp_data,

    input logic d_req_valid,
    output logic d_req_ready,
    input logic d_req_write,
    input logic [31:0] d_req_address,
    input logic [31:0] d_req_wdata,
    input logic [3:0] d_req_mask,
    output logic d_resp_valid,
    output logic [31:0] d_resp_data,

    // Device request view (the D$ bus fanned out) and enables.
    output logic device_write,
    output logic [31:0] device_address,
    output logic [31:0] device_wdata,
    output logic [3:0] device_mask,
    output logic clint_enable,
    input logic [31:0] clint_rdata,
    output logic uart_enable,
    input logic [31:0] uart_rdata,

    output logic mem_req_valid,
    input logic mem_req_ready,
    output logic mem_req_write,
    output logic [31:0] mem_req_address,
    output logic [31:0] mem_req_wdata,
    output logic [3:0] mem_req_mask,
    input logic mem_resp_valid,
    input logic [31:0] mem_resp_data
);
    typedef enum logic [1:0] {T_MEM, T_CLINT, T_UART} Target_;

    logic busy, owner_d;
    Target_ target;

    wire grant_d = !busy && d_req_valid;
    wire grant_i = !busy && !d_req_valid && i_req_valid;
    wire d_device = d_req_address[31];

    assign device_write = d_req_write;
    assign device_address = d_req_address;
    assign device_wdata = d_req_wdata;
    assign device_mask = d_req_mask;
    assign clint_enable = grant_d && d_device && !d_req_address[8];
    assign uart_enable = grant_d && d_device && d_req_address[8];

    assign mem_req_valid = (grant_d && !d_device) || grant_i;
    assign mem_req_write = d_req_valid ? d_req_write : 1'b0;
    assign mem_req_address = d_req_valid ? d_req_address : i_req_address;
    assign mem_req_wdata = d_req_wdata;
    assign mem_req_mask = d_req_valid ? d_req_mask : 4'b0000;

    assign d_req_ready = grant_d && (d_device || mem_req_ready);
    assign i_req_ready = grant_i && mem_req_ready;

    wire done = busy && (target != T_MEM || mem_resp_valid);
    logic [31:0] data;
    always_comb begin
        unique case (target)
            T_MEM: data = mem_resp_data;
            T_CLINT: data = clint_rdata;
            T_UART: data = uart_rdata;
        endcase
    end
    assign d_resp_valid = done && owner_d;
    assign i_resp_valid = done && !owner_d;
    assign d_resp_data = data;
    assign i_resp_data = data;

    always_ff @(posedge clk) begin
        if (reset) busy <= 1'b0;
        else if (d_req_ready || i_req_ready) busy <= 1'b1;
        else if (done) busy <= 1'b0;
        if (d_req_ready || i_req_ready) begin
            owner_d <= d_req_ready;
            target <= !d_req_ready || !d_device ? T_MEM : d_req_address[8] ? T_UART : T_CLINT;
        end
    end
endmodule
