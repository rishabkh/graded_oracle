module scoped_nextline_prefetch #(
    parameter integer ADDR_W = 8,
    parameter integer DEPTH = 96
) (
    input  wire                  i_clk,
    input  wire                  i_miss_valid,
    output wire                  o_miss_ready,
    input  wire [ADDR_W-1:0]     i_miss_line,
    input  wire                  i_region_begin,
    input  wire                  i_region_end,
    output wire                  o_fetch_valid,
    input  wire                  i_fetch_ready,
    output wire [ADDR_W-1:0]     o_fetch_line,
    output reg  [ADDR_W-1:0]     o_last_miss_line,
    output reg  [ADDR_W-1:0]     o_issued_count
);

    localparam integer Q_W = ($clog2(DEPTH + 1) < 8)
                             ? 8 : $clog2(DEPTH + 1);
    localparam [Q_W-1:0] Q_ZERO = {Q_W{1'b0}};
    localparam [Q_W-1:0] Q_ONE = {{(Q_W-1){1'b0}}, 1'b1};
    localparam [Q_W-1:0] CAPACITY = DEPTH;
    localparam [Q_W:0] CAPACITY_EXT = DEPTH;
    localparam [Q_W-1:0] LAST_SLOT = DEPTH - 1;
    localparam [ADDR_W-1:0] LINE_ONE =
        {{(ADDR_W-1){1'b0}}, 1'b1};

    reg [ADDR_W-1:0] prefetch_q [0:DEPTH-1];
    reg [Q_W-1:0] rd_ptr;
    reg [Q_W-1:0] wr_ptr;
    reg [Q_W-1:0] used;
    reg have_data;
    reg have_space;
    reg window;
    reg past_valid;

    wire push;
    wire pop;
    wire [Q_W-1:0] next_used;

    assign o_miss_ready = have_space;
    assign o_fetch_valid = have_data;
    assign o_fetch_line = prefetch_q[rd_ptr];
    assign push = i_miss_valid && o_miss_ready;
    assign pop = o_fetch_valid && i_fetch_ready;
    assign next_used = (push && !pop) ? (used + Q_ONE) :
                       (pop && !push) ? (used - Q_ONE) : used;

    integer init_i;
    initial begin
        rd_ptr = Q_ZERO;
        wr_ptr = Q_ZERO;
        used = Q_ZERO;
        have_data = 1'b0;
        have_space = 1'b1;
        window = 1'b0;
        past_valid = 1'b0;
        o_last_miss_line = {ADDR_W{1'b0}};
        o_issued_count = {ADDR_W{1'b0}};
        for (init_i = 0; init_i < DEPTH; init_i = init_i + 1)
            prefetch_q[init_i] = {ADDR_W{1'b0}};
    end

    // Each accepted demand miss creates exactly one next-line request.
    // A full queue refuses new misses, even if a dequeue occurs that cycle.
    always @(posedge i_clk) begin
        if (push || pop) begin
            used <= next_used;
            have_data <= (next_used != Q_ZERO);
            have_space <= (next_used < CAPACITY);
            past_valid <= 1'b1;
        end

        if (push) begin
            prefetch_q[wr_ptr] <= i_miss_line + LINE_ONE;
            o_last_miss_line <= i_miss_line;
            wr_ptr <= (wr_ptr == LAST_SLOT)
                      ? Q_ZERO : (wr_ptr + Q_ONE);

            // Q: accepted begin marker. R: accepted end marker.
            // End wins if both metadata bits accompany the same miss.
            if (i_region_end)
                window <= 1'b0;
            else if (i_region_begin)
                window <= 1'b1;
        end

        if (pop) begin
            rd_ptr <= (rd_ptr == LAST_SLOT)
                      ? Q_ZERO : (rd_ptr + Q_ONE);
            o_issued_count <= o_issued_count + LINE_ONE;
        end
    end

    // Idle condition: i_miss_valid=0 and i_fetch_ready=0.
    // Every register, including the scope and checker-valid state, then holds.
    // Absence within the window: a live unissued head and replacement of
    // its address must never coexist. An unchanged issue counter means
    // that no output handshake occurred during the sampled transition.
    always @(posedge i_clk) begin
        if (past_valid && window && $past(o_fetch_valid) &&
            $stable(o_issued_count))
            assert ($stable(o_fetch_line));
    end

endmodule
