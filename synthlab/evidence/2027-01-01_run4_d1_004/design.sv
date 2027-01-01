module paced_reservation_queue #(
    parameter integer DATA_W = 8,
    parameter integer COUNT_W = 8,
    parameter integer DEPTH = 8,
    parameter integer CREDIT_LIMIT = 128,
    parameter integer INTERVAL = 4
) (
    input  wire clk,
    input  wire in_valid,
    output wire in_ready,
    input  wire [DATA_W-1:0] in_data,
    input  wire return_credit,
    output wire out_valid,
    input  wire out_ready,
    output wire [DATA_W-1:0] out_data,
    output reg [COUNT_W-1:0] credits,
    output reg [$clog2(DEPTH+1)-1:0] queued,
    output reg [$clog2(DEPTH+1)-1:0] refunds,
    output reg [((INTERVAL > 1) ? $clog2(INTERVAL) : 1)-1:0] delay_count
);
    localparam integer PTR_W = $clog2(DEPTH);
    localparam integer LEVEL_W = $clog2(DEPTH+1);
    localparam integer WAIT_W = (INTERVAL > 1) ? $clog2(INTERVAL) : 1;
    localparam integer REFUND_WINDOW = 8;
    localparam integer REFUND_AGE_W = $clog2(REFUND_WINDOW);
    localparam logic [PTR_W-1:0] LAST_SLOT = DEPTH - 1;
    localparam logic [LEVEL_W-1:0] SLOTS = DEPTH;
    localparam logic [WAIT_W-1:0] RELOAD = INTERVAL - 1;
    localparam logic [COUNT_W-1:0] LIMIT = CREDIT_LIMIT;
    localparam logic [REFUND_AGE_W-1:0] LAST_REFUND_TICK = REFUND_WINDOW - 1;

    reg [PTR_W-1:0] head;
    reg [PTR_W-1:0] tail;
    reg [DATA_W-1:0] words [0:DEPTH-1];
    reg [REFUND_AGE_W-1:0] refund_timer;

    assign in_ready = (credits != {COUNT_W{1'b0}})
        && (queued < SLOTS);
    wire take = in_valid && in_ready;
    wire resident = (queued != {LEVEL_W{1'b0}});
    assign out_valid = (delay_count == {WAIT_W{1'b0}})
        && (resident || take);
    assign out_data = resident ? words[head] : in_data;

    wire issue = out_valid && out_ready;
    wire bypass = !resident && issue;
    wire enqueue = take && !bypass;
    wire dequeue = resident && issue;

    // Coalesce returns, but release them immediately on credit starvation.
    wire release_refunds = (refunds != {LEVEL_W{1'b0}})
        && ((refunds == SLOTS)
            || (refund_timer == LAST_REFUND_TICK)
            || (credits == {COUNT_W{1'b0}}));
    wire [COUNT_W-1:0] returned_credits = release_refunds
        ? refunds : {COUNT_W{1'b0}};
    wire [COUNT_W-1:0] spent_credit = take
        ? {{(COUNT_W-1){1'b0}}, 1'b1} : {COUNT_W{1'b0}};

    initial begin
        head = {PTR_W{1'b0}};
        tail = {PTR_W{1'b0}};
        credits = LIMIT;
        queued = {LEVEL_W{1'b0}};
        refunds = {LEVEL_W{1'b0}};
        delay_count = {WAIT_W{1'b0}};
        refund_timer = {REFUND_AGE_W{1'b0}};
        for (integer index = 0; index < DEPTH; index = index + 1)
            words[index] = {DATA_W{1'b0}};
    end

    always @(posedge clk) begin
        if (release_refunds || take)
            credits <= credits + returned_credits - spent_credit;

        if (release_refunds)
            refunds <= return_credit
                ? {{(LEVEL_W-1){1'b0}}, 1'b1} : {LEVEL_W{1'b0}};
        else if (return_credit)
            refunds <= refunds + 1'b1;

        if (release_refunds || (refunds == {LEVEL_W{1'b0}}))
            refund_timer <= {REFUND_AGE_W{1'b0}};
        else
            refund_timer <= refund_timer + 1'b1;

        if (enqueue ^ dequeue)
            queued <= enqueue ? queued + 1'b1 : queued - 1'b1;

        if (enqueue) begin
            words[tail] <= in_data;
            tail <= (tail == LAST_SLOT)
                ? {PTR_W{1'b0}} : tail + 1'b1;
        end

        if (dequeue) begin
            head <= (head == LAST_SLOT)
                ? {PTR_W{1'b0}} : head + 1'b1;
        end

        // A successful issue starts the next minimum inter-write interval.
        if (issue)
            delay_count <= RELOAD;
        else if (delay_count != {WAIT_W{1'b0}})
            delay_count <= delay_count - 1'b1;
    end
endmodule

module flow_token_fifo #(
    parameter integer DATA_W = 8,
    parameter integer COUNT_W = 8,
    parameter integer DEPTH = 128,
    parameter integer RESERVE_DEPTH = 8,
    parameter integer ISSUE_INTERVAL = 4
) (
    input  wire                  clk,
    input  wire                  in_valid,
    output wire                  in_ready,
    input  wire [DATA_W-1:0]     in_data,
    output wire                  out_valid,
    input  wire                  out_ready,
    output wire [DATA_W-1:0]     out_data,
    output wire [COUNT_W-1:0] reservation_credits,
    output wire [$clog2(RESERVE_DEPTH+1)-1:0] pending_count,
    output wire [$clog2(RESERVE_DEPTH+1)-1:0] pending_refunds,
    output wire [((ISSUE_INTERVAL > 1) ? $clog2(ISSUE_INTERVAL) : 1)-1:0] issue_delay,
    output wire [COUNT_W:0] buffered_items
);
    localparam logic [COUNT_W-1:0] ZERO = {COUNT_W{1'b0}};
    localparam logic [COUNT_W-1:0] ONE = {{(COUNT_W-1){1'b0}}, 1'b1};
    localparam logic [COUNT_W-1:0] NEG_ONE = {COUNT_W{1'b1}};
    localparam logic [COUNT_W-1:0] CAPACITY = DEPTH;
    localparam logic [COUNT_W-1:0] LAST_INDEX = CAPACITY - ONE;

    typedef enum logic [1:0] {
        EMPTY  = 2'b00,
        ACTIVE = 2'b01
    } state_t;

    state_t state;
    logic [COUNT_W-1:0] used_count;
    logic [COUNT_W-1:0] free_count;
    logic [COUNT_W-1:0] read_ptr;
    logic [COUNT_W-1:0] write_ptr;
    logic [DATA_W-1:0] storage [0:DEPTH-1];
    logic window;
    logic pv;

    wire staged_valid;
    wire [DATA_W-1:0] staged_data;
    assign buffered_items = {1'b0, used_count} + pending_count;
    assign out_valid = (state == ACTIVE) && (used_count != ZERO);
    assign out_data = storage[read_ptr];

    wire push = staged_valid;
    wire pop = out_valid && out_ready;

    paced_reservation_queue #(
        .DATA_W(DATA_W),
        .COUNT_W(COUNT_W),
        .DEPTH(RESERVE_DEPTH),
        .CREDIT_LIMIT(DEPTH),
        .INTERVAL(ISSUE_INTERVAL)
    ) ingress_queue (
        .clk(clk),
        .in_valid(in_valid),
        .in_ready(in_ready),
        .in_data(in_data),
        .return_credit(pop),
        .out_valid(staged_valid),
        .out_ready(1'b1),
        .out_data(staged_data),
        .credits(reservation_credits),
        .queued(pending_count),
        .refunds(pending_refunds),
        .delay_count(issue_delay)
    );

    wire [COUNT_W:0] used_adjusted;
    wire [COUNT_W:0] free_adjusted;

    // Both accounting rails use combinational Ladner-Fischer adders.
    // A push transfers one free slot to the occupied side; a pop reverses it.
    lf_prefix_adder #(.WIDTH(COUNT_W)) used_adder (
        .a(used_count),
        .b(push ? ONE : NEG_ONE),
        .sum(used_adjusted)
    );

    lf_prefix_adder #(.WIDTH(COUNT_W)) free_adder (
        .a(free_count),
        .b(pop ? ONE : NEG_ONE),
        .sum(free_adjusted)
    );

    wire [COUNT_W-1:0] occupancy_next = (push ^ pop)
        ? used_adjusted[COUNT_W-1:0] : used_count;
    wire [COUNT_W-1:0] vacancy_next = (push ^ pop)
        ? free_adjusted[COUNT_W-1:0] : free_count;

    initial begin
        state = EMPTY;
        used_count = ZERO;
        free_count = CAPACITY;
        read_ptr = ZERO;
        write_ptr = ZERO;
        window = 1'b0;
        pv = 1'b0;
        for (integer index = 0; index < DEPTH; index = index + 1)
            storage[index] = {DATA_W{1'b0}};
    end

    always @(posedge clk) begin
        if (push || pop) begin
            used_count <= occupancy_next;
            free_count <= vacancy_next;
            // A transfer establishes a previous sample. Idle changes nothing.
            pv <= 1'b1;
        end

        if (push) begin
            storage[write_ptr] <= staged_data;
            write_ptr <= (write_ptr == LAST_INDEX)
                ? ZERO : write_ptr + ONE;
        end

        if (pop) begin
            read_ptr <= (read_ptr == LAST_INDEX)
                ? ZERO : read_ptr + ONE;
        end

        // Q: the first accepted token opens the occupied-work window.
        if ((state == EMPTY) && push) begin
            state <= ACTIVE;
            window <= 1'b1;
        end else if ((state == ACTIVE) && pop && !push
                     && (used_count == ONE)) begin
            // R: accepting the final output closes the window.
            state <= EMPTY;
            window <= 1'b0;
        end
    end

    // Previous-cycle post-handshake occupancy is the occupancy committed
    // into the current cycle. Bound it throughout the latched work window.
    always @(posedge clk)
        if (pv && window)
            assert ($past(occupancy_next) <= CAPACITY);
endmodule

// Combinational Ladner-Fischer hybrid: adjacent-pair reduction,
// divide-and-broadcast prefix over pairs, then even-prefix completion.
// WIDTH is a power of two, at least two; the default is eight bits.
module lf_prefix_adder #(
    parameter integer WIDTH = 8
) (
    input  wire [WIDTH-1:0] a,
    input  wire [WIDTH-1:0] b,
    output wire [WIDTH:0]   sum
);
    localparam integer PAIRS = WIDTH / 2;
    localparam integer PAIR_LEVELS = $clog2(PAIRS);

    wire [WIDTH-1:0] bit_p;
    wire [WIDTH-1:0] bit_g;
    wire [WIDTH-1:0] prefix_g;
    wire [PAIRS-1:0] group_p [0:PAIR_LEVELS];
    wire [PAIRS-1:0] group_g [0:PAIR_LEVELS];

    assign bit_p = a ^ b;
    assign bit_g = a & b;
    assign prefix_g[0] = bit_g[0];

    genvar pair_index;
    genvar level;
    genvar node;
    genvar bit_index;
    generate
        for (pair_index = 0; pair_index < PAIRS;
             pair_index = pair_index + 1) begin : reduce_pairs
            assign group_p[0][pair_index] =
                bit_p[2*pair_index+1] & bit_p[2*pair_index];
            assign group_g[0][pair_index] =
                bit_g[2*pair_index+1]
                | (bit_p[2*pair_index+1] & bit_g[2*pair_index]);

            assign prefix_g[2*pair_index+1] =
                group_g[PAIR_LEVELS][pair_index];

            if (pair_index > 0) begin : complete_even
                assign prefix_g[2*pair_index] =
                    bit_g[2*pair_index]
                    | (bit_p[2*pair_index]
                       & group_g[PAIR_LEVELS][pair_index-1]);
            end
        end

        for (level = 0; level < PAIR_LEVELS;
             level = level + 1) begin : pair_prefix
            localparam integer SPAN = 1 << (level + 1);
            localparam integer HALF = 1 << level;
            for (node = 0; node < PAIRS; node = node + 1) begin : nodes
                if ((node % SPAN) >= HALF) begin : combine
                    localparam integer BASE =
                        (node / SPAN) * SPAN + HALF - 1;
                    assign group_p[level+1][node] =
                        group_p[level][node] & group_p[level][BASE];
                    assign group_g[level+1][node] =
                        group_g[level][node]
                        | (group_p[level][node] & group_g[level][BASE]);
                end else begin : retain
                    assign group_p[level+1][node] = group_p[level][node];
                    assign group_g[level+1][node] = group_g[level][node];
                end
            end
        end

        for (bit_index = 1; bit_index < WIDTH;
             bit_index = bit_index + 1) begin : sum_bits
            assign sum[bit_index] =
                bit_p[bit_index] ^ prefix_g[bit_index-1];
        end
    endgenerate

    assign sum[0] = bit_p[0];
    assign sum[WIDTH] = prefix_g[WIDTH-1];
endmodule
