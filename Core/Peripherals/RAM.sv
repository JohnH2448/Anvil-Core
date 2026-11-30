// Shared instruction/data RAM: byte addresses [0, MAX_MEMORY_ADDRESS].
//
// Word-interleaved into BANKS dual-port banks (bank = word index mod BANKS,
// BANKS = next power of two >= FETCH_WORDS+1). A fetch reads FETCH_WORDS+1
// consecutive words, which always land in distinct banks. Every bank has two
// ports: port A serves fetch and port B serves data (read/write), so fetch and
// data never conflict and need no arbitration.
//
// Read-during-write across ports: a fetch reading the row a store writes in the
// same cycle may see either value. Code that modifies itself already needs
// FENCE.I, so the order is never observed.
//
// Rows are indexed by the word address truncated to the row width; the RAM
// starts at address 0, so no base subtraction exists on the address paths.
//
// data_enable: a data request in the lower half (address[31] = 0). Device
// accesses must not enable it: their truncated index would alias real RAM.
// Lower-half stores above MAX_MEMORY_ADDRESS never reach the bus (the AGU
// faults them).
//
// Both clients have one-cycle synchronous access. The fetch port's read
// register holds until its next access to the bank; the data port reads every
// cycle (its response is consumed in the cycle after the request). Data writes
// are enabled from the store-side inputs (data_store, data_write_address).
// Fetch port: returns FETCH_WORDS words starting at the requested halfword.
// Words above MAX_MEMORY_ADDRESS read as zero, which decodes as an illegal instruction.
module RAM
    import Parameters::*;
    import DerivedParameters::*;
#(
    parameter HEX_FILE = "" // Optional $readmemh image, word 0 = address 0.
)(
    input logic clk,

    // Data port
    input logic data_enable,
    input logic [31:0] data_address, data_wdata,
    // Store to RAM, and the store's address (equal to data_address whenever
    // data_store is set). Only the per-bank write enables decode these; the
    // BRAM row address is always data_address (one address per port).
    input logic data_store,
    input logic [31:0] data_write_address,
    input logic [3:0] data_mask,
    output logic [31:0] data_rdata,

    // Fetch port
    input logic fetch_enable,
    input logic [31:0] fetch_address,
    output logic [FETCH_WORDS*32-1:0] fetch_data
);
    localparam int unsigned TOTAL_WORDS = (MAX_MEMORY_ADDRESS + 1) / 4; // from address 0
    localparam int unsigned BANKS = 2 ** $clog2(FETCH_WORDS + 1);
    localparam int unsigned BANK_W = $clog2(BANKS);
    localparam int unsigned ROWS = (TOTAL_WORDS + BANKS - 1) / BANKS;
    localparam int unsigned ROW_W = ROWS > 1 ? $clog2(ROWS) : 1;
    localparam int unsigned WINDOW = FETCH_WORDS + 1;

    initial begin
        if (MAX_MEMORY_ADDRESS[1:0] != 2'b11 || MAX_MEMORY_ADDRESS[31])
            $error("RAM: MAX_MEMORY_ADDRESS must end a word and lie below 0x8000_0000 (devices)");
    end

    logic [29:0] data_word, fetch_word;
    logic [BANK_W-1:0] data_bank;
    logic [ROW_W-1:0] data_row;
    assign data_word = data_address[31:2];
    assign fetch_word = fetch_address[31:2];
    assign data_bank = data_word[BANK_W-1:0];
    assign data_row = ROW_W'(data_word >> BANK_W);

    logic [31:0] data_output [BANKS];
    logic [31:0] fetch_output [BANKS];
    for (genvar b = 0; b < BANKS; b++) begin : bank
        logic [BANK_W-1:0] offset; // Which window word lands in this bank.
        logic [29:0] fetch_index;
        logic store_here, fetch_here;
        logic [ROW_W-1:0] fetch_row;
        (* ram_style = "block" *) logic [31:0] memory [ROWS];
        initial begin
            logic [31:0] image [ROWS*BANKS];
            for (int unsigned i = 0; i < ROWS*BANKS; i++) image[i] = '0;
            if (HEX_FILE != "") $readmemh(HEX_FILE, image, 0, MAX_MEMORY_ADDRESS / 4);
            for (int unsigned r = 0; r < ROWS; r++) memory[r] = image[r*BANKS + b];
        end
        assign offset = BANK_W'(b) - fetch_word[BANK_W-1:0];
        assign fetch_index = fetch_word + 30'(offset);
        assign fetch_row = ROW_W'(fetch_index >> BANK_W);
        // Write enable from the store-side address only (timing: no direct-send
        // select in front of WE).
        assign store_here = data_store && data_write_address[2 +: BANK_W] == BANK_W'(b);
        assign fetch_here = fetch_enable && offset < BANK_W'(WINDOW);
        // Port A: fetch (read only).
        always_ff @(posedge clk) begin
            if (fetch_here) fetch_output[b] <= memory[fetch_row];
        end
        // Port B: data (read/write, byte mask). Always enabled: it reads
        // data_row every cycle (a response is consumed in the cycle after its
        // request, so no hold is needed), and the enable pin carries no
        // request decode (timing).
        always_ff @(posedge clk) begin
            data_output[b] <= memory[data_row];
            if (store_here)
                for (int i = 0; i < 4; i++)
                    if (data_mask[i]) memory[data_row][8*i +: 8] <= data_wdata[8*i +: 8];
        end
    end

    // Registered selects for the response cycle.
    logic [BANK_W-1:0] data_bank_q, fetch_bank_q;
    logic fetch_halfword_q;
    logic fetch_in_range_q [WINDOW];
    always_ff @(posedge clk) begin
        if (data_enable) data_bank_q <= data_bank;
        if (fetch_enable) begin
            fetch_bank_q <= fetch_word[BANK_W-1:0];
            fetch_halfword_q <= fetch_address[1];
            // Only the upper bound matters (the RAM starts at 0).
            for (int k = 0; k < WINDOW; k++)
                fetch_in_range_q[k] <= 32'(fetch_word) + 32'(k) < TOTAL_WORDS;
        end
    end
    assign data_rdata = data_output[data_bank_q];

    logic [WINDOW*32-1:0] window;
    always_comb begin
        for (int k = 0; k < WINDOW; k++)
            window[k*32 +: 32] = fetch_in_range_q[k] ? fetch_output[BANK_W'(fetch_bank_q + BANK_W'(k))] : '0;
        fetch_data = fetch_halfword_q ? window[16 +: FETCH_WORDS*32] : window[0 +: FETCH_WORDS*32];
    end
endmodule
