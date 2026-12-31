module gray_order_sequencer #(
    parameter integer WIDTH = 64
) (
    input  wire                 i_clk,
    input  wire                 i_ce,
    input  wire [WIDTH-1:0]     i_gray_a,
    input  wire [WIDTH-1:0]     i_gray_b,
    output wire                 o_busy,
    output wire                 o_arm,
    output wire                 o_start,
    output wire                 o_finish,
    output reg  [1:0]           o_relation,
    output wire [WIDTH-1:0]     o_event_index
);
    // WIDTH must be at least two. Operands are continuous sample buses:
    // each o_arm edge captures one pair automatically. There is no request,
    // acknowledgement, or receiver-ready input. o_busy identifies all edges
    // on which a new operand pair would not be sampled.
    //
    // A frame consists of arm, start, WIDTH scan edges, and finish.
    // o_relation is registered on the last scan edge, before o_finish.
    // Relation encodings are equal=00, less=01, greater=10.
    localparam [WIDTH-1:0] C0 = {WIDTH{1'b0}};
    localparam [WIDTH-1:0] C1 = {{(WIDTH-1){1'b0}}, 1'b1};
    localparam [WIDTH-1:0] C2 = C1 << 1'b1;
    localparam [WIDTH-1:0] C3 = C2 | C1;
    localparam [WIDTH-1:0] SCAN_BITS = WIDTH;

    localparam [1:0] PH_EMPTY   = 2'b00;
    localparam [1:0] PH_ARMED   = 2'b01;
    localparam [1:0] PH_STARTED = 2'b10;
    localparam [1:0] REL_EQ     = 2'b00;
    localparam [1:0] REL_LT     = 2'b01;
    localparam [1:0] REL_GT     = 2'b10;

    // Ticket differences encode the sequencer's three lifecycle states.
    reg [WIDTH-1:0] arm_count;
    reg [WIDTH-1:0] start_count;
    reg [WIDTH-1:0] finish_count;

    // Event ordinal for an external trace recorder, plus an independent
    // three-state history observer for the chain-precedence assertion.
    reg [WIDTH-1:0] event_count;
    reg [1:0] order_phase;

    reg [WIDTH-1:0] a_shift;
    reg [WIDTH-1:0] b_shift;
    reg [WIDTH-1:0] bits_left;
    reg parity_a;
    reg parity_b;
    reg [1:0] scan_relation;

    wire arm_due = (arm_count == finish_count) &&
                   (start_count == finish_count);
    wire start_due = !arm_due && (arm_count != start_count);
    wire scan_due = !arm_due && !start_due;
    wire finish_due = scan_due && (bits_left == C0);

    assign o_arm = i_ce && arm_due;
    assign o_start = i_ce && start_due;
    assign o_finish = i_ce && finish_due;
    assign o_busy = !o_arm;
    assign o_event_index = event_count;

    // Direct Gray comparison: scan from MSB to LSB, carrying the inversion
    // parity of each prefix. No binary operand word is ever constructed.
    wire next_parity_a = parity_a ^ a_shift[WIDTH-1];
    wire next_parity_b = parity_b ^ b_shift[WIDTH-1];
    wire [1:0] next_relation =
        ((scan_relation == REL_EQ) &&
         (next_parity_a != next_parity_b))
        ? (next_parity_a ? REL_GT : REL_LT)
        : scan_relation;

    initial begin
        arm_count = C0;
        start_count = C0;
        finish_count = C0;
        event_count = C0;
        order_phase = PH_EMPTY;
        a_shift = C0;
        b_shift = C0;
        bits_left = C0;
        parity_a = 1'b0;
        parity_b = 1'b0;
        scan_relation = REL_EQ;
        o_relation = REL_EQ;
    end

    always @(posedge i_clk) begin
        if (i_ce) begin
            if (arm_due) begin
                a_shift <= i_gray_a;
                b_shift <= i_gray_b;
                arm_count <= arm_count + C1;
                event_count <= event_count + C1;
                order_phase <= PH_ARMED;
            end else if (start_due) begin
                parity_a <= 1'b0;
                parity_b <= 1'b0;
                scan_relation <= REL_EQ;
                bits_left <= SCAN_BITS;
                start_count <= start_count + C1;
                event_count <= event_count + C1;
                order_phase <= PH_STARTED;
            end else if (bits_left != C0) begin
                parity_a <= next_parity_a;
                parity_b <= next_parity_b;
                scan_relation <= next_relation;
                a_shift <= {a_shift[WIDTH-2:0], 1'b0};
                b_shift <= {b_shift[WIDTH-2:0], 1'b0};
                bits_left <= bits_left - C1;
                if (bits_left == C1)
                    o_relation <= next_relation;
            end else begin
                finish_count <= finish_count + C1;
                event_count <= event_count + C1;
                order_phase <= PH_EMPTY;
            end
        end
    end

    // Global chain precedence: start requires an observed arm, and finish
    // requires the subsequent start. This observer never gates the scheduler.
    assert property (
        !(o_start || o_finish) ||
        ((!o_start || (order_phase == PH_ARMED)) &&
         (!o_finish || (order_phase == PH_STARTED)))
    );
endmodule