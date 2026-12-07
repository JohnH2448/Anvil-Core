module BranchUnit
    import Parameters::*;
    import DerivedParameters::*;
    import Enumerations::*;
(
    input BranchOperation_ operation,
    input logic [31:0] source_1,
    input logic [31:0] source_2,
    input logic [31:0] immediate,
    // pc + immediate, registered by the lane (JAL and conditional branches).
    input logic [31:0] direct_target,
    input logic predicted_taken,
    input logic [31:0] return_rs1, // CHECK_RETURN: rs1 that makes the predicted target correct
    input logic return_imm_zero, // CHECK_RETURN: the JALR offset is zero
    output logic redirect,
    output logic [31:0] target,
    output logic taken // Resolved direction (for predictor training)
);
    // A predicted-taken JALR must also hit its target (RAS returns).
    localparam bit CHECK_RETURN = ENABLE_RAS;

    logic actual_taken;
    logic [31:0] taken_target;
    logic [31:0] target_sum;
    // Only JALR needs an execute-stage add (its base is an operand).
    assign target_sum = operation == BR_JALR ? source_1 + immediate : direct_target;

    always_comb begin
        // Bit 0 cleared for every operation: JALR requires it, and B/J targets
        // (pc + even immediate) already have it clear. With C always present
        // (IALIGN = 16) no target can be misaligned, so there is no
        // instruction-address-misaligned check.
        taken_target = {target_sum[31:1], 1'b0};
        actual_taken = 1'b0;
        // BR_NONE (every non-branch op) is listed so the case is complete:
        // with it missing, synthesis treats the unique case as full and may
        // drop the actual_taken = 0 default, asserting misaligned/taken for
        // non-branches (Verilator keeps the default; silicon need not).
        unique case (operation)
            BR_NONE: actual_taken = 1'b0;
            BR_EQ: actual_taken = source_1 == source_2;
            BR_NE: actual_taken = source_1 != source_2;
            BR_LT: actual_taken = $signed(source_1) < $signed(source_2);
            BR_GE: actual_taken = $signed(source_1) >= $signed(source_2);
            BR_LTU: actual_taken = source_1 < source_2;
            BR_GEU: actual_taken = source_1 >= source_2;
            BR_JAL: actual_taken = 1'b1;
            BR_JALR: begin
                actual_taken = 1'b1;

            end
        endcase
        target = taken_target;
        taken = actual_taken;
        // The lane qualifies redirect with capability == CAP_BRU and no trap,
        // which implies operation != BR_NONE, so no operation check here.
        redirect = (actual_taken != predicted_taken ||
             // RAS: a JALR is predicted taken only as a return. It is correct only
             // with a zero offset and rs1 == target: a plain operand equality (no
             // adder on this path).
             (CHECK_RETURN && operation == BR_JALR && predicted_taken &&
              (source_1 != return_rs1 || !return_imm_zero)));
    end

endmodule
