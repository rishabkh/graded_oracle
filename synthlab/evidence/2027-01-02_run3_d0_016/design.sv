module color_matrix_stream_buffer #(
    parameter integer WORD_W = 16,
    parameter integer DEPTH = 32
) (
    input  wire                  clk,
    input  wire                  i_valid,
    output wire                  o_ready,
    input  wire [WORD_W-1:0]     i_r,
    input  wire [WORD_W-1:0]     i_g,
    input  wire [WORD_W-1:0]     i_b,

    output wire                  o_red_valid,
    input  wire                  i_red_ready,
    output wire [WORD_W-1:0]     o_red_data,
    output wire                  o_green_valid,
    input  wire                  i_green_ready,
    output wire [WORD_W-1:0]     o_green_data,
    output wire                  o_blue_valid,
    input  wire                  i_blue_ready,
    output wire [WORD_W-1:0]     o_blue_data,
    output wire [WORD_W-1:0]     o_queued_words
);
    // DEPTH is a power of two, at least two, with 3*DEPTH < 2**WORD_W.
    // Output streams carry the three transformed components independently.
    // Arithmetic is modulo 2**WORD_W: these are unnormalized matrix results.
    localparam integer ADDR_W = $clog2(DEPTH);
    localparam [WORD_W-1:0] ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] ONE = WORD_W'(1);
    localparam [WORD_W-1:0] TWO = WORD_W'(2);
    localparam [WORD_W-1:0] THREE = WORD_W'(3);
    localparam [WORD_W-1:0] NEG_ONE = {WORD_W{1'b1}};
    localparam [WORD_W-1:0] CAPACITY = WORD_W'(DEPTH);
    localparam [WORD_W-1:0] MAX_PENDING = WORD_W'(3 * DEPTH);

    // Fixed coefficient registers implement:
    //   component 0 =  R + 2G + B
    //   component 1 =  R      - B
    //   component 2 = -R + 2G - B
    reg [WORD_W-1:0] c00, c01, c02;
    reg [WORD_W-1:0] c10, c11, c12;
    reg [WORD_W-1:0] c20, c21, c22;

    reg [WORD_W-1:0] red_mem   [0:DEPTH-1];
    reg [WORD_W-1:0] green_mem [0:DEPTH-1];
    reg [WORD_W-1:0] blue_mem  [0:DEPTH-1];

    reg [WORD_W-1:0] accepted_pixels;
    reg [WORD_W-1:0] red_emitted, green_emitted, blue_emitted;
    reg [WORD_W-1:0] red_count, green_count, blue_count;
    reg [WORD_W-1:0] pending_words;

    wire [ADDR_W-1:0] write_addr = accepted_pixels[ADDR_W-1:0];
    wire [ADDR_W-1:0] red_addr = red_emitted[ADDR_W-1:0];
    wire [ADDR_W-1:0] green_addr = green_emitted[ADDR_W-1:0];
    wire [ADDR_W-1:0] blue_addr = blue_emitted[ADDR_W-1:0];

    wire [WORD_W-1:0] converted_red =
        c00 * i_r + c01 * i_g + c02 * i_b;
    wire [WORD_W-1:0] converted_green =
        c10 * i_r + c11 * i_g + c12 * i_b;
    wire [WORD_W-1:0] converted_blue =
        c20 * i_r + c21 * i_g + c22 * i_b;

    // A pixel is accepted only when all three component queues have space.
    assign o_ready = (red_count < CAPACITY) &&
                     (green_count < CAPACITY) &&
                     (blue_count < CAPACITY);
    wire take_pixel = i_valid && o_ready;

    assign o_red_valid = (red_count != ZERO);
    assign o_green_valid = (green_count != ZERO);
    assign o_blue_valid = (blue_count != ZERO);
    wire red_pop = o_red_valid && i_red_ready;
    wire green_pop = o_green_valid && i_green_ready;
    wire blue_pop = o_blue_valid && i_blue_ready;

    assign o_red_data = red_mem[red_addr];
    assign o_green_data = green_mem[green_addr];
    assign o_blue_data = blue_mem[blue_addr];
    assign o_queued_words = pending_words;

    integer n;
    initial begin
        c00 = ONE;     c01 = TWO;  c02 = ONE;
        c10 = ONE;     c11 = ZERO; c12 = NEG_ONE;
        c20 = NEG_ONE; c21 = TWO;  c22 = NEG_ONE;
        accepted_pixels = ZERO;
        red_emitted = ZERO;
        green_emitted = ZERO;
        blue_emitted = ZERO;
        red_count = ZERO;
        green_count = ZERO;
        blue_count = ZERO;
        pending_words = ZERO;
        for (n = 0; n < DEPTH; n = n + 1) begin
            red_mem[n] = ZERO;
            green_mem[n] = ZERO;
            blue_mem[n] = ZERO;
        end
    end

    always @(posedge clk) begin
        if (take_pixel) begin
            red_mem[write_addr] <= converted_red;
            green_mem[write_addr] <= converted_green;
            blue_mem[write_addr] <= converted_blue;
            accepted_pixels <= accepted_pixels + ONE;
        end
        if (red_pop)
            red_emitted <= red_emitted + ONE;
        if (green_pop)
            green_emitted <= green_emitted + ONE;
        if (blue_pop)
            blue_emitted <= blue_emitted + ONE;

        red_count <= red_count + (take_pixel ? ONE : ZERO)
                               - (red_pop ? ONE : ZERO);
        green_count <= green_count + (take_pixel ? ONE : ZERO)
                                   - (green_pop ? ONE : ZERO);
        blue_count <= blue_count + (take_pixel ? ONE : ZERO)
                                 - (blue_pop ? ONE : ZERO);
        pending_words <= pending_words + (take_pixel ? THREE : ZERO)
                                       - (red_pop ? ONE : ZERO)
                                       - (green_pop ? ONE : ZERO)
                                       - (blue_pop ? ONE : ZERO);
    end

    // With i_valid and all three ready inputs low, every register holds.
    // The total number of buffered transformed components never exceeds
    // the combined capacity of the three component queues.
    always @(*) assert (pending_words <= MAX_PENDING);
endmodule