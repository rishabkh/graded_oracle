module buffered_issue_fifo #(
    parameter integer DATA_W = 32'd64,
    parameter integer COUNT_W = 32'd64,
parameter [COUNT_W-32'd1:32'd0] DEPTH = 64'd32,
parameter integer ISSUE_DEPTH = 5
) (
    input  wire                            clk,
    input  wire                            in_valid,
    output wire                            in_ready,
    input  wire [DATA_W-32'd1:32'd0]         in_data,
    output wire                            out_valid,
    input  wire                            out_ready,
output wire [DATA_W-32'd1:32'd0]         out_data,
output wire                            issue_error
);
    // DEPTH is positive and representable in COUNT_W bits.
    localparam [COUNT_W-32'd1:32'd0] ZERO = {COUNT_W{1'b0}};
    localparam [COUNT_W-32'd1:32'd0] ONE =
        {{(COUNT_W-32'd1){1'b0}}, 1'b1};

    reg [DATA_W-32'd1:32'd0] storage [64'd0:DEPTH-64'd1];
    reg [COUNT_W-32'd1:32'd0] write_index;
    reg [COUNT_W-32'd1:32'd0] read_index;
    reg [COUNT_W-32'd1:32'd0] occupancy;
    reg [COUNT_W-32'd1:32'd0] ready_count;
    reg before_fence;
localparam integer ISSUE_PTR_W = $clog2(ISSUE_DEPTH);
reg [DATA_W-32'd1:32'd0] issue_data [0:ISSUE_DEPTH-1];
reg [ISSUE_DEPTH-1:0] issue_parity;
reg [ISSUE_PTR_W:0] issue_read, issue_write;
reg [DATA_W-32'd1:32'd0] stage_data;
reg stage_valid, stage_parity;
integer issue_init;
wire [ISSUE_PTR_W-1:0] issue_rslot =
    issue_read[ISSUE_PTR_W-1:0];
wire [ISSUE_PTR_W-1:0] issue_wslot =
    issue_write[ISSUE_PTR_W-1:0];
wire issue_empty = (issue_read == issue_write);
wire issue_full = (issue_rslot == issue_wslot) &&
    (issue_read[ISSUE_PTR_W] != issue_write[ISSUE_PTR_W]);
wire [ISSUE_PTR_W:0] issue_used =
    (issue_read[ISSUE_PTR_W] == issue_write[ISSUE_PTR_W]) ?
    (issue_wslot - issue_rslot) :
    (ISSUE_DEPTH + issue_wslot - issue_rslot);
wire issue_take = !issue_empty && !stage_valid;
assign issue_error = stage_valid &&
    (stage_parity != (^stage_data));

// Reservations cover posted words as well as the main FIFO.
// The issue stage separates payload capture from checked commit.
assign in_ready = (ready_count < DEPTH) && !issue_full;
    assign out_valid = (occupancy != ZERO);
    assign out_data = storage[read_index];

wire accept = in_valid && in_ready;
wire push = stage_valid &&
    ((occupancy < DEPTH) || pop);
    wire pop = out_valid && out_ready;
wire [COUNT_W-32'd1:32'd0] next_ready_count =
    (accept && !pop) ? ready_count + ONE :
    (pop && !accept) ? ready_count - ONE : ready_count;

    wire [COUNT_W-32'd1:32'd0] next_occupancy =
        (push && !pop) ? occupancy + ONE :
        (pop && !push) ? occupancy - ONE : occupancy;
    wire [COUNT_W-32'd1:32'd0] buffered_next_occupancy;

    // Stateless, non-inverting buffers: each output equals its input.
// The buffered reservation bus also accounts for posted requests.
    genvar bit_number;
    generate
        for (bit_number = 32'd0; bit_number < COUNT_W;
             bit_number = bit_number + 32'd1) begin : g_count_buffers
            buf count_buffer (
                buffered_next_occupancy[bit_number],
next_ready_count[bit_number]
            );
        end
    endgenerate

    genvar entry_number;
    generate
        for (entry_number = 32'd0; entry_number < DEPTH;
             entry_number = entry_number + 32'd1) begin : g_storage_init
            initial storage[entry_number] = {DATA_W{1'b0}};
        end
    endgenerate

    initial begin
        write_index = ZERO;
        read_index = ZERO;
        occupancy = ZERO;
        ready_count = ZERO;
        before_fence = 1'b1;
issue_read = 0;
issue_write = 0;
issue_parity = {ISSUE_DEPTH{1'b0}};
stage_data = {DATA_W{1'b0}};
stage_valid = 1'b0;
stage_parity = 1'b0;
for (issue_init = 0; issue_init < ISSUE_DEPTH; issue_init = issue_init + 1)
    issue_data[issue_init] = {DATA_W{1'b0}};
    end

always @(posedge clk) begin
    if (accept) begin
        issue_data[issue_wslot] <= in_data;
        issue_parity[issue_wslot] <= ^in_data;
        if (issue_wslot == ISSUE_DEPTH - 1)
            issue_write <=
                {~issue_write[ISSUE_PTR_W], {ISSUE_PTR_W{1'b0}}};
        else
            issue_write <= issue_write + 1'b1;
    end
    if (issue_take) begin
        stage_valid <= 1'b1;
        stage_data <= issue_data[issue_rslot];
        stage_parity <= issue_parity[issue_rslot];
        if (issue_rslot == ISSUE_DEPTH - 1)
            issue_read <=
                {~issue_read[ISSUE_PTR_W], {ISSUE_PTR_W{1'b0}}};
        else
            issue_read <= issue_read + 1'b1;
    end else if (push)
        stage_valid <= 1'b0;
end

    always @(posedge clk) begin
        // Neither endpoint register is refreshed during idle. This also
        // makes arbitrary induction states capable of stalling forever.
if (push || pop)
            occupancy <= next_occupancy;
if (accept || pop)
            ready_count <= buffered_next_occupancy;

        if (push) begin
storage[write_index] <= stage_data;
            if (write_index == DEPTH - ONE)
                write_index <= ZERO;
            else
                write_index <= write_index + ONE;
        end

        if (pop) begin
            if (read_index == DEPTH - ONE)
                read_index <= ZERO;
            else
                read_index <= read_index + ONE;

            // A retired word with its high bit set is a fence event.
            // Once that event occurs, the before-event scope stays closed.
            if (out_data[DATA_W-32'd1])
                before_fence <= 1'b0;
        end
    end

    always @(posedge clk)
        assert (!before_fence || (occupancy <= DEPTH));

always @(posedge clk)
    if (push)
        assert (!issue_error);
endmodule
