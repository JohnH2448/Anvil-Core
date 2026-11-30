module ArithmaticUnit
    import Parameters::*;
    import DerivedParameters::*;
    import Definitions::*;
(
    // Registered one-hot result select plus subtract/arithmetic-shift flags.
    input AluControl_ control,
    // SRA-immediate sign-fill mask (registered by the lane; zero otherwise).
    // Used only by the bypass copy of the right shift.
    input logic [31:0] bypass_fill_mask,
    // Immediate shift amount (registered by the lane). Used only by the bypass
    // shifter; only immediate shifts bypass.
    input logic [4:0] bypass_shamt,
    // Final operands. PC, zero and immediate selection happens at the lane's
    // operand latch, keeping it out of the ALU-to-bypass loop.
    input logic [31:0] lhs,
    input logic [31:0] rhs,
    output logic [31:0] result,
    // Same-cycle bypass value. Valid only for alu_bypassable operations (add,
    // sub, xor, or, and; shifts/compares only with ENABLE_SHIFT_BYPASS /
    // ENABLE_COMPARE_BYPASS). Decode never bypasses anything else, so a
    // disabled class's unit stays out of the bypass loop.
    output logic [31:0] bypass_result
);

    logic [31:0] sum;
    // One logical right shifter for both outputs. SRA's sign fill is ORed in
    // after it: from the lane's registered immediate mask (SRAI, both outputs)
    // or, for a register-amount SRA (control.arithmetic_shift, full result
    // only; it never bypasses), from a mask decoded from rhs.
    logic [31:0] logical_right, right_result;
    assign logical_right = lhs >> rhs[4:0];
    assign right_result = logical_right | (bypass_fill_mask & {32{lhs[31]}}) |
        ({32{control.arithmetic_shift && lhs[31]}} & ~(32'hFFFF_FFFF >> rhs[4:0]));

    // ADD/SUB share one adder.
    assign sum = lhs + (rhs ^ {32{control.subtract}}) + {31'b0, control.subtract};

    // Bitwise result from the 2-bit code: per bit a function of lhs[i], rhs[i]
    // and logic_op, so it merges with the sum term into one LUT6 per bit.
    logic [31:0] logic_value;
    always_comb begin
        unique case (control.logic_op)
            LOGIC_NONE: logic_value = '0;
            LOGIC_XOR: logic_value = lhs ^ rhs;
            LOGIC_OR: logic_value = lhs | rhs;
            LOGIC_AND: logic_value = lhs & rhs;
        endcase
    end

    // Base fan-in: lhs, rhs, control.subtract (inside sum), control.sum and
    // control.logic_op. The shift and compare terms join only when enabled.
    wire [31:0] fast_value = ({32{control.sum}} & sum) | logic_value;
    wire [31:0] shift_value =
        ({32{control.shift_left}} & (lhs << rhs[4:0])) |
        ({32{control.shift_right}} & right_result);
    wire [31:0] compare_value =
        {31'b0, control.set_less && ($signed(lhs) < $signed(rhs))} |
        {31'b0, control.set_less_unsigned && (lhs < rhs)};
    // Bypass shifter: a separate barrel whose amount is the lane's immediate
    // flop (bypass_shamt), not the shared rhs operand flop, plus the
    // precomputed SRA fill. Valid for immediate shifts, the only shifts that
    // bypass; the full result keeps its own rhs-driven shifters.
    wire [31:0] bypass_shift_value =
        ({32{control.shift_left}} & (lhs << bypass_shamt)) |
        ({32{control.shift_right}} & ((lhs >> bypass_shamt) | (bypass_fill_mask & {32{lhs[31]}})));
    assign bypass_result = fast_value |
        (ENABLE_SHIFT_BYPASS ? bypass_shift_value : '0) |
        (ENABLE_COMPARE_BYPASS ? compare_value : '0);

    // Full result into the lane's data_payload[2] register; flat AND-OR over
    // mutually exclusive registered controls.
    assign result = fast_value | shift_value | compare_value;

endmodule
