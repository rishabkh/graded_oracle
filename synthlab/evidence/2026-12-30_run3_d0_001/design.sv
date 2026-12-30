module dynamic_word_sampler #(
    parameter integer WORD_BITS = 32,
    parameter [31:0] HOLD_CYCLES = 32'd8
) (
    input  wire                 clk,
    input  wire                 i_ce,
    input  wire                 sample_gate,
    input  wire [WORD_BITS-1:0]  sample_data,
    output wire                 busy,
    output wire                 done,
    output reg  [WORD_BITS-1:0]  result
);
    // HOLD_CYCLES is a positive retention interval, normally 4 through 16.
    // This is a synchronous, discrete-time model of a dynamic word latch:
    // the pass gate samples the input onto a capacitive node, and the node
    // loses its stored value after HOLD_CYCLES enabled clock edges.
    // Completion is automatic and has no receiver-side flow control.
    // busy reports refusal of a sampling request, including during a stall.
    // done is a pulse measured in enabled clock cycles.

    reg pending;
    reg done_q;
    reg [WORD_BITS-1:0] capacitive_node;
    reg [31:0] charge_ticks;
    reg [31:0] response_left;
    reg [31:0] exposure;
    reg [31:0] epoch;
    reg [31:0] sampled_epoch;
    reg [31:0] read_epoch;

    wire pass_gate_on;
    wire read_now;

    assign busy = pending || !i_ce;
    assign done = done_q && i_ce;
    assign pass_gate_on = sample_gate && !busy;
    assign read_now = pending && ((epoch + 32'd1) == read_epoch);

    initial begin
        pending = 1'b0;
        done_q = 1'b0;
        capacitive_node = {WORD_BITS{1'b0}};
        charge_ticks = 32'd0;
        response_left = 32'd0;
        exposure = 32'd0;
        epoch = 32'd0;
        sampled_epoch = 32'd0;
        read_epoch = 32'd0;
        result = {WORD_BITS{1'b0}};
    end

    always @(posedge clk) begin
        if (i_ce) begin
            epoch <= epoch + 32'd1;
            done_q <= 1'b0;

            // Sample through the pass gate, otherwise retain stored charge
            // until leakage exhausts it. Expiration destroys the node value.
            if (pass_gate_on) begin
                capacitive_node <= sample_data;
                charge_ticks <= HOLD_CYCLES;
            end else if (charge_ticks != 32'd0) begin
                charge_ticks <= charge_ticks - 32'd1;
                if (charge_ticks == 32'd1)
                    capacitive_node <= {WORD_BITS{1'b0}};
            end

            if (pass_gate_on) begin
                pending <= 1'b1;
                response_left <= HOLD_CYCLES;
                exposure <= 32'd0;
                sampled_epoch <= epoch + 32'd1;
                read_epoch <= epoch + 32'd1 + HOLD_CYCLES;
            end else if (pending) begin
                exposure <= exposure + 32'd1;
                if (response_left != 32'd0)
                    response_left <= response_left - 32'd1;

                // Read the charged node on its final usable edge, before
                // the nonblocking expiration update destroys its contents.
                if (read_now) begin
                    result <= capacitive_node;
                    done_q <= 1'b1;
                    pending <= 1'b0;
                end
            end
        end
    end

    // Service deadline: an accepted sample cannot remain outstanding
    // after its response countdown expires.
    always @(posedge clk)
        if (pending)
            assert (response_left != 32'd0);

    // Retention deadline: that same request must finish before its
    // capacitive storage has exhausted its charge countdown.
    always @(posedge clk)
        if (pending)
            assert (charge_ticks != 32'd0);
endmodule