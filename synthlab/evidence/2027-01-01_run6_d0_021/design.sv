module bus_turnaround_controller #(
    parameter integer WORD_BITS = 16,
    parameter integer RANK_BITS = 16,
    parameter integer TIMER_BITS = 16,
    parameter [TIMER_BITS-1:0] T_WTR  = 16'd5,
    parameter [TIMER_BITS-1:0] T_RTW  = 16'd7,
    parameter [TIMER_BITS-1:0] T_RANK = 16'd6
) (
    input  wire                  clk,
    input  wire                  rst_n,
    input  wire                  i_ce,
    input  wire                  cmd_valid,
    output wire                  cmd_ready,
    input  wire                  cmd_write,
    input  wire [RANK_BITS-1:0]   cmd_rank,
    input  wire [WORD_BITS-1:0]   cmd_word,
    output wire                  bus_valid,
    input  wire                  bus_ready,
    output wire                  bus_write,
    output wire [RANK_BITS-1:0]   bus_rank,
    output wire [WORD_BITS-1:0]   bus_word,
    output reg  [TIMER_BITS-1:0]  wait_left
);
    localparam [TIMER_BITS-1:0] TIMER_ZERO = {TIMER_BITS{1'b0}};
    localparam [TIMER_BITS-1:0] TIMER_ONE =
        {{(TIMER_BITS-1){1'b0}}, 1'b1};
    localparam [TIMER_BITS-1:0] DIRECTION_MAX =
        (T_WTR > T_RTW) ? T_WTR : T_RTW;
    localparam [TIMER_BITS-1:0] MAX_GAP =
        (DIRECTION_MAX > T_RANK) ? DIRECTION_MAX : T_RANK;

    reg pending;
    reg pending_write;
    reg [RANK_BITS-1:0] pending_rank;
    reg [WORD_BITS-1:0] pending_word;
    reg last_valid;
    reg last_write;
    reg [RANK_BITS-1:0] last_rank;

    // Offset-coded countdowns. Subtraction deliberately wraps at TIMER_BITS.
    // Progress advances toward its deadline; neither register needs clearing
    // when the interval expires.
    reg [TIMER_BITS-1:0] wtr_deadline;
    reg [TIMER_BITS-1:0] wtr_progress;
    reg [TIMER_BITS-1:0] rtw_deadline;
    reg [TIMER_BITS-1:0] rtw_progress;
    reg [TIMER_BITS-1:0] rank_deadline;
    reg [TIMER_BITS-1:0] rank_progress;

    wire [TIMER_BITS-1:0] wtr_remaining = wtr_deadline - wtr_progress;
    wire [TIMER_BITS-1:0] rtw_remaining = rtw_deadline - rtw_progress;
    wire [TIMER_BITS-1:0] rank_remaining = rank_deadline - rank_progress;
    reg [TIMER_BITS-1:0] required_gap;

    // Transfers occur only on enabled scheduling cycles. A pending request
    // advances without another request and presents valid independently of ready.
    assign cmd_ready = rst_n && i_ce && !pending;
    assign bus_valid = i_ce && pending && (wait_left == TIMER_ZERO);
    assign bus_write = pending_write;
    assign bus_rank = pending_rank;
    assign bus_word = pending_word;

    wire accept_cmd = cmd_valid && cmd_ready;
    wire issue_cmd = bus_valid && bus_ready;

    always @(*) begin
        required_gap = TIMER_ZERO;
        if (last_valid) begin
            if (last_write && !cmd_write)
                required_gap = wtr_remaining;
            else if (!last_write && cmd_write)
                required_gap = rtw_remaining;
            if ((cmd_rank != last_rank) &&
                (rank_remaining > required_gap))
                required_gap = rank_remaining;
        end
    end

    initial begin
        pending = 1'b0;
        pending_write = 1'b0;
        pending_rank = {RANK_BITS{1'b0}};
        pending_word = {WORD_BITS{1'b0}};
        last_valid = 1'b0;
        last_write = 1'b0;
        last_rank = {RANK_BITS{1'b0}};
        wait_left = TIMER_ZERO;
        wtr_deadline = TIMER_ZERO;
        wtr_progress = TIMER_ZERO;
        rtw_deadline = TIMER_ZERO;
        rtw_progress = TIMER_ZERO;
        rank_deadline = TIMER_ZERO;
        rank_progress = TIMER_ZERO;
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            pending <= 1'b0;
            pending_write <= 1'b0;
            pending_rank <= {RANK_BITS{1'b0}};
            pending_word <= {WORD_BITS{1'b0}};
            last_valid <= 1'b0;
            last_write <= 1'b0;
            last_rank <= {RANK_BITS{1'b0}};
            wait_left <= TIMER_ZERO;
            wtr_deadline <= TIMER_ZERO;
            wtr_progress <= TIMER_ZERO;
            rtw_deadline <= TIMER_ZERO;
            rtw_progress <= TIMER_ZERO;
            rank_deadline <= TIMER_ZERO;
            rank_progress <= TIMER_ZERO;
        end else if (i_ce) begin
            if (accept_cmd) begin
                pending <= 1'b1;
                pending_write <= cmd_write;
                pending_rank <= cmd_rank;
                pending_word <= cmd_word;
                // Sampling before this edge's timer advance is conservative.
                wait_left <= required_gap;
            end else if (pending && (wait_left != TIMER_ZERO)) begin
                wait_left <= wait_left - TIMER_ONE;
            end else if (issue_cmd) begin
                pending <= 1'b0;
            end

            if (issue_cmd) begin
                last_valid <= 1'b1;
                last_write <= pending_write;
                last_rank <= pending_rank;
            end

            // A write starts the write-to-read exclusion interval.
            // Rearming freezes progress and places the deadline T_WTR ahead.
            if (issue_cmd && pending_write) begin
                wtr_deadline <= wtr_progress + T_WTR;
            end else if (wtr_progress != wtr_deadline) begin
                wtr_progress <= wtr_progress + TIMER_ONE;
            end

            // A read starts the read-to-write exclusion interval.
            if (issue_cmd && !pending_write) begin
                rtw_deadline <= rtw_progress + T_RTW;
            end else if (rtw_progress != rtw_deadline) begin
                rtw_progress <= rtw_progress + TIMER_ONE;
            end

            // Every issued command starts a rank-switch exclusion interval.
            if (issue_cmd) begin
                rank_deadline <= rank_progress + T_RANK;
            end else if (rank_progress != rank_deadline) begin
                rank_progress <= rank_progress + TIMER_ONE;
            end
        end
    end

    always @(*) assert (wait_left <= MAX_GAP);
endmodule
