module timed_cascade_vector_link #(
    parameter integer DATA_W = 16,
    parameter integer TIME_W = 16,
    parameter integer ID_W = 16,
    parameter [TIME_W-1:0] DEFAULT_SPAN = 16'd7
) (
    input  wire                  clk,
    input  wire                  i_ce,

    input  wire                  cfg_valid,
    output wire                  cfg_ready,
    input  wire [ID_W-1:0]       cfg_cascade_identity,
    input  wire                  cfg_slave_mode,
    input  wire [TIME_W-1:0]     cfg_phase_offset,
    input  wire [TIME_W-1:0]     cfg_response_span,

    input  wire                  scope_close,
    output wire                  scope_close_ready,

    input  wire                  in_valid,
    output wire                  in_ready,
    input  wire [DATA_W-1:0]     in_vector,

    output reg                   out_valid,
    input  wire                  out_ready,
    output reg  [DATA_W-1:0]     out_vector
);
    localparam [TIME_W-1:0] TIME_ZERO = {TIME_W{1'b0}};
    localparam [TIME_W-1:0] TIME_ONE = {{(TIME_W-1){1'b0}}, 1'b1};
    localparam [ID_W-1:0] ID_ZERO = {ID_W{1'b0}};
    localparam [DATA_W-1:0] DATA_ZERO = {DATA_W{1'b0}};

    reg [ID_W-1:0] cascade_identity;
    reg slave_mode;
    reg [TIME_W-1:0] phase_offset;
    reg [TIME_W-1:0] configured_span;

    reg window;
    reg outstanding;
    reg [DATA_W-1:0] saved_vector;
    reg [ID_W-1:0] selected_line;

    reg [TIME_W-1:0] primary_tick;
    reg [TIME_W-1:0] slave_tick;
    reg [TIME_W-1:0] primary_due;
    reg [TIME_W-1:0] slave_due;
    reg [TIME_W-1:0] countdown;

    wire empty = !outstanding && !out_valid;

    // Configuration acceptance is Q: it opens the monitoring window.
    // An accepted close command is R; closing is allowed only when empty.
    assign scope_close_ready = i_ce && empty;
    assign cfg_ready = i_ce && empty && !scope_close;
    assign in_ready = i_ce && empty && window && slave_mode
                      && (configured_span != TIME_ZERO)
                      && !cfg_valid && !scope_close;

    // The only populated primary-controller input is the cascade line.
    // Its interrupt level comes directly from the secondary controller.
    wire slave_irq = outstanding;
    wire primary_cascade_irq = slave_irq;

    wire [TIME_W-1:0] primary_next = primary_tick + TIME_ONE;
    wire [TIME_W-1:0] slave_next = slave_tick + TIME_ONE;

    // The primary selects the configured cascade identity and acknowledges
    // at its scheduled link slot. The slave uses its offset local clock.
    wire primary_ack = primary_cascade_irq
                       && (selected_line == cascade_identity)
                       && (primary_next == primary_due);
    wire slave_reply = primary_ack && slave_mode
                       && (slave_next == slave_due);

    initial begin
        cascade_identity = ID_ZERO;
        slave_mode = 1'b0;
        phase_offset = TIME_ZERO;
        configured_span = DEFAULT_SPAN;
        window = 1'b0;
        outstanding = 1'b0;
        saved_vector = DATA_ZERO;
        selected_line = ID_ZERO;
        primary_tick = TIME_ZERO;
        slave_tick = TIME_ZERO;
        primary_due = TIME_ZERO;
        slave_due = TIME_ZERO;
        countdown = TIME_ZERO;
        out_valid = 1'b0;
        out_vector = DATA_ZERO;
    end

    // i_ce defines enabled link-clock cycles, including handshake sampling.
    // With i_ce low every state register holds its value. The response bound
    // counts enabled cycles through presentation of the forwarded vector,
    // not through its potentially back-pressured consumption.
    always @(posedge clk) begin
        if (i_ce) begin
            if (out_valid && out_ready)
                out_valid <= 1'b0;

            if (scope_close && scope_close_ready)
                window <= 1'b0;

            if (cfg_valid && cfg_ready) begin
                cascade_identity <= cfg_cascade_identity;
                slave_mode <= cfg_slave_mode;
                phase_offset <= cfg_phase_offset;
                configured_span <= cfg_response_span;
                primary_tick <= TIME_ZERO;
                slave_tick <= cfg_phase_offset;
                window <= 1'b1;
            end

            if (in_valid && in_ready) begin
                saved_vector <= in_vector;
                selected_line <= cascade_identity;
                primary_due <= primary_tick + configured_span;
                slave_due <= slave_tick + configured_span;
                countdown <= configured_span;
                outstanding <= 1'b1;
            end

            // Autonomous servicing does not depend on subsequent requests
            // or on the receiver raising out_ready.
            if (outstanding) begin
                primary_tick <= primary_next;
                slave_tick <= slave_next;
                countdown <= countdown - TIME_ONE;
                if (slave_reply) begin
                    out_vector <= saved_vector;
                    out_valid <= 1'b1;
                    outstanding <= 1'b0;
                end
            end
        end
    end

    assert property (!window || !outstanding || (countdown != TIME_ZERO));
endmodule