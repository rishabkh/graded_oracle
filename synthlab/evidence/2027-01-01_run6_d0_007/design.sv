module gated_event_trace #(
    parameter integer COUNT_W = 64,
    parameter integer CHANNELS = 4
) (
    input  wire                  clk,
    input  wire                  in_valid,
    output wire                  in_ready,
    input  wire                  in_gate,
    input  wire [CHANNELS-1:0]   in_events,
    input  wire [COUNT_W-1:0]    in_tag,

    output wire                  out_valid,
    input  wire                  out_ready,
    output logic [COUNT_W-1:0]   out_tag,
    output logic                 out_gate,
    output logic [CHANNELS-1:0]  out_events,
    output logic                 out_closed,
    output logic [COUNT_W-1:0]   out_count,
    output logic [COUNT_W-1:0]   out_delta,
    output wire                  out_zero_count,
    output wire                  out_nonzero_delta
);
    // Each accepted trace sample is returned once through the response slot.
    // Gate/event levels advance only on accepted samples. Closing samples
    // carry a latched measurement and an independent bank-delta audit.
    // Counts and delta arithmetic are modulo 2**COUNT_W.
    localparam logic [COUNT_W-1:0] ZERO = {COUNT_W{1'b0}};
    localparam logic [COUNT_W-1:0] ONE = {{(COUNT_W-1){1'b0}}, 1'b1};
    localparam integer SPLIT = CHANNELS / 2;

    typedef enum logic [0:0] {
        IDLE   = 1'b0,
        REPORT = 1'b1
    } state_t;
    state_t state;

    logic gate_q;
    logic [CHANNELS-1:0] event_q;
    logic armed;

    logic [COUNT_W-1:0] edge_count;
    logic [COUNT_W-1:0] bank_count_a, bank_count_b;
    logic [COUNT_W-1:0] total_a, total_b;
    logic [COUNT_W-1:0] base_a, base_b;
    logic [COUNT_W-1:0] increment_a, increment_b;

    wire [CHANNELS-1:0] rising_edges;
    wire take_sample;

    assign rising_edges = in_events & ~event_q;
    assign out_valid = (state == REPORT);
    assign in_ready = (state == IDLE) || out_ready;
    assign take_sample = in_valid && in_ready;

    assign out_zero_count = out_valid && out_closed &&
                            (out_count == ZERO);
    assign out_nonzero_delta = out_valid && out_closed &&
                               (out_delta != ZERO);

    // Two banks maintain both lifetime totals and current-window counts.
    always @(*) begin
        increment_a = ZERO;
        increment_b = ZERO;
        for (integer lane = 0; lane < CHANNELS; lane = lane + 1) begin
            if (rising_edges[lane]) begin
                if (lane < SPLIT)
                    increment_a = increment_a + ONE;
                else
                    increment_b = increment_b + ONE;
            end
        end
    end

    initial begin
        state = IDLE;
        gate_q = 1'b0;
        event_q = {CHANNELS{1'b0}};
        armed = 1'b0;
        edge_count = ZERO;
        bank_count_a = ZERO;
        bank_count_b = ZERO;
        total_a = ZERO;
        total_b = ZERO;
        base_a = ZERO;
        base_b = ZERO;
        out_tag = ZERO;
        out_gate = 1'b0;
        out_events = {CHANNELS{1'b0}};
        out_closed = 1'b0;
        out_count = ZERO;
        out_delta = ZERO;
    end

    always @(posedge clk) begin
        if (take_sample) begin
            state <= REPORT;
            out_tag <= in_tag;
            out_gate <= in_gate;
            out_events <= in_events;
            out_closed <= gate_q && !in_gate;
            gate_q <= in_gate;
            event_q <= in_events;

            if (in_gate) begin
                total_a <= total_a + increment_a;
                total_b <= total_b + increment_b;

                if (!gate_q) begin
                    // Opening snapshots precede any edges on this sample.
                    base_a <= total_a;
                    base_b <= total_b;
                    bank_count_a <= increment_a;
                    bank_count_b <= increment_b;
                    edge_count <= increment_a + increment_b;
                end else begin
                    bank_count_a <= bank_count_a + increment_a;
                    bank_count_b <= bank_count_b + increment_b;
                    edge_count <= edge_count + (increment_a + increment_b);
                end
            end

            if (gate_q && !in_gate) begin
                out_count <= edge_count;
                out_delta <= (total_a - base_a) + (total_b - base_b);
                // Q: the first accepted gate-closing sample.
                armed <= 1'b1;
            end
        end else if (out_valid && out_ready) begin
            state <= IDLE;
        end
        // With in_valid=0 and out_ready=0, every register holds.
        // A stalled response also holds every output field unchanged.
    end

    assert property (!armed || !(out_zero_count && out_nonzero_delta));
endmodule
