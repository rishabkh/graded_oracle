module qualified_startup_por #(
    parameter [63:0] HOLD_CYCLES = 64'd6
) (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        i_ce,
    input  wire        clock_stable,
    output wire        reset_asserted,
    output wire        arm_valid,
    output wire        start_valid,
    output reg  [63:0] arm_cycle,
    output reg  [63:0] start_cycle,
    output reg  [63:0] finish_cycle,
    output reg  [63:0] stable_count
);
    // Three ordered milestones require at least three stable cycles.
    localparam [63:0] EFFECTIVE_HOLD =
        (HOLD_CYCLES < 64'd3) ? 64'd3 : HOLD_CYCLES;

    localparam [1:0] WAIT_STABLE = 2'd0;
    localparam [1:0] ARMED       = 2'd1;
    localparam [1:0] COUNTING    = 2'd2;
    localparam [1:0] RELEASED    = 2'd3;

    reg [1:0]  phase;
    reg [63:0] ticks;
    reg [63:0] remaining;

    assign reset_asserted = (phase != RELEASED);
    assign arm_valid = (phase != WAIT_STABLE);
    assign start_valid = (phase == COUNTING) || (phase == RELEASED);

    initial begin
        phase        = WAIT_STABLE;
        ticks        = 64'd0;
        remaining    = 64'd0;
        stable_count = 64'd0;
        arm_cycle    = 64'd0;
        start_cycle  = 64'd0;
        finish_cycle = 64'd0;
    end

    // Autonomous qualification: the first stable cycle arms, the second
    // starts, and the programmed final stable cycle finishes. An unstable
    // sample restarts qualification. Timestamps use modulo-64-bit arithmetic.
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            phase        <= WAIT_STABLE;
            ticks        <= 64'd0;
            remaining    <= 64'd0;
            stable_count <= 64'd0;
            arm_cycle    <= 64'd0;
            start_cycle  <= 64'd0;
            finish_cycle <= 64'd0;
        end else if (i_ce) begin
            if (!clock_stable) begin
                phase        <= WAIT_STABLE;
                ticks        <= ticks + 64'd1;
                remaining    <= 64'd0;
                stable_count <= 64'd0;
                arm_cycle    <= 64'd0;
                start_cycle  <= 64'd0;
                finish_cycle <= 64'd0;
            end else begin
                case (phase)
                    WAIT_STABLE: begin
                        phase        <= ARMED;
                        ticks        <= ticks + 64'd1;
                        arm_cycle    <= ticks;
                        stable_count <= 64'd1;
                        remaining    <= EFFECTIVE_HOLD - 64'd1;
                    end
                    ARMED: begin
                        phase        <= COUNTING;
                        ticks        <= ticks + 64'd1;
                        start_cycle  <= ticks;
                        stable_count <= stable_count + 64'd1;
                        remaining    <= remaining - 64'd1;
                    end
                    COUNTING: begin
                        ticks        <= ticks + 64'd1;
                        stable_count <= stable_count + 64'd1;
                        remaining    <= remaining - 64'd1;
                        if (remaining == 64'd1) begin
                            phase        <= RELEASED;
                            finish_cycle <= ticks;
                        end
                    end
                    RELEASED: begin
                        // Hold the completed diagnostic record until unstable.
                    end
                endcase
            end
        end
    end

    // Global chain precedence: start follows arm by one stable cycle;
    // finish follows that start by the rest of the programmed interval.
    always @(*) begin
        if ((phase == COUNTING) || (phase == RELEASED))
            assert (
                ((start_cycle - arm_cycle) == 64'd1) &&
                ((phase != RELEASED) ||
                 ((finish_cycle - start_cycle) ==
                  (EFFECTIVE_HOLD - 64'd2)))
            );
    end
endmodule