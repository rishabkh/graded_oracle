module framed_serial_barrel #(
    parameter [31:0] WORD_BITS = 32'd32,
parameter [31:0] DEPTH = 32'd48,
parameter [31:0] QUEUE_DEPTH = 32'd4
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
output wire [31:0] o_cfg_readback,
output wire [$clog2(QUEUE_DEPTH+32'd2)-1:0] o_pending_frames,
output wire [31:0] o_reserved_position,
output wire o_prefetch_valid,
output wire [31:0] o_prefetch_end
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

    // The reservation FIFO uses a power-of-two depth and phase pointers.
    localparam [31:0] QUEUE_INDEX_BITS = $clog2(QUEUE_DEPTH);
    localparam [31:0] QUEUE_PTR_BITS = QUEUE_INDEX_BITS + 32'd1;
    localparam [31:0] PENDING_COUNT_BITS = $clog2(QUEUE_DEPTH + 32'd2);
    reg [WORD_BITS-32'd1:0] queued_lo [0:QUEUE_DEPTH-32'd1];
    reg [WORD_BITS-32'd1:0] queued_hi [0:QUEUE_DEPTH-32'd1];
    reg queued_mode [0:QUEUE_DEPTH-32'd1];
    reg [31:0] queued_end [0:QUEUE_DEPTH-32'd1];
    reg [QUEUE_PTR_BITS-32'd1:0] queue_write;
    reg [QUEUE_PTR_BITS-32'd1:0] queue_read;
    reg [31:0] reserved_position;
    reg prefetch_valid;
    reg [WORD_BITS-32'd1:0] prefetch_lo;
    reg [WORD_BITS-32'd1:0] prefetch_hi;
    reg prefetch_mode;
    reg [31:0] prefetch_end;

    wire [QUEUE_INDEX_BITS-32'd1:0] queue_write_index =
        queue_write[QUEUE_INDEX_BITS-32'd1:0];
    wire [QUEUE_INDEX_BITS-32'd1:0] queue_read_index =
        queue_read[QUEUE_INDEX_BITS-32'd1:0];
    wire queue_empty = (queue_write == queue_read);
    wire queue_full =
        (queue_write[QUEUE_PTR_BITS-32'd1] != queue_read[QUEUE_PTR_BITS-32'd1]) &&
        (queue_write_index == queue_read_index);
    wire [QUEUE_PTR_BITS-32'd1:0] queue_count =
        queue_write - queue_read;
    wire [PENDING_COUNT_BITS-32'd1:0] pending_frames =
        queue_count + {{(PENDING_COUNT_BITS-32'd1){1'b0}}, prefetch_valid};
    wire [31:0] pending_bits = pending_frames * FRAME_BITS;
    wire [31:0] reserved_sum = reserved_position + FRAME_BITS;
    wire [31:0] next_reserved_position =
        (reserved_sum >= POSITION_MOD)
            ? reserved_sum - POSITION_MOD : reserved_sum;
    wire load_prefetch = i_ce && !queue_empty;

    assign o_pending_frames = pending_frames;
    assign o_reserved_position = reserved_position;
    assign o_prefetch_valid = prefetch_valid;
    assign o_prefetch_end = prefetch_end;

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
        queue_write = {QUEUE_PTR_BITS{1'b0}};
        queue_read = {QUEUE_PTR_BITS{1'b0}};
        reserved_position = 32'd0;
        prefetch_valid = 1'b0;
        prefetch_lo = {WORD_BITS{1'b0}};
        prefetch_hi = {WORD_BITS{1'b0}};
        prefetch_mode = 1'b0;
        prefetch_end = 32'd0;
    end

    wire empty = (used_bits == 32'd0);
    wire cursor_empty = (wr_word == rd_word) &&
                        (wr_offset == rd_offset);

    assign o_empty = empty;
    assign o_in_ready = i_ce && !queue_full &&
                        (used_bits <= BUFFER_BITS - FRAME_BITS);
    assign o_out_valid = i_ce && !cursor_empty;
    assign o_cfg_ready = i_ce;
    assign o_cfg_readback = config_word;

    wire accept_frame = i_in_valid && o_in_ready;
    wire take_frame = i_ce && prefetch_valid;
    wire take_bit = o_out_valid && i_out_ready;

    wire [31:0] wr_physical_word =
        (wr_word >= DEPTH) ? wr_word - DEPTH : wr_word;
    wire [31:0] rd_physical_word =
        (rd_word >= DEPTH) ? rd_word - DEPTH : rd_word;
    wire [31:0] write_address =
        wr_physical_word * WORD_BITS + wr_offset;

    // Header bits precede the two payload lanes; all bits leave LSB first.
    // A configuration write affects frames accepted on subsequent cycles.
    wire [1:0] sync_header = prefetch_mode ? 2'b10 : 2'b01;
    wire [FRAME_BITS-32'd1:0] frame_bits =
        {prefetch_hi, prefetch_lo, sync_header};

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

    genvar q;
    generate
        for (q = 32'd0; q < QUEUE_DEPTH; q = q + 32'd1) begin : g_queue
            initial begin
                queued_lo[q] = {WORD_BITS{1'b0}};
                queued_hi[q] = {WORD_BITS{1'b0}};
                queued_mode[q] = 1'b0;
                queued_end[q] = 32'd0;
            end
            always @(posedge clk)
                if (accept_frame && (queue_write_index == q)) begin
                    queued_lo[q] <= i_payload_lo;
                    queued_hi[q] <= i_payload_hi;
                    queued_mode[q] <= config_word[0];
                    queued_end[q] <= next_reserved_position;
                end
        end
    endgenerate

    // Prefetch frees a FIFO slot while isolating its read port from the barrel.
    always @(posedge clk) begin
        if (i_ce) begin
            if (accept_frame) begin
                if (queue_write_index == QUEUE_DEPTH - 32'd1)
                    queue_write <= {~queue_write[QUEUE_PTR_BITS-32'd1],
                                    {QUEUE_INDEX_BITS{1'b0}}};
                else
                    queue_write <= queue_write + 1'b1;
                reserved_position <= next_reserved_position;
            end
            if (load_prefetch) begin
                if (queue_read_index == QUEUE_DEPTH - 32'd1)
                    queue_read <= {~queue_read[QUEUE_PTR_BITS-32'd1],
                                   {QUEUE_INDEX_BITS{1'b0}}};
                else
                    queue_read <= queue_read + 1'b1;
                prefetch_lo <= queued_lo[queue_read_index];
                prefetch_hi <= queued_hi[queue_read_index];
                prefetch_mode <= queued_mode[queue_read_index];
                prefetch_end <= queued_end[queue_read_index];
            end
            prefetch_valid <= load_prefetch;
        end
    end

    assign o_out_bit = barrel[rd_physical_word][rd_offset];


    always @(posedge clk) begin
        if (i_ce) begin
            past_valid <= 1'b1;

            if (i_cfg_valid)
                config_word <= i_cfg_data;

            // Saturation prevents the budget monitor from underflowing.
            // In normal operation, a read always has positive occupancy.
            if (accept_frame || take_bit)
                used_bits <= used_bits
                    + (accept_frame ? FRAME_BITS : 32'd0)
                    - ((take_bit && !empty) ? 32'd1 : 32'd0);

            if (take_frame) begin
                wr_offset <= prefetch_end % WORD_BITS;
                wr_word <= prefetch_end / WORD_BITS;
                wr_position <= prefetch_end;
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

    always @(posedge clk)
        if (past_valid && i_ce && prefetch_valid)
            assert ((used_bits >= FRAME_BITS) &&
                    (prefetch_end ==
                        (((wr_position + FRAME_BITS) >= POSITION_MOD)
                            ? wr_position + FRAME_BITS - POSITION_MOD
                            : wr_position + FRAME_BITS)));

    // Global absence: uninterrupted empty status and serial-read cursor
    // advancement must never coincide. No receiver-ready dependency is
    // placed on output valid, and every accepted frame drains independently.
    always @(posedge clk)
        if (past_valid && empty && $stable(empty))
            assert ($stable(rd_offset));
endmodule
