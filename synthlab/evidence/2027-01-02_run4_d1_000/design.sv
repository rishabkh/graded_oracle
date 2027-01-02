module trellis_acs_watchdog #(
    parameter WORD_W = 16,
    parameter STATES = 2,
   parameter TRACE_DEPTH = 2,
   parameter RESULT_DEPTH = 8
) (
    input  wire                         clk,
    input  wire                         i_valid,
    output wire                         o_ready,
    input  wire [STATES*WORD_W-1:0]      i_branch_straight,
    input  wire [STATES*WORD_W-1:0]      i_branch_cross,
    output reg                          o_valid,
    input  wire                         i_out_ready,
    output wire [STATES*WORD_W-1:0]      o_metrics,
    output wire [TRACE_DEPTH*WORD_W-1:0] o_traceback,
    output wire [4*WORD_W-1:0]           o_stage_counts,
    output wire [WORD_W-1:0]             o_deadline,
   output wire                         o_busy,
   output reg  [WORD_W-1:0]             o_result_ticket,
   output wire [2*WORD_W-1:0]           o_result_counts,
   output wire [$clog2(RESULT_DEPTH):0] o_result_fill,
   output reg  [WORD_W-1:0]             o_best_metric,
   output reg  [WORD_W-1:0]             o_metric_spread
);
    // Supported configurations have 2 <= STATES <= WORD_W and TRACE_DEPTH >= 2.
    localparam [WORD_W-1:0] WORD_ZERO       = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] WORD_ONE        = {{(WORD_W-1){1'b0}}, 1'b1};
    localparam [WORD_W-1:0] WORD_MAX        = {WORD_W{1'b1}};
    localparam [WORD_W-1:0] ST_IDLE         = 16'd0;
    localparam [WORD_W-1:0] ST_ADD          = 16'd1;
    localparam [WORD_W-1:0] ST_SELECT       = 16'd2;
    localparam [WORD_W-1:0] ST_TRACE        = 16'd3;
    localparam [WORD_W-1:0] SERVICE_CYCLES  = 16'd3;
    localparam [WORD_W-1:0] BUDGET_PLUS_ONE = 16'd4;
    localparam [WORD_W-1:0] DECISION_MASK   = WORD_MAX >> (WORD_W-STATES);
   // RESULT_DEPTH is a power of two; the extra pointer bit records wrap.
   localparam RESULT_ADDR_W = $clog2(RESULT_DEPTH);
   reg [RESULT_ADDR_W:0] result_rd_ptr;
   reg [RESULT_ADDR_W:0] result_wr_ptr;
   reg [WORD_W-1:0] prefetched_count;
   reg [WORD_W-1:0] retired_count;
   reg [WORD_W-1:0] result_ticket_mem [0:RESULT_DEPTH-1];
   reg [WORD_W-1:0] result_metric_mem [0:RESULT_DEPTH-1][0:STATES-1];
   reg [WORD_W-1:0] result_trace_mem [0:RESULT_DEPTH-1][0:TRACE_DEPTH-1];
   reg [WORD_W-1:0] held_metric [0:STATES-1];
   reg [WORD_W-1:0] held_trace [0:TRACE_DEPTH-1];
   reg [WORD_W-1:0] worst_metric;
   wire [RESULT_ADDR_W:0] result_used;
   wire [RESULT_ADDR_W-1:0] result_offset [0:RESULT_DEPTH-1];
   wire [RESULT_DEPTH-1:0] result_live;
   wire [RESULT_ADDR_W+1:0] result_outstanding;
   wire result_empty;
   wire result_full;
   wire result_push;
   wire result_load;
   wire result_take;
   integer init_slot;
   integer init_state;
   integer init_trace;
   integer move_state;
   integer move_trace;
   integer reduce_state;

    reg [WORD_W-1:0] phase;
    reg [WORD_W-1:0] deadline;
    reg [WORD_W-1:0] accepted_count;
    reg [WORD_W-1:0] added_count;
    reg [WORD_W-1:0] selected_count;
    reg [WORD_W-1:0] completed_count;

    reg [WORD_W-1:0] path_metric       [0:STATES-1];
    reg [WORD_W-1:0] branch_straight   [0:STATES-1];
    reg [WORD_W-1:0] branch_cross      [0:STATES-1];
    reg [WORD_W-1:0] candidate_straight[0:STATES-1];
    reg [WORD_W-1:0] candidate_cross   [0:STATES-1];
    reg [STATES-1:0] survivor_sel;
    reg [WORD_W-1:0] trace_mem         [0:TRACE_DEPTH-1];

    wire [STATES-1:0] choose_cross;
    wire [WORD_W-1:0] unfinished_count;
    wire [WORD_W-1:0] decision_word;
    wire accept;
    wire idle;

    assign o_busy = (phase != ST_IDLE);
   assign o_ready = !o_busy && !result_full;
    assign accept = i_valid && o_ready;
    assign idle = !o_busy && !i_valid && !i_out_ready;
    assign unfinished_count = accepted_count - completed_count;
    assign decision_word = {{(WORD_W-STATES){1'b0}}, survivor_sel};
    assign o_stage_counts = {accepted_count, added_count,
                             selected_count, completed_count};
    assign o_deadline = deadline;
   assign result_used = result_wr_ptr - result_rd_ptr;
   assign result_empty = result_wr_ptr == result_rd_ptr;
   assign result_full =
       (result_wr_ptr[RESULT_ADDR_W] != result_rd_ptr[RESULT_ADDR_W]) &&
       (result_wr_ptr[RESULT_ADDR_W-1:0] ==
        result_rd_ptr[RESULT_ADDR_W-1:0]);
   assign result_push = phase == ST_TRACE;
   assign result_load = !result_empty && (!o_valid || i_out_ready);
   assign result_take = o_valid && i_out_ready;
   assign o_result_counts = {prefetched_count, retired_count};
   assign o_result_fill = result_used;
   assign result_outstanding =
       {1'b0, result_used} + (phase != ST_IDLE) + o_valid;

   genvar r;
   generate
       for (r = 0; r < RESULT_DEPTH; r = r + 1) begin : result_position
           assign result_offset[r] = r - result_rd_ptr[RESULT_ADDR_W-1:0];
           assign result_live[r] = {1'b0, result_offset[r]} < result_used;
       end
   endgenerate

   always @(*) begin
       o_best_metric = held_metric[0];
       worst_metric = held_metric[0];
       for (reduce_state = 1; reduce_state < STATES; reduce_state = reduce_state + 1) begin
           if (held_metric[reduce_state] < o_best_metric)
               o_best_metric = held_metric[reduce_state];
           if (held_metric[reduce_state] > worst_metric)
               worst_metric = held_metric[reduce_state];
       end
       o_metric_spread = worst_metric - o_best_metric;
   end

    function automatic [WORD_W-1:0] sat_add;
        input [WORD_W-1:0] a;
        input [WORD_W-1:0] b;
        begin
            if (b > (WORD_MAX - a))
                sat_add = WORD_MAX;
            else
                sat_add = a + b;
        end
    endfunction

    initial begin
        phase = ST_IDLE;
        deadline = WORD_ZERO;
        accepted_count = WORD_ZERO;
        added_count = WORD_ZERO;
        selected_count = WORD_ZERO;
        completed_count = WORD_ZERO;
        o_valid = 1'b0;
    end

   initial begin
       result_rd_ptr = {(RESULT_ADDR_W+1){1'b0}};
       result_wr_ptr = {(RESULT_ADDR_W+1){1'b0}};
       prefetched_count = WORD_ZERO;
       retired_count = WORD_ZERO;
       o_result_ticket = WORD_ZERO;
       for (init_slot = 0; init_slot < RESULT_DEPTH; init_slot = init_slot + 1) begin
           result_ticket_mem[init_slot] = WORD_ZERO;
           for (init_state = 0; init_state < STATES; init_state = init_state + 1)
               result_metric_mem[init_slot][init_state] = WORD_ZERO;
           for (init_trace = 0; init_trace < TRACE_DEPTH; init_trace = init_trace + 1)
               result_trace_mem[init_slot][init_trace] = WORD_ZERO;
       end
       for (init_state = 0; init_state < STATES; init_state = init_state + 1)
           held_metric[init_state] = WORD_ZERO;
       for (init_trace = 0; init_trace < TRACE_DEPTH; init_trace = init_trace + 1)
           held_trace[init_trace] = WORD_ZERO;
   end

    // A request advances autonomously through ADD, SELECT, and TRACE.
    // Admission budgets the new operation plus previously unfinished work.
   // Completion publishes into the reserved FIFO slot, before retirement.
    always @(posedge clk) begin
        if (!idle) begin

            case (phase)
                ST_IDLE: begin
                    if (accept) begin
                        accepted_count <= accepted_count + WORD_ONE;
                        deadline <= unfinished_count + SERVICE_CYCLES;
                        phase <= ST_ADD;
                    end
                end
                ST_ADD: begin
                    added_count <= added_count + WORD_ONE;
                    deadline <= deadline - WORD_ONE;
                    phase <= ST_SELECT;
                end
                ST_SELECT: begin
                    selected_count <= selected_count + WORD_ONE;
                    deadline <= deadline - WORD_ONE;
                    phase <= ST_TRACE;
                end
                ST_TRACE: begin
                    completed_count <= completed_count + WORD_ONE;
                    deadline <= deadline - WORD_ONE;
                    phase <= ST_IDLE;
                end
                default: begin
                    // Illegal phases hold rather than silently discard work.
                end
            endcase
        end
    end

    genvar s;
    generate
        for (s = 0; s < STATES; s = s + 1) begin : acs_state
            localparam PREDECESSOR = (s + STATES - 1) % STATES;

            initial begin
                path_metric[s] = (s == 0) ? WORD_ZERO : WORD_MAX;
                branch_straight[s] = WORD_ZERO;
                branch_cross[s] = WORD_ZERO;
                candidate_straight[s] = WORD_ZERO;
                candidate_cross[s] = WORD_ZERO;
                survivor_sel[s] = 1'b0;
            end

            assign choose_cross[s] = candidate_cross[s] < candidate_straight[s];
           assign o_metrics[s*WORD_W +: WORD_W] = held_metric[s];

            always @(posedge clk) begin
                if (accept) begin
                    branch_straight[s] <= i_branch_straight[s*WORD_W +: WORD_W];
                    branch_cross[s] <= i_branch_cross[s*WORD_W +: WORD_W];
                end
                if (phase == ST_ADD) begin
                    candidate_straight[s] <= sat_add(path_metric[s], branch_straight[s]);
                    candidate_cross[s] <= sat_add(path_metric[PREDECESSOR], branch_cross[s]);
                end
                if (phase == ST_SELECT) begin
                    path_metric[s] <= choose_cross[s] ? candidate_cross[s]
                                                     : candidate_straight[s];
                    survivor_sel[s] <= choose_cross[s];
                end
            end
        end
    endgenerate

    // Each traceback entry stores one trellis step's predecessor decisions.
    // The newest entry is zero; older entries shift toward the end.
    genvar t;
    generate
        for (t = 0; t < TRACE_DEPTH; t = t + 1) begin : traceback_entry
            initial trace_mem[t] = WORD_ZERO;
           assign o_traceback[t*WORD_W +: WORD_W] = held_trace[t];
            if (t == 0) begin : newest
                always @(posedge clk)
                    if (phase == ST_TRACE)
                        trace_mem[t] <= decision_word;
            end else begin : older
                always @(posedge clk)
                    if (phase == ST_TRACE)
                        trace_mem[t] <= trace_mem[t-1];
            end
        end
    endgenerate

   // Admission reserves space, so TRACE never waits for the output receiver.
   // Save the post-TRACE history rather than the previous traceback window.
   always @(posedge clk) begin
       if (result_push) begin
           result_ticket_mem[result_wr_ptr[RESULT_ADDR_W-1:0]] <=
               completed_count + WORD_ONE;
           for (move_state = 0; move_state < STATES; move_state = move_state + 1)
               result_metric_mem[result_wr_ptr[RESULT_ADDR_W-1:0]][move_state] <=
                   path_metric[move_state];
           for (move_trace = 0; move_trace < TRACE_DEPTH; move_trace = move_trace + 1) begin
               if (move_trace == 0)
                   result_trace_mem[result_wr_ptr[RESULT_ADDR_W-1:0]][move_trace] <=
                       decision_word;
               else
                   result_trace_mem[result_wr_ptr[RESULT_ADDR_W-1:0]][move_trace] <=
                       trace_mem[move_trace-1];
           end
           result_wr_ptr <= result_wr_ptr + 1'b1;
       end

       if (result_take)
           retired_count <= retired_count + WORD_ONE;

       if (result_load) begin
           result_rd_ptr <= result_rd_ptr + 1'b1;
           prefetched_count <= prefetched_count + WORD_ONE;
           o_result_ticket <= result_ticket_mem[result_rd_ptr[RESULT_ADDR_W-1:0]];
           for (move_state = 0; move_state < STATES; move_state = move_state + 1)
               held_metric[move_state] <=
                   result_metric_mem[result_rd_ptr[RESULT_ADDR_W-1:0]][move_state];
           for (move_trace = 0; move_trace < TRACE_DEPTH; move_trace = move_trace + 1)
               held_trace[move_trace] <=
                   result_trace_mem[result_rd_ptr[RESULT_ADDR_W-1:0]][move_trace];
           o_valid <= 1'b1;
       end else if (result_take) begin
           o_valid <= 1'b0;
       end
   end

   always @(*) begin
       if (o_valid)
           assert (o_result_ticket == retired_count + WORD_ONE);
   end

    // Globally, an accepted request must complete before its budget expires.
    assert property ((phase == ST_IDLE) || (deadline != WORD_ZERO));
endmodule