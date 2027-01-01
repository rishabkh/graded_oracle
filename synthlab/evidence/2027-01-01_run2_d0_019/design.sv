module byte_enable_report_queue #(
    parameter integer DATA_W = 16,
    parameter integer DEPTH = 64
) (
    input  wire                  clk,
    input  wire                  in_valid,
    output wire                  in_ready,
    input  wire [DATA_W-1:0]     in_data,
    input  wire [1:0]            in_strb,
    output wire                  out_valid,
    input  wire                  out_ready,
    output wire [DATA_W-1:0]     out_data,
    output reg  [DATA_W-1:0]     image,
    output reg  [DATA_W-1:0]     reported_score
);
    // The default image contains two eight-bit feature-report counters.
    // DEPTH is positive and fits in the sixteen-bit queue counters.
    localparam integer BYTE_W = DATA_W / 2;
    localparam [15:0] CAPACITY = DEPTH;
    localparam [16:0] CAPACITY_EXT = DEPTH;
    localparam [15:0] LAST_SLOT = CAPACITY - 16'd1;

    reg [DATA_W-1:0] reports [0:DEPTH-1];
    reg [15:0] rd_ptr, wr_ptr, used;
    reg armed;

    // Wrapping ledgers record newly written and superseded byte values.
    reg [DATA_W-1:0] lo_written, lo_retired;
    reg [DATA_W-1:0] hi_written, hi_retired;
    reg [DATA_W-1:0] total_credit;

    wire [DATA_W-1:0] old_lo =
        {{(DATA_W-BYTE_W){1'b0}}, image[BYTE_W-1:0]};
    wire [DATA_W-1:0] old_hi =
        {{BYTE_W{1'b0}}, image[DATA_W-1:BYTE_W]};
    wire [DATA_W-1:0] new_lo =
        {{(DATA_W-BYTE_W){1'b0}}, in_data[BYTE_W-1:0]};
    wire [DATA_W-1:0] new_hi =
        {{BYTE_W{1'b0}}, in_data[DATA_W-1:BYTE_W]};

    wire [DATA_W-1:0] delta_lo = in_strb[0]
        ? (new_lo - old_lo) : {DATA_W{1'b0}};
    wire [DATA_W-1:0] delta_hi = in_strb[1]
        ? (new_hi - old_hi) : {DATA_W{1'b0}};
    wire [DATA_W-1:0] next_score =
        total_credit + delta_lo + delta_hi;

    wire take_out;
    wire take_in;
    assign out_valid = (used != 16'd0);
    assign take_out = out_valid && out_ready;
    assign in_ready = (used < CAPACITY) || take_out;
    assign take_in = in_valid && in_ready;
    assign out_data = reports[rd_ptr];

    integer init_index;
    initial begin
        image = {DATA_W{1'b0}};
        reported_score = {DATA_W{1'b0}};
        lo_written = {DATA_W{1'b0}};
        lo_retired = {DATA_W{1'b0}};
        hi_written = {DATA_W{1'b0}};
        hi_retired = {DATA_W{1'b0}};
        total_credit = {DATA_W{1'b0}};
        rd_ptr = 16'd0;
        wr_ptr = 16'd0;
        used = 16'd0;
        armed = 1'b0;
        for (init_index = 32'd0; init_index < DEPTH;
             init_index = init_index + 32'd1)
            reports[init_index] = {DATA_W{1'b0}};
    end

    always @(posedge clk) begin
        if (take_in) begin
            // A masked-off byte retains its previous value.
            if (in_strb[0]) begin
                image[BYTE_W-1:0] <= in_data[BYTE_W-1:0];
                lo_written <= lo_written + new_lo;
                lo_retired <= lo_retired + old_lo;
            end
            if (in_strb[1]) begin
                image[DATA_W-1:BYTE_W] <= in_data[DATA_W-1:BYTE_W];
                hi_written <= hi_written + new_hi;
                hi_retired <= hi_retired + old_hi;
            end

            // Refresh the cache from the independent lane ledgers.
            // The short report path adjusts the previous cached total.
            total_credit <= (lo_written - lo_retired)
                          + (hi_written - hi_retired)
                          + delta_lo + delta_hi;
            reported_score <= next_score;
            reports[wr_ptr] <= next_score;

            if (wr_ptr == LAST_SLOT)
                wr_ptr <= 16'd0;
            else
                wr_ptr <= wr_ptr + 16'd1;

            // Q: the first accepted write selecting at least one byte.
            if (|in_strb)
                armed <= 1'b1;
        end

        if (take_out) begin
            if (rd_ptr == LAST_SLOT)
                rd_ptr <= 16'd0;
            else
                rd_ptr <= rd_ptr + 16'd1;
        end

        case ({take_in, take_out})
            2'b10: used <= used + 16'd1;
            2'b01: used <= used - 16'd1;
            default: begin end
        endcase
    end

    // Every accepted update queues one report, including a zero-strobe update.
    // No later request is required to expose that report at the output.
    assert property (!armed ||
        (reported_score ==
            ({{(DATA_W-BYTE_W){1'b0}}, image[BYTE_W-1:0]} +
             {{BYTE_W{1'b0}}, image[DATA_W-1:BYTE_W]})));
endmodule
