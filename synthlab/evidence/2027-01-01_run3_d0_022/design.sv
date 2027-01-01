module packet_search_fifo #(
    parameter integer DATA_W  = 16,
    parameter integer COUNT_W = 16,
    parameter integer DEPTH   = 16
) (
    input  wire                   clk,
    input  wire                   ce,
    input  wire                   scope_begin,
    input  wire                   scope_end,

    input  wire                   in_valid,
    output wire                   in_ready,
    input  wire [DATA_W-1:0]      in_data,
    output wire                   out_valid,
    input  wire                   out_ready,
    output wire [DATA_W-1:0]      out_data,

    input  wire                   query_valid,
    output wire                   query_ready,
    input  wire [DATA_W-1:0]      query_key,
    output wire                   hit_valid,
    output wire [COUNT_W-1:0]     hit_position,
    output wire                   query_done
);
    localparam [COUNT_W-1:0] ZERO = {COUNT_W{1'b0}};
    localparam [COUNT_W-1:0] ONE = {{(COUNT_W-1){1'b0}}, 1'b1};
    localparam [COUNT_W-1:0] DEPTH_COUNT = DEPTH;
    localparam [COUNT_W-1:0] LAST_SLOT = DEPTH_COUNT - ONE;
    localparam [COUNT_W:0] DEPTH_EXT = {1'b0, DEPTH_COUNT};
    localparam [DATA_W-1:0] DATA_ZERO = {DATA_W{1'b0}};

    typedef enum logic [1:0] {
        IDLE = 2'b00,
        SCAN = 2'b01,
        DONE = 2'b10
    } state_t;
    state_t state;

    reg [DATA_W-1:0] words [0:DEPTH-1];
    reg [DEPTH-1:0] slot_valid;
    reg [COUNT_W-1:0] head;
    reg [COUNT_W-1:0] tail;
    reg [COUNT_W-1:0] fifo_count;

    reg [DEPTH-1:0] pending_mask;
    reg [COUNT_W-1:0] query_head;
    reg [COUNT_W-1:0] deadline;
    reg window;
    reg past_valid;

    // All transfers use the common enable. Deasserting ce freezes every
    // register; it also prevents either input interface accepting a request.
    assign in_ready = ce && (fifo_count < DEPTH_COUNT);
    assign out_valid = ce && (fifo_count != ZERO);
    assign out_data = words[head];
    wire enqueue = in_valid && in_ready;
    wire dequeue = out_valid && out_ready;

    assign query_ready = ce && (state == IDLE);
    wire accept_query = query_valid && query_ready;

    // Search results are an always-accepted stream on enabled cycles.
    // Positions are offsets from the head at query acceptance, not from
    // the potentially changing live FIFO head. Physical slots are visited
    // in priority order; ordinary packet dequeue remains FIFO ordered.
    assign hit_valid = ce && (state == SCAN);
    assign query_done = (state == DONE);

    wire [DEPTH-1:0] candidate_mask;
    wire [DEPTH-1:0] expected_valid;
    wire [COUNT_W-1:0] valid_sum [0:DEPTH];
    wire [COUNT_W-1:0] pending_sum [0:DEPTH];
    wire [COUNT_W-1:0] valid_count = valid_sum[DEPTH];
    wire [COUNT_W-1:0] pending_count = pending_sum[DEPTH];
    assign valid_sum[0] = ZERO;
    assign pending_sum[0] = ZERO;

    wire [COUNT_W:0] tail_sum = {1'b0, head} + {1'b0, fifo_count};
    wire [COUNT_W:0] wrapped_tail =
        (tail_sum >= DEPTH_EXT) ? tail_sum - DEPTH_EXT : tail_sum;
    wire [COUNT_W-1:0] expected_tail = wrapped_tail[COUNT_W-1:0];

    genvar g;
    generate
        for (g = 0; g < DEPTH; g = g + 1) begin : slots
            localparam [COUNT_W:0] SLOT_NUMBER = g;
            wire [COUNT_W:0] distance_from_head =
                (SLOT_NUMBER >= {1'b0, head})
                ? SLOT_NUMBER - {1'b0, head}
                : SLOT_NUMBER + DEPTH_EXT - {1'b0, head};

            assign expected_valid[g] =
                distance_from_head < {1'b0, fifo_count};
            assign candidate_mask[g] =
                slot_valid[g] && (words[g] == query_key);
            assign valid_sum[g+1] = valid_sum[g] +
                {{(COUNT_W-1){1'b0}}, slot_valid[g]};
            assign pending_sum[g+1] = pending_sum[g] +
                {{(COUNT_W-1){1'b0}}, pending_mask[g]};
        end
    endgenerate

    reg [DEPTH-1:0] selected_onehot;
    reg [COUNT_W-1:0] selected_slot;
    reg selected_found;
    always @(*) begin
        selected_onehot = {DEPTH{1'b0}};
        selected_slot = ZERO;
        selected_found = 1'b0;
        for (integer j = 0; j < DEPTH; j = j + 1) begin
            if (!selected_found && pending_mask[j]) begin
                selected_onehot[j] = 1'b1;
                selected_slot = j;
                selected_found = 1'b1;
            end
        end
    end

    assign hit_position = (selected_slot >= query_head)
        ? selected_slot - query_head
        : (DEPTH_COUNT - query_head) + selected_slot;

    wire [DEPTH-1:0] pending_after = pending_mask & ~selected_onehot;
    wire deadline_expired = (deadline == ZERO);

    initial begin
        state = IDLE;
        slot_valid = {DEPTH{1'b0}};
        head = ZERO;
        tail = ZERO;
        fifo_count = ZERO;
        pending_mask = {DEPTH{1'b0}};
        query_head = ZERO;
        deadline = ZERO;
        window = 1'b0;
        past_valid = 1'b0;
        for (integer k = 0; k < DEPTH; k = k + 1)
            words[k] = DATA_ZERO;
    end

    always @(posedge clk) begin
        if (ce) begin
            past_valid <= 1'b1;

            // Repeated between-scope windows; closing wins if both occur.
            if (scope_end)
                window <= 1'b0;
            else if (scope_begin)
                window <= 1'b1;

            if (enqueue) begin
                words[tail] <= in_data;
                slot_valid[tail] <= 1'b1;
                tail <= (tail == LAST_SLOT) ? ZERO : tail + ONE;
            end
            if (dequeue) begin
                slot_valid[head] <= 1'b0;
                head <= (head == LAST_SLOT) ? ZERO : head + ONE;
            end
            case ({enqueue, dequeue})
                2'b10: fifo_count <= fifo_count + ONE;
                2'b01: fifo_count <= fifo_count - ONE;
                default: fifo_count <= fifo_count;
            endcase

            // Compare every resident word in parallel at acceptance.
            // The snapshot includes the pre-edge FIFO contents, so a
            // simultaneous enqueue/dequeue cannot alter this query later.
            case (state)
                IDLE: begin
                    if (accept_query) begin
                        pending_mask <= candidate_mask;
                        query_head <= head;
                        deadline <= fifo_count;
                        if (candidate_mask == {DEPTH{1'b0}})
                            state <= DONE;
                        else
                            state <= SCAN;
                    end
                end
                SCAN: begin
                    // No further query input or receiver readiness is
                    // needed: emit one captured match per enabled cycle.
                    pending_mask <= pending_after;
                    deadline <= deadline - ONE;
                    if (pending_after == {DEPTH{1'b0}})
                        state <= DONE;
                end
                DONE: begin
                    state <= IDLE;
                end
                default: begin
                    state <= IDLE;
                    pending_mask <= {DEPTH{1'b0}};
                end
            endcase
        end
    end

    // Bounded response inside the latched scope: when the countdown
    // expires, the accepted query must no longer be outstanding.
    always @(posedge clk)
        if (past_valid && window && $rose(deadline_expired))
            assert (state != SCAN);
endmodule