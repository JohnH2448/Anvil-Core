module Multiplier
    import Parameters::*;
    import DerivedParameters::*;
    import Enumerations::*;
    import Definitions::*;
(

    // Standard Inputs
    input logic clk,
    input logic reset,
    input logic stall,
    input logic flush,
    input logic valid_in,

    // Working Set
    input IntegerOperands_ integer_payload, 
    input DecodeMul_ multiply_payload,

    // Outputs
    output logic [31:0] result,
    output logic valid_out,
    output logic iteration_stall

);

    // Step 1: radix-4 Booth. b is recoded into 17 digits in -2..2; each digit
    // selects a 34-bit row 0, a or 2a, inverted when negative, so a row bit is a
    // function of two bits of a and three of b and shares its LUT with an adder.
    // The +1 completing a negation is added separately.
    wire signed_a = multiply_payload.operation == MUL_HIGH_SS || multiply_payload.operation == MUL_HIGH_SU;
    wire signed_b = multiply_payload.operation == MUL_HIGH_SS;
    wire [31:0] a = integer_payload.source_1;
    wire [31:0] b = integer_payload.source_2;
    wire [33:0] a_once = {{2{signed_a && a[31]}}, a};
    wire [33:0] a_twice = {signed_a && a[31], a, 1'b0};
    wire [32:0] digits = {b, 1'b0};
    logic [33:0] row [16];
    logic [15:0] negate;
    for (genvar i = 0; i < 16; i++) begin : gen_row
        wire [2:0] digit = digits[2*i +: 3];
        assign negate[i] = digit[2];
        assign row[i] = ((digit[1] ^ digit[0]) ? a_once :
            (digit == 3'b100 || digit == 3'b011) ? a_twice : 34'b0) ^ {34{digit[2]}};
    end
    // Digit 16 is a when b is unsigned with its top bit set, else 0.
    wire [31:0] top_row = {32{b[31] && !signed_b}} & a_once[31:0];

    // Neighbouring rows are added in pairs. A pair is a signed 37-bit value at
    // weight 2^(4p); inverting its sign bit adds 2^36 and makes it unsigned, so
    // no row needs sign extension. BIAS takes those constants out again (pair
    // 7's falls off the 64-bit result).
    localparam logic [31:0] BIAS = -32'h1111_1110;
    logic [63:0] rows [9];
    logic [31:0] odd_negate;
    for (genvar p = 0; p < 8; p++) begin : gen_pair
        wire [36:0] pair_sum = {{3{row[2*p][33]}}, row[2*p]} +
            {row[2*p+1][33], row[2*p+1], 1'b0, negate[2*p]};
        assign rows[p] = 64'({!pair_sum[36], pair_sum[35:0]}) << (4*p);
        assign odd_negate[4*p +: 4] = {1'b0, negate[2*p+1], 2'b0};
    end
    // The top digit's row has 32 free low bits: they hold the odd rows' +1s.
    assign rows[8] = {top_row + BIAS, odd_negate};

    // One 3:2 pass, then the pipeline register.
    logic [63:0] saved [6], product_vector [6];
    for (genvar i = 0; i < 3; i++) begin : gen_save
        wire [63:0] x = rows[3*i], y = rows[3*i+1], z = rows[3*i+2];
        assign saved[2*i] = x ^ y ^ z;
        assign saved[2*i+1] = ((x & y) | (y & z) | (x & z)) << 1;
    end

    // Step 2: 3:2 passes down to two rows (6, 4, 3, 2), then the only 64-bit
    // carry chain of the step.
    function automatic logic [127:0] save(input logic [63:0] x, y, z);
        return {((x & y) | (y & z) | (x & z)) << 1, x ^ y ^ z};
    endfunction
    logic [63:0] c [4], s [4];
    assign {c[0], s[0]} = save(product_vector[0], product_vector[1], product_vector[2]);
    assign {c[1], s[1]} = save(product_vector[3], product_vector[4], product_vector[5]);
    assign {c[2], s[2]} = save(s[0], c[0], s[1]);
    assign {c[3], s[3]} = save(s[2], c[2], c[1]);
    wire [63:0] sum = s[3] + c[3];

    // One internal register; the lane registers the combinational result.
    MulOperation_ multiply_payload_step_2;
    logic valid_step_2;
    assign result = multiply_payload_step_2 == MUL_LOW ? sum[31:0] : sum[63:32];
    assign valid_out = valid_step_2;
    // Feed this request back through the lane's shared stall. The result is
    // consumed on the next edge, which also clears valid_step_2 while stalled.
    assign iteration_stall = (EXECUTION_UNROLL == 1) && valid_step_2;

    always_ff @(posedge clk) begin
        if (reset) valid_step_2 <= 1'b0;
        else if (!stall) valid_step_2 <= valid_in && !flush;
        // The lane consumes this result while iterating. Retire its valid
        // after that edge so held operands cannot produce duplicate results.
        else if (EXECUTION_UNROLL == 1) valid_step_2 <= 1'b0;

        if (!stall) begin
            multiply_payload_step_2 <= multiply_payload.operation;
            product_vector <= saved;
        end
    end

endmodule

// inputs, raw pipeline, outputs for all modules like this.
// outputs should be fixed latency for now
// outputs can be random latency, but they need to carry a
// tag corresponding to the instruction and the lane needs
// to maintain ordering. 
