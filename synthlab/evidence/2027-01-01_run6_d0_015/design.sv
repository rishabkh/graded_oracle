module report_chain_fifo #(
    parameter integer DEPTH = 32'd24,
    parameter integer DATA_WIDTH = 32'd16
) (
    input  wire                  clk,
    input  wire                  in_valid,
    output wire                  in_ready,
    input  wire [1:0]            in_step,
    input  wire [DATA_WIDTH-1:0] in_word,
    output wire                  out_valid,
    input  wire                  out_ready,
    output wire [1:0]            out_step,
    output wire [DATA_WIDTH-1:0] out_word,
    output wire                  out_indent,
    output wire                  full,
    output wire                  empty
);
    typedef enum logic [1:0] {
        ARM    = 2'b00,
        START  = 2'b01,
        FINISH = 2'b10
    } state_t;

    // Supported depths satisfy 1 <= DEPTH and 3*DEPTH <= 65535.
    // Extended cursors wrap at a multiple of both DEPTH and three.
    // Thus their low logical phase also encodes each queued operation;
    // only the payload needs storage.
    localparam integer CURSOR_QUANTUM = 32'd3 * DEPTH;
    localparam integer PTR_SPAN_INT =
        (32'd65535 / CURSOR_QUANTUM) * CURSOR_QUANTUM;
    localparam [15:0] PTR_SPAN = PTR_SPAN_INT;
    localparam [15:0] PTR_LAST = PTR_SPAN - 16'd1;
    localparam [15:0] DEPTH_COUNT = DEPTH;

    logic [15:0] wr_ptr;
    logic [15:0] rd_ptr;
    logic [15:0] occupancy;
    logic [DATA_WIDTH-1:0] words [0:DEPTH-1];
    state_t ingress_state;
    state_t egress_state;

    initial begin
        wr_ptr = 16'd0;
        rd_ptr = 16'd0;
        occupancy = 16'd0;
        ingress_state = ARM;
        egress_state = ARM;
        for (integer k = 32'd0; k < DEPTH; k = k + 32'd1)
            words[k] = {DATA_WIDTH{1'b0}};
    end

    assign full = (occupancy == DEPTH_COUNT);
    assign empty = (occupancy == 16'd0);

    // Wrong-phase commands are explicitly refused, not discarded.
    assign in_ready = !full && (in_step == ingress_state);
    assign out_valid = !empty;
    assign out_word = words[rd_ptr % DEPTH_COUNT];
    assign out_step =
        ((rd_ptr % 16'd3) == {14'd0, ARM}) ? ARM :
        ((rd_ptr % 16'd3) == {14'd0, START}) ? START : FINISH;

    // START payloads are indented inside the armed report section.
    assign out_indent = (egress_state == START);

    wire write_fire = in_valid && in_ready;
    wire read_fire = out_valid && out_ready;

    always @(posedge clk) begin
        if (write_fire) begin
            words[wr_ptr % DEPTH_COUNT] <= in_word;
            wr_ptr <= (wr_ptr == PTR_LAST) ? 16'd0 :
                                                     wr_ptr + 16'd1;
            case (ingress_state)
                ARM:    ingress_state <= START;
                START:  ingress_state <= FINISH;
                FINISH: ingress_state <= ARM;
                default: ingress_state <= ARM;
            endcase
        end

        if (read_fire) begin
            rd_ptr <= (rd_ptr == PTR_LAST) ? 16'd0 :
                                                     rd_ptr + 16'd1;

            // Formatter history advances only after observing the
            // corresponding operation transfer: arm, start, finish.
            case (egress_state)
                ARM: begin
                    if (out_step == ARM)
                        egress_state <= START;
                end
                START: begin
                    if (out_step == START)
                        egress_state <= FINISH;
                end
                FINISH: begin
                    if (out_step == FINISH)
                        egress_state <= ARM;
                end
                default: egress_state <= ARM;
            endcase
        end

        case ({write_fire, read_fire})
            2'b10: occupancy <= occupancy + 16'd1;
            2'b01: occupancy <= occupancy - 16'd1;
            default: begin end
        endcase
    end

    // A later report step requires the corresponding earlier history.
    // START requires an observed ARM; FINISH requires ARM then START.
    always @(posedge clk)
        if (out_valid && (out_step != ARM))
            assert (((out_step == START) && (egress_state == START)) ||
                    ((out_step == FINISH) && (egress_state == FINISH)));
endmodule
