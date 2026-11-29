module Divider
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
    localparam integer unsigned STAGES=(32+DIVIDER_AUTO_PIPE-1)/DIVIDER_AUTO_PIPE;
    // Register 0 is the magnitude latch at lane index 2. The lane's last
    // execution slot is index EXECUTION_UNROLL+1, hence this internal boundary.
    localparam integer unsigned ITERATION_INDEX=EXECUTION_UNROLL-1;
    localparam integer unsigned CHOICES=1<<DIVIDER_AUTO_PIPE;
    localparam integer unsigned MW=32+DIVIDER_AUTO_PIPE;
    if (DIVIDER_AUTO_PIPE<1 || DIVIDER_AUTO_PIPE>4) begin : invalid_configuration
        initial $fatal(1,"DividerParallel DIVIDER_AUTO_PIPE must be in 1..4");
    end
    // The divider always iterates: the lane's final slot falls inside the
    // pipeline (guaranteed by EXECUTION_UNROLL <= 10 and DIVIDER_AUTO_PIPE <= 4).
    if (ITERATION_INDEX > STAGES+1) begin : not_iterating
        initial $fatal(1,"Divider: EXECUTION_UNROLL past the divider latency is not supported");
    end

    logic signed_op, neg_a, neg_b;
    logic [31:0] a_magnitude, b_magnitude;
    logic negative_q, negative_r, remainder_op;
    logic magnitude_valid;
    always_ff @(posedge clk) begin
        if (reset) magnitude_valid <= 1'b0;
        // Match the lane's first execution latch; flush is replayed on stall.
        else if (!stall) magnitude_valid <= valid_in && !flush;
        // The free-running tail may consume a held stage once, then bubbles.
        else if (1>ITERATION_INDEX) magnitude_valid <= 1'b0;
    end
    assign signed_op = div_payload.operation==DIV_SIGNED || div_payload.operation==REM_SIGNED;
    assign neg_a = signed_op && integer_payload.source_1[31];
    assign neg_b = signed_op && integer_payload.source_2[31];
    always_ff @(posedge clk) begin
        if (!stall) begin
            a_magnitude <= neg_a ? -integer_payload.source_1 : integer_payload.source_1;
            b_magnitude <= neg_b ? -integer_payload.source_2 : integer_payload.source_2;
            negative_q <= (neg_a ^ neg_b) && integer_payload.source_2!=0;
            negative_r <= neg_a;
            remainder_op <= div_payload.operation==REM_SIGNED || div_payload.operation==REM_UNSIGNED;
        end
    end

    logic [MW-1:0] multiple [0:STAGES-1][0:CHOICES-1];
    logic [31:0] dividend [0:STAGES-1], quotient [0:STAGES-1], remainder_value [0:STAGES-1];
    logic q_neg [0:STAGES-1], r_neg [0:STAGES-1], rem_op [0:STAGES-1];
    // stage_valid[STAGES] is the registered raw result ahead of sign correction.
    logic stage_valid [0:STAGES];
    // Registered occupancy of the iteration region. Only one instruction can be
    // in the region: its stall holds everything upstream. Set on the edge it
    // latches into the first region register, cleared on the edge the final
    // stage's result is captured by the lane. Stall stays asserted through capture.
    logic entering, busy;
    if (ITERATION_INDEX == 0) begin : enter_magnitude
        assign entering = !stall && valid_in && !flush;
    end else if (ITERATION_INDEX == 1) begin : enter_first_stage
        assign entering = !stall && magnitude_valid;
    end else begin : enter_stage
        assign entering = !stall && stage_valid[ITERATION_INDEX-2];
    end
    always_ff @(posedge clk) begin
        if (reset) busy <= 1'b0;
        else if (busy) busy <= !valid_out;
        else busy <= entering;
    end
    assign iteration_stall = busy;
    assign valid_out = stage_valid[STAGES];
    logic [31:0] final_quotient, final_remainder;
    logic final_q_neg, final_r_neg, final_rem_op;
    always_ff @(posedge clk) begin
        if (reset) stage_valid[0] <= 1'b0;
        else if (!stall || 1>ITERATION_INDEX) stage_valid[0] <= magnitude_valid;
        else if (2>ITERATION_INDEX) stage_valid[0] <= 1'b0;
    end
    // Carry-save construction of k*D avoids cascading adders for 7D/11D/13D/15D.
    for (genvar k=0;k<CHOICES;k++) begin : prepare_multiple
        wire [MW-1:0] p0 = ((k & 1) != 0) ? MW'(b_magnitude) : '0;
        wire [MW-1:0] p1 = ((k & 2) != 0) ? MW'(b_magnitude)<<1 : '0;
        wire [MW-1:0] p2 = ((k & 4) != 0) ? MW'(b_magnitude)<<2 : '0;
        wire [MW-1:0] p3 = ((k & 8) != 0) ? MW'(b_magnitude)<<3 : '0;
        wire [MW-1:0] sum0=p0 ^ p1 ^ p2;
        wire [MW-1:0] carry0=((p0&p1) | (p0&p2) | (p1&p2))<<1;
        wire [MW-1:0] sum1=sum0 ^ carry0 ^ p3;
        wire [MW-1:0] carry1=((sum0&carry0) | (sum0&p3) | (carry0&p3))<<1;
        always_ff @(posedge clk) begin
            if (!stall || 1>ITERATION_INDEX)
                multiple[0][k] <= sum1+carry1;
        end
    end
    always_ff @(posedge clk) begin
        if (!stall || 1>ITERATION_INDEX) begin
            dividend[0]<=a_magnitude;
            quotient[0]<='0;
            remainder_value[0]<='0;
            q_neg[0]<=negative_q;
            r_neg[0]<=negative_r;
            rem_op[0]<=remainder_op;
        end
    end

    for (genvar s=0;s<STAGES;s++) begin : stage
        localparam integer unsigned BITS=(32-s*DIVIDER_AUTO_PIPE<DIVIDER_AUTO_PIPE) ? 32-s*DIVIDER_AUTO_PIPE : DIVIDER_AUTO_PIPE;
        localparam integer unsigned N=s*DIVIDER_AUTO_PIPE+BITS;
        localparam integer unsigned DIGITS=1<<BITS;
        logic [N-1:0] shifted;
        logic [N:0] trial [0:DIGITS-1];
        logic [DIGITS:0] ge;
        logic [DIGITS-1:0] choose;
        logic [N-1:0] rem_next;
        logic [BITS-1:0] digit_next;
        assign shifted=(N'(remainder_value[s])<<BITS) |
                       N'(dividend[s][31-s*DIVIDER_AUTO_PIPE -: BITS]);
        assign trial[0]={1'b0,shifted};
        assign ge[0]=1'b1;
        assign ge[DIGITS]=1'b0;
        for (genvar k=1;k<DIGITS;k++) begin : subtract
            assign trial[k]={1'b0,shifted}-{1'b0,multiple[s][k][N-1:0]};
            assign ge[k]=~trial[k][N] && !(|multiple[s][k][MW-1:N]);
        end
        for (genvar k=0;k<DIGITS;k++) begin : select_digit
            assign choose[k]=ge[k] && !ge[k+1];
        end
        // Adjacent comparison flags produce a one-hot select, avoiding a
        // priority mux chain across all candidate quotient digits.
        always_comb begin
            rem_next='0;
            digit_next='0;
            for (int unsigned k = 0;k<DIGITS;k++) begin
                rem_next |= trial[k][N-1:0] & {N{choose[k]}};
                digit_next |= BITS'(k) & {BITS{choose[k]}};
            end
        end
        if (s == STAGES-1) begin : final_registered
            // The last digit step registers the raw result. Sign correction and
            // quotient/remainder selection happen in the following cycle, in
            // front of the lane's capture register.
            always_ff @(posedge clk) begin
                if (reset) stage_valid[s+1] <= 1'b0;
                else if (!stall || s+2>ITERATION_INDEX) stage_valid[s+1] <= stage_valid[s];
                else if (s+3>ITERATION_INDEX) stage_valid[s+1] <= 1'b0;
            end
            always_ff @(posedge clk) begin
                if (!stall || s+2>ITERATION_INDEX) begin
                    final_quotient <= (quotient[s]<<BITS) | 32'(digit_next);
                    final_remainder <= 32'(rem_next);
                    final_q_neg <= q_neg[s];
                    final_r_neg <= r_neg[s];
                    final_rem_op <= rem_op[s];
                end
            end
        end else begin : registered_stage
            always_ff @(posedge clk) begin
                if (reset) stage_valid[s+1] <= 1'b0;
                else if (!stall || s+2>ITERATION_INDEX) stage_valid[s+1] <= stage_valid[s];
                // Clear the held boundary after its downstream stage consumes it.
                else if (s+3>ITERATION_INDEX) stage_valid[s+1] <= 1'b0;
            end
            always_ff @(posedge clk) begin
                if (!stall || s+2>ITERATION_INDEX) begin
                    for (int unsigned k = 0;k<CHOICES;k++) multiple[s+1][k]<=multiple[s][k];
                    dividend[s+1]<=dividend[s];
                    quotient[s+1]<=(quotient[s]<<BITS) | 32'(digit_next);
                    remainder_value[s+1]<=32'(rem_next);
                    q_neg[s+1]<=q_neg[s];
                    r_neg[s+1]<=r_neg[s];
                    rem_op[s+1]<=rem_op[s];
                end
            end
        end
    end
    wire [31:0] corrected_q=final_q_neg ? -final_quotient : final_quotient;
    wire [31:0] corrected_r=final_r_neg ? -final_remainder : final_remainder;
    assign data=final_rem_op ? corrected_r : corrected_q;
endmodule

