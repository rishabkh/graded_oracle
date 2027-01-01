module query_snapshot_queue #(
    parameter integer ENTRIES = 4,
    parameter integer SLOTS = 16,
    parameter integer POSITION_W = 16
) (
    input wire clk, ce,
    input wire request_valid,
    output wire request_ready,
    input wire [SLOTS-1:0] request_mask,
    input wire [POSITION_W-1:0] request_head,
    input wire [POSITION_W-1:0] request_budget,
    output wire front_valid,
    output wire [SLOTS-1:0] front_mask,
    output wire [POSITION_W-1:0] front_head,
    output wire [POSITION_W-1:0] front_budget,
    input wire retire,
    input wire response,
    output reg [$clog2(SLOTS+1)-1:0] issued,
    output reg [$clog2(ENTRIES+1)-1:0] used,
    output reg [$clog2(ENTRIES)-1:0] rd, wr,
    output wire [ENTRIES*SLOTS-1:0] masks_flat,
    output wire [ENTRIES*$clog2(SLOTS+1)-1:0] budgets_flat
);
    localparam integer PTR_W = $clog2(ENTRIES);
    localparam integer HEAD_W = $clog2(SLOTS);
    localparam integer BUDGET_W = $clog2(SLOTS+1);
    reg [SLOTS-1:0] masks [0:ENTRIES-1];
    reg [HEAD_W-1:0] heads [0:ENTRIES-1];
    reg [BUDGET_W-1:0] budgets [0:ENTRIES-1];

    assign front_valid = (used != 0);
    wire pop = ce && retire && front_valid;
    assign request_ready = ce && ((used < ENTRIES) || pop);
    wire push = request_valid && request_ready;
    assign front_mask = masks[rd];
    assign front_head = heads[rd];
    assign front_budget = budgets[rd];

    genvar slot;
    generate
        for (slot = 0; slot < ENTRIES; slot = slot + 1) begin : observation
            assign masks_flat[slot*SLOTS +: SLOTS] = masks[slot];
            assign budgets_flat[slot*BUDGET_W +: BUDGET_W] = budgets[slot];
        end
    endgenerate

    integer entry;
    initial begin
        rd = 0;
        wr = 0;
        used = 0;
        issued = 0;
        for (entry = 0; entry < ENTRIES; entry = entry + 1) begin
            masks[entry] = {SLOTS{1'b0}};
            heads[entry] = {HEAD_W{1'b0}};
            budgets[entry] = {BUDGET_W{1'b0}};
        end
    end

    always @(posedge clk) begin
        if (ce) begin
            if (push) begin
                masks[wr] <= request_mask;
                heads[wr] <= request_head[HEAD_W-1:0];
                budgets[wr] <= request_budget[BUDGET_W-1:0];
                wr <= (wr == ENTRIES-1) ? {PTR_W{1'b0}} : wr + 1'b1;
            end
            if (pop) begin
                rd <= (rd == ENTRIES-1) ? {PTR_W{1'b0}} : rd + 1'b1;
                issued <= {BUDGET_W{1'b0}};
            end else if (response && front_valid)
                issued <= issued + 1'b1;
            case ({push, pop})
                2'b10: used <= used + 1'b1;
                2'b01: used <= used - 1'b1;
                default: used <= used;
            endcase
        end
    end
endmodule

module packet_search_fifo #(
    parameter integer DATA_W  = 16,
    parameter integer COUNT_W = 16,
parameter integer DEPTH   = 16,
parameter integer SNAPSHOT_ENTRIES = 4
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
output wire                   query_done,
output wire [$clog2(SNAPSHOT_ENTRIES+1)-1:0] query_backlog,
output wire [$clog2(DEPTH+1)-1:0] query_emitted,
output wire [COUNT_W-1:0]     query_budget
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

    localparam integer SNAP_PTR_W = $clog2(SNAPSHOT_ENTRIES);
    localparam integer SNAP_BUDGET_W = $clog2(DEPTH+1);
    wire [SNAP_PTR_W-1:0] snapshot_rd, snapshot_wr;
    wire snapshot_valid;
    wire [DEPTH-1:0] snapshot_mask;
    wire [COUNT_W-1:0] snapshot_head;
    wire [SNAPSHOT_ENTRIES*DEPTH-1:0] snapshot_masks_flat;
    wire [SNAPSHOT_ENTRIES*SNAP_BUDGET_W-1:0] snapshot_budgets_flat;
    wire [DEPTH-1:0] snapshot_masks [0:SNAPSHOT_ENTRIES-1];
    wire [SNAP_BUDGET_W-1:0] snapshot_budgets [0:SNAPSHOT_ENTRIES-1];
    wire [SNAP_BUDGET_W-1:0] snapshot_weight [0:SNAPSHOT_ENTRIES-1];

    // All transfers use the common enable. Deasserting ce freezes every
    // register; it also prevents either input interface accepting a request.
    assign in_ready = ce && (fifo_count < DEPTH_COUNT);
    assign out_valid = ce && (fifo_count != ZERO);
    assign out_data = words[head];
    wire enqueue = in_valid && in_ready;
    wire dequeue = out_valid && out_ready;

    wire accept_query = ce && (state == IDLE) && snapshot_valid;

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

    function automatic [SNAP_BUDGET_W-1:0] snapshot_weight_of;
        input [DEPTH-1:0] bits;
        integer bit_number;
        begin
            snapshot_weight_of = {SNAP_BUDGET_W{1'b0}};
            for (bit_number = 0; bit_number < DEPTH; bit_number = bit_number + 1)
                snapshot_weight_of = snapshot_weight_of + bits[bit_number];
        end
    endfunction

    genvar snapshot_index;
    generate
        for (snapshot_index = 0; snapshot_index < SNAPSHOT_ENTRIES;
             snapshot_index = snapshot_index + 1) begin : snapshot_observation
            assign snapshot_masks[snapshot_index] =
                snapshot_masks_flat[snapshot_index*DEPTH +: DEPTH];
            assign snapshot_budgets[snapshot_index] =
                snapshot_budgets_flat[snapshot_index*SNAP_BUDGET_W +: SNAP_BUDGET_W];
            assign snapshot_weight[snapshot_index] =
                snapshot_weight_of(snapshot_masks[snapshot_index]);
        end
    endgenerate

    query_snapshot_queue #(
        .ENTRIES(SNAPSHOT_ENTRIES),
        .SLOTS(DEPTH),
        .POSITION_W(COUNT_W)
    ) query_snapshots (
        .clk(clk), .ce(ce),
        .request_valid(query_valid), .request_ready(query_ready),
        .request_mask(candidate_mask),
        .request_head(head), .request_budget(fifo_count),
        .front_valid(snapshot_valid), .front_mask(snapshot_mask),
        .front_head(snapshot_head), .front_budget(query_budget),
        .retire(query_done), .response(hit_valid),
        .issued(query_emitted), .used(query_backlog),
        .rd(snapshot_rd), .wr(snapshot_wr),
        .masks_flat(snapshot_masks_flat),
        .budgets_flat(snapshot_budgets_flat)
    );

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

            // Start the oldest captured query. Its FIFO view was sampled
            // at ingress, independently of scanner load and later traffic.
            case (state)
                IDLE: begin
                    if (accept_query) begin
                        pending_mask <= snapshot_mask;
                        query_head <= snapshot_head;
                        deadline <= query_budget;
                        if (snapshot_mask == {DEPTH{1'b0}})
                            state <= DONE;
                        else
                            state <= SCAN;
                    end
                end
                SCAN: begin
                    // No further query input or receiver readiness is
                    // needed: emit one captured match per enabled cycle.
                    pending_mask <= pending_after;
                    deadline <= query_budget - query_emitted - ONE;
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