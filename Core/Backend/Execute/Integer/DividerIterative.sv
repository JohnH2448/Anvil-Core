// DividerIterative: one digit step reused every cycle (ENABLE_ITERATIVE_DIVIDER),
// a drop-in for Divider.sv. Only one divide is ever inside the iteration region
// (it holds the pipeline from the lane's final slot), so the unrolled stages of
// Divider.sv never overlap work; this keeps one of them.
//
// Leading zero nibbles of the dividend are skipped, so latency follows its size:
//   first execute stage   magnitudes
//   slot before the final  align the dividend, form the divisor multiples
//   final slot             2..32/DIVIDER_AUTO_PIPE digit steps, then sign correction
// A zero divisor skips nothing: every step then selects the largest digit, which
// gives the architectural all-ones quotient and remainder = dividend.
module DividerIterative
    import Parameters::*;
    import DerivedParameters::*;
    import Enumerations::*;
    import Definitions::*;
(
    input logic clk,
    input logic reset,
    input logic stall,
    input logic flush,
    input logic valid_in,

    input IntegerOperands_ integer_payload,
    input DecodeDiv_ div_payload,

    output logic [31:0] data,
    output logic valid_out,
    output logic iteration_stall
);
    localparam int unsigned BITS = DIVIDER_AUTO_PIPE;
    localparam int unsigned DIGITS = 1 << BITS;
    localparam int unsigned STEPS = 32 / BITS;
    localparam int unsigned W = 32 + BITS;
    localparam int unsigned COUNT_W = $clog2(STEPS + 1);
    if (!(BITS inside {1, 2, 4})) begin : invalid_configuration
        $fatal(1, "DividerIterative: DIVIDER_AUTO_PIPE must be 1, 2 or 4");
    end

    // Magnitudes, one register per lane slot from the first execute stage up to
    // the one before the final slot. At EXECUTION_UNROLL = 1 the first register
    // is already beside the final slot and the alignment takes an extra cycle.
    typedef struct packed {
        logic [31:0] a, b;
        logic negative_q, negative_r, remainder_op;
    } Operands_;
    localparam int unsigned HOLD = EXECUTION_UNROLL > 1 ? EXECUTION_UNROLL - 1 : 1;
    Operands_ incoming, held [1:HOLD];
    logic held_valid [1:HOLD];
    always_comb begin
        logic signed_op, neg_a, neg_b;
        signed_op = div_payload.operation == DIV_SIGNED || div_payload.operation == REM_SIGNED;
        neg_a = signed_op && integer_payload.source_1[31];
        neg_b = signed_op && integer_payload.source_2[31];
        incoming.a = neg_a ? -integer_payload.source_1 : integer_payload.source_1;
        incoming.b = neg_b ? -integer_payload.source_2 : integer_payload.source_2;
        incoming.negative_q = (neg_a ^ neg_b) && integer_payload.source_2 != 0;
        incoming.negative_r = neg_a;
        incoming.remainder_op = div_payload.operation == REM_SIGNED || div_payload.operation == REM_UNSIGNED;
    end
    always_ff @(posedge clk) begin
        for (int i = 1; i <= HOLD; i++)
            if (!stall) held[i] <= i == 1 ? incoming : held[i > 1 ? i-1 : 1];
        for (int i = 1; i <= HOLD; i++)
            if (reset) held_valid[i] <= 1'b0;
            else if (!stall) held_valid[i] <= i == 1 ? valid_in && !flush : held_valid[i > 1 ? i-1 : 1];
            else if (EXECUTION_UNROLL == 1) held_valid[i] <= 1'b0; // consumed by load
    end

    // busy: the divide sits in the final slot without its result. load: the
    // aligned operands enter the digit loop.
    logic busy, running, load;
    wire entering = !stall && (EXECUTION_UNROLL > 1 ? held_valid[HOLD] : valid_in && !flush);
    assign load = EXECUTION_UNROLL > 1 ? entering : held_valid[1];
    always_ff @(posedge clk) begin
        if (reset) busy <= 1'b0;
        else if (busy) busy <= !valid_out;
        else busy <= entering;
    end
    assign iteration_stall = busy;

    wire Operands_ source = held[HOLD];
    logic [2:0] skip; // nibbles not iterated, at most seven
    logic [31:0] aligned;
    always_comb begin
        skip = 3'd7;
        for (int i = 0; i < 8; i++)
            if (source.a[4*i +: 4] != 0) skip = 3'(7 - i);
        if (source.b == 0) skip = 3'd0;
        aligned = source.a << {skip, 2'b00};
    end

    logic [31:0] remainder_value, shifter; // shifter: dividend out at the top, quotient in at the bottom
    logic [W-1:0] multiple [1:DIGITS-1];
    logic [COUNT_W-1:0] steps;
    logic negative_q, negative_r, remainder_op;

    wire [W-1:0] partial = {remainder_value, shifter[31 -: BITS]};
    logic [W:0] trial [1:DIGITS-1];
    logic [BITS-1:0] digit;
    logic [W-1:0] next_remainder;
    always_comb begin
        digit = '0;
        next_remainder = partial;
        for (int k = 1; k < DIGITS; k++) begin
            trial[k] = {1'b0, partial} - {1'b0, multiple[k]};
            if (!trial[k][W]) digit = BITS'(k); // multiples increase: the last fit wins
        end
        for (int k = 1; k < DIGITS; k++)
            if (digit == BITS'(k)) next_remainder = trial[k][W-1:0];
    end

    always_ff @(posedge clk) begin
        if (load) begin
            shifter <= aligned;
            remainder_value <= '0;
            for (int k = 1; k < DIGITS; k++) multiple[k] <= W'(source.b) * W'(k);
            steps <= COUNT_W'(STEPS) - COUNT_W'(32'(skip) * (4 / BITS));
            {negative_q, negative_r, remainder_op} <= {source.negative_q, source.negative_r, source.remainder_op};
        end else if (running) begin
            shifter <= {shifter[31-BITS:0], digit};
            remainder_value <= 32'(next_remainder);
            steps <= steps - 1'b1;
        end
        if (reset) running <= 1'b0;
        else if (load) running <= 1'b1;
        else if (steps == COUNT_W'(1)) running <= 1'b0;
        valid_out <= !reset && running && steps == COUNT_W'(1);
    end
    assign data = remainder_op ? (negative_r ? -remainder_value : remainder_value) :
                                 (negative_q ? -shifter : shifter);
endmodule
