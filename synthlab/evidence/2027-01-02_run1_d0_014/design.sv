module timing_event_chain #(
    parameter integer TIME_W = 64
) (
    input  wire                  clk,
    input  wire                  i_ce,
    input  wire                  arm_event,
    input  wire [TIME_W-1:0]     in_arrival,
    input  wire [TIME_W-1:0]     in_cell_delay,
    input  wire [TIME_W-1:0]     in_net_delay,
    input  wire [TIME_W-1:0]     in_buffer_delay,
    output wire                  arm_ready,
    output wire                  out_valid,
    input  wire                  out_ready,
    output reg  [TIME_W-1:0]     out_arrival
);

    reg arm_captured;
    reg [TIME_W-1:0] captured_arrival;
    reg [TIME_W-1:0] captured_cell_delay;
    reg [TIME_W-1:0] captured_net_delay;
    reg [TIME_W-1:0] captured_buffer_delay;

    reg armed;
    reg started;
    reg settled;
    reg finish_seen;
    reg [TIME_W-1:0] arm_time;
    reg [TIME_W-1:0] start_time;
    reg [TIME_W-1:0] settled_time;

    // arm_event is a synchronous request-valid signal. A job is
    // accepted only on a clock edge with arm_event && arm_ready.
    // Both interfaces are paused while i_ce is low.
    assign arm_ready = i_ce && !arm_captured;
    assign out_valid = i_ce && finish_seen;

    initial begin
        arm_captured          = 1'b0;
        captured_arrival      = {TIME_W{1'b0}};
        captured_cell_delay   = {TIME_W{1'b0}};
        captured_net_delay    = {TIME_W{1'b0}};
        captured_buffer_delay = {TIME_W{1'b0}};
        armed                 = 1'b0;
        started               = 1'b0;
        settled               = 1'b0;
        finish_seen           = 1'b0;
        arm_time              = {TIME_W{1'b0}};
        start_time            = {TIME_W{1'b0}};
        settled_time          = {TIME_W{1'b0}};
        out_arrival           = {TIME_W{1'b0}};
    end

    // Each accepted job progresses without further requests and without
    // waiting for out_ready. Arithmetic wraps modulo 2**TIME_W.
    always @(posedge clk) begin
        if (i_ce) begin
            if (!arm_captured) begin
                if (arm_event) begin
                    arm_captured          <= 1'b1;
                    captured_arrival      <= in_arrival;
                    captured_cell_delay   <= in_cell_delay;
                    captured_net_delay    <= in_net_delay;
                    captured_buffer_delay <= in_buffer_delay;
                end
            end else if (!armed) begin
                armed    <= 1'b1;
                arm_time <= captured_arrival + captured_cell_delay;
            end else if (!started) begin
                started    <= 1'b1;
                start_time <= arm_time + captured_net_delay;
            end else if (!settled) begin
                settled      <= 1'b1;
                settled_time <= start_time + captured_buffer_delay;
            end else if (!finish_seen) begin
                finish_seen <= 1'b1;
                out_arrival <= settled_time;
            end else if (out_ready) begin
                // Retire exactly once, then reopen the input interface.
                arm_captured <= 1'b0;
                armed        <= 1'b0;
                started      <= 1'b0;
                settled      <= 1'b0;
                finish_seen  <= 1'b0;
            end
        end
    end

    always @(posedge clk) begin
        if (finish_seen)
            assert (arm_captured && armed && started && settled &&
                    (out_arrival ==
                     (((captured_arrival + captured_cell_delay) +
                       captured_net_delay) + captured_buffer_delay)));
    end

endmodule
