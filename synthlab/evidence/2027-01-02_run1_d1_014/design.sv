module scope_jk_phase_monitor #(
    parameter integer WORD_W = 64
) (
    input  wire                  clk,
    input  wire                  in_valid,
    output wire                  in_ready,
    input  wire                  in_config,
    input  wire [WORD_W-1:0]     in_data,
    output wire                  out_valid,
    input  wire                  out_ready,
    output wire [WORD_W-1:0]     out_data,
    output reg                   out_config,
    output wire [3:0]            phase_hit,
    input  wire                  peer_valid,
    output wire                  peer_ready,
    input  wire [WORD_W-1:0]     peer_data,
    output wire                  out_peer,
    output wire [WORD_W-1:0]     out_peer_span,
    output wire [1:0]            peer_phase_hit
);
    localparam [WORD_W-1:0] ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] ONE  = {{(WORD_W-1){1'b0}}, 1'b1};
    localparam [WORD_W-1:0] TWO  = ONE + ONE;
    localparam [WORD_W-1:0] THREE = TWO + ONE;
    localparam integer CHANNELS = 2, PEER_DEPTH = 7;
    localparam integer PEER_PTR_W = $clog2(PEER_DEPTH);
    localparam integer PEER_COUNT_W = $clog2(PEER_DEPTH + 1);

    reg window;
    reg [WORD_W-1:0] sample_word;
    reg [WORD_W-1:0] spacing;
    reg [WORD_W-1:0] capture_cursor;
    reg [WORD_W-1:0] arm_cursor;
    reg [WORD_W-1:0] tail_cursor;
    reg [WORD_W-1:0] drain_cursor;
    reg [WORD_W-1:0] peer_word [0:PEER_DEPTH-1];
    reg [WORD_W-1:0] peer_span [0:PEER_DEPTH-1];
    reg [WORD_W-1:0] endpoint_span;
    reg [PEER_PTR_W-1:0] peer_rd, peer_wr;
    reg [PEER_COUNT_W-1:0] peer_count;
    reg [$clog2(CHANNELS)-1:0] turn;
    reg locked, locked_peer, sample_config;
    integer entry;
    wire choose_peer = locked ? locked_peer :
                       ((peer_count != 0) && (!window || turn == 1'b1));

    assign in_ready = !window;
    assign out_valid = choose_peer ? (peer_count != 0) : window;
    assign out_data = choose_peer ? peer_word[peer_rd] : sample_word;
    assign peer_ready = peer_count < PEER_DEPTH;
    assign out_peer = choose_peer;
    assign out_peer_span = peer_span[peer_rd];
    assign peer_phase_hit[0] = peer_word[peer_rd] == ZERO;
    assign peer_phase_hit[1] = peer_word[peer_rd] == peer_span[peer_rd];
    always @(*) out_config = choose_peer ? 1'b0 : sample_config;

    wire take = in_valid && in_ready;
    wire give = out_valid && out_ready && !choose_peer;
    wire peer_push = peer_valid && peer_ready;
    wire peer_pop = out_valid && out_ready && choose_peer;

    // Configuration words select a nonzero phase spacing and are echoed.
    // Other words are observed tags and advance each phase cursor once.
    wire [WORD_W-1:0] cfg_spacing = (in_data == ZERO) ? ONE : in_data;
    wire [WORD_W-1:0] cfg_twice = cfg_spacing + cfg_spacing;
    wire [WORD_W-1:0] cfg_thrice = cfg_twice + cfg_spacing;

    wire [WORD_W-1:0] capture_toggle;
    wire [WORD_W-1:0] arm_toggle;
    wire [WORD_W-1:0] tail_toggle;
    wire [WORD_W-1:0] drain_toggle;

    // Explicit gated JK excitation: configuration uses set/reset;
    // ordinary observations use J=K=carry for hold/toggle counting.
    wire [WORD_W-1:0] capture_j = in_config ? ZERO : capture_toggle;
    wire [WORD_W-1:0] capture_k = in_config ? ~ZERO : capture_toggle;
    wire [WORD_W-1:0] arm_j = in_config ? cfg_spacing : arm_toggle;
    wire [WORD_W-1:0] arm_k = in_config ? ~cfg_spacing : arm_toggle;
    wire [WORD_W-1:0] tail_j = in_config ? cfg_twice : tail_toggle;
    wire [WORD_W-1:0] tail_k = in_config ? ~cfg_twice : tail_toggle;
    wire [WORD_W-1:0] drain_j = in_config ? cfg_thrice : drain_toggle;
    wire [WORD_W-1:0] drain_k = in_config ? ~cfg_thrice : drain_toggle;

    initial begin
        window = 1'b0;
        sample_word = ZERO;
        sample_config = 1'b0;
        spacing = ONE;
        capture_cursor = ZERO;
        arm_cursor = ONE;
        tail_cursor = TWO;
        drain_cursor = THREE;
        endpoint_span = THREE;
        peer_rd = 0;
        peer_wr = 0;
        peer_count = 0;
        turn = 0;
        locked = 1'b0;
        locked_peer = 1'b0;
        for (entry = 0; entry < PEER_DEPTH; entry = entry + 1) begin
            peer_word[entry] = ZERO;
            peer_span[entry] = ZERO;
        end
    end

    always @(posedge clk) begin
        if (peer_push) begin
            peer_word[peer_wr] <= peer_data;
            peer_span[peer_wr] <= endpoint_span;
            peer_wr <= (peer_wr == PEER_DEPTH-1) ? 0 : peer_wr + 1'b1;
        end
        if (peer_pop)
            peer_rd <= (peer_rd == PEER_DEPTH-1) ? 0 : peer_rd + 1'b1;
        case ({peer_push, peer_pop})
            2'b10: peer_count <= peer_count + 1'b1;
            2'b01: peer_count <= peer_count - 1'b1;
        endcase
        if (out_valid && !out_ready && !locked) begin
            locked <= 1'b1;
            locked_peer <= choose_peer;
        end
        if (out_valid && out_ready) begin
            locked <= 1'b0;
            turn <= choose_peer ? 1'b0 : 1'b1;
        end
    end
    always @(*) begin
        assert (!(out_peer && (peer_count != 0)) ||
                !((out_data == ZERO) && (out_data == out_peer_span)));
    end

    genvar bit_index;
    generate
        for (bit_index = 0; bit_index < WORD_W; bit_index = bit_index + 1) begin : jk_bank
            if (bit_index == 0) begin : least_bit
                assign capture_toggle[bit_index] = 1'b1;
                assign arm_toggle[bit_index] = 1'b1;
                assign tail_toggle[bit_index] = 1'b1;
                assign drain_toggle[bit_index] = 1'b1;
            end else begin : upper_bit
                assign capture_toggle[bit_index] = &capture_cursor[bit_index-1:0];
                assign arm_toggle[bit_index] = &arm_cursor[bit_index-1:0];
                assign tail_toggle[bit_index] = &tail_cursor[bit_index-1:0];
                assign drain_toggle[bit_index] = &drain_cursor[bit_index-1:0];
            end

            always @(posedge clk) begin
                if (take) begin
                    capture_cursor[bit_index] <=
                        (capture_j[bit_index] & ~capture_cursor[bit_index]) |
                        (~capture_k[bit_index] & capture_cursor[bit_index]);
                    arm_cursor[bit_index] <=
                        (arm_j[bit_index] & ~arm_cursor[bit_index]) |
                        (~arm_k[bit_index] & arm_cursor[bit_index]);
                    tail_cursor[bit_index] <=
                        (tail_j[bit_index] & ~tail_cursor[bit_index]) |
                        (~tail_k[bit_index] & tail_cursor[bit_index]);
                    drain_cursor[bit_index] <=
                        (drain_j[bit_index] & ~drain_cursor[bit_index]) |
                        (~drain_k[bit_index] & drain_cursor[bit_index]);
                end
            end
        end
    endgenerate

    always @(posedge clk) begin
        if (take) begin
            sample_word <= in_data;
            sample_config <= in_config;
            window <= 1'b1;
            if (in_config) begin
                spacing <= cfg_spacing;
                endpoint_span <= cfg_thrice;
            end
        end else if (give) begin
            window <= 1'b0;
        end
    end

    assign phase_hit[0] = sample_word == capture_cursor;
    assign phase_hit[1] = sample_word == arm_cursor;
    assign phase_hit[2] = sample_word == tail_cursor;
    assign phase_hit[3] = sample_word == drain_cursor;

    // The capture-to-delivery window can open and close repeatedly.
    // Endpoint separation is three nonzero spacings modulo 2**WORD_W;
    // multiplication by the odd constant three cannot turn it into zero.
    assert property (!window || !(phase_hit[0] && phase_hit[3]));
endmodule