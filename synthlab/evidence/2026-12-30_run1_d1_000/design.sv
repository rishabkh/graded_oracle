module mdio_request_queue #(
    parameter integer WORD_W = 16,
    parameter integer DEPTH = 5,
    parameter integer COUNT_W = $clog2(DEPTH + 1),
    parameter integer WORK_W = $clog2((DEPTH + 1) * (4 * WORD_W) + 1)
) (
    input wire i_clk, i_ce,
    input wire i_valid, i_take, i_bit_tick,
    input wire i_read,
    input wire [WORD_W-1:0] i_hi, i_lo,
    output wire o_ready,
    output wire o_read,
    output wire [WORD_W-1:0] o_hi, o_lo,
    output reg [COUNT_W-1:0] o_count,
    output reg [WORK_W-1:0] o_work_bits
);
    localparam [WORK_W-1:0] COMMAND_BITS = 4 * WORD_W;
    reg [WORD_W-1:0] headers [0:DEPTH-1];
    reg [WORD_W-1:0] payloads [0:DEPTH-1];
    reg modes [0:DEPTH-1];
    wire pop = i_ce && i_take && (o_count != 0);
    wire push = i_valid && o_ready;
    integer n;
    assign o_ready = i_ce && ((o_count < DEPTH) || pop);
    assign o_hi = headers[0];
    assign o_lo = payloads[0];
    assign o_read = modes[0];
    initial begin
        o_count = 0;
        o_work_bits = 0;
        for (n = 0; n < DEPTH; n = n + 1) begin
            headers[n] = {WORD_W{1'b0}};
            payloads[n] = {WORD_W{1'b0}};
            modes[n] = 1'b0;
        end
    end
    always @(posedge i_clk) begin
        if (i_ce) begin
            case ({push, pop})
                2'b10: o_count <= o_count + 1'b1;
                2'b01: o_count <= o_count - 1'b1;
                default: begin end
            endcase
            if (pop) begin
                for (n = 0; n < DEPTH-1; n = n + 1) begin
                    headers[n] <= headers[n+1];
                    payloads[n] <= payloads[n+1];
                    modes[n] <= modes[n+1];
                end
            end
            if (push) begin
                headers[o_count - pop] <= i_hi;
                payloads[o_count - pop] <= i_lo;
                modes[o_count - pop] <= i_read;
            end
            case ({push, i_bit_tick})
                2'b10: o_work_bits <= o_work_bits + COMMAND_BITS;
                2'b01: o_work_bits <= o_work_bits - 1'b1;
                2'b11: o_work_bits <= o_work_bits + COMMAND_BITS - 1'b1;
                default: begin end
            endcase
        end
    end
endmodule

module scoped_mdio_master #(
    parameter integer WORD_W = 16,
    parameter integer QUEUE_DEPTH = 5
) (
    input  wire                  i_clk,
    input  wire                  i_ce,
    input  wire                  i_start,
    input  wire                  i_read,
    input  wire [4:0]            i_phy_addr,
    input  wire [4:0]            i_reg_addr,
    input  wire [WORD_W-1:0]     i_write_data,
    input  wire                  i_mdio,
    output wire                  o_busy,
    output wire                  o_done,
    output wire                  o_mdc,
    output wire                  o_mdio,
    output wire                  o_mdio_oe,
    output wire [WORD_W-1:0]     o_read_data,
    output wire [$clog2(QUEUE_DEPTH+1)-1:0] o_queued,
    output wire [$clog2((QUEUE_DEPTH+1)*(4*WORD_W)+1)-1:0] o_work_bits
);
    // Clause 22 uses WORD_W=16. The frame shifter has two word halves.
    localparam [WORD_W-1:0] ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] ONE = {{(WORD_W-1){1'b0}}, 1'b1};
    localparam [WORD_W-1:0] DATA_BITS = WORD_W;
    localparam [WORD_W-1:0] FRAME_BITS = DATA_BITS + DATA_BITS;
    localparam [WORD_W-1:0] PREAMBLE_BITS = FRAME_BITS;
    localparam [WORD_W-1:0] TOTAL_BITS = PREAMBLE_BITS + FRAME_BITS;
    localparam [WORD_W-1:0] TA_FIRST = DATA_BITS + ONE + ONE;
    localparam [WORD_W-1:0] TA_SECOND = DATA_BITS + ONE;

    reg [WORD_W-1:0] preamble_left;
    reg [WORD_W-1:0] frame_left;
    reg [WORD_W-1:0] total_left;
    reg [WORD_W-1:0] frame_hi;
    reg [WORD_W-1:0] frame_lo;
    reg [WORD_W-1:0] read_data;
    reg read_mode;
    reg turnaround;
    reg window;
    reg mdc;
    reg done;
    wire q_read, q_ready;
    wire [WORD_W-1:0] q_hi, q_lo;
    wire q_launch = i_ce && !window && (o_queued != 0);
    wire q_tick = window && mdc;

    mdio_request_queue #(
        .WORD_W(WORD_W), .DEPTH(QUEUE_DEPTH)
    ) command_queue (
        .i_clk(i_clk), .i_ce(i_ce),
        .i_valid(i_start), .i_take(q_launch), .i_bit_tick(q_tick),
        .i_read(i_read),
        .i_hi({2'b01, (i_read ? 2'b10 : 2'b01),
               i_phy_addr, i_reg_addr, 2'b10}),
        .i_lo(i_write_data), .o_ready(q_ready),
        .o_read(q_read), .o_hi(q_hi), .o_lo(q_lo),
        .o_count(o_queued), .o_work_bits(o_work_bits)
    );

    initial begin
        preamble_left = ZERO;
        frame_left = ZERO;
        total_left = ZERO;
        frame_hi = ZERO;
        frame_lo = ZERO;
        read_data = ZERO;
        read_mode = 1'b0;
        turnaround = 1'b0;
        window = 1'b0;
        mdc = 1'b0;
        done = 1'b0;
    end

    // Busy applies to command admission; queued transfers run in FIFO order.
    // Disabled clocks also backpressure the command sender.
    assign o_busy = !q_ready;
    assign o_done = done;
    assign o_mdc = mdc;
    assign o_read_data = read_data;
    assign o_mdio = (!window || (preamble_left != ZERO))
                  ? 1'b1 : frame_hi[WORD_W-1];

    // The global wire-bit budget controls release for read turnaround/data.
    assign o_mdio_oe = window &&
                       (!read_mode || (total_left > TA_FIRST));

    always @(posedge i_clk) begin
        if (i_ce) begin
            if (!window) begin
                if (q_launch) begin
                    // Q: an accepted command opens the transaction window.
                    window <= 1'b1;
                    done <= 1'b0;
                    mdc <= 1'b0;
                    read_mode <= q_read;
                    turnaround <= 1'b0;
                    preamble_left <= PREAMBLE_BITS;
                    frame_left <= FRAME_BITS;
                    total_left <= TOTAL_BITS;
                    frame_hi <= q_hi;
                    frame_lo <= q_lo;
                    read_data <= ZERO;
                end
            end else if (!mdc) begin
                // Rising MDC samples PHY read data without further commands.
                mdc <= 1'b1;
                if (read_mode && (preamble_left == ZERO) &&
                    (frame_left <= DATA_BITS) && (frame_left != ZERO))
                    read_data <= {read_data[WORD_W-2:0], i_mdio};
            end else begin
                // Falling MDC advances the serial frame and bit budgets.
                mdc <= 1'b0;
                total_left <= total_left - ONE;
                if (preamble_left != ZERO) begin
                    preamble_left <= preamble_left - ONE;
                end else begin
                    frame_left <= frame_left - ONE;
                    {frame_hi, frame_lo} <=
                        {frame_hi[WORD_W-2:0], frame_lo, 1'b0};
                    turnaround <= read_mode &&
                        ((frame_left == (TA_FIRST + ONE)) ||
                         (frame_left == TA_FIRST));
                    if (frame_left == ONE) begin
                        // R: completion closes the window; another may open.
                        window <= 1'b0;
                        turnaround <= 1'b0;
                        done <= 1'b1;
                    end
                end
            end
        end
    end

    // Absence: read turnaround and master drive never overlap in the window.
    always @(posedge i_clk)
        assert (!window || !(turnaround && o_mdio_oe));

    // Reserved wire time must cover the transfer currently on the bus.
    always @(posedge i_clk)
        assert (!window || (o_work_bits >= total_left));
endmodule
