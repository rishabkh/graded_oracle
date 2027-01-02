module queued_uart_tx #(
    parameter integer DATA_W = 8,
    parameter integer DEPTH = 32
) (
    input  wire              i_clk,
    input  wire              i_ce,
    input  wire              i_valid,
    output wire              o_ready,
    input  wire [DATA_W-1:0] i_data,
    input  wire              i_odd_parity,
    output wire              o_tx,
    output wire              o_tx_busy
);
    // One enabled clock is one UART bit interval. Deasserting i_ce
    // pauses the entire block, including its input handshake.
    // Supported parameter ranges: DEPTH=1..255, DATA_W=1..252.
    localparam [7:0] DEPTH_COUNT = DEPTH;
    localparam [7:0] LAST_ADDR   = DEPTH - 1;
    localparam [7:0] DATA_BITS   = DATA_W;
    localparam [7:0] DATA_FIRST  = DATA_W + 2;
    localparam [7:0] FRAME_BITS  = DATA_W + 3;

    reg [DATA_W-1:0] byte_mem [0:DEPTH-1];
    reg              odd_mem [0:DEPTH-1];
    reg [7:0] wr_ptr;
    reg [7:0] rd_ptr;
    reg [7:0] q_count;

    reg [DATA_W-1:0] active_byte;
    reg [DATA_W-1:0] shift_data;
    reg active_odd;
    reg parity_acc;
    reg [7:0] data_sent;
    reg [7:0] bits_left;
    reg busy;
    reg window;

    wire push;
    wire launch;
    wire finish;
    wire data_tick;
    wire [7:0] expected_sent;

    assign o_ready = i_ce && (q_count < DEPTH_COUNT);
    assign push = i_valid && o_ready;
    assign launch = i_ce && !busy && (q_count != 8'd0);
    assign finish = i_ce && busy && (bits_left == 8'd1);
    assign data_tick = (bits_left >= 8'd3) &&
                       (bits_left < FRAME_BITS);

    // Start, DATA_W data bits LSB-first, parity, then one stop bit.
    assign o_tx = !busy ? 1'b1 :
                  (bits_left == FRAME_BITS) ? 1'b0 :
                  (bits_left >= 8'd3) ? shift_data[0] :
                  (bits_left == 8'd2) ? (parity_acc ^ active_odd) :
                  1'b1;
    assign o_tx_busy = busy;

    // Number of data bits already emitted at the current frame position.
    assign expected_sent = (bits_left > DATA_FIRST) ? 8'd0 :
                           (bits_left >= 8'd3) ?
                               (DATA_FIRST - bits_left) : DATA_BITS;

    integer n;
    initial begin
        wr_ptr = 8'd0;
        rd_ptr = 8'd0;
        q_count = 8'd0;
        active_byte = {DATA_W{1'b0}};
        shift_data = {DATA_W{1'b0}};
        active_odd = 1'b0;
        parity_acc = 1'b0;
        data_sent = 8'd0;
        bits_left = 8'd0;
        busy = 1'b0;
        window = 1'b0;
        for (n = 0; n < DEPTH; n = n + 1) begin
            byte_mem[n] = {DATA_W{1'b0}};
            odd_mem[n] = 1'b0;
        end
    end

    always @(posedge i_clk) begin
        if (i_ce) begin
            if (push) begin
                byte_mem[wr_ptr] <= i_data;
                odd_mem[wr_ptr] <= i_odd_parity;
                if (wr_ptr == LAST_ADDR)
                    wr_ptr <= 8'd0;
                else
                    wr_ptr <= wr_ptr + 8'd1;
            end

            if (launch) begin
                if (rd_ptr == LAST_ADDR)
                    rd_ptr <= 8'd0;
                else
                    rd_ptr <= rd_ptr + 8'd1;
            end

            case ({push, launch})
                2'b10: q_count <= q_count + 8'd1;
                2'b01: q_count <= q_count - 8'd1;
                default: begin end
            endcase

            // Q: accept a byte. R: finish a frame with no queued work.
            // Acceptance wins if Q and R occur on the same edge.
            if (push)
                window <= 1'b1;
            else if (finish && (q_count == 8'd0))
                window <= 1'b0;

            if (!busy) begin
                if (launch) begin
                    active_byte <= byte_mem[rd_ptr];
                    shift_data <= byte_mem[rd_ptr];
                    active_odd <= odd_mem[rd_ptr];
                    parity_acc <= 1'b0;
                    data_sent <= 8'd0;
                    bits_left <= FRAME_BITS;
                    busy <= 1'b1;
                end
            end else if (bits_left == 8'd1) begin
                // The stop-bit interval has completed.
                busy <= 1'b0;
                bits_left <= 8'd0;
            end else begin
                bits_left <= bits_left - 8'd1;
                if (data_tick) begin
                    parity_acc <= parity_acc ^ shift_data[0];
                    shift_data <= shift_data >> 8'd1;
                    data_sent <= data_sent + 8'd1;
                end
            end
        end
    end

    always @(*) begin
        if (window && busy && (bits_left == 8'd2) && !active_odd)
            assert (o_tx == (^active_byte));
        if (window && busy && (bits_left == 8'd2) && active_odd)
            assert (o_tx == (~(^active_byte)));
    end
endmodule
