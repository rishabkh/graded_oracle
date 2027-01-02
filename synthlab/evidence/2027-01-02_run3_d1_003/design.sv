module dq_eye_center_stream #(
    parameter integer LANES = 2,
    parameter integer WORD_W = 16,
    parameter [WORD_W-1:0] TAP_COUNT = 16'd8,
    parameter integer SAMPLE_DEPTH = 4
) (
    input  wire clk,
    input  wire rst_n,

    input  wire req_valid,
    output wire req_ready,
    input  wire [1:0] req_cmd,
    input  wire [WORD_W-1:0] req_pattern,
    input  wire [LANES*WORD_W-1:0] dq_words,

    output reg  rsp_valid,
    input  wire rsp_ready,
    output wire rsp_finish,
    output wire [LANES-1:0] rsp_eye_found,
    output wire [LANES*WORD_W-1:0] rsp_left_edges,
    output wire [LANES*WORD_W-1:0] rsp_right_edges,
    output wire [LANES*WORD_W-1:0] rsp_centers,
    output wire [LANES*WORD_W-1:0] dq_capture_delays,

    output reg [1:0] phase,
    output reg [WORD_W-1:0] capture_tap,
    output reg [WORD_W-1:0] arm_count,
    output reg [WORD_W-1:0] start_count,
    output reg [WORD_W-1:0] edge_count,
    output reg [WORD_W-1:0] finish_count,
    output wire [WORD_W-1:0] acquisition_tap,
    output wire [$clog2(SAMPLE_DEPTH):0] sample_buffered,
    output wire sample_full,
    output wire sample_empty,
    output wire acquisition_complete,
    output reg rsp_is_sample,
    output reg [LANES-1:0] rsp_sample_pass
);
    localparam [1:0] CMD_ARM    = 2'b00;
    localparam [1:0] CMD_START  = 2'b01;
    localparam [1:0] CMD_SAMPLE = 2'b10;

    localparam [1:0] PH_IDLE   = 2'b00;
    localparam [1:0] PH_ARMED  = 2'b01;
    localparam [1:0] PH_SWEEP  = 2'b10;
    localparam [1:0] PH_RESULT = 2'b11;
    localparam [WORD_W-1:0] LAST_TAP = TAP_COUNT - 16'd1;

    reg scope_active;
    reg [WORD_W-1:0] expected_pattern;
    reg [LANES-1:0] eye_seen;
    reg [LANES-1:0] eye_closed;
    reg [WORD_W-1:0] left_edge [0:LANES-1];
    reg [WORD_W-1:0] right_edge [0:LANES-1];
    reg [WORD_W-1:0] center_delay [0:LANES-1];

    localparam integer SAMPLE_AW = $clog2(SAMPLE_DEPTH);
    reg [SAMPLE_AW:0] sample_wr_ptr;
    reg [SAMPLE_AW:0] sample_rd_ptr;
    reg [WORD_W-1:0] sample_taps [0:SAMPLE_DEPTH-1];
    reg [WORD_W-1:0] sample_words [0:SAMPLE_DEPTH-1][0:LANES-1];
    reg sample_stage_valid;
    reg [WORD_W-1:0] sample_stage_tap;
    reg [WORD_W-1:0] sample_stage_words [0:LANES-1];
    reg [WORD_W-1:0] issued_taps;
    wire [LANES-1:0] sample_lane_pass;
    wire [SAMPLE_AW:0] sample_used =
        sample_wr_ptr - sample_rd_ptr;

    assign sample_empty = (sample_wr_ptr == sample_rd_ptr);
    assign sample_full =
        (sample_wr_ptr[SAMPLE_AW] != sample_rd_ptr[SAMPLE_AW]) &&
        (sample_wr_ptr[SAMPLE_AW-1:0] == sample_rd_ptr[SAMPLE_AW-1:0]);
    assign sample_buffered = sample_used +
        {{SAMPLE_AW{1'b0}}, sample_stage_valid};
    assign acquisition_complete = (issued_taps == TAP_COUNT);
    assign acquisition_tap =
        acquisition_complete ? LAST_TAP : issued_taps;

    // Every accepted operation produces exactly one status response.
    // ARM supplies the known training word. START begins the sweep.
    // SAMPLE supplies one captured training word per lane at acquisition_tap.
    // Acquisition may run ahead while earlier status responses wait.
    // Responses do not require another operation to become valid.
    wire command_allowed =
        ((phase == PH_IDLE)  && (req_cmd == CMD_ARM)) ||
        ((phase == PH_ARMED) && (req_cmd == CMD_START)) ||
        ((phase == PH_SWEEP) && (req_cmd == CMD_SAMPLE));

    assign req_ready = command_allowed &&
        ((phase == PH_SWEEP) ?
         (!sample_full && !acquisition_complete) : !rsp_valid);
    wire take_req = req_valid && req_ready;
    wire sample_push = take_req && (phase == PH_SWEEP);
    wire sample_pop = sample_stage_valid && !rsp_valid &&
        (phase == PH_SWEEP);
    wire sample_fetch = !sample_empty &&
        (!sample_stage_valid || sample_pop);
    wire run_command = sample_pop ||
        (take_req && (phase != PH_SWEEP));
    assign rsp_finish = (phase == PH_RESULT);
    assign rsp_eye_found = eye_seen;

    generate
        for (genvar g = 0; g < LANES; g = g + 1) begin : lane_outputs
            assign sample_lane_pass[g] =
                (sample_stage_words[g] == expected_pattern);
            assign rsp_left_edges[g*WORD_W +: WORD_W] = left_edge[g];
            assign rsp_right_edges[g*WORD_W +: WORD_W] = right_edge[g];
            assign rsp_centers[g*WORD_W +: WORD_W] = center_delay[g];
            assign dq_capture_delays[g*WORD_W +: WORD_W] =
                (phase == PH_SWEEP) ? acquisition_tap : center_delay[g];
        end
    endgenerate

    initial begin
        sample_wr_ptr = {(SAMPLE_AW+1){1'b0}};
        sample_rd_ptr = {(SAMPLE_AW+1){1'b0}};
        sample_stage_valid = 1'b0;
        sample_stage_tap = 16'd0;
        issued_taps = 16'd0;
        rsp_is_sample = 1'b0;
        rsp_sample_pass = {LANES{1'b0}};
        for (integer s = 0; s < SAMPLE_DEPTH; s = s + 1) begin
            sample_taps[s] = 16'd0;
            for (integer b = 0; b < LANES; b = b + 1) begin
                sample_words[s][b] = 16'd0;
            end
        end
        for (integer b = 0; b < LANES; b = b + 1) begin
            sample_stage_words[b] = 16'd0;
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            sample_wr_ptr <= {(SAMPLE_AW+1){1'b0}};
            sample_rd_ptr <= {(SAMPLE_AW+1){1'b0}};
            sample_stage_valid <= 1'b0;
            sample_stage_tap <= 16'd0;
            issued_taps <= 16'd0;
            rsp_is_sample <= 1'b0;
            rsp_sample_pass <= {LANES{1'b0}};
            for (integer s = 0; s < SAMPLE_DEPTH; s = s + 1) begin
                sample_taps[s] <= 16'd0;
                for (integer b = 0; b < LANES; b = b + 1) begin
                    sample_words[s][b] <= 16'd0;
                end
            end
            for (integer b = 0; b < LANES; b = b + 1) begin
                sample_stage_words[b] <= 16'd0;
            end
        end else begin
            if (take_req &&
                (phase != PH_SWEEP)) begin
                issued_taps <= 16'd0;
            end
            if (sample_push) begin
                issued_taps <= issued_taps + 16'd1;
                sample_wr_ptr <= sample_wr_ptr + 1'b1;
                sample_taps[sample_wr_ptr[SAMPLE_AW-1:0]] <= issued_taps;
                for (integer b = 0; b < LANES; b = b + 1) begin
                    sample_words[sample_wr_ptr[SAMPLE_AW-1:0]][b] <=
                        dq_words[b*WORD_W +: WORD_W];
                end
            end
            if (sample_pop) begin
                sample_stage_valid <= 1'b0;
            end
            if (sample_fetch) begin
                sample_rd_ptr <= sample_rd_ptr + 1'b1;
                sample_stage_valid <= 1'b1;
                sample_stage_tap <=
                    sample_taps[sample_rd_ptr[SAMPLE_AW-1:0]];
                for (integer b = 0; b < LANES; b = b + 1) begin
                    sample_stage_words[b] <=
                        sample_words[sample_rd_ptr[SAMPLE_AW-1:0]][b];
                end
            end
            if (run_command) begin
                rsp_is_sample <= sample_pop;
                if (sample_pop)
                    rsp_sample_pass <= sample_lane_pass;
                else
                    rsp_sample_pass <= {LANES{1'b0}};
            end
        end
    end

    initial begin
        phase = PH_IDLE;
        scope_active = 1'b0;
        capture_tap = 16'd0;
        expected_pattern = 16'd0;
        eye_seen = {LANES{1'b0}};
        eye_closed = {LANES{1'b0}};
        arm_count = 16'd0;
        start_count = 16'd0;
        edge_count = 16'd0;
        finish_count = 16'd0;
        rsp_valid = 1'b0;
        for (integer b = 0; b < LANES; b = b + 1) begin
            left_edge[b] = 16'd0;
            right_edge[b] = 16'd0;
            center_delay[b] = 16'd0;
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            phase <= PH_IDLE;
            scope_active <= 1'b0;
            capture_tap <= 16'd0;
            expected_pattern <= 16'd0;
            eye_seen <= {LANES{1'b0}};
            eye_closed <= {LANES{1'b0}};
            arm_count <= 16'd0;
            start_count <= 16'd0;
            edge_count <= 16'd0;
            finish_count <= 16'd0;
            rsp_valid <= 1'b0;
            for (integer b = 0; b < LANES; b = b + 1) begin
                left_edge[b] <= 16'd0;
                right_edge[b] <= 16'd0;
                center_delay[b] <= 16'd0;
            end
        end else begin
            if (rsp_valid && rsp_ready) begin
                rsp_valid <= 1'b0;
                if (phase == PH_RESULT) begin
                    phase <= PH_IDLE;
                    finish_count <= finish_count + 16'd1;
                    // R: retirement of the final calibration response.
                    scope_active <= 1'b0;
                end
            end

            if (run_command) begin
                rsp_valid <= 1'b1;
                case (phase)
                    PH_IDLE: begin
                        phase <= PH_ARMED;
                        arm_count <= arm_count + 16'd1;
                        // Q: an accepted ARM opens the persistent scope.
                        scope_active <= 1'b1;
                        expected_pattern <= req_pattern;
                        capture_tap <= 16'd0;
                        eye_seen <= {LANES{1'b0}};
                        eye_closed <= {LANES{1'b0}};
                        for (integer b = 0; b < LANES; b = b + 1) begin
                            left_edge[b] <= 16'd0;
                            right_edge[b] <= 16'd0;
                            center_delay[b] <= 16'd0;
                        end
                    end

                    PH_ARMED: begin
                        phase <= PH_SWEEP;
                        start_count <= start_count + 16'd1;
                        capture_tap <= 16'd0;
                    end

                    PH_SWEEP: begin
                        // Find the first contiguous passing eye per lane.
                        // A later passing island cannot overwrite that eye.
                        for (integer b = 0; b < LANES; b = b + 1) begin
                            if (!eye_closed[b]) begin
                                if (sample_lane_pass[b]) begin
                                    eye_seen[b] <= 1'b1;
                                    right_edge[b] <= sample_stage_tap;
                                    if (!eye_seen[b]) begin
                                        left_edge[b] <= sample_stage_tap;
                                        center_delay[b] <= sample_stage_tap;
                                    end else begin
                                        // Overflow-free floor((left + right)/2).
                                        center_delay[b] <=
                                            (left_edge[b] & sample_stage_tap) +
                                            ((left_edge[b] ^ sample_stage_tap) >> 16'd1);
                                    end
                                end else if (eye_seen[b]) begin
                                    eye_closed[b] <= 1'b1;
                                end
                            end
                            if (sample_stage_tap == LAST_TAP)
                                eye_closed[b] <= 1'b1;
                        end

                        if (sample_stage_tap == LAST_TAP) begin
                            phase <= PH_RESULT;
                            edge_count <= edge_count + 16'd1;
                        end else begin
                            capture_tap <= sample_stage_tap + 16'd1;
                        end
                    end

                    default: begin end
                endcase
            end
        end
    end

    always @(*) begin
        if (sample_pop)
            assert (sample_stage_tap == capture_tap);
    end

    // Modulo-WORD_W ordinals identify the arm/start/finish chain.
    // A visible start must have its matching arm. A visible finish must
    // have both preceding stages for the next unretired calibration.
    assert property (
        !scope_active ||
        (((phase != PH_SWEEP) || (arm_count == start_count)) &&
         ((phase != PH_RESULT) ||
          ((arm_count == finish_count + 16'd1) &&
           (start_count == finish_count + 16'd1))))
    );
endmodule
