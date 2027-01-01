module fetch_buffer_stream_reader #(
    parameter integer W = 16,
    parameter integer DEPTH = 16
) (
    input  wire                     clk,
    input  wire                     cmd_valid,
    output wire                     cmd_ready,
    input  wire [W-1:0]             cmd_base,
    input  wire [W-1:0]             cmd_length,
    input  wire [DEPTH*W-1:0]       cmd_buffer,

    output wire                     out_valid,
    input  wire                     out_ready,
    output wire [W-1:0]             out_data,
    output wire [W-1:0]             out_addr,
    output wire [W-1:0]             out_packet_base,
    output wire [W-1:0]             out_packet_words,
    output wire [W-1:0]             out_packet_limit,
    output wire                     out_start,
    output wire                     out_last
);
    localparam integer INDEX_W = (DEPTH > 1) ? $clog2(DEPTH) : 1;
    localparam logic [W-1:0] ZERO = W'(0);
    localparam logic [W-1:0] ONE = W'(1);
    localparam logic [W-1:0] FOUR = W'(4);
    localparam logic [W-1:0] CAPACITY = W'(DEPTH);

    typedef enum logic [0:0] {
        IDLE   = 1'b0,
        STREAM = 1'b1
    } state_t;

    state_t state;
    logic window;
    logic [W-1:0] base_addr;
    logic [W-1:0] read_addr;
    logic [W-1:0] read_index;
    logic [W-1:0] packet_size;
    logic [W-1:0] remaining;
    logic [W-1:0] limit_addr;
    logic [W-1:0] buffer_mem [0:DEPTH-1];

    wire [W-1:0] accepted_length;
    wire cmd_fire;
    wire out_fire;

    // A command supplies a complete buffer snapshot. Only its first
    // accepted_length words belong to the packet; other lanes are padding.
    // Length zero requests one word; oversized requests select the capacity.
    assign accepted_length = (cmd_length == ZERO) ? ONE :
                             (cmd_length > CAPACITY) ? CAPACITY : cmd_length;

    assign cmd_ready = (state == IDLE);
    assign cmd_fire = cmd_valid && cmd_ready;
    assign out_valid = (state == STREAM);
    assign out_fire = out_valid && out_ready;

    assign out_data = out_valid ?
                      buffer_mem[read_index[INDEX_W-1:0]] : ZERO;
    assign out_addr = read_addr;
    assign out_packet_base = base_addr;
    assign out_packet_words = packet_size;
    assign out_packet_limit = limit_addr;
    assign out_start = out_valid && (read_index == ZERO);
    assign out_last = out_valid && (remaining == ONE);

    initial begin
        state = IDLE;
        window = 1'b0;
        base_addr = ZERO;
        read_addr = ZERO;
        read_index = ZERO;
        packet_size = ZERO;
        remaining = ZERO;
        limit_addr = ZERO;
    end

    genvar lane;
    generate
        for (lane = 0; lane < DEPTH; lane = lane + 1) begin : g_buffer
            initial buffer_mem[lane] = ZERO;
            always @(posedge clk) begin
                if (cmd_fire)
                    buffer_mem[lane] <= cmd_buffer[lane*W +: W];
            end
        end
    endgenerate

    always @(posedge clk) begin
        case (state)
            IDLE: begin
                if (cmd_fire) begin
                    base_addr <= cmd_base;
                    read_addr <= cmd_base;
                    read_index <= ZERO;
                    packet_size <= accepted_length;
                    remaining <= accepted_length;
                    limit_addr <= cmd_base + accepted_length;
                    state <= STREAM;
                    // Q: accepting a packet opens the checking window.
                    window <= 1'b1;
                end
            end
            STREAM: begin
                if (out_fire) begin
                    read_addr <= read_addr + ONE;
                    read_index <= read_index + ONE;
                    remaining <= remaining - ONE;
                    if (remaining == ONE) begin
                        state <= IDLE;
                        // R: accepting the final word closes the window.
                        window <= 1'b0;
                    end
                end
            end
        endcase
    end

    // Packet-end consistency at two distinct tail positions.
    // The unchecked positions between them permit stalled induction CTIs.
    always @(posedge clk) begin
        if (window) begin
            assert ((remaining != ONE) ||
                    ((read_addr + ONE) == limit_addr));
            assert ((remaining != FOUR) ||
                    ((read_addr + FOUR) == limit_addr));
        end
    end
endmodule
