module dq_eye_center_stream #(
    parameter integer LANES = 2,
    parameter integer WORD_W = 16,
    parameter [WORD_W-1:0] TAP_COUNT = 16'd8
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
    output reg [WORD_W-1:0] finish_count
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

    // Every accepted operation produces exactly one status response.
    // ARM supplies the known training word. START begins the sweep.
    // SAMPLE supplies one captured training word per lane at capture_tap.
    // Responses do not require another operation to become valid.
    wire command_allowed =
        ((phase == PH_IDLE)  && (req_cmd == CMD_ARM)) ||
        ((phase == PH_ARMED) && (req_cmd == CMD_START)) ||
        ((phase == PH_SWEEP) && (req_cmd == CMD_SAMPLE));

    assign req_ready = !rsp_valid && command_allowed;
    wire take_req = req_valid && req_ready;
    assign rsp_finish = (phase == PH_RESULT);
    assign rsp_eye_found = eye_seen;

    generate
        for (genvar g = 0; g < LANES; g = g + 1) begin : lane_outputs
            assign rsp_left_edges[g*WORD_W +: WORD_W] = left_edge[g];
            assign rsp_right_edges[g*WORD_W +: WORD_W] = right_edge[g];
            assign rsp_centers[g*WORD_W +: WORD_W] = center_delay[g];
            assign dq_capture_delays[g*WORD_W +: WORD_W] =
                (phase == PH_SWEEP) ? capture_tap : center_delay[g];
        end
    endgenerate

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

            if (take_req) begin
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
                                if (dq_words[b*WORD_W +: WORD_W] == expected_pattern) begin
                                    eye_seen[b] <= 1'b1;
                                    right_edge[b] <= capture_tap;
                                    if (!eye_seen[b]) begin
                                        left_edge[b] <= capture_tap;
                                        center_delay[b] <= capture_tap;
                                    end else begin
                                        // Overflow-free floor((left + right)/2).
                                        center_delay[b] <=
                                            (left_edge[b] & capture_tap) +
                                            ((left_edge[b] ^ capture_tap) >> 16'd1);
                                    end
                                end else if (eye_seen[b]) begin
                                    eye_closed[b] <= 1'b1;
                                end
                            end
                            if (capture_tap == LAST_TAP)
                                eye_closed[b] <= 1'b1;
                        end

                        if (capture_tap == LAST_TAP) begin
                            phase <= PH_RESULT;
                            edge_count <= edge_count + 16'd1;
                        end else begin
                            capture_tap <= capture_tap + 16'd1;
                        end
                    end

                    default: begin end
                endcase
            end
        end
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
