module build_work_distributor #(
    parameter integer LANES = 4,
    parameter integer WIDTH = 64
) (
    input  wire                       clk,
    input  wire                       rst_n,
    input  wire                       in_valid,
    output wire                       in_ready,
    input  wire [WIDTH-1:0]           in_data,
    output wire [LANES-1:0]           out_valid,
    input  wire [LANES-1:0]           out_ready,
    output wire [LANES*WIDTH-1:0]     out_data
);
    // Supported LANES values are powers of two from 2 through 16.
    // Each worker has one independently back-pressured job slot.
    localparam [WIDTH-1:0] ZERO = {WIDTH{1'b0}};
    localparam [WIDTH-1:0] ONE = {{(WIDTH-1){1'b0}}, 1'b1};
    localparam [WIDTH-1:0] LANE_COUNT = LANES;
    localparam [WIDTH-1:0] HALF_COUNT = LANES / 2;
    localparam [WIDTH-1:0] LAST_LANE = LANE_COUNT - ONE;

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

    wire [WIDTH-1:0] route_index = next_ticket % LANE_COUNT;
    assign out_valid = slot_valid;
    assign in_ready = !slot_valid[route_index] || out_ready[route_index];

    wire take_in = in_valid && in_ready;
    wire [LANES-1:0] take_out = slot_valid & out_ready;
    wire activity = take_in || (|take_out);

    genvar g;
    generate
        for (g = 0; g < LANES; g = g + 1) begin : output_words
            assign out_data[g*WIDTH +: WIDTH] = slot_data[g];
        end
    endgenerate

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
                    slot_data[i] <= in_data;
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
endmodule
