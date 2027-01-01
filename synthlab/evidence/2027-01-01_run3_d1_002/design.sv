module zq_short_scheduler #(
    parameter integer WORD_W = 32'd16,
    parameter [WORD_W-1:0] INTERVAL_CYCLES = 16'd8,
    parameter [WORD_W-1:0] BLOCK_CYCLES = 16'd4,
    parameter integer REQUEST_DEPTH = 5,
    parameter [WORD_W-1:0] ZQ_SHORT_OPCODE = 16'h0056
) (
    input  wire                  clk,
    input  wire                  rst_n,
    input  wire                  i_ce,
    input  wire                  req_valid,
    output wire                  req_ready,
    output wire                  zq_issue,
    output wire [WORD_W-1:0]     zq_command,
    output reg                   cal_busy,
    output wire                  memory_blocked,
    output wire                  calibration_done,
    output wire [WORD_W-1:0]     req_ticket,
    output wire [WORD_W-1:0]     issued_ticket,
    output wire [WORD_W-1:0]     done_ticket,
    output wire                  issued_forced,
    output wire                  request_done
);
    // Supported configuration: WORD_W >= 2, INTERVAL_CYCLES >= 1,
    // and 1 <= BLOCK_CYCLES < the largest WORD_W-bit value.
    // i_ce is the controller clock enable. With it low, every state
    // register holds, including during calibration. Timing is measured
    // in enabled controller cycles.
    localparam [WORD_W-1:0] ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] ONE = {{(WORD_W-1){1'b0}}, 1'b1};

    reg [WORD_W-1:0] interval_count;
    reg [WORD_W-1:0] block_timer;
    reg [WORD_W-1:0] deadline;
    localparam integer REQUEST_PTR_W = $clog2(REQUEST_DEPTH);
    reg [WORD_W-1:0] request_mem [0:REQUEST_DEPTH-1];
    reg [REQUEST_PTR_W:0] request_rd, request_wr;
    reg [WORD_W-1:0] next_ticket, completed_ticket;
    reg active_forced;
    wire request_empty = (request_rd == request_wr);
    wire request_full =
        (request_rd[REQUEST_PTR_W-1:0] == request_wr[REQUEST_PTR_W-1:0]) &&
        (request_rd[REQUEST_PTR_W] != request_wr[REQUEST_PTR_W]);
    wire [REQUEST_PTR_W:0] request_used = (request_rd[REQUEST_PTR_W] == request_wr[REQUEST_PTR_W])
        ? (request_wr[REQUEST_PTR_W-1:0] - request_rd[REQUEST_PTR_W-1:0])
        : (REQUEST_DEPTH + request_wr[REQUEST_PTR_W-1:0] - request_rd[REQUEST_PTR_W-1:0]);
    wire request_push = req_valid && req_ready;
    wire [REQUEST_PTR_W:0] request_outstanding = request_used + active_forced;
    assign req_ticket = next_ticket;
    assign issued_ticket = request_mem[request_rd[REQUEST_PTR_W-1:0]];
    assign done_ticket = completed_ticket;
    assign issued_forced = zq_issue && !request_empty;
    assign request_done = calibration_done && active_forced;
    integer init_slot, slot;

    // Ticketed requests may wait behind an active calibration.
    // Backpressure preserves every accepted request until completion.
    assign req_ready = i_ce && !request_full;

    // The DRAM command interface is a non-backpressured issue strobe.
    // A forced request and an expired interval can share one calibration.
    assign zq_issue = i_ce && !cal_busy &&
                      (!request_empty || (interval_count == ZERO));
    assign zq_command = ZQ_SHORT_OPCODE;
    assign memory_blocked = cal_busy;
    assign calibration_done = i_ce && cal_busy && (block_timer == ONE);

    initial begin
        interval_count = INTERVAL_CYCLES - ONE;
        block_timer = ZERO;
        deadline = ZERO;
        cal_busy = 1'b0;
        request_rd = 0; request_wr = 0;
        next_ticket = ZERO; completed_ticket = ZERO;
        active_forced = 1'b0;
        for (init_slot = 0; init_slot < REQUEST_DEPTH; init_slot = init_slot + 1)
            request_mem[init_slot] = ZERO;
    end
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            request_rd <= 0; request_wr <= 0;
            next_ticket <= ZERO; completed_ticket <= ZERO;
            active_forced <= 1'b0;
            for (slot = 0; slot < REQUEST_DEPTH; slot = slot + 1)
                request_mem[slot] <= ZERO;
        end else if (i_ce) begin
            if (request_push) begin
                request_mem[request_wr[REQUEST_PTR_W-1:0]] <= next_ticket;
                next_ticket <= next_ticket + ONE;
                request_wr <= (request_wr[REQUEST_PTR_W-1:0] == REQUEST_DEPTH-1)
                    ? {~request_wr[REQUEST_PTR_W], {REQUEST_PTR_W{1'b0}}} : request_wr + 1'b1;
            end
            if (issued_forced)
                request_rd <= (request_rd[REQUEST_PTR_W-1:0] == REQUEST_DEPTH-1)
                    ? {~request_rd[REQUEST_PTR_W], {REQUEST_PTR_W{1'b0}}} : request_rd + 1'b1;
            if (zq_issue) active_forced <= !request_empty;
            else if (calibration_done) active_forced <= 1'b0;
            if (request_done) completed_ticket <= completed_ticket + ONE;
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            interval_count <= INTERVAL_CYCLES - ONE;
            block_timer <= ZERO;
            deadline <= ZERO;
            cal_busy <= 1'b0;
        end else if (i_ce) begin
            if (cal_busy) begin
                // Completion depends on the physical blocking timer,
                // not on the independently maintained response deadline.
                // No subsequent request is needed to make progress.
                if (block_timer == ONE) begin
                    cal_busy <= 1'b0;
                    block_timer <= ZERO;
                    deadline <= ZERO;
                end else begin
                    block_timer <= block_timer - ONE;
                    if (deadline != ZERO)
                        deadline <= deadline - ONE;
                end
            end else if (zq_issue) begin
                // Accept the forced request, or issue periodic maintenance.
                cal_busy <= 1'b1;
                block_timer <= BLOCK_CYCLES;
                deadline <= BLOCK_CYCLES + ONE;
                interval_count <= INTERVAL_CYCLES - ONE;
            end else begin
                interval_count <= interval_count - ONE;
            end
        end
    end
    always @(posedge clk)
        if (issued_forced)
            assert (issued_ticket == completed_ticket);

    // Global bounded-response safety: an accepted calibration must finish
    // before its enabled-cycle deadline expires.
    assert property (!cal_busy || (deadline != ZERO));
endmodule
