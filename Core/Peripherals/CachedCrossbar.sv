// CachedCrossbar: system crossbar for ENABLE_CACHES = 1 (the uncached
// configuration uses Crossbar.sv). Up to MEMORY_OUTSTANDING transactions are in
// flight on the external bus, so a memory that accepts a word every cycle streams
// a line refill and drains one store per cycle. A memory that takes one at a time
// simply holds mem_req_ready low.
//
// Requests: the D$ wins. Responses return in order, writes are answered too; a
// FIFO of owners routes them. Device accesses run alone: granted only with
// nothing in flight.
//   address[31] = 0                  external memory bus
//   address[31] = 1, address[8] = 0  CLINT (answers next cycle)
//   address[31] = 1, address[8] = 1  UART  (answers next cycle)
module CachedCrossbar
    import Parameters::*;
(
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
    localparam int unsigned DEPTH = MEMORY_OUTSTANDING;
    localparam int unsigned PTR_W = DEPTH > 1 ? $clog2(DEPTH) : 1;
    localparam int unsigned CNT_W = $clog2(DEPTH + 1);
    if (DEPTH < 1 || (DEPTH & (DEPTH - 1)) != 0) begin : bad_depth
        $fatal(1, "CachedCrossbar: MEMORY_OUTSTANDING must be a power of two");
    end

    logic owner_d [DEPTH];
    logic [PTR_W-1:0] head, tail;
    logic [CNT_W-1:0] count;
    logic room, idle;                  // registered: count < DEPTH, count == 0
    logic device_busy, device_is_uart; // a device answers the cycle after its grant

    wire d_device = d_req_address[31];
    wire d_memory = d_req_valid && !d_device;
    // A device access waits for an empty bus; nothing is granted past it.
    wire grant_device = d_req_valid && d_device && idle && !device_busy;
    wire grant_memory = room && !device_busy && !(d_req_valid && d_device);

    assign device_write = d_req_write;
    assign device_address = d_req_address;
    assign device_wdata = d_req_wdata;
    assign device_mask = d_req_mask;
    assign clint_enable = grant_device && !d_req_address[8];
    assign uart_enable = grant_device && d_req_address[8];

    assign mem_req_valid = grant_memory && (d_memory || i_req_valid);
    assign mem_req_write = d_req_valid && d_req_write;
    assign mem_req_address = d_req_valid ? d_req_address : i_req_address;
    assign mem_req_wdata = d_req_wdata;
    assign mem_req_mask = d_req_valid ? d_req_mask : 4'b0000;
    assign d_req_ready = d_device ? grant_device : grant_memory && mem_req_ready;
    assign i_req_ready = grant_memory && !d_req_valid && mem_req_ready;

    wire push = mem_req_valid && mem_req_ready;
    wire [CNT_W-1:0] count_next = count + CNT_W'(push) - CNT_W'(mem_resp_valid);
    always_ff @(posedge clk) begin
        if (push) owner_d[tail] <= d_req_valid;
        if (reset) begin
            head <= '0;
            tail <= '0;
            count <= '0;
            room <= 1'b1;
            idle <= 1'b1;
            device_busy <= 1'b0;
        end else begin
            if (push) tail <= 32'(tail) == DEPTH - 1 ? '0 : tail + 1'b1;
            if (mem_resp_valid) head <= 32'(head) == DEPTH - 1 ? '0 : head + 1'b1;
            count <= count_next;
            room <= 32'(count_next) < DEPTH;
            idle <= count_next == '0;
            device_busy <= grant_device;
        end
        device_is_uart <= d_req_address[8];
    end

    assign d_resp_valid = device_busy || (mem_resp_valid && owner_d[head]);
    assign i_resp_valid = mem_resp_valid && !owner_d[head];
    assign d_resp_data = device_busy ? (device_is_uart ? uart_rdata : clint_rdata) : mem_resp_data;
    assign i_resp_data = mem_resp_data;
endmodule
