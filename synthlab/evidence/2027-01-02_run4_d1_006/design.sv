module scoped_dualrail_serializer #(
    parameter [63:0] WORD_BITS = 64'd64
) (
    input  wire clk,
    input  wire rst_n,
    input  wire in_valid,
    output wire in_ready,
    input  wire [WORD_BITS-64'd1:64'd0] in_word,
    output wire out_valid,
    input  wire out_ready,
    output wire out_one,
    output wire out_zero,
    output wire out_last,
output reg  tx_bit,
input  wire peer_valid,
output wire peer_ready,
input  wire [WORD_BITS-64'd1:64'd0] peer_word,
output wire out_peer,
output reg  [WORD_BITS-64'd1:64'd0] frame_image
);
    localparam [63:0] LAST_BIT = WORD_BITS - 64'd1;
    localparam [WORD_BITS-64'd1:64'd0] FIRST_MASK = 64'd1;

    reg [WORD_BITS-64'd1:64'd0] load_word;
    reg [WORD_BITS-64'd1:64'd0] shift_word;
    reg [WORD_BITS-64'd1:64'd0] bit_mask;
    reg [63:0] bit_index;
    reg [63:0] bits_after;
    reg window;
    reg pv;
localparam CHANNELS = 2, PEER_DEPTH = 5, PTR_W = $clog2(PEER_DEPTH);
localparam BIT_W = (WORD_BITS > 64'd1) ? $clog2(WORD_BITS) : 1;
reg [WORD_BITS-64'd1:64'd0] peer_words [0:PEER_DEPTH-1];
reg [PTR_W-1:0] peer_rd, peer_wr;
reg [$clog2(PEER_DEPTH+1)-1:0] peer_count;
reg [BIT_W-1:0] peer_bit;
reg [$clog2(CHANNELS)-1:0] prefer_peer;
reg peer_active;
integer k;
wire peer_start, peer_push, peer_pop;
wire [WORD_BITS-64'd1:64'd0] image_next;

    wire load_fire;
    wire send_fire;

    // One retained word; no additional word can enter during its frame.
assign in_ready = !window && !peer_active && !(prefer_peer && (peer_count != 0));
assign out_valid = window || peer_active;
    assign load_fire = in_valid && in_ready;
assign send_fire = window && out_ready;
assign peer_ready = peer_count < PEER_DEPTH;
assign peer_push = peer_valid && peer_ready;
assign peer_start = !window && !peer_active && (peer_count != 0) && (!in_valid || prefer_peer);
assign peer_pop = peer_active && out_ready && (peer_bit == LAST_BIT);
assign out_peer = peer_active;

    // LSB-first dual-rail symbols from two distinct serializer paths.
    // The one rail uses the shifter; the zero rail selects the retained word.
assign out_one = window ? shift_word[0] : (peer_active && peer_words[peer_rd][peer_bit]);
assign out_zero = window ? ((load_word & bit_mask) == {WORD_BITS{1'b0}}) :
                          (peer_active && !peer_words[peer_rd][peer_bit]);
assign out_last = window ? (bit_index == LAST_BIT) : (peer_active && (peer_bit == LAST_BIT));
assign image_next = frame_image | (out_one ?
                    (FIRST_MASK << (window ? bit_index : peer_bit)) : {WORD_BITS{1'b0}});

    initial begin
        load_word = {WORD_BITS{1'b0}};
        shift_word = {WORD_BITS{1'b0}};
        bit_mask = FIRST_MASK;
        bit_index = 64'd0;
        bits_after = LAST_BIT;
        window = 1'b0;
        pv = 1'b0;
        tx_bit = 1'b0;
peer_rd = 0; peer_wr = 0; peer_count = 0; peer_bit = 0;
peer_active = 1'b0; prefer_peer = 1'b0; frame_image = {WORD_BITS{1'b0}};
for (k = 0; k < PEER_DEPTH; k = k + 1) peer_words[k] = {WORD_BITS{1'b0}};
    end
always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        peer_rd <= 0; peer_wr <= 0; peer_count <= 0; peer_bit <= 0;
        peer_active <= 1'b0; prefer_peer <= 1'b0; frame_image <= {WORD_BITS{1'b0}};
        for (k = 0; k < PEER_DEPTH; k = k + 1) peer_words[k] <= {WORD_BITS{1'b0}};
    end else begin
        peer_count <= peer_count + peer_push - peer_pop;
        if (peer_push) begin
            peer_words[peer_wr] <= peer_word;
            peer_wr <= (peer_wr == PEER_DEPTH-1) ? 0 : peer_wr + 1'b1;
        end
        if (peer_pop) peer_rd <= (peer_rd == PEER_DEPTH-1) ? 0 : peer_rd + 1'b1;
        if (load_fire || peer_start) prefer_peer <= load_fire;
        if (load_fire || peer_start) frame_image <= {WORD_BITS{1'b0}};
        else if (out_valid && out_ready) frame_image <= image_next;
        if (peer_start) begin peer_active <= 1'b1; peer_bit <= 0; end
        else if (peer_active && out_ready) begin
            if (peer_pop) peer_active <= 1'b0;
            else peer_bit <= peer_bit + 1'b1;
        end
    end
end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            load_word <= {WORD_BITS{1'b0}};
            shift_word <= {WORD_BITS{1'b0}};
            bit_mask <= FIRST_MASK;
            bit_index <= 64'd0;
            bits_after <= LAST_BIT;
            window <= 1'b0;
            pv <= 1'b0;
            tx_bit <= 1'b0;
        end else if (load_fire) begin
            // Open the frame window and immediately offer its first bit.
            load_word <= in_word;
            shift_word <= in_word;
            bit_mask <= FIRST_MASK;
            bit_index <= 64'd0;
            bits_after <= LAST_BIT;
            window <= 1'b1;
            pv <= 1'b1;
        end else if (send_fire) begin
            // Registered line image of the most recently transferred bit.
            tx_bit <= out_one;
            pv <= 1'b1;
            if (bits_after == 64'd0) begin
                // Close the window only after the final bit is accepted.
                window <= 1'b0;
            end else begin
                shift_word <= shift_word >> 64'd1;
                bit_mask <= bit_mask << 64'd1;
                bit_index <= bit_index + 64'd1;
                bits_after <= bits_after - 64'd1;
            end
        end
    end

    // Both conditions describe the transfer in the previous cycle:
    // tx_bit is its captured one rail, and $past(out_zero) is its zero rail.
    // Event-gating pv also preserves complete state freeze during idle.
    always @(posedge clk) begin
        if (pv && $past(window) && $past(out_ready))
            assert (!(tx_bit && $past(out_zero)));
    end
always @(posedge clk) begin
    if (out_valid && out_ready && out_last)
        assert (image_next == (window ? load_word : peer_words[peer_rd]));
end
endmodule
