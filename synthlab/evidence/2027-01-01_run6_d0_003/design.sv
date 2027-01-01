module snapshot_ticket_bridge #(
    parameter integer WORD_W = 64
) (
    input  wire                  clk,
    input  wire                  i_ce,
    input  wire                  capture_valid,
    output wire                  capture_ready,
    output wire                  result_valid,
    input  wire                  result_ready,
    output reg  [WORD_W-1:0]      result_data,
    output wire [WORD_W-1:0]      result_tag,
    output reg  [WORD_W-1:0]      outstanding
);

    localparam logic [WORD_W-1:0] ZERO = {WORD_W{1'b0}};
    localparam logic [WORD_W-1:0] ONE  = {{(WORD_W-1){1'b0}}, 1'b1};

    typedef enum logic [1:0] {
        IDLE     = 2'b00,
        WAIT_ACK = 2'b01,
        RESULT   = 2'b10
    } state_t;
    state_t state;

    reg source_phase;
    reg [WORD_W-1:0] source_value;
    reg [WORD_W-1:0] frozen_value;

    reg request_toggle;
    reg req_meta;
    reg req_sync;
    reg completion_toggle;
    reg done_meta;
    reg done_sync;
    reg completion_seen;

    reg [WORD_W-1:0] issued_seq;
    reg [WORD_W-1:0] captured_seq;
    reg [WORD_W-1:0] delivered_seq;
    reg [WORD_W-1:0] retired_seq;

    // Relative to the last destination-observed completion, a single
    // request advances through these six handshake positions in order.
    wire [5:0] crossing_frontier = {
        request_toggle    ^ completion_seen,
        req_meta          ^ completion_seen,
        req_sync          ^ completion_seen,
        completion_toggle ^ completion_seen,
        done_meta         ^ completion_seen,
        done_sync         ^ completion_seen
    };

    // Both interfaces are paused when i_ce is low.
    assign capture_ready = i_ce && (state == IDLE);
    assign result_valid  = i_ce && (state == RESULT);
    assign result_tag    = delivered_seq;

    initial begin
        state             = IDLE;
        source_phase      = 1'b0;
        source_value      = ZERO;
        frozen_value      = ZERO;
        request_toggle    = 1'b0;
        req_meta          = 1'b0;
        req_sync          = 1'b0;
        completion_toggle = 1'b0;
        done_meta         = 1'b0;
        done_sync         = 1'b0;
        completion_seen   = 1'b0;
        issued_seq        = ZERO;
        captured_seq      = ZERO;
        delivered_seq     = ZERO;
        retired_seq       = ZERO;
        outstanding       = ZERO;
        result_data       = ZERO;
    end

    // Multirate reference-clock implementation: the source domain runs
    // on every second enabled tick. It needs no subsequent request or
    // receiver activity to finish an accepted capture.
    always @(posedge clk) begin
        if (i_ce) begin
            source_phase <= ~source_phase;
            if (source_phase) begin
                source_value <= source_value + ONE;
                req_meta <= request_toggle;
                req_sync <= req_meta;

                if (req_sync != completion_toggle) begin
                    frozen_value <= source_value;
                    captured_seq <= captured_seq + ONE;
                    completion_toggle <= req_sync;
                end
            end
        end
    end

    // Destination side: synchronize completion before reading the
    // frozen source word and its capture ticket.
    always @(posedge clk) begin
        if (i_ce) begin
            done_meta <= completion_toggle;
            done_sync <= done_meta;

            case (state)
                IDLE: begin
                    if (capture_valid) begin
                        request_toggle <= ~request_toggle;
                        issued_seq <= issued_seq + ONE;
                        outstanding <= (issued_seq + ONE) - retired_seq;
                        state <= WAIT_ACK;
                    end
                end

                WAIT_ACK: begin
                    if (done_sync == request_toggle) begin
                        result_data <= frozen_value;
                        delivered_seq <= captured_seq;
                        completion_seen <= done_sync;
                        outstanding <= captured_seq - retired_seq;
                        state <= RESULT;
                    end
                end

                RESULT: begin
                    if (result_ready) begin
                        retired_seq <= delivered_seq;
                        outstanding <= issued_seq - delivered_seq;
                        state <= IDLE;
                    end
                end

                default: state <= IDLE;
            endcase
        end
    end

    always @(posedge clk)
        if (state == WAIT_ACK || state == RESULT)
            assert (outstanding <= ONE);

endmodule
