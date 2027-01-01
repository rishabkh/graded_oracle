module activation_hysteresis_settler #(
    parameter integer WORD_W = 128,
parameter integer BAND_BITS = 4,
parameter integer REQUEST_DEPTH = 7
) (
    input  wire                  clk,
    input  wire                  i_ce,
    input  wire                  in_valid,
    output wire                  in_ready,
    input  wire [WORD_W-1:0]     in_sample,
    input  wire [WORD_W-1:0]     in_band_base,
    output wire [WORD_W-1:0]     result_word,
    output wire                  result_high,
    output reg                   result_valid,
output reg                   deadline_expired,
output wire [$clog2(REQUEST_DEPTH):0] pending_requests
);
    // Supported parameter range: 1 <= BAND_BITS <= WORD_W.
    localparam [WORD_W-1:0] WORD_ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] BAND_MASK =
        {{(WORD_W-BAND_BITS){1'b0}}, {BAND_BITS{1'b1}}};

    typedef enum logic [0:0] {
        IDLE   = 1'b0,
        SETTLE = 1'b1
    } state_t;

    state_t state;
    reg [WORD_W-1:0] sample_q;
    reg [WORD_W-1:0] fall_threshold;
    reg [WORD_W-1:0] rise_threshold;
    reg                  level_q;
    reg [1:0]            deadline;
    reg                  history_valid;

    wire would_toggle;
    assign would_toggle =
        ((!level_q) && (sample_q >= rise_threshold)) ||
        (level_q && (sample_q <= fall_threshold));

    localparam integer REQUEST_PTR_W = $clog2(REQUEST_DEPTH);
    reg [WORD_W-1:0] request_sample [0:REQUEST_DEPTH-1];
    reg [WORD_W-1:0] request_band [0:REQUEST_DEPTH-1];
    reg [REQUEST_PTR_W:0] request_rd;
    reg [REQUEST_PTR_W:0] request_wr;
    wire [REQUEST_PTR_W-1:0] request_rd_slot = request_rd[REQUEST_PTR_W-1:0];
    wire [REQUEST_PTR_W-1:0] request_wr_slot = request_wr[REQUEST_PTR_W-1:0];
    wire request_empty = (request_rd == request_wr);
    wire request_full =
        (request_rd_slot == request_wr_slot) &&
        (request_rd[REQUEST_PTR_W] != request_wr[REQUEST_PTR_W]);
    wire request_push = in_valid && in_ready;
    wire request_start = i_ce && (state == IDLE) && !request_empty;
    wire request_finish = i_ce && (state == SETTLE) && !would_toggle;
    wire [REQUEST_PTR_W:0] request_used =
        (request_rd[REQUEST_PTR_W] == request_wr[REQUEST_PTR_W]) ?
        (request_wr_slot - request_rd_slot) :
        (REQUEST_DEPTH + request_wr_slot - request_rd_slot);
    wire head_would_toggle =
        ((!level_q) &&
         (request_sample[request_rd_slot] >= (request_band[request_rd_slot] | BAND_MASK))) ||
        (level_q &&
         (request_sample[request_rd_slot] <= request_band[request_rd_slot]));
    integer init_request;

assign in_ready    = i_ce && !request_full;
    assign result_word = sample_q;
    assign result_high = level_q;
    assign pending_requests = request_used;

    // Accepted requests retain their head slot through settling.
    // The queue absorbs bursts; only a full queue backpressures input.
    // Results remain sticky until the next queued request is dispatched.
    initial begin
        state            = IDLE;
        sample_q         = WORD_ZERO;
        fall_threshold   = WORD_ZERO;
        rise_threshold   = BAND_MASK;
        level_q          = 1'b0;
        deadline         = 2'd0;
        result_valid     = 1'b0;
        deadline_expired = 1'b0;
        history_valid    = 1'b0;
        request_rd = 0;
        request_wr = 0;
        for (init_request = 0; init_request < REQUEST_DEPTH; init_request = init_request + 1) begin
            request_sample[init_request] = WORD_ZERO;
            request_band[init_request] = WORD_ZERO;
        end
    end

    // Retiring the active head releases its slot for a later request.
    always @(posedge clk) begin
        if (i_ce) begin
            if (request_push) begin
                request_sample[request_wr_slot] <= in_sample;
                request_band[request_wr_slot] <= in_band_base & ~BAND_MASK;
                if (request_wr_slot == REQUEST_DEPTH - 1) begin
                    request_wr <= {~request_wr[REQUEST_PTR_W], {REQUEST_PTR_W{1'b0}}};
                end else begin
                    request_wr <= request_wr + 1'b1;
                end
            end
            if (request_finish) begin
                if (request_rd_slot == REQUEST_DEPTH - 1) begin
                    request_rd <= {~request_rd[REQUEST_PTR_W], {REQUEST_PTR_W{1'b0}}};
                end else begin
                    request_rd <= request_rd + 1'b1;
                end
            end
        end
    end

    always @(posedge clk) begin
        if (i_ce) begin
            // History qualification only, not request-dependent arming.
            history_valid <= 1'b1;
            case (state)
                IDLE: begin
                    if (request_start) begin
                        sample_q         <= request_sample[request_rd_slot];
                        fall_threshold   <= request_band[request_rd_slot];
                        rise_threshold   <= request_band[request_rd_slot] | BAND_MASK;
                        deadline         <= 2'd2;
                        deadline_expired <= 1'b0;
                        result_valid     <= 1'b0;
                        state            <= SETTLE;
                    end
                end

                SETTLE: begin
                    // Reevaluate the registered hysteresis level until
                    // it is a fixed point for the captured activation.
                    // Ordered thresholds permit at most one toggle,
                    // followed by one confirmation cycle.
                    if (would_toggle) begin
                        level_q <= ~level_q;
                        if (deadline != 2'd0)
                            deadline <= deadline - 2'd1;
                        deadline_expired <= (deadline <= 2'd1);
                    end else begin
                        state            <= IDLE;
                        deadline         <= 2'd0;
                        deadline_expired <= 1'b0;
                        result_valid     <= 1'b1;
                    end
                end
            endcase
        end
        // i_ce low freezes every register. A dispatched request completes
        // within two enabled cycles; queued requests keep their order.
    end

    // While the request remains outstanding, expiration must not change.
    // Since expiration starts clear, this forbids exhausting its budget
    // before completion. The check applies globally after history exists.
    always @(posedge clk) begin
        if (history_valid && (state == SETTLE) && $stable(state))
            assert ($stable(deadline_expired));
    end

    // A released head must already be a hysteresis fixed point.
    always @(posedge clk) begin
        if (history_valid && i_ce)
            assert ((request_used <= REQUEST_DEPTH) &&
                    (!request_finish || !head_would_toggle));
    end
endmodule