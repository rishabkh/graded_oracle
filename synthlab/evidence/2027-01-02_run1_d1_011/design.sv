module video_packet_buffer_writer #(
    parameter integer DEPTH = 12,
    parameter integer DATA_W = 32,
parameter integer COUNT_W = 32,
parameter integer INGRESS_DEPTH = 7
) (
    input  wire                   clk,
    input  wire                   rst_n,
    input  wire                   s_valid,
    output wire                   s_ready,
    input  wire [DATA_W-1:0]      s_data,
    input  wire                   s_last,

    output wire                   wr_valid,
    input  wire                   wr_ready,
    output wire [DATA_W-1:0]      wr_data,
    output wire [COUNT_W-1:0]     wr_buffer_slot,
    output wire [COUNT_W-1:0]     wr_byte_addr,
    output wire                   wr_last,
    output wire [COUNT_W-1:0]     wr_length_bytes,
    output wire [COUNT_W-1:0]     wr_packet_start_word,
output wire [COUNT_W-1:0]     wr_packet_end_word,
output wire [$clog2(INGRESS_DEPTH + 3)-1:0] buffered_words,
output wire [COUNT_W-1:0]     accepted_word_cursor
);
    // Supported DATA_W values contain a power-of-two number of bytes.
    // Cursor and length arithmetic is modulo 2**COUNT_W.
    localparam integer BYTE_SHIFT = $clog2(DATA_W / 32'd8);
    localparam [COUNT_W-1:0] COUNT_ZERO = {COUNT_W{1'b0}};
    localparam [COUNT_W-1:0] COUNT_ONE = {{(COUNT_W-1){1'b0}}, 1'b1};
    localparam [COUNT_W-1:0] BYTE_STEP = DATA_W / 32'd8;
    localparam [COUNT_W-1:0] SLOT_COUNT = DEPTH;
    localparam [COUNT_W-1:0] LAST_SLOT = DEPTH - 32'd1;
localparam integer INGRESS_ADDR_W = $clog2(INGRESS_DEPTH);
localparam integer INGRESS_LEVEL_W = $clog2(INGRESS_DEPTH + 1);
localparam [INGRESS_ADDR_W-1:0] INGRESS_LAST = INGRESS_DEPTH - 32'd1;
localparam [INGRESS_LEVEL_W-1:0] INGRESS_CAPACITY = INGRESS_DEPTH;
localparam [INGRESS_ADDR_W:0] INGRESS_PTR_ONE = {{INGRESS_ADDR_W{1'b0}}, 1'b1};

    reg [DATA_W-1:0] buffer_mem [0:DEPTH-1];
    reg [COUNT_W-1:0] write_slot;
    reg pending;
    reg last_hold;
    reg packet_window;

    // Independent word-address and byte-address generators.
    reg [COUNT_W-1:0] word_cursor;
    reg [COUNT_W-1:0] byte_cursor;
    reg [COUNT_W-1:0] packet_base_word;
    reg [COUNT_W-1:0] packet_base_byte;
    reg [COUNT_W-1:0] packet_bytes;

    // Rolling packet descriptor, final when last_hold is asserted.
    reg [COUNT_W-1:0] start_word_capture;
    reg [COUNT_W-1:0] end_word_capture;
    reg [COUNT_W-1:0] length_capture;

// Allocate word addresses at ingress, before downstream stalls.
reg [DATA_W-1:0] ingress_data [0:INGRESS_DEPTH-1];
reg [COUNT_W-1:0] ingress_word [0:INGRESS_DEPTH-1];
reg ingress_last [0:INGRESS_DEPTH-1];
reg [INGRESS_ADDR_W:0] ingress_rd;
reg [INGRESS_ADDR_W:0] ingress_wr;
reg [COUNT_W-1:0] ingress_cursor;
reg [DATA_W-1:0] dispatch_data;
reg [COUNT_W-1:0] dispatch_word;
reg dispatch_last;
reg dispatch_valid;
wire [INGRESS_ADDR_W-1:0] ingress_head = ingress_rd[INGRESS_ADDR_W-1:0];
wire [INGRESS_ADDR_W-1:0] ingress_tail = ingress_wr[INGRESS_ADDR_W-1:0];
wire ingress_empty = ingress_rd == ingress_wr;
wire ingress_full = (ingress_head == ingress_tail) &&
                    (ingress_rd[INGRESS_ADDR_W] != ingress_wr[INGRESS_ADDR_W]);
wire [INGRESS_LEVEL_W-1:0] ingress_used =
    (ingress_rd[INGRESS_ADDR_W] == ingress_wr[INGRESS_ADDR_W]) ?
    ingress_tail - ingress_head : INGRESS_CAPACITY + ingress_tail - ingress_head;

assign s_ready = !ingress_full;
    assign wr_valid = pending;
    assign wr_data = buffer_mem[write_slot];
    assign wr_buffer_slot = write_slot;
    assign wr_byte_addr = packet_base_byte + packet_bytes - BYTE_STEP;
    assign wr_last = last_hold;
    assign wr_length_bytes = length_capture;
    assign wr_packet_start_word = start_word_capture;
    assign wr_packet_end_word = end_word_capture;
assign buffered_words = {1'b0, ingress_used} + dispatch_valid + pending;
assign accepted_word_cursor = ingress_cursor;

    wire take_input = s_valid && s_ready;
    wire take_write = wr_valid && wr_ready;
wire take_dispatch = dispatch_valid &&
                     (!pending || (wr_ready && !last_hold));
wire take_stage = !ingress_empty && (!dispatch_valid || take_dispatch);
wire [COUNT_W-1:0] next_write_slot =
    (write_slot == LAST_SLOT) ? COUNT_ZERO : write_slot + COUNT_ONE;
wire [COUNT_W-1:0] load_slot =
    take_write ? next_write_slot : write_slot;

integer ingress_init_index;
initial begin
    ingress_rd = {(INGRESS_ADDR_W+1){1'b0}};
    ingress_wr = {(INGRESS_ADDR_W+1){1'b0}};
    ingress_cursor = COUNT_ZERO;
    dispatch_data = {DATA_W{1'b0}};
    dispatch_word = COUNT_ZERO;
    dispatch_last = 1'b0;
    dispatch_valid = 1'b0;
    for (ingress_init_index = 32'd0; ingress_init_index < INGRESS_DEPTH;
         ingress_init_index = ingress_init_index + 32'd1) begin
        ingress_data[ingress_init_index] = {DATA_W{1'b0}};
        ingress_word[ingress_init_index] = COUNT_ZERO;
        ingress_last[ingress_init_index] = 1'b0;
    end
end

integer ingress_reset_index;
always @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
        ingress_rd <= {(INGRESS_ADDR_W+1){1'b0}};
        ingress_wr <= {(INGRESS_ADDR_W+1){1'b0}};
        ingress_cursor <= COUNT_ZERO;
        dispatch_data <= {DATA_W{1'b0}};
        dispatch_word <= COUNT_ZERO;
        dispatch_last <= 1'b0;
        dispatch_valid <= 1'b0;
        for (ingress_reset_index = 32'd0; ingress_reset_index < INGRESS_DEPTH;
             ingress_reset_index = ingress_reset_index + 32'd1) begin
            ingress_data[ingress_reset_index] <= {DATA_W{1'b0}};
            ingress_word[ingress_reset_index] <= COUNT_ZERO;
            ingress_last[ingress_reset_index] <= 1'b0;
        end
    end else begin
        if (take_input) begin
            ingress_data[ingress_tail] <= s_data;
            ingress_word[ingress_tail] <= ingress_cursor + COUNT_ONE;
            ingress_last[ingress_tail] <= s_last;
            ingress_cursor <= ingress_cursor + COUNT_ONE;
            if (ingress_tail == INGRESS_LAST)
                ingress_wr <= {!ingress_wr[INGRESS_ADDR_W], {INGRESS_ADDR_W{1'b0}}};
            else
                ingress_wr <= ingress_wr + INGRESS_PTR_ONE;
        end
        if (take_stage) begin
            dispatch_data <= ingress_data[ingress_head];
            dispatch_word <= ingress_word[ingress_head];
            dispatch_last <= ingress_last[ingress_head];
            dispatch_valid <= 1'b1;
            if (ingress_head == INGRESS_LAST)
                ingress_rd <= {!ingress_rd[INGRESS_ADDR_W], {INGRESS_ADDR_W{1'b0}}};
            else
                ingress_rd <= ingress_rd + INGRESS_PTR_ONE;
        end else if (take_dispatch) begin
            dispatch_valid <= 1'b0;
        end
    end
end

    integer init_index;
    initial begin
        write_slot = COUNT_ZERO;
        pending = 1'b0;
        last_hold = 1'b0;
        packet_window = 1'b0;
        word_cursor = COUNT_ZERO;
        byte_cursor = COUNT_ZERO;
        packet_base_word = COUNT_ZERO;
        packet_base_byte = COUNT_ZERO;
        packet_bytes = COUNT_ZERO;
        start_word_capture = COUNT_ZERO;
        end_word_capture = COUNT_ZERO;
        length_capture = COUNT_ZERO;
        for (init_index = 32'd0; init_index < DEPTH; init_index = init_index + 32'd1)
            buffer_mem[init_index] = {DATA_W{1'b0}};
    end

    integer reset_index;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            write_slot <= COUNT_ZERO;
            pending <= 1'b0;
            last_hold <= 1'b0;
            packet_window <= 1'b0;
            word_cursor <= COUNT_ZERO;
            byte_cursor <= COUNT_ZERO;
            packet_base_word <= COUNT_ZERO;
            packet_base_byte <= COUNT_ZERO;
            packet_bytes <= COUNT_ZERO;
            start_word_capture <= COUNT_ZERO;
            end_word_capture <= COUNT_ZERO;
            length_capture <= COUNT_ZERO;
            for (reset_index = 32'd0; reset_index < DEPTH; reset_index = reset_index + 32'd1)
                buffer_mem[reset_index] <= {DATA_W{1'b0}};
end else if (take_dispatch) begin
    // Refill a retired non-final write without a pipeline bubble.
    buffer_mem[load_slot] <= dispatch_data;
    if (take_write)
        write_slot <= next_write_slot;
            pending <= 1'b1;
last_hold <= dispatch_last;
word_cursor <= dispatch_word;
            byte_cursor <= byte_cursor + BYTE_STEP;
            packet_bytes <= packet_bytes + BYTE_STEP;
            start_word_capture <= packet_base_word;
end_word_capture <= dispatch_word;
            length_capture <= packet_bytes + BYTE_STEP;

            // Q: the first accepted word opens the packet's scope window.
            if (!packet_window)
                packet_window <= 1'b1;
        end else if (take_write) begin
            pending <= 1'b0;
write_slot <= next_write_slot;

            // R: acceptance of the final memory write closes the window.
            // Without that event the window remains armed indefinitely.
            if (last_hold) begin
                packet_window <= 1'b0;
                packet_base_word <= word_cursor;
                packet_base_byte <= byte_cursor;
                packet_bytes <= COUNT_ZERO;
            end
        end
    end

    // The captured byte length agrees with the captured word-pointer span
    // throughout the latched packet window, including stalled cycles.
    always @(posedge clk)
        assert (!packet_window ||
                (length_capture ==
                 ((end_word_capture - start_word_capture) << BYTE_SHIFT)));
endmodule
