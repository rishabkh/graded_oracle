module build_work_distributor #(
    parameter integer LANES = 4,
    parameter integer WIDTH = 64,
    parameter integer DEPTH = 6
) (
    input  wire                       clk,
    input  wire                       rst_n,
    input  wire                       in_valid,
    output wire                       in_ready,
    input  wire [WIDTH-1:0]           in_data,
    output wire [LANES-1:0]           out_valid,
    input  wire [LANES-1:0]           out_ready,
    output wire [LANES*WIDTH-1:0]     out_data,
    output wire [$clog2(DEPTH+2)-1:0] pending_jobs,
    output wire [WIDTH-1:0]          reserve_cursor,
    output wire [WIDTH-1:0]          dispatch_cursor,
    output wire                      dispatch_valid
);
    // Supported LANES values are powers of two from 2 through 16.
    // Each worker has one independently back-pressured job slot.
    localparam [WIDTH-1:0] ZERO = {WIDTH{1'b0}};
    localparam [WIDTH-1:0] ONE = {{(WIDTH-1){1'b0}}, 1'b1};
    localparam [WIDTH-1:0] LANE_COUNT = LANES;
    localparam [WIDTH-1:0] HALF_COUNT = LANES / 2;
    localparam [WIDTH-1:0] LAST_LANE = LANE_COUNT - ONE;
    localparam integer ADDR_W = $clog2(DEPTH);
    localparam integer COUNT_W = $clog2(DEPTH + 1);
    reg [WIDTH-1:0] queue_data [0:DEPTH-1];
    reg [WIDTH-1:0] queue_ticket [0:DEPTH-1];
    reg [ADDR_W:0] read_ptr;
    reg [ADDR_W:0] write_ptr;
    reg [WIDTH-1:0] reserve_ticket;
    reg launch_valid;
    reg [WIDTH-1:0] launch_data;
    reg [WIDTH-1:0] launch_ticket;

    wire queue_empty = (write_ptr == read_ptr);
    wire queue_full = (write_ptr[ADDR_W] != read_ptr[ADDR_W]) &&
        (write_ptr[ADDR_W-1:0] == read_ptr[ADDR_W-1:0]);
    wire [ADDR_W:0] queue_span =
        {1'b0, write_ptr[ADDR_W-1:0]} -
        {1'b0, read_ptr[ADDR_W-1:0]} +
        ((write_ptr[ADDR_W] != read_ptr[ADDR_W]) ?
         (ADDR_W+1)'(DEPTH) : {(ADDR_W+1){1'b0}});
    wire [COUNT_W-1:0] queue_count = COUNT_W'(queue_span);
    assign pending_jobs = queue_count + launch_valid;
    assign reserve_cursor = reserve_ticket;
    assign dispatch_cursor = launch_ticket;
    assign dispatch_valid = launch_valid;

    reg [LANES-1:0] slot_valid;
    reg [WIDTH-1:0] slot_data [0:LANES-1];
    reg [WIDTH-1:0] lane_jobs [0:LANES-1];

    // Full-width rotating ticket and its two-bank dispatch ledger.
    reg [WIDTH-1:0] next_ticket;
    reg [WIDTH-1:0] low_issued;
    reg [WIDTH-1:0] high_issued;
    reg [WIDTH-1:0] accepted_total;
    reg batch_open;
    reg past_valid;

    reg [WIDTH-1:0] low_sum;
    reg [WIDTH-1:0] high_sum;
    integer j;
    always @(*) begin
        low_sum = ZERO;
        high_sum = ZERO;
        for (j = 0; j < LANES; j = j + 1) begin
            if (j < LANES / 2)
                low_sum = low_sum + lane_jobs[j];
            else
                high_sum = high_sum + lane_jobs[j];
        end
    end

    wire [WIDTH-1:0] route_index = launch_ticket % LANE_COUNT;
    assign out_valid = slot_valid;
    wire lane_ready = !slot_valid[route_index] || out_ready[route_index];

    wire take_in = launch_valid && lane_ready;
    wire queue_fetch = !queue_empty && (!launch_valid || take_in);
    assign in_ready = !queue_full || queue_fetch;
    wire queue_push = in_valid && in_ready;
    wire [LANES-1:0] take_out = slot_valid & out_ready;
    wire activity = take_in || (|take_out);

    genvar g;
    generate
        for (g = 0; g < LANES; g = g + 1) begin : output_words
            assign out_data[g*WIDTH +: WIDTH] = slot_data[g];
        end
    endgenerate

    // Reserve destinations at ingress and prefetch the oldest waiting job.
    integer q;
    initial begin
        read_ptr = {(ADDR_W+1){1'b0}};
        write_ptr = {(ADDR_W+1){1'b0}};
        reserve_ticket = ZERO;
        launch_valid = 1'b0;
        launch_data = ZERO;
        launch_ticket = ZERO;
        for (q = 0; q < DEPTH; q = q + 1) begin
            queue_data[q] = ZERO;
            queue_ticket[q] = ZERO;
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            read_ptr <= {(ADDR_W+1){1'b0}};
            write_ptr <= {(ADDR_W+1){1'b0}};
            reserve_ticket <= ZERO;
            launch_valid <= 1'b0;
            launch_data <= ZERO;
            launch_ticket <= ZERO;
            for (q = 0; q < DEPTH; q = q + 1) begin
                queue_data[q] <= ZERO;
                queue_ticket[q] <= ZERO;
            end
        end else begin
            if (queue_push) begin
                queue_data[write_ptr[ADDR_W-1:0]] <= in_data;
                queue_ticket[write_ptr[ADDR_W-1:0]] <= reserve_ticket;
                reserve_ticket <= reserve_ticket + ONE;
                if (write_ptr[ADDR_W-1:0] == ADDR_W'(DEPTH-1))
                    write_ptr <= {~write_ptr[ADDR_W], {ADDR_W{1'b0}}};
                else
                    write_ptr <= write_ptr + 1'b1;
            end
            if (queue_fetch) begin
                launch_valid <= 1'b1;
                launch_data <= queue_data[read_ptr[ADDR_W-1:0]];
                launch_ticket <= queue_ticket[read_ptr[ADDR_W-1:0]];
                if (read_ptr[ADDR_W-1:0] == ADDR_W'(DEPTH-1))
                    read_ptr <= {~read_ptr[ADDR_W], {ADDR_W{1'b0}}};
                else
                    read_ptr <= read_ptr + 1'b1;
            end else if (take_in) begin
                launch_valid <= 1'b0;
            end
        end
    end

    integer i;
    initial begin
        slot_valid = {LANES{1'b0}};
        next_ticket = ZERO;
        low_issued = ZERO;
        high_issued = ZERO;
        accepted_total = ZERO;
        batch_open = 1'b0;
        past_valid = 1'b0;
        for (i = 0; i < LANES; i = i + 1) begin
            slot_data[i] = ZERO;
            lane_jobs[i] = ZERO;
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            slot_valid <= {LANES{1'b0}};
            next_ticket <= ZERO;
            low_issued <= ZERO;
            high_issued <= ZERO;
            accepted_total <= ZERO;
            batch_open <= 1'b0;
            past_valid <= 1'b0;
            for (i = 0; i < LANES; i = i + 1) begin
                slot_data[i] <= ZERO;
                lane_jobs[i] <= ZERO;
            end
        end else if (activity) begin
            past_valid <= 1'b1;

            // Refresh cached accounting on either dispatch or retirement.
            low_issued <= low_sum +
                ((take_in && route_index < HALF_COUNT) ? ONE : ZERO);
            high_issued <= high_sum +
                ((take_in && route_index >= HALF_COUNT) ? ONE : ZERO);
            next_ticket <= low_issued + high_issued +
                (take_in ? ONE : ZERO);

            if (take_in) begin
                accepted_total <= accepted_total + ONE;

                // Q: dispatch to the first worker opens the batch window.
                // R: dispatch to the last worker closes that window.
                if (route_index == ZERO)
                    batch_open <= 1'b1;
                else if (route_index == LAST_LANE)
                    batch_open <= 1'b0;
            end

            for (i = 0; i < LANES; i = i + 1) begin
                if (take_in && route_index == WIDTH'(i)) begin
                    slot_valid[i] <= 1'b1;
                    slot_data[i] <= launch_data;
                    lane_jobs[i] <= lane_jobs[i] + ONE;
                end else if (take_out[i]) begin
                    slot_valid[i] <= 1'b0;
                end
            end
        end
    end

    // Retiring jobs without accepting another must not change routing state.
    always @(posedge clk)
        if (past_valid && batch_open && $stable(accepted_total))
            assert ($stable({next_ticket, low_issued, high_issued}));

    // Committed reservations must agree with the dispatch ledger.
    always @(posedge clk)
        if (past_valid && take_in)
            assert (launch_ticket == next_ticket);
endmodule
