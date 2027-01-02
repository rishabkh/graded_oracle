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
    output reg  tx_bit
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

    wire load_fire;
    wire send_fire;

    // One retained word; no additional word can enter during its frame.
    assign in_ready = !window;
    assign out_valid = window;
    assign load_fire = in_valid && in_ready;
    assign send_fire = out_valid && out_ready;

    // LSB-first dual-rail symbols from two distinct serializer paths.
    // The one rail uses the shifter; the zero rail selects the retained word.
    assign out_one = window && shift_word[0];
    assign out_zero = window &&
                      ((load_word & bit_mask) == {WORD_BITS{1'b0}});
    assign out_last = window && (bit_index == LAST_BIT);

    initial begin
        load_word = {WORD_BITS{1'b0}};
        shift_word = {WORD_BITS{1'b0}};
        bit_mask = FIRST_MASK;
        bit_index = 64'd0;
        bits_after = LAST_BIT;
        window = 1'b0;
        pv = 1'b0;
        tx_bit = 1'b0;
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
endmodule
