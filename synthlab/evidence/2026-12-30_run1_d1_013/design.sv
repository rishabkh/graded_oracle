module palette_johnson_order #(
    parameter integer WIDTH = 16,
    parameter integer DEPTH = 7
) (
    input  wire clk,
    input  wire i_ce,
    input  wire i_frame_sync,
    output wire o_arm,
    output wire o_start,
    output wire o_finish,
    output wire o_rgb_drive,
    output wire o_step_ready,
    output wire o_prefetch_ready,
    output wire [WIDTH-1:0] o_next_slot
);
    // WIDTH must be at least four. Frame sync is sampled on enabled edges.
    localparam [WIDTH-1:0] ZERO = {WIDTH{1'b0}};
    localparam [WIDTH-1:0] ONE = {{(WIDTH-1){1'b0}}, 1'b1};
    localparam [WIDTH-1:0] ONES = {WIDTH{1'b1}};
    localparam [WIDTH-1:0] WAIT_ARM = ZERO;
    localparam [WIDTH-1:0] WAIT_START = ONE;
    localparam [WIDTH-1:0] WAIT_FINISH = {{(WIDTH-2){1'b0}}, 2'b10};
    localparam [WIDTH-1:0] ARM_CODE = ONE;
    localparam [WIDTH-1:0] START_CODE = ONES >> (WIDTH / 2);
    localparam [WIDTH-1:0] FINISH_CODE = ONES;

    reg [WIDTH-1:0] johnson;
    reg [WIDTH-1:0] seq_state;
    reg scope_armed;
    localparam integer PTR_BITS = $clog2(DEPTH);
    reg [WIDTH-1:0] timing_mem [0:DEPTH-1];
    reg [WIDTH-1:0] timing_next;
    reg [PTR_BITS:0] timing_rd, timing_wr;
    wire timing_empty = (timing_rd == timing_wr);
    wire timing_full =
        (timing_rd[PTR_BITS-1:0] == timing_wr[PTR_BITS-1:0]) &&
        (timing_rd[PTR_BITS] != timing_wr[PTR_BITS]);
    wire timing_offer = 1'b1;
    wire timing_push = timing_offer && o_prefetch_ready;
    wire timing_pop = i_ce && o_step_ready;
    wire [PTR_BITS:0] timing_used =
        (timing_rd[PTR_BITS] == timing_wr[PTR_BITS]) ?
        (timing_wr[PTR_BITS-1:0] - timing_rd[PTR_BITS-1:0]) :
        (DEPTH + timing_wr[PTR_BITS-1:0] - timing_rd[PTR_BITS-1:0]);
    integer slot;

    initial begin
        johnson = ZERO;
        seq_state = WAIT_ARM;
        scope_armed = 1'b0;
        timing_rd = 0;
        timing_wr = 0;
        timing_next = ONE;
        for (slot = 0; slot < DEPTH; slot = slot + 1)
            timing_mem[slot] = ZERO;
    end

    // Johnson timing slots sequence palette preparation and RGB drive.
    assign o_arm = (johnson == ARM_CODE);
    assign o_start = (johnson == START_CODE);
    assign o_finish = (johnson == FINISH_CODE);
    assign o_rgb_drive = (seq_state == WAIT_FINISH);
    assign o_step_ready = !timing_empty;
    assign o_prefetch_ready = !timing_full;
    assign o_next_slot = timing_empty ? johnson : timing_mem[timing_rd[PTR_BITS-1:0]];

    // Prefetch upcoming palette slots independently of enabled scanout.
    always @(posedge clk) begin
        // Q is an enabled frame-sync observation; its scope never clears.
        if (i_ce && i_frame_sync)
            scope_armed <= 1'b1;
        if (timing_push) begin
            timing_mem[timing_wr[PTR_BITS-1:0]] <= timing_next;
            timing_next <= {timing_next[WIDTH-2:0], ~timing_next[WIDTH-1]};
            if (timing_wr[PTR_BITS-1:0] == DEPTH - 1)
                timing_wr <= {~timing_wr[PTR_BITS], {PTR_BITS{1'b0}}};
            else
                timing_wr <= timing_wr + 1'b1;
        end
        if (timing_pop) begin
            if (timing_rd[PTR_BITS-1:0] == DEPTH - 1)
                timing_rd <= {~timing_rd[PTR_BITS], {PTR_BITS{1'b0}}};
            else
                timing_rd <= timing_rd + 1'b1;
        end
    end

    always @(posedge clk) begin
        if (timing_pop) begin
            johnson <= timing_mem[timing_rd[PTR_BITS-1:0]];


            case (seq_state)
                WAIT_ARM: begin
                    if (o_arm)
                        seq_state <= WAIT_START;
                end
                WAIT_START: begin
                    if (o_start)
                        seq_state <= WAIT_FINISH;
                end
                WAIT_FINISH: begin
                    if (o_finish)
                        seq_state <= WAIT_ARM;
                end
                default: seq_state <= WAIT_ARM;
            endcase
        end
    end

    // After Q, start requires an earlier arm, and finish an earlier start.
    always @(*) begin
        if (scope_armed)
            assert (((johnson != START_CODE) || (seq_state == WAIT_START)) &&
                    ((johnson != FINISH_CODE) || (seq_state == WAIT_FINISH)));
    end
endmodule
