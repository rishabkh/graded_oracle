module queued_serial_frames #(
    parameter [63:0] WORD_BITS = 64'd64,
    parameter DEPTH = 4
) (
    input wire clk, rst_n,
    input wire in_valid,
    output wire in_ready,
    input wire [WORD_BITS-64'd1:64'd0] in_word,
    input wire frame_start, bit_fire, frame_done, serial_one,
    input wire [WORD_BITS-64'd1:64'd0] serial_mask,
    output wire [WORD_BITS-64'd1:64'd0] head_word,
    output reg [WORD_BITS-64'd1:64'd0] tx_image,
    output reg [$clog2(DEPTH+1)-1:0] occupancy
);
    reg [WORD_BITS-64'd1:64'd0] words [0:DEPTH-1];
    wire push;
    integer i;
    assign in_ready = occupancy < DEPTH;
    assign push = in_valid && in_ready;
    assign head_word = words[0];
    initial begin
        occupancy = 0;
        tx_image = {WORD_BITS{1'b0}};
        for (i = 0; i < DEPTH; i = i + 1)
            words[i] = {WORD_BITS{1'b0}};
    end
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            occupancy <= 0;
            tx_image <= {WORD_BITS{1'b0}};
            for (i = 0; i < DEPTH; i = i + 1)
                words[i] <= {WORD_BITS{1'b0}};
        end else begin
            case ({push, frame_done})
                2'b10: occupancy <= occupancy + 1'b1;
                2'b01: occupancy <= occupancy - 1'b1;
                default: occupancy <= occupancy;
            endcase
            if (frame_done)
                for (i = 0; i < DEPTH-1; i = i + 1)
                    words[i] <= words[i+1];
            if (push)
                words[occupancy - (frame_done ? 1'b1 : 1'b0)] <= in_word;
            if (frame_start)
                tx_image <= {WORD_BITS{1'b0}};
            else if (bit_fire)
                tx_image <= tx_image |
                            (serial_one ? serial_mask : {WORD_BITS{1'b0}});
        end
    end
endmodule

module scoped_dualrail_serializer #(
    parameter [63:0] WORD_BITS = 64'd64,
    parameter QUEUE_DEPTH = 4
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
    output wire [$clog2(QUEUE_DEPTH+1)-1:0] queued_words,
    output wire [WORD_BITS-64'd1:64'd0] tx_image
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
    wire [WORD_BITS-64'd1:64'd0] queue_head;

    queued_serial_frames #(.WORD_BITS(WORD_BITS), .DEPTH(QUEUE_DEPTH)) frames (
        .clk(clk), .rst_n(rst_n),
        .in_valid(in_valid), .in_ready(in_ready), .in_word(in_word),
        .frame_start(load_fire), .bit_fire(send_fire),
        .frame_done(send_fire && out_last), .serial_one(out_one),
        .serial_mask(bit_mask), .head_word(queue_head),
        .tx_image(tx_image), .occupancy(queued_words)
    );

    // Retain the active queue head until its complete frame transfers.
    assign out_valid = window;
    assign load_fire = !window && (queued_words != 0);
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
            load_word <= queue_head;
            shift_word <= queue_head;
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
        if (send_fire && out_last)
            assert ((tx_image | (out_one ? bit_mask : {WORD_BITS{1'b0}}))
                    == queue_head);
    end
endmodule
