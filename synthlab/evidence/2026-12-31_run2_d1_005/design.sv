module dco_band_sar #(
    parameter integer CODE_BITS = 16
) (
    input  wire                     clk,
    input  wire                     rst_n,
    input  wire                     ce,
    input  wire                     in_valid,
    output wire                     in_ready,
    input  wire [CODE_BITS-1:0]     requested_count,
    input  wire                     peer_in_valid,
    output wire                     peer_in_ready,
    input  wire [CODE_BITS-1:0]      peer_a, peer_b,
    output wire                     peer_out_valid,
    input  wire                     peer_out_ready,
    output reg  [CODE_BITS-1:0]      peer_sum,
    output reg                      busy,
    output reg                      out_valid,
    input  wire                     out_ready,
    output wire [CODE_BITS-1:0]     band_code
);
    localparam [CODE_BITS-1:0] ZERO_CODE = {CODE_BITS{1'b0}};
    localparam [CODE_BITS-1:0] ONE_CODE = {{(CODE_BITS-1){1'b0}}, 1'b1};
    localparam [CODE_BITS-1:0] TOP_BIT = {1'b1, {(CODE_BITS-1){1'b0}}};
    localparam [15:0] CODE_LIMIT = CODE_BITS;
    localparam [15:0] LAST_POSITION = CODE_LIMIT - 16'd1;
    localparam integer CHANNELS = 2, PEER_DEPTH = 8;
    localparam integer PEER_PTR_BITS = $clog2(PEER_DEPTH);

    reg [CODE_BITS-1:0] reference_count;
    reg [CODE_BITS-1:0] prefix_code;
    reg [CODE_BITS-1:0] trial_code;
    reg [CODE_BITS-1:0] probe_mask;
    reg [15:0]          bit_position;
    reg [CODE_BITS-1:0] measured_count;
    reg                 upper_seen;
    reg [CODE_BITS-1:0] upper_code;
    reg                 before_first_delivery;
    reg [CODE_BITS-1:0] peer_lhs [0:PEER_DEPTH-1], peer_rhs [0:PEER_DEPTH-1];
    reg [CODE_BITS-1:0] operand_a, operand_b;
    reg [PEER_PTR_BITS-1:0] peer_rd, peer_wr;
    reg [PEER_PTR_BITS:0] peer_count;
    reg [1:0] peer_phase;
    reg [$clog2(CHANNELS)-1:0] turn;
    reg peer_result_valid;
    integer k;
    wire parent_request = busy || (!out_valid && in_valid);
    wire peer_grant = (peer_phase == 2'd0) && (peer_count != 0) && !peer_result_valid && (!parent_request || (turn == 1'b1));
    wire parent_step = (peer_phase == 2'd0) && !peer_grant;
    wire peer_push = peer_in_valid && peer_in_ready;
    wire peer_pop = ce && (peer_phase == 2'd2);
    assign peer_in_ready = ce && (peer_count < PEER_DEPTH);
    assign peer_out_valid = ce && peer_result_valid;

    assign in_ready = ce && !busy && !out_valid && parent_step;
    assign band_code = prefix_code;

    wire take_trial = measured_count <= reference_count;
    wire [CODE_BITS-1:0] chosen_prefix = take_trial ? trial_code : prefix_code;
    wire [15:0] following_position = bit_position + 16'd1;
    wire [CODE_BITS-1:0] following_mask = probe_mask >> 16'd1;
    wire [CODE_BITS-1:0] following_trial = chosen_prefix | following_mask;
    wire [CODE_BITS-1:0] add_lhs = (peer_phase == 2'd1) ? operand_a :
        (peer_phase == 2'd3) ? prefix_code : chosen_prefix;
    wire [CODE_BITS-1:0] add_rhs = (peer_phase == 2'd1) ? operand_b :
        (peer_phase == 2'd3) ? (TOP_BIT >> bit_position) : (TOP_BIT >> following_position);
    wire [CODE_BITS-1:0] shared_sum = add_lhs + add_rhs;

    // Ideal additive DCO characterization model: each enabled band bit
    // contributes its binary weight in pulses per reference window.
    // The retained prefix and scheduled probe branch generate the sampled
    // count independently of the registered trial-code presentation.
    wire [CODE_BITS-1:0] following_measurement =
        shared_sum;

    initial begin
        peer_rd = 0; peer_wr = 0; peer_count = 0;
        peer_phase = 2'd0; turn = 0; peer_result_valid = 1'b0;
        operand_a = ZERO_CODE; operand_b = ZERO_CODE; peer_sum = ZERO_CODE;
        for (k = 0; k < PEER_DEPTH; k = k + 1) begin peer_lhs[k] = ZERO_CODE; peer_rhs[k] = ZERO_CODE; end
        busy                  = 1'b0;
        out_valid             = 1'b0;
        reference_count       = ZERO_CODE;
        prefix_code           = ZERO_CODE;
        trial_code            = ZERO_CODE;
        probe_mask            = ZERO_CODE;
        bit_position          = CODE_LIMIT;
        measured_count        = ZERO_CODE;
        upper_seen            = 1'b0;
        upper_code            = ZERO_CODE;
        before_first_delivery = 1'b1;
    end

    // A request starts one MSB-first search. Once accepted, it advances on
    // every enabled clock without requiring more requests or output ready.
    // The completed result remains valid and stable until acknowledged.
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            busy                  <= 1'b0;
            out_valid             <= 1'b0;
            reference_count       <= ZERO_CODE;
            prefix_code           <= ZERO_CODE;
            trial_code            <= ZERO_CODE;
            probe_mask            <= ZERO_CODE;
            bit_position          <= CODE_LIMIT;
            measured_count        <= ZERO_CODE;
            upper_seen            <= 1'b0;
            upper_code            <= ZERO_CODE;
            before_first_delivery <= 1'b1;
        end else if (ce) begin
            if ((peer_phase == 2'd1) || (peer_phase == 2'd3)) measured_count <= shared_sum;
            if (busy) begin
                if (parent_step) begin
                prefix_code    <= chosen_prefix;
                trial_code     <= following_trial;
                probe_mask     <= following_mask;
                bit_position   <= following_position;
                measured_count <= following_measurement;

                if (!take_trial) begin
                    upper_seen <= 1'b1;
                    upper_code <= trial_code;
                end

                if (bit_position == LAST_POSITION) begin
                    busy      <= 1'b0;
                    out_valid <= 1'b1;
                end
                end
            end else if (out_valid) begin
                if (out_ready) begin
                    out_valid             <= 1'b0;
                    before_first_delivery <= 1'b0;
                end
            end else if (in_valid && parent_step) begin
                busy            <= 1'b1;
                out_valid       <= 1'b0;
                reference_count <= requested_count;
                prefix_code     <= ZERO_CODE;
                trial_code      <= TOP_BIT;
                probe_mask      <= TOP_BIT;
                bit_position    <= 16'd0;
                measured_count  <= TOP_BIT;
                upper_seen      <= 1'b0;
                upper_code      <= ZERO_CODE;
            end
        end
    end
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            peer_rd <= 0; peer_wr <= 0; peer_count <= 0;
            peer_phase <= 2'd0; turn <= 0; peer_result_valid <= 1'b0;
            operand_a <= ZERO_CODE; operand_b <= ZERO_CODE; peer_sum <= ZERO_CODE;
            for (k = 0; k < PEER_DEPTH; k = k + 1) begin peer_lhs[k] <= ZERO_CODE; peer_rhs[k] <= ZERO_CODE; end
        end else if (ce) begin
            if (peer_result_valid && peer_out_ready) peer_result_valid <= 1'b0;
            if (peer_push) begin
                peer_lhs[peer_wr] <= peer_a; peer_rhs[peer_wr] <= peer_b; peer_wr <= peer_wr + 1'b1;
            end
            case ({peer_push, peer_pop})
                2'b10: peer_count <= peer_count + 1'b1;
                2'b01: peer_count <= peer_count - 1'b1;
            endcase
            if (peer_grant) begin
                operand_a <= peer_lhs[peer_rd]; operand_b <= peer_rhs[peer_rd];
                peer_phase <= 2'd1; turn <= 0;
            end else if (peer_phase == 2'd1) peer_phase <= 2'd2;
            else if (peer_phase == 2'd2) begin
                peer_sum <= measured_count; peer_result_valid <= 1'b1;
                peer_rd <= peer_rd + 1'b1; peer_phase <= 2'd3;
            end else if (peer_phase == 2'd3) peer_phase <= 2'd0;
            else if (parent_request) turn <= 1'b1;
        end
    end
    always @(posedge clk) begin
        if (ce && (peer_phase == 2'd2)) assert (measured_count == (peer_lhs[peer_rd] + peer_rhs[peer_rd]));
    end

    // Before the first result transfer, the retained code is a lower
    // bound and every recorded rejected code is a strict upper bound.
    always @(posedge clk) begin
        if (before_first_delivery) begin
            assert (prefix_code <= reference_count);
            assert (!upper_seen || (reference_count < upper_code));
        end
    end
endmodule
