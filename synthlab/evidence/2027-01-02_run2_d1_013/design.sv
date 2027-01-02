module funnel_request_queue #(
    parameter integer WORD_WIDTH = 64,
    parameter integer DEPTH = 8
) (
    input wire clk, rst_n,
    input wire push_valid,
    output wire push_ready,
    input wire [WORD_WIDTH-1:0] push_lo, push_hi, push_offset,
    input wire retire,
    output wire head_valid,
    output wire [WORD_WIDTH-1:0] head_lo, head_hi, head_offset,
    output reg [$clog2(DEPTH)-1:0] rd_ptr, wr_ptr,
    output reg [$clog2(DEPTH+1)-1:0] count
);
    reg [WORD_WIDTH-1:0] lo_mem [0:DEPTH-1];
    reg [WORD_WIDTH-1:0] hi_mem [0:DEPTH-1];
    reg [WORD_WIDTH-1:0] offset_mem [0:DEPTH-1];
    integer n;
    wire push, pop;
    assign head_valid = (count != 0);
    assign pop = retire && head_valid;
    assign push_ready = (count < DEPTH) || pop;
    assign push = push_valid && push_ready;
    assign head_lo = lo_mem[rd_ptr];
    assign head_hi = hi_mem[rd_ptr];
    assign head_offset = offset_mem[rd_ptr];
    initial begin
        rd_ptr = 0; wr_ptr = 0; count = 0;
        for (n = 0; n < DEPTH; n = n + 1) begin
            lo_mem[n] = {WORD_WIDTH{1'b0}};
            hi_mem[n] = {WORD_WIDTH{1'b0}};
            offset_mem[n] = {WORD_WIDTH{1'b0}};
        end
    end
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rd_ptr <= 0; wr_ptr <= 0; count <= 0;
            for (n = 0; n < DEPTH; n = n + 1) begin
                lo_mem[n] <= {WORD_WIDTH{1'b0}};
                hi_mem[n] <= {WORD_WIDTH{1'b0}};
                offset_mem[n] <= {WORD_WIDTH{1'b0}};
            end
        end else begin
            if (push) begin
                lo_mem[wr_ptr] <= push_lo;
                hi_mem[wr_ptr] <= push_hi;
                offset_mem[wr_ptr] <= push_offset;
                wr_ptr <= (wr_ptr == DEPTH-1) ? 0 : wr_ptr + 1'b1;
            end
            if (pop)
                rd_ptr <= (rd_ptr == DEPTH-1) ? 0 : rd_ptr + 1'b1;
            case ({push, pop})
                2'b10: count <= count + 1'b1;
                2'b01: count <= count - 1'b1;
                default: count <= count;
            endcase
        end
    end
endmodule

module banked_funnel_retire #(
    parameter integer WORD_WIDTH = 64,
    parameter integer QUEUE_DEPTH = 8
) (
    input  wire                  clk,
    input  wire                  rst_n,
    input  wire                  in_valid,
    output wire                  in_ready,
    input  wire [WORD_WIDTH-1:0] in_lo,
    input  wire [WORD_WIDTH-1:0] in_hi,
    input  wire [WORD_WIDTH-1:0] in_offset,
    input  wire                  in_checkpoint,
    output reg                   out_valid,
    input  wire                  out_ready,
    output wire [WORD_WIDTH-1:0] out_data,
    output reg                   retired_zero,
    output reg                   retired_nonzero,
    output wire [$clog2(QUEUE_DEPTH+1)-1:0] queue_level,
    output wire [WORD_WIDTH-1:0] out_source_lo,
    output wire [WORD_WIDTH-1:0] out_source_hi,
    output wire [WORD_WIDTH-1:0] out_source_offset
);
    localparam integer HALF_WIDTH = WORD_WIDTH / 2;
    localparam [WORD_WIDTH-1:0] WORD_BITS = WORD_WIDTH;
    localparam [WORD_WIDTH-1:0] LOW_MASK =
        {WORD_WIDTH{1'b1}} >> (WORD_WIDTH - HALF_WIDTH);
    localparam [WORD_WIDTH-1:0] HIGH_MASK = ~LOW_MASK;

    // One pending item. The three lanes are contributions to that
    // same item, not independently queued words.
    reg [WORD_WIDTH-1:0] source_lo;
    reg [WORD_WIDTH-1:0] source_hi;
    reg [WORD_WIDTH-1:0] source_offset;
    reg [WORD_WIDTH-1:0] lane_low;
    reg [WORD_WIDTH-1:0] lane_high;
    reg [WORD_WIDTH-1:0] lane_cross;
    reg before_checkpoint;
    localparam integer QUEUE_PTR_WIDTH = $clog2(QUEUE_DEPTH);
    wire [WORD_WIDTH-1:0] queue_lo, queue_hi, queue_offset;
    wire queue_valid;
    wire [QUEUE_PTR_WIDTH-1:0] queue_rd, queue_wr;
    funnel_request_queue #(.WORD_WIDTH(WORD_WIDTH), .DEPTH(QUEUE_DEPTH)) request_queue (
        .clk(clk), .rst_n(rst_n),
        .push_valid(in_valid), .push_ready(in_ready),
        .push_lo(in_lo), .push_hi(in_hi), .push_offset(in_offset),
        .retire(out_valid && out_ready), .head_valid(queue_valid),
        .head_lo(queue_lo), .head_hi(queue_hi), .head_offset(queue_offset),
        .rd_ptr(queue_rd), .wr_ptr(queue_wr), .count(queue_level)
    );
    assign out_source_lo = source_lo;
    assign out_source_hi = source_hi;
    assign out_source_offset = source_offset;

    wire [WORD_WIDTH-1:0] incoming_shift;
    wire [WORD_WIDTH-1:0] incoming_cross_shift;
    wire [WORD_WIDTH-1:0] slot_shift;
    wire [WORD_WIDTH-1:0] slot_cross_shift;
    wire [(2*WORD_WIDTH)-1:0] classification_window;
    wire [WORD_WIDTH-1:0] classification_field;

    assign incoming_shift = queue_offset % WORD_BITS;
    assign incoming_cross_shift = WORD_BITS - incoming_shift;
    assign slot_shift = source_offset % WORD_BITS;
    assign slot_cross_shift = WORD_BITS - slot_shift;

    assign out_data = lane_low | lane_high | lane_cross;

    // Independent source-based classification uses a combinational
    // funnel shifter: extract one word from the concatenated pair.
    assign classification_window = {queue_hi, queue_lo};
    assign classification_field = classification_window >> slot_shift;

    initial begin
        source_lo = {WORD_WIDTH{1'b0}};
        source_hi = {WORD_WIDTH{1'b0}};
        source_offset = {WORD_WIDTH{1'b0}};
        lane_low = {WORD_WIDTH{1'b0}};
        lane_high = {WORD_WIDTH{1'b0}};
        lane_cross = {WORD_WIDTH{1'b0}};
        out_valid = 1'b0;
        retired_zero = 1'b0;
        retired_nonzero = 1'b0;
        before_checkpoint = 1'b1;
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            source_lo <= {WORD_WIDTH{1'b0}};
            source_hi <= {WORD_WIDTH{1'b0}};
            source_offset <= {WORD_WIDTH{1'b0}};
            lane_low <= {WORD_WIDTH{1'b0}};
            lane_high <= {WORD_WIDTH{1'b0}};
            lane_cross <= {WORD_WIDTH{1'b0}};
            out_valid <= 1'b0;
            retired_zero <= 1'b0;
            retired_nonzero <= 1'b0;
            before_checkpoint <= 1'b1;
        end else begin
            // These flags describe the most recently transferred word
            // and hold their values between output transfers.
            if (out_valid && out_ready) begin
                out_valid <= 1'b0;
                retired_zero <=
                    (classification_field == {WORD_WIDTH{1'b0}});
                retired_nonzero <=
                    (out_data != {WORD_WIDTH{1'b0}});
            end

            if (!out_valid && queue_valid) begin
                source_lo <= queue_lo;
                source_hi <= queue_hi;
                source_offset <= queue_offset;

                // Banked implementation of the same funnel extraction.
                lane_low <= (queue_lo & LOW_MASK) >> incoming_shift;
                lane_high <= (queue_lo & HIGH_MASK) >> incoming_shift;
                lane_cross <= queue_hi << incoming_cross_shift;
                out_valid <= 1'b1;

            end
            if (in_valid && in_ready && in_checkpoint)
                before_checkpoint <= 1'b0;
        end
    end

    // Before the first accepted checkpoint, opposite completion
    // classifications must never be asserted together.
    always @(*) begin
        if (before_checkpoint)
            assert (!(retired_zero && retired_nonzero));
    end
endmodule