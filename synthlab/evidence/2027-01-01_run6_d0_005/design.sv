module axi_write_route_ledger #(
    parameter [31:0] DEPTH = 32'd16,
    parameter [31:0] PORTS = 32'd4,
    parameter integer PORT_BITS = (PORTS > 32'd1) ? $clog2(PORTS) : 32'd1
) (
    input  wire clk,
    input  wire i_ce,
    input  wire scope_open,
    input  wire scope_close,

    input  wire aw_valid,
    output wire aw_ready,
    input  wire [31:0] aw_route,

    input  wire w_valid,
    output wire w_ready,
    input  wire [31:0] w_data,

    output reg  [PORTS-32'd1:0] m_wvalid,
    input  wire [PORTS-32'd1:0] m_wready,
    output wire [31:0] m_wdata,

    output wire b_valid,
    input  wire b_ready,
    output wire [31:0] b_route,

    output wire head_valid,
    output wire [31:0] head_route
);

    // Single-beat write-channel router. The low PORT_BITS of each AW
    // word are the destination port index; the upper bits are an opaque
    // transaction tag. The complete word is returned with completion.
    // Legal parameters have DEPTH >= 1 and 1 <= PORTS <= 16.
    reg [31:0] dest_queue [0:DEPTH-32'd1];
    reg [31:0] rptr;
    reg [31:0] wptr;
    reg [31:0] queued_count;

    // A prefetched head retains its array slot until its W transfer.
    reg route_valid;
    reg [31:0] route_word;

    // One independently backpressured completion slot.
    reg done_valid;
    reg [31:0] response_word;

    reg [31:0] aw_accepted;
    reg [31:0] routes_loaded;
    reg [31:0] writes_sent;
    reg [31:0] responses_retired;
    reg audit_window;
    reg past_valid;

    wire [31:0] occupied = queued_count +
                               (route_valid ? 32'd1 : 32'd0);
    wire drained = (queued_count == 32'd0) &&
                   !route_valid && !done_valid;
    wire [PORT_BITS-1:0] selected_port = route_word[PORT_BITS-1:0];

    assign aw_ready = i_ce && (occupied < DEPTH) &&
                      (aw_route[PORT_BITS-1:0] < PORTS);
    wire aw_take = aw_valid && aw_ready;

    // Prefetch is autonomous: it needs neither another AW nor WVALID.
    wire load_route = i_ce && !route_valid &&
                      (queued_count != 32'd0);

    wire completion_space = !done_valid || b_ready;
    assign w_ready = i_ce && route_valid && completion_space &&
                     m_wready[selected_port];
    wire w_take = w_valid && w_ready;

    // W data is accepted exactly when the selected slave accepts it.
    // VALID never depends on that slave's READY.
    always @(*) begin
        m_wvalid = {PORTS{1'b0}};
        if (i_ce && route_valid && w_valid && completion_space)
            m_wvalid[selected_port] = 1'b1;
    end
    assign m_wdata = w_data;

    assign b_valid = i_ce && done_valid;
    assign b_route = response_word;
    wire b_take = b_valid && b_ready;

    assign head_valid = route_valid;
    assign head_route = route_word;

    integer init_index;
    initial begin
        rptr = 32'd0;
        wptr = 32'd0;
        queued_count = 32'd0;
        route_valid = 1'b0;
        route_word = 32'd0;
        done_valid = 1'b0;
        response_word = 32'd0;
        aw_accepted = 32'd0;
        routes_loaded = 32'd0;
        writes_sent = 32'd0;
        responses_retired = 32'd0;
        audit_window = 1'b0;
        past_valid = 1'b0;
        for (init_index = 32'd0; init_index < DEPTH;
             init_index = init_index + 32'd1)
            dest_queue[init_index] = 32'd0;
    end

    always @(posedge clk) begin
        if (i_ce) begin
            past_valid <= 1'b1;

            if (scope_close)
                audit_window <= 1'b0;
            else if (scope_open)
                audit_window <= 1'b1;

            if (aw_take) begin
                dest_queue[wptr] <= aw_route;
                wptr <= (wptr == DEPTH - 32'd1) ?
                        32'd0 : wptr + 32'd1;
                aw_accepted <= aw_accepted + 32'd1;
            end

            if (load_route) begin
                route_word <= dest_queue[rptr];
                route_valid <= 1'b1;
                routes_loaded <= routes_loaded + 32'd1;
            end else if (w_take) begin
                route_valid <= 1'b0;
            end

            case ({aw_take, load_route})
                2'b10: queued_count <= queued_count + 32'd1;
                2'b01: queued_count <= queued_count - 32'd1;
                default: queued_count <= queued_count;
            endcase

            if (w_take) begin
                rptr <= (rptr == DEPTH - 32'd1) ?
                        32'd0 : rptr + 32'd1;
                writes_sent <= writes_sent + 32'd1;
                response_word <= route_word;
            end

            if (w_take)
                done_valid <= 1'b1;
            else if (b_take)
                done_valid <= 1'b0;

            if (b_take)
                responses_retired <= responses_retired + 32'd1;
        end
    end

    always @(posedge clk)
        if (past_valid && audit_window && $rose(drained))
            assert (aw_accepted == responses_retired);

endmodule
