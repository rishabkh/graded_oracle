module framed_serial_barrel #(
    parameter [31:0] WORD_BITS = 32'd32,
    parameter [31:0] DEPTH = 32'd48
) (
    input  wire clk,
    input  wire i_ce,
    input  wire i_in_valid,
    output wire o_in_ready,
    input  wire [WORD_BITS-32'd1:0] i_payload_lo,
    input  wire [WORD_BITS-32'd1:0] i_payload_hi,
    output wire o_out_valid,
    input  wire i_out_ready,
    output wire o_out_bit,
    output wire o_empty,
    input  wire i_cfg_valid,
    output wire o_cfg_ready,
    input  wire [31:0] i_cfg_data,
    output wire [31:0] o_cfg_readback
);
    // Defaults implement 64b/66b framing with a 48-word circular barrel.
    // Legal sizes provide room for at least one complete frame, and all
    // address arithmetic fits in the 32-bit counters.
    localparam [31:0] FRAME_BITS = 32'd2 * WORD_BITS + 32'd2;
    localparam [31:0] BUFFER_BITS = DEPTH * WORD_BITS;
    localparam [31:0] WORD_MOD = 32'd2 * DEPTH;
    localparam [31:0] POSITION_MOD = 32'd2 * BUFFER_BITS;

    reg [WORD_BITS-32'd1:0] barrel [0:DEPTH-32'd1];
    reg [31:0] config_word;
    reg [31:0] used_bits;

    // Split cursors address the barrel. Their word indices include one
    // ring-phase bit, represented in a 32-bit counter.
    reg [31:0] wr_word, wr_offset;
    reg [31:0] rd_word, rd_offset;

    // Linear cursors support bit-budget accounting independently of the
    // split word/offset address generators.
    reg [31:0] wr_position, rd_position;
    reg past_valid;

    initial begin
        config_word = 32'd0;
        used_bits = 32'd0;
        wr_word = 32'd0;
        wr_offset = 32'd0;
        rd_word = 32'd0;
        rd_offset = 32'd0;
        wr_position = 32'd0;
        rd_position = 32'd0;
        past_valid = 1'b0;
    end

    wire empty = (used_bits == 32'd0);
    wire cursor_empty = (wr_word == rd_word) &&
                        (wr_offset == rd_offset);

    assign o_empty = empty;
    assign o_in_ready = i_ce &&
                        (used_bits <= BUFFER_BITS - FRAME_BITS);
    assign o_out_valid = i_ce && !cursor_empty;
    assign o_cfg_ready = i_ce;
    assign o_cfg_readback = config_word;

    wire take_frame = i_in_valid && o_in_ready;
    wire take_bit = o_out_valid && i_out_ready;

    wire [31:0] wr_physical_word =
        (wr_word >= DEPTH) ? wr_word - DEPTH : wr_word;
    wire [31:0] rd_physical_word =
        (rd_word >= DEPTH) ? rd_word - DEPTH : rd_word;
    wire [31:0] write_address =
        wr_physical_word * WORD_BITS + wr_offset;

    // Header bits precede the two payload lanes; all bits leave LSB first.
    // A configuration write affects frames accepted on subsequent cycles.
    wire [1:0] sync_header = config_word[0] ? 2'b10 : 2'b01;
    wire [FRAME_BITS-32'd1:0] frame_bits =
        {i_payload_hi, i_payload_lo, sync_header};

    wire [BUFFER_BITS-32'd1:0] barrel_flat;
    wire [BUFFER_BITS-32'd1:0] padded_frame =
        {{(BUFFER_BITS-FRAME_BITS){1'b0}}, frame_bits};
    localparam [BUFFER_BITS-32'd1:0] FRAME_MASK =
        {{(BUFFER_BITS-FRAME_BITS){1'b0}}, {FRAME_BITS{1'b1}}};

    // Circular barrel insertion handles frames crossing the last word.
    wire [BUFFER_BITS-32'd1:0] insertion_bits =
        (padded_frame << write_address) |
        (padded_frame >> (BUFFER_BITS - write_address));
    wire [BUFFER_BITS-32'd1:0] insertion_mask =
        (FRAME_MASK << write_address) |
        (FRAME_MASK >> (BUFFER_BITS - write_address));
    wire [BUFFER_BITS-32'd1:0] merged_barrel =
        (barrel_flat & ~insertion_mask) | insertion_bits;

    genvar g;
    generate
        for (g = 32'd0; g < DEPTH; g = g + 32'd1) begin : g_barrel
            initial barrel[g] = {WORD_BITS{1'b0}};
            assign barrel_flat[g*WORD_BITS +: WORD_BITS] = barrel[g];
            always @(posedge clk)
                if (take_frame)
                    barrel[g] <= merged_barrel[g*WORD_BITS +: WORD_BITS];
        end
    endgenerate

    assign o_out_bit = barrel[rd_physical_word][rd_offset];

    wire [31:0] wr_offset_sum = wr_offset + FRAME_BITS;
    wire [31:0] wr_word_sum =
        wr_word + (wr_offset_sum / WORD_BITS);
    wire [31:0] wr_position_sum = wr_position + FRAME_BITS;

    always @(posedge clk) begin
        if (i_ce) begin
            past_valid <= 1'b1;

            if (i_cfg_valid)
                config_word <= i_cfg_data;

            // Saturation prevents the budget monitor from underflowing.
            // In normal operation, a read always has positive occupancy.
            if (take_frame || take_bit)
                used_bits <= used_bits
                    + (take_frame ? FRAME_BITS : 32'd0)
                    - ((take_bit && !empty) ? 32'd1 : 32'd0);

            if (take_frame) begin
                wr_offset <= wr_offset_sum % WORD_BITS;
                wr_word <= (wr_word_sum >= WORD_MOD)
                    ? wr_word_sum - WORD_MOD : wr_word_sum;
                wr_position <= (wr_position_sum >= POSITION_MOD)
                    ? wr_position_sum - POSITION_MOD : wr_position_sum;
            end

            if (take_bit) begin
                rd_position <= (rd_position == POSITION_MOD - 32'd1)
                    ? 32'd0 : rd_position + 32'd1;
                if (rd_offset == WORD_BITS - 32'd1) begin
                    rd_offset <= 32'd0;
                    rd_word <= (rd_word == WORD_MOD - 32'd1)
                        ? 32'd0 : rd_word + 32'd1;
                end else begin
                    rd_offset <= rd_offset + 32'd1;
                end
            end
        end
    end

    // Global absence: uninterrupted empty status and serial-read cursor
    // advancement must never coincide. No receiver-ready dependency is
    // placed on output valid, and every accepted frame drains independently.
    always @(posedge clk)
        if (past_valid && empty && $stable(empty))
            assert ($stable(rd_offset));
endmodule
