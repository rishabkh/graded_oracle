module eye_scan_irq_monitor #(
    parameter integer WORD_W = 8,
    parameter integer SAMPLE_CYCLES = 8
) (
    input  wire                  clk,
    input  wire                  i_ce,
    input  wire                  arm_valid,
    output wire                  arm_ready,
    input  wire [WORD_W-1:0]     arm_h_offset,
    input  wire [WORD_W-1:0]     arm_v_offset,
    input  wire                  data_slicer,
    input  wire                  offset_slicer,
    output reg  [WORD_W-1:0]     h_offset,
    output reg  [WORD_W-1:0]     v_offset,
    output reg  [WORD_W-1:0]     sample_count,
    output reg  [WORD_W-1:0]     mismatch_count,
    output reg  [WORD_W-1:0]     finish_mark,
    output wire                  finish_irq,
    output wire                  result_valid,
    input  wire                  result_ready
);
    // Legal configurations have 1 <= SAMPLE_CYCLES < 2**WORD_W.
    localparam [WORD_W-1:0] ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] ONE = {{(WORD_W-1){1'b0}}, 1'b1};
    localparam [WORD_W-1:0] SAMPLE_LIMIT = SAMPLE_CYCLES;
    localparam [WORD_W-1:0] LAST_SAMPLE = SAMPLE_LIMIT - ONE;

    typedef enum logic [1:0] {
        IDLE   = 2'b00,
        ARMED  = 2'b01,
        SCAN   = 2'b10,
        REPORT = 2'b11
    } state_t;
    state_t state;

    reg scope_armed;
    reg pv;
    reg arm_seen;
    reg start_seen;
    reg [WORD_W-1:0] arm_mark;
    reg [WORD_W-1:0] start_mark;
    reg [WORD_W-1:0] match_count;
    reg [WORD_W-1:0] match_total;

    wire mismatch_now = offset_slicer != data_slicer;
    wire [WORD_W-1:0] sample_next = sample_count + ONE;
    wire [WORD_W-1:0] mismatch_next =
        mismatch_count + (mismatch_now ? ONE : ZERO);
    wire [WORD_W-1:0] match_next =
        match_count + (mismatch_now ? ZERO : ONE);
    wire [WORD_W-1:0] match_total_next =
        match_total + (mismatch_now ? ZERO : ONE);

    assign arm_ready = i_ce && (state == IDLE);
    assign finish_irq = state == REPORT;
    // Transfers are explicitly disabled while the entire monitor is frozen.
    assign result_valid = i_ce && finish_irq;

    initial begin
        state = IDLE;
        scope_armed = 1'b0;
        pv = 1'b0;
        arm_seen = 1'b0;
        start_seen = 1'b0;
        arm_mark = ZERO;
        start_mark = ZERO;
        match_count = ZERO;
        match_total = ZERO;
        sample_count = ZERO;
        mismatch_count = ZERO;
        finish_mark = ZERO;
        h_offset = ZERO;
        v_offset = ZERO;
    end

    // h_offset and v_offset drive the external offset sampler. Its slicer
    // result is compared with the main data slicer on each enabled SCAN cycle.
    // An accepted arm command advances autonomously to a held result.
    always @(posedge clk) begin
        if (i_ce) begin
            pv <= 1'b1;
            case (state)
                IDLE: begin
                    if (arm_valid && arm_ready) begin
                        state <= ARMED;
                        h_offset <= arm_h_offset;
                        v_offset <= arm_v_offset;
                        arm_mark <= match_total;
                        arm_seen <= 1'b1;
                        start_seen <= 1'b0;
                        sample_count <= ZERO;
                        match_count <= ZERO;
                        mismatch_count <= ZERO;
                        // Q is the first accepted arm command.
                        scope_armed <= 1'b1;
                    end
                end

                ARMED: begin
                    state <= SCAN;
                    start_seen <= 1'b1;
                    start_mark <= match_total;
                    sample_count <= ZERO;
                    match_count <= ZERO;
                    mismatch_count <= ZERO;
                end

                SCAN: begin
                    sample_count <= sample_next;
                    match_count <= match_next;
                    mismatch_count <= mismatch_next;
                    match_total <= match_total_next;
                    if (sample_count == LAST_SAMPLE) begin
                        state <= REPORT;
                        // Recover the matching-sample boundary at scan start
                        // from the final global and local measurement totals.
                        finish_mark <= match_total_next - sample_next
                                       + mismatch_next;
                    end
                end

                REPORT: begin
                    if (result_ready) begin
                        state <= IDLE;
                        arm_seen <= 1'b0;
                        start_seen <= 1'b0;
                    end
                end
            endcase
        end
    end

    // Chain precedence after Q: start requires an earlier arm, and finish
    // requires both event records with matching measurement-window marks.
    always @(posedge clk) begin
        if (pv && scope_armed)
            assert ((!$rose(start_seen) || arm_seen) &&
                    (!$rose(finish_irq) ||
                     (arm_seen && start_seen &&
                      (finish_mark == arm_mark) &&
                      (finish_mark == start_mark))));
    end
endmodule
