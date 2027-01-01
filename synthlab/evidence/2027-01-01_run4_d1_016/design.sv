module activation_reciprocal_queue #(
    parameter integer DEPTH = 64,
    parameter [7:0] ITERATIONS = 8'd8
) (
    input  wire       clk,
    input  wire       ce,
    input  wire       in_valid,
    output wire       in_ready,
    input  wire [7:0] in_scale,
    output wire       out_valid,
    input  wire       out_ready,
    output wire [7:0] out_gain,
    input  wire       peer_in_valid,
    output wire       peer_in_ready,
    input  wire [7:0] peer_in_value,
    input  wire [7:0] peer_in_factor,
    output wire       peer_out_valid,
    input  wire       peer_out_ready,
    output wire [7:0] peer_out_value
);
    localparam [7:0] ONE = 8'd64;
    localparam [7:0] TWO = 8'd128;
    localparam [7:0] DEPTH_COUNT = DEPTH;
    localparam [8:0] DEPTH_EXT = DEPTH;
    localparam integer CHANNELS = 2;
    localparam integer PEER_DEPTH = 4;
    localparam integer LANE_W = $clog2(CHANNELS);
    localparam integer PEER_PTR_W = $clog2(PEER_DEPTH);
    localparam integer PEER_COUNT_W = $clog2(PEER_DEPTH + 1);

    // Normalized Q2.6 denominators waiting for the reciprocal engine.
    reg [7:0] denom_queue [0:DEPTH-1];
    reg [7:0] rd_ptr;
    reg [7:0] wr_ptr;
    reg [7:0] fifo_count;

    reg [7:0] numerator;
    reg [7:0] denominator;
    reg [7:0] factor;
    reg [7:0] iteration;
    reg [7:0] result;
    reg busy;
    reg result_pending;
    reg armed;
    reg past_valid;
    reg [7:0] peer_value_queue [0:PEER_DEPTH-1];
    reg [7:0] peer_factor_queue [0:PEER_DEPTH-1];
    reg [PEER_PTR_W-1:0] peer_rd, peer_wr;
    reg [PEER_COUNT_W-1:0] peer_count;
    reg [7:0] peer_result;
    reg peer_pending;
    reg [LANE_W-1:0] mul_turn;

    initial begin
        rd_ptr = 8'd0;
        wr_ptr = 8'd0;
        fifo_count = 8'd0;
        numerator = ONE;
        denominator = ONE;
        factor = ONE;
        iteration = 8'd0;
        result = 8'd0;
        busy = 1'b0;
        result_pending = 1'b0;
        armed = 1'b0;
        past_valid = 1'b0;
        peer_rd = {PEER_PTR_W{1'b0}};
        peer_wr = {PEER_PTR_W{1'b0}};
        peer_count = {PEER_COUNT_W{1'b0}};
        peer_result = 8'd0;
        peer_pending = 1'b0;
        mul_turn = 1'b1;
    end

    genvar g;
    generate
        for (g = 0; g < DEPTH; g = g + 1) begin : init_queue
            initial denom_queue[g] = ONE;
        end
        for (g = 0; g < PEER_DEPTH; g = g + 1) begin : init_peer_queue
            initial peer_value_queue[g] = 8'd0;
            initial peer_factor_queue[g] = 8'd0;
        end
    endgenerate

    // Handshakes count only on enabled cycles.
    assign in_ready = ce && (fifo_count < DEPTH_COUNT);
    assign out_valid = ce && result_pending;
    assign out_gain = result;
    assign peer_in_ready = ce && (peer_count < PEER_DEPTH);
    assign peer_out_valid = ce && peer_pending;
    assign peer_out_value = peer_result;

    wire enqueue = in_valid && in_ready;
    wire launch = !busy && !result_pending && (fifo_count != 8'd0);
    wire [7:0] normalized_scale = ONE | (in_scale & 8'd63);

    // The multiplier and retirement path share the numerator register.
    wire multiply_grant = busy && (denominator != ONE)
                              && (iteration < ITERATIONS);
    wire retire_grant = busy && ((factor == ONE)
                              || (iteration == ITERATIONS));
    wire port_collision = multiply_grant && retire_grant;
    wire peer_push = peer_in_valid && peer_in_ready;
    wire peer_room = !peer_pending || peer_out_ready;
    wire peer_request = (peer_count != 0) && peer_room;
    wire choose_peer = peer_request && (!multiply_grant || mul_turn);
    wire peer_grant = ce && choose_peer;
    wire [7:0] mul_a = choose_peer ? peer_value_queue[peer_rd] : numerator;
    wire [7:0] mul_b = choose_peer ? peer_factor_queue[peer_rd] : factor;

    // Goldschmidt division: N advances as N*F, D as D*F.
    // The factor has its own recurrence F' = 2 - (2-F)*F.
    wire [7:0] factor_complement = TWO - factor;
    wire [15:0] numerator_product = mul_a * mul_b;
    wire [15:0] denominator_product = denominator * factor;
    wire [15:0] factor_product = factor_complement * factor;
    wire [7:0] next_numerator =
        (numerator_product + 16'd32) >> 8'd6;
    wire [7:0] next_denominator =
        (denominator_product + 16'd32) >> 8'd6;
    wire [7:0] next_factor =
        TWO - ((factor_product + 16'd32) >> 8'd6);

    always @(posedge clk) begin
        if (ce) begin
            past_valid <= 1'b1;

            if (peer_push) begin
                peer_value_queue[peer_wr] <= peer_in_value;
                peer_factor_queue[peer_wr] <= peer_in_factor;
                peer_wr <= (peer_wr == PEER_DEPTH - 1) ? {PEER_PTR_W{1'b0}} : peer_wr + 1'b1;
            end
            if (peer_grant)
                peer_rd <= (peer_rd == PEER_DEPTH - 1) ? {PEER_PTR_W{1'b0}} : peer_rd + 1'b1;
            case ({peer_push, peer_grant})
                2'b10: peer_count <= peer_count + 1'b1;
                2'b01: peer_count <= peer_count - 1'b1;
            endcase
            if (peer_pending && peer_out_ready)
                peer_pending <= 1'b0;
            if (peer_grant) begin
                peer_result <= next_numerator;
                peer_pending <= 1'b1;
            end
            // Retain a losing primary request's turn until it is served.
            if (multiply_grant)
                mul_turn <= !choose_peer;

            if (enqueue) begin
                denom_queue[wr_ptr] <= normalized_scale;
                if (wr_ptr == DEPTH_COUNT - 8'd1)
                    wr_ptr <= 8'd0;
                else
                    wr_ptr <= wr_ptr + 8'd1;
            end

            // Launch is autonomous; no subsequent input is needed.
            if (launch) begin
                numerator <= ONE;
                denominator <= denom_queue[rd_ptr];
                factor <= TWO - denom_queue[rd_ptr];
                iteration <= 8'd0;
                busy <= 1'b1;
                armed <= 1'b1;
                if (rd_ptr == DEPTH_COUNT - 8'd1)
                    rd_ptr <= 8'd0;
                else
                    rd_ptr <= rd_ptr + 8'd1;
            end

            case ({enqueue, launch})
                2'b10: fifo_count <= fifo_count + 8'd1;
                2'b01: fifo_count <= fifo_count - 8'd1;
                default: fifo_count <= fifo_count;
            endcase

            if (result_pending && out_ready)
                result_pending <= 1'b0;

            if (multiply_grant && !choose_peer) begin
                numerator <= next_numerator;
                denominator <= next_denominator;
                factor <= next_factor;
                iteration <= iteration + 8'd1;
            end

            if (retire_grant) begin
                result <= numerator;
                result_pending <= 1'b1;
                busy <= 1'b0;
            end
        end
    end

    // After the first launch, an unchanged scope arm requires the
    // shared-register ownership collision indication to stay low and stable.
    always @(posedge clk) begin
        if (past_valid && armed && $stable(armed))
            assert (!port_collision && $stable(port_collision));
    end
    always @(posedge clk) begin
        if (past_valid && ce)
            assert (!((mul_turn == 1'b0) && retire_grant) && (peer_count <= PEER_DEPTH));
    end
endmodule
