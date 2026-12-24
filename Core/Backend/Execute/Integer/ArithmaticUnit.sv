module ArithmaticUnit
    import Parameters::*;
    import DerivedParameters::*;
    import Definitions::*;
(
    // Registered one-hot result select plus subtract/arithmetic-shift flags.
    input AluControl_ control,
    // Shift amount: rhs[4:0] in its own low-fanout flops (kept by the lane).
    input logic [4:0] shamt,
    // Final operands. PC, zero and immediate selection happens at the lane's
    // operand latch, keeping it out of the ALU-to-bypass loop.
    input logic [31:0] lhs,
    input logic [31:0] rhs,
    input logic less, // lhs < rhs, from the lane's one comparator
    output logic [31:0] sum, // lhs + rhs (also the JALR target)
    output logic [31:0] result,
    // Same-cycle bypass value. Valid only for alu_bypassable operations (add,
    // sub, xor, or, and; shifts/compares only with ENABLE_SHIFT_BYPASS /
    // ENABLE_COMPARE_BYPASS). Decode never bypasses anything else, so a
    // disabled class's unit stays out of the bypass loop.
    output logic [31:0] bypass_result
);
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
    wire [31:0] fast_value = ({32{control.sum}} & sum) | logic_value;

    // One left and one right shifter serve both outputs. The right shifter
    // fills the vacated bits itself (SRA), so there is no separate fill mask.
    wire [31:0] right_value = 32'($signed({control.arithmetic_shift && lhs[31], lhs}) >>> shamt);
    wire [31:0] shift_value =
        ({32{control.shift_left}} & (lhs << shamt)) |
        ({32{control.shift_right}} & right_value);
    wire [31:0] compare_value = {31'b0, control.set_less && less};

    assign bypass_result = fast_value |
        (ENABLE_SHIFT_BYPASS ? shift_value : '0) |
        (ENABLE_COMPARE_BYPASS ? compare_value : '0);
    // Full result into the lane's data_payload[2] register; flat AND-OR over
    // mutually exclusive registered controls.
    assign result = fast_value | shift_value | compare_value;
endmodule
