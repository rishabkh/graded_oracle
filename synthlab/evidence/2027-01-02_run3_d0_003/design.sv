module capture_sum_check #(
    parameter integer WORD_W = 64
) (
    input  wire                  clk,
    input  wire                  i_ce,
    input  wire                  i_open_window,
    input  wire                  i_close_window,
    input  wire                  i_req_valid,
    output wire                  o_req_ready,
    input  wire [WORD_W-1:0]     i_a,
    input  wire [WORD_W-1:0]     i_b,
    input  wire [WORD_W-1:0]     i_target,
    output wire                  o_rsp_valid,
    input  wire                  i_rsp_ready,
    output wire                  o_equal
);
    // WORD_W must be at least two. Each request checks two captured
    // byte-count components against a target, with overflow rejected.
    localparam logic [WORD_W-1:0] ZERO = {WORD_W{1'b0}};

    typedef enum logic [1:0] {
        IDLE    = 2'b00,
        PREPARE = 2'b01,
        CHECK   = 2'b10,
        REPORT  = 2'b11
    } state_t;

    state_t state;
    logic capture_window;
    logic accept_pending;

    // Shadows record the earlier request-acceptance event and its values.
    logic [WORD_W-1:0] saved_a, saved_b, saved_target;

    // Registered carry-save rails and registered target.
    logic [WORD_W-1:0] cs_xor, cs_gen, target_q;
    logic equal_q;

    // The target predicts each required carry-in independently.
    // Local generate/propagate logic predicts the corresponding carry-out.
    // Comparing neighboring predictions requires no carry-propagating sum.
    wire [WORD_W-1:0] required_cin = cs_xor ^ target_q;
    wire [WORD_W-1:0] predicted_cout =
        cs_gen | (cs_xor & required_cin);
    wire work_match =
        (required_cin == {predicted_cout[WORD_W-2:0], 1'b0}) &&
        !predicted_cout[WORD_W-1];

    // Classify the values saved at the earlier acceptance event.
    wire [WORD_W-1:0] history_xor = saved_a ^ saved_b;
    wire [WORD_W-1:0] history_gen = saved_a & saved_b;
    wire [WORD_W-1:0] history_cin = history_xor ^ saved_target;
    wire [WORD_W-1:0] history_cout =
        history_gen | (history_xor & history_cin);
    wire history_match =
        (history_cin == {history_cout[WORD_W-2:0], 1'b0}) &&
        !history_cout[WORD_W-1];

    // Clock enable qualifies both external handshakes. No transfer is
    // advertised while frozen; a pending response remains stored.
    assign o_req_ready = i_ce && (state == IDLE);
    assign o_rsp_valid = i_ce && (state == REPORT);
    assign o_equal = equal_q;

    initial begin
        state = IDLE;
        capture_window = 1'b0;
        accept_pending = 1'b0;
        saved_a = ZERO;
        saved_b = ZERO;
        saved_target = ZERO;
        cs_xor = ZERO;
        cs_gen = ZERO;
        target_q = ZERO;
        equal_q = 1'b0;
    end

    always @(posedge clk) begin
        if (i_ce) begin
            // Closing wins if both scope events occur together.
            if (i_close_window)
                capture_window <= 1'b0;
            else if (i_open_window)
                capture_window <= 1'b1;

            case (state)
                IDLE: begin
                    if (i_req_valid) begin
                        saved_a <= i_a;
                        saved_b <= i_b;
                        saved_target <= i_target;
                        accept_pending <= 1'b1;
                        state <= PREPARE;
                    end
                end

                PREPARE: begin
                    cs_xor <= saved_a ^ saved_b;
                    cs_gen <= saved_a & saved_b;
                    target_q <= saved_target;
                    state <= CHECK;
                end

                CHECK: begin
                    equal_q <= work_match;
                    state <= REPORT;
                end

                REPORT: begin
                    if (i_rsp_ready) begin
                        accept_pending <= 1'b0;
                        state <= IDLE;
                    end
                end
            endcase
        end
    end

    // During the latched capture scope, every observed decision must
    // have a preceding acceptance with the corresponding saved values.
    always @(*) begin
        if (capture_window && o_rsp_valid)
            assert (accept_pending && (equal_q == history_match));
    end
endmodule
