// UART: 8N1, LSB first, one stop bit. Offsets from the UART base (word
// registers):
//   0x00  TX_DATA   R/W  byte to send; a write while TX_BUSY is dropped
//   0x04  TX_BUSY   R    1 from the TX_DATA write through the stop bit
//   0x08  RX_DATA   R    last received byte (reading clears RX_READY)
//   0x0C  RX_READY  R    a received byte is waiting (a new byte overwrites)
//   0x10  BAUD_DIV  R/W  clock cycles per bit (2 .. 2^20-1; full-word write)
// Offsets 5-7 read undefined and ignore writes. Only address[4:2] is decoded,
// so the registers alias across the UART region.
//
// rx_irq: level, = RX_READY (a received byte is waiting), for the core's
// external interrupt (mip.MEIP). It drops when software reads RX_DATA.
//
// Bus interface: every bus input is registered unconditionally on arrival, and
// a write takes effect from those registers one cycle later. The read data is
// broadcast unconditionally from the registered offset, so it is valid in the
// cycle after the access (the Crossbar selects it then). Only the registered
// enable qualifies writes and the RX_DATA read side effect.
module UART
    import Parameters::*;
    import DerivedParameters::*;
(
    // Standard Inputs
    input logic clk,
    input logic reset,

    // CPU Interface
    input logic enable, write,
    input logic [31:0] address, wdata,
    input logic [3:0] mask,
    output logic [31:0] rdata,

    // UART Interface
    output logic tx,
    input logic rx,

    // Interrupt
    output logic rx_irq

);
    // Reset Register
    logic reset_reg;
    always_ff @(posedge clk) begin
        if (reset) begin
            reset_reg <= 1'b1;
        end else begin
            reset_reg <= 1'b0;
        end
    end
    logic reset_active;
    assign reset_active = reset || reset_reg;

    localparam int unsigned BAUD_W = 20; // 300 baud up to 314 MHz
    localparam logic [BAUD_W-1:0] RESET_BAUD_DIV = 16;

    logic [7:0] tx_data;
    logic [7:0] rx_data;
    logic tx_busy;
    logic rx_ready;
    logic [BAUD_W-1:0] baud_div;
    // Tick thresholds, registered from baud_div (timing: keeps the -1
    // subtracts and the half select out of the tick compares). They lag a
    // BAUD_DIV write by one cycle; the >= compares tolerate any change.
    logic [BAUD_W-1:0] full_limit, rx_half_limit;
    always_ff @(posedge clk) begin
        full_limit <= baud_div - 1;
        rx_half_limit <= (baud_div >> 1) - 1;
    end

    // Registered bus inputs (no reset: the core holds the bus idle in reset,
    // and reset_active covers the cycle after it).
    logic bus_enable, bus_write;
    logic [2:0] offset;
    logic [31:0] bus_wdata;
    logic bus_mask_0;
    always_ff @(posedge clk) begin
        bus_enable <= enable;
        bus_write <= write;
        offset <= address[4:2];
        bus_wdata <= wdata;
        bus_mask_0 <= mask[0];
    end
    wire store = bus_enable && bus_write;
    wire load = bus_enable && !bus_write;
    wire tx_start = store && offset == 3'd0 && bus_mask_0 && !tx_busy;

    // Read Data Broadcast
    always_comb begin
        case (offset)
            3'b000: rdata = {24'b0, tx_data};
            3'b001: rdata = {31'b0, tx_busy};
            3'b010: rdata = {24'b0, rx_data};
            3'b011: rdata = {31'b0, rx_ready};
            3'b100: rdata = 32'(baud_div);
            default: rdata = 'x;
        endcase
    end

    always_ff @(posedge clk) begin
        if (tx_start) tx_data <= bus_wdata[7:0];
        if (reset_active) baud_div <= RESET_BAUD_DIV;
        else if (store && offset == 3'd4) baud_div <= bus_wdata[BAUD_W-1:0];
    end

    logic [BAUD_W-1:0] tx_count;
    logic [3:0] tx_bit;
    wire tx_tick = tx_count >= full_limit; // >=: a mid-frame BAUD_DIV drop cannot strand the timer
    always_ff @(posedge clk) begin
        tx_count <= (tx_start || tx_tick) ? '0 : tx_count + 1;
        if (tx_start) tx_bit <= '0;
        else if (tx_busy && tx_tick) tx_bit <= tx_bit + 1;
    end
    always_ff @(posedge clk) begin
        if (reset_active) begin
            tx <= 1'b1;
            tx_busy <= 1'b0;
        end else if (tx_start) begin
            tx <= 1'b0; // Start bit
            tx_busy <= 1'b1;
        end else if (tx_busy && tx_tick) begin
            if (tx_bit < 8) tx <= tx_data[tx_bit[2:0]];
            else if (tx_bit == 8) tx <= 1'b1; // Stop bit
            else tx_busy <= 1'b0; // Stop bit held one period
        end
    end

    // RX Synchronization
    logic rx_sync_0, rx_sync_1;
    always_ff @(posedge clk) begin
        rx_sync_0 <= rx;
        rx_sync_1 <= rx_sync_0;
    end

    logic sample;
    logic rx_busy;
    logic [BAUD_W-1:0] rx_count;
    logic [3:0] rx_bit;
    logic [7:0] rx_shift;
    wire rx_fall = sample && !rx_sync_1;
    // The start-bit check is pulled in one cycle: rx_sync_1 trails the pin by
    // one cycle more than the edge detect accounts for, so without it the
    // sample lands a cycle past mid-bit (off the end of the bit at BAUD_DIV 2).
    // Both compares run in parallel; the flop rx_bit only selects.
    wire rx_tick = rx_bit == 0 ? rx_count >= rx_half_limit : rx_count >= full_limit;
    wire rx_begin = !rx_busy && rx_fall;
    wire rx_done = rx_busy && rx_tick && rx_bit == 9 && rx_sync_1;
    always_ff @(posedge clk) begin
        sample <= rx_sync_1;
        rx_count <= (rx_begin || rx_tick) ? '0 : rx_count + 1;
        if (rx_begin) rx_bit <= '0;
        else if (rx_busy && rx_tick) begin
            rx_bit <= rx_bit + 1;
            if (rx_bit != 0 && rx_bit != 9) rx_shift <= {rx_sync_1, rx_shift[7:1]};
        end
        if (rx_done) rx_data <= rx_shift;
    end
    always_ff @(posedge clk) begin
        if (reset_active) begin
            rx_busy <= 1'b0;
            rx_ready <= 1'b0;
        end else begin
            if (rx_begin) rx_busy <= 1'b1;
            else if (rx_busy && rx_tick && (rx_bit == 9 || (rx_bit == 0 && rx_sync_1)))
                rx_busy <= 1'b0;
            if (rx_done) rx_ready <= 1'b1;
            else if (load && offset == 3'd2) rx_ready <= 1'b0;
        end
    end
    assign rx_irq = rx_ready; // a flop, reset low

endmodule
