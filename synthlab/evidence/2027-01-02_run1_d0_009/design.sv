module video_packet_buffer_writer #(
    parameter integer DEPTH = 12,
    parameter integer DATA_W = 32,
    parameter integer COUNT_W = 32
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
    output wire [COUNT_W-1:0]     wr_packet_end_word
);
    // Supported DATA_W values contain a power-of-two number of bytes.
    // Cursor and length arithmetic is modulo 2**COUNT_W.
    localparam integer BYTE_SHIFT = $clog2(DATA_W / 32'd8);
    localparam [COUNT_W-1:0] COUNT_ZERO = {COUNT_W{1'b0}};
    localparam [COUNT_W-1:0] COUNT_ONE = {{(COUNT_W-1){1'b0}}, 1'b1};
    localparam [COUNT_W-1:0] BYTE_STEP = DATA_W / 32'd8;
    localparam [COUNT_W-1:0] SLOT_COUNT = DEPTH;
    localparam [COUNT_W-1:0] LAST_SLOT = DEPTH - 32'd1;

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

    assign s_ready = !pending;
    assign wr_valid = pending;
    assign wr_data = buffer_mem[write_slot];
    assign wr_buffer_slot = write_slot;
    assign wr_byte_addr = packet_base_byte + packet_bytes - BYTE_STEP;
    assign wr_last = last_hold;
    assign wr_length_bytes = length_capture;
    assign wr_packet_start_word = start_word_capture;
    assign wr_packet_end_word = end_word_capture;

    wire take_input = s_valid && s_ready;
    wire take_write = wr_valid && wr_ready;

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
        end else if (take_input) begin
            // Serialize writes through a rotating twelve-word staging buffer.
            // No occupied slot can be overwritten before its write is accepted.
            buffer_mem[write_slot] <= s_data;
            pending <= 1'b1;
            last_hold <= s_last;
            word_cursor <= word_cursor + COUNT_ONE;
            byte_cursor <= byte_cursor + BYTE_STEP;
            packet_bytes <= packet_bytes + BYTE_STEP;
            start_word_capture <= packet_base_word;
            end_word_capture <= word_cursor + COUNT_ONE;
            length_capture <= packet_bytes + BYTE_STEP;

            // Q: the first accepted word opens the packet's scope window.
            if (!packet_window)
                packet_window <= 1'b1;
        end else if (take_write) begin
            pending <= 1'b0;
            if (write_slot == LAST_SLOT)
                write_slot <= COUNT_ZERO;
            else
                write_slot <= write_slot + COUNT_ONE;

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
