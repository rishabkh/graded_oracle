module capture_event_lookahead #(
    parameter [63:0] DEPTH = 64'd128
) (
    input  wire        clk,
    input  wire        i_ce,
    input  wire        arm_valid,
    output wire        arm_ready,
    output wire        out_valid,
    input  wire        out_ready,
    output wire [63:0] out_event,
    input  wire [63:0] peek_offset,
    output wire        peek_valid,
    output wire [63:0] peek_data
);
    localparam [63:0] ARM    = 64'd1;
    localparam [63:0] START  = 64'd2;
    localparam [63:0] FINISH = 64'd3;

    reg [63:0] event_mem [64'd0:DEPTH-64'd1];
    reg [63:0] head, tail, count;
    reg [63:0] issued, retired;
    reg window;
    reg arm_seen, start_seen;

    wire open_window;
    wire push_event, pop_event;
    wire [63:0] peek_sum, peek_index;
    wire [DEPTH-64'd1:64'd0] entry_ok;

    // Q is acceptance of an acquisition-arm request. While its window is
    // open, the producer FSM emits ARM, START, FINISH without further input.
    // R is retirement of FINISH. Another request may then open a new window.
    assign arm_ready = i_ce && !window;
    assign open_window = arm_valid && arm_ready;

    // Both streaming handshakes are qualified by the global clock enable.
    // In particular, valid does not depend on the receiver's ready.
    assign out_valid = i_ce && (count != 64'd0);
    assign out_event = (count != 64'd0) ? event_mem[head] : 64'd0;
    assign pop_event = out_valid && out_ready;
    assign push_event = i_ce && window &&
                        (issued < FINISH) && (count < DEPTH);

    // Non-destructive access to any queued entry by offset from the head.
    // A valid offset needs at most one subtraction to wrap its address.
    assign peek_sum = head + peek_offset;
    assign peek_index = (peek_sum >= DEPTH) ?
                        (peek_sum - DEPTH) : peek_sum;
    assign peek_valid = i_ce && (peek_offset < count);
    assign peek_data = peek_valid ? event_mem[peek_index] : 64'd0;

    initial begin
        head = 64'd0;
        tail = 64'd0;
        count = 64'd0;
        issued = 64'd0;
        retired = 64'd0;
        window = 1'b0;
        arm_seen = 1'b0;
        start_seen = 1'b0;
    end

    // Same-cycle inspection helpers, one per physical FIFO slot.
    // Occupied slots hold the consecutive event ordinals following retired.
    genvar g;
    generate
        for (g = 0; g < DEPTH; g = g + 1) begin : g_entry
            localparam [63:0] SLOT = g;
            wire [63:0] distance;
            initial event_mem[g] = 64'd0;
            assign distance = (SLOT >= head) ?
                              (SLOT - head) : (SLOT + DEPTH - head);
            assign entry_ok[g] = (distance >= count) ||
                (event_mem[g] == retired + distance + 64'd1);
        end
    endgenerate

    always @(posedge clk) begin
        if (i_ce) begin
            if (open_window) begin
                window <= 1'b1;
                issued <= 64'd0;
                retired <= 64'd0;
                count <= 64'd0;
                arm_seen <= 1'b0;
                start_seen <= 1'b0;
            end else begin
                if (push_event) begin
                    event_mem[tail] <= issued + 64'd1;
                    tail <= (tail == DEPTH - 64'd1) ?
                            64'd0 : tail + 64'd1;
                    issued <= issued + 64'd1;
                end

                if (pop_event) begin
                    head <= (head == DEPTH - 64'd1) ?
                            64'd0 : head + 64'd1;
                    retired <= retired + 64'd1;
                    if (out_event == ARM)
                        arm_seen <= 1'b1;
                    if (out_event == START)
                        start_seen <= arm_seen;
                    if (out_event == FINISH)
                        window <= 1'b0;
                end

                case ({push_event, pop_event})
                    2'b10: count <= count + 64'd1;
                    2'b01: count <= count - 64'd1;
                    default: count <= count;
                endcase
            end
        end
    end

    // Chain precedence concerns the ordered output, not speculative peeks.
    always @(posedge clk)
        if (window && out_valid)
            assert (((out_event != START) || arm_seen) &&
                    ((out_event != FINISH) || (arm_seen && start_seen)));
endmodule
