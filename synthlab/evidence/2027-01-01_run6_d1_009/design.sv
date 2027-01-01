module bus_turnaround_controller #(
    parameter integer WORD_BITS = 16,
    parameter integer RANK_BITS = 16,
    parameter integer TIMER_BITS = 16,
    parameter [TIMER_BITS-1:0] T_WTR  = 16'd5,
    parameter [TIMER_BITS-1:0] T_RTW  = 16'd7,
    parameter [TIMER_BITS-1:0] T_RANK = 16'd6,
    parameter integer QUEUE_DEPTH = 5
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
    output wire [$clog2(QUEUE_DEPTH+2)-1:0] buffered_commands,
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

    localparam integer PTR_BITS = $clog2(QUEUE_DEPTH);
    localparam integer COUNT_BITS = $clog2(QUEUE_DEPTH+1);
    localparam [COUNT_BITS-1:0] QUEUE_CAPACITY = QUEUE_DEPTH;
    reg [PTR_BITS:0] q_read_ptr;
    reg [PTR_BITS:0] q_write_ptr;
    reg q_write [0:QUEUE_DEPTH-1];
    reg [RANK_BITS-1:0] q_rank [0:QUEUE_DEPTH-1];
    reg [WORD_BITS-1:0] q_word [0:QUEUE_DEPTH-1];
    reg [TIMER_BITS-1:0] q_gap [0:QUEUE_DEPTH-1];
    reg [QUEUE_DEPTH-1:0] q_used;
    wire [PTR_BITS-1:0] q_read_index = q_read_ptr[PTR_BITS-1:0];
    wire [PTR_BITS-1:0] q_write_index = q_write_ptr[PTR_BITS-1:0];
    wire q_empty = (q_read_ptr == q_write_ptr);
    wire q_full = (q_read_index == q_write_index) &&
                  (q_read_ptr[PTR_BITS] != q_write_ptr[PTR_BITS]);
    wire [COUNT_BITS-1:0] q_count;
    wire q_take;
    integer q_init;
    integer q_slot;
    integer q_scan;

    function [PTR_BITS:0] queue_next;
        input [PTR_BITS:0] ptr;
        begin
            if (ptr[PTR_BITS-1:0] == QUEUE_DEPTH-1)
                queue_next = {!ptr[PTR_BITS], {PTR_BITS{1'b0}}};
            else
                queue_next = {ptr[PTR_BITS], ptr[PTR_BITS-1:0] + 1'b1};
        end
    endfunction

    function [TIMER_BITS-1:0] turnaround_delay;
        input next_write;
        input [RANK_BITS-1:0] next_rank;
        input prior_write;
        input [RANK_BITS-1:0] prior_rank;
        begin
            turnaround_delay = TIMER_ZERO;
            if (prior_write && !next_write)
                turnaround_delay = T_WTR;
            else if (!prior_write && next_write)
                turnaround_delay = T_RTW;
            if ((next_rank != prior_rank) && (T_RANK > turnaround_delay))
                turnaround_delay = T_RANK;
        end
    endfunction

    always @(*) begin
        for (q_scan = 0; q_scan < QUEUE_DEPTH; q_scan = q_scan + 1) begin
            if (q_read_ptr[PTR_BITS] == q_write_ptr[PTR_BITS])
                q_used[q_scan] = (q_scan >= q_read_index) &&
                                 (q_scan < q_write_index);
            else
                q_used[q_scan] = (q_scan >= q_read_index) ||
                                 (q_scan < q_write_index);
        end
    end

    // Transfers occur only on enabled scheduling cycles. A pending request
    // advances without another request and presents valid independently of ready.
    assign cmd_ready = rst_n && i_ce && !q_full;
    assign bus_valid = i_ce && pending && (wait_left == TIMER_ZERO);
    assign bus_write = pending_write;
    assign bus_rank = pending_rank;
    assign bus_word = pending_word;

    wire accept_cmd = cmd_valid && cmd_ready;
    wire issue_cmd = bus_valid && bus_ready;

    assign q_take = i_ce && !pending && !q_empty;
    assign q_count = (q_read_ptr[PTR_BITS] == q_write_ptr[PTR_BITS]) ?
                     q_write_index - q_read_index :
                     QUEUE_CAPACITY - q_read_index + q_write_index;
    assign buffered_commands = {1'b0, q_count} + pending;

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
        q_read_ptr = {(PTR_BITS+1){1'b0}};
        q_write_ptr = {(PTR_BITS+1){1'b0}};
        for (q_init = 0; q_init < QUEUE_DEPTH; q_init = q_init + 1) begin
            q_write[q_init] = 1'b0;
            q_rank[q_init] = {RANK_BITS{1'b0}};
            q_word[q_init] = {WORD_BITS{1'b0}};
            q_gap[q_init] = TIMER_ZERO;
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            q_read_ptr <= {(PTR_BITS+1){1'b0}};
            q_write_ptr <= {(PTR_BITS+1){1'b0}};
            for (q_slot = 0; q_slot < QUEUE_DEPTH; q_slot = q_slot + 1) begin
                q_write[q_slot] <= 1'b0;
                q_rank[q_slot] <= {RANK_BITS{1'b0}};
                q_word[q_slot] <= {WORD_BITS{1'b0}};
                q_gap[q_slot] <= TIMER_ZERO;
            end
        end else if (i_ce) begin
            // Keep eligibility local to each buffered command.
            for (q_slot = 0; q_slot < QUEUE_DEPTH; q_slot = q_slot + 1) begin
                if (!q_used[q_slot])
                    q_gap[q_slot] <= TIMER_ZERO;
                else if (issue_cmd)
                    q_gap[q_slot] <= turnaround_delay(
                        q_write[q_slot], q_rank[q_slot],
                        pending_write, pending_rank);
                else if (q_gap[q_slot] != TIMER_ZERO)
                    q_gap[q_slot] <= q_gap[q_slot] - TIMER_ONE;
            end

            if (q_take)
                q_read_ptr <= queue_next(q_read_ptr);

            if (accept_cmd) begin
                q_write_ptr <= queue_next(q_write_ptr);
                q_write[q_write_index] <= cmd_write;
                q_rank[q_write_index] <= cmd_rank;
                q_word[q_write_index] <= cmd_word;
                // An issue on this edge supersedes the previous bus history.
                if (issue_cmd)
                    q_gap[q_write_index] <= turnaround_delay(
                        cmd_write, cmd_rank, pending_write, pending_rank);
                else if (required_gap != TIMER_ZERO)
                    q_gap[q_write_index] <= required_gap - TIMER_ONE;
                else
                    q_gap[q_write_index] <= TIMER_ZERO;
            end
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
            if (q_take) begin
                pending <= 1'b1;
                pending_write <= q_write[q_read_index];
                pending_rank <= q_rank[q_read_index];
                pending_word <= q_word[q_read_index];
                // Preserve the conservative pre-edge eligibility snapshot.
                wait_left <= q_gap[q_read_index];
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
