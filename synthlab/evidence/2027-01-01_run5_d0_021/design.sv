module interrupt_priority_monitor #(
    parameter integer WORD_W = 8,
    parameter integer SOURCES = 16
) (
    input  wire                  clk,
    input  wire                  i_valid,
    output wire                  o_ready,
    input  wire [1:0]            i_command,
    input  wire [WORD_W-1:0]     i_index,
    input  wire [WORD_W-1:0]     i_priority,
    input  wire [WORD_W-1:0]     i_source_a,
    input  wire [WORD_W-1:0]     i_source_b,
    input  wire [WORD_W-1:0]     i_source_c,
    input  wire [WORD_W-1:0]     i_age_a,
    input  wire [WORD_W-1:0]     i_age_b,
    input  wire [WORD_W-1:0]     i_age_c,
    input  wire                  i_begin_window,
    input  wire                  i_end_window,
    output reg                   o_valid,
    input  wire                  i_ready,
    output reg                   o_is_decision,
    output reg  [WORD_W-1:0]     o_source,
    output reg  [WORD_W-1:0]     o_priority
);
    // Supported configurations have at least three sources, with the source
    // count representable in WORD_W bits.
    localparam [WORD_W-1:0] ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] ONE = WORD_W'(8'd1);
    localparam [WORD_W-1:0] SOURCE_LIMIT = WORD_W'(SOURCES);
    localparam [1:0] CMD_WRITE  = 2'd0;
    localparam [1:0] CMD_SELECT = 2'd1;
    localparam [1:0] CMD_TICK   = 2'd2;
    localparam [1:0] CMD_POLL   = 2'd3;

    // Software-programmed interrupt priority levels.
    reg [WORD_W-1:0] priority_level [0:SOURCES-1];

    // Three subscribed interrupt candidates and their cached effective levels.
    // Effective levels and age adjustments use modular WORD_W-bit arithmetic.
    reg [WORD_W-1:0] source_a, source_b, source_c;
    reg [WORD_W-1:0] age_a, age_b, age_c;
    reg [WORD_W-1:0] effective_a, effective_b, effective_c;

    reg window_active;
    reg history_valid;
    reg [WORD_W-1:0] accepted_source;
    reg [WORD_W-1:0] accepted_priority;

    wire [WORD_W-1:0] reference_a;
    wire [WORD_W-1:0] reference_b;
    wire [WORD_W-1:0] reference_c;
    assign reference_a = priority_level[source_a] + age_a;
    assign reference_b = priority_level[source_b] + age_b;
    assign reference_c = priority_level[source_c] + age_c;

    reg [WORD_W-1:0] cached_choice, cached_level;
    reg [WORD_W-1:0] reference_choice, reference_level;

    // Highest effective priority wins; equal priorities favor A, then B.
    always @(*) begin
        cached_choice = source_a;
        cached_level = effective_a;
        if (effective_b > cached_level) begin
            cached_choice = source_b;
            cached_level = effective_b;
        end
        if (effective_c > cached_level) begin
            cached_choice = source_c;
            cached_level = effective_c;
        end

        reference_choice = source_a;
        reference_level = reference_a;
        if (reference_b > reference_level) begin
            reference_choice = source_b;
            reference_level = reference_b;
        end
        if (reference_c > reference_level) begin
            reference_choice = source_c;
            reference_level = reference_c;
        end
    end

    wire command_legal;
    wire accept_command;
    assign command_legal =
        ((i_command != CMD_WRITE) || (i_index < SOURCE_LIMIT)) &&
        ((i_command != CMD_SELECT) ||
         ((i_source_a < SOURCE_LIMIT) &&
          (i_source_b < SOURCE_LIMIT) &&
          (i_source_c < SOURCE_LIMIT)));

    // Every command receives one response, including configuration commands.
    // Illegal addresses are refused and a stalled response blocks acceptance.
    assign o_ready = (!o_valid || i_ready) && command_legal;
    assign accept_command = i_valid && o_ready;

    initial begin
        for (integer n = 0; n < SOURCES; n = n + 1)
            priority_level[n] = ZERO;
        source_a = ZERO;
        source_b = ONE;
        source_c = WORD_W'(8'd2);
        age_a = ZERO;
        age_b = ZERO;
        age_c = ZERO;
        effective_a = ZERO;
        effective_b = ZERO;
        effective_c = ZERO;
        window_active = 1'b0;
        history_valid = 1'b0;
        accepted_source = ZERO;
        accepted_priority = ZERO;
        o_valid = 1'b0;
        o_is_decision = 1'b0;
        o_source = ZERO;
        o_priority = ZERO;
    end

    // With i_valid and i_ready low, every state register holds.
    always @(posedge clk) begin
        if (o_valid && i_ready)
            o_valid <= 1'b0;

        if (accept_command) begin
            history_valid <= 1'b1;
            o_valid <= 1'b1;
            o_is_decision <= (i_command == CMD_POLL);
            o_source <= ZERO;
            o_priority <= ZERO;

            case (i_command)
                CMD_WRITE: begin
                    priority_level[i_index] <= i_priority;

                    // Patch each subscribed cache by the programming delta.
                    if (source_a == i_index)
                        effective_a <= effective_a + i_priority
                                     - priority_level[i_index];
                    if (source_b == i_index)
                        effective_b <= effective_b + i_priority
                                     - priority_level[i_index];
                    if (source_c == i_index)
                        effective_c <= effective_c + i_priority
                                     - priority_level[i_index];

                    o_source <= i_index;
                    o_priority <= i_priority;
                end

                CMD_SELECT: begin
                    source_a <= i_source_a;
                    source_b <= i_source_b;
                    source_c <= i_source_c;
                    age_a <= i_age_a;
                    age_b <= i_age_b;
                    age_c <= i_age_c;
                    effective_a <= priority_level[i_source_a] + i_age_a;
                    effective_b <= priority_level[i_source_b] + i_age_b;
                    effective_c <= priority_level[i_source_c] + i_age_c;
                end

                CMD_TICK: begin
                    age_a <= age_a + ONE;
                    age_b <= age_b + ONE;
                    age_c <= age_c + ONE;
                    effective_a <= effective_a + ONE;
                    effective_b <= effective_b + ONE;
                    effective_c <= effective_c + ONE;
                end

                CMD_POLL: begin
                    o_source <= cached_choice;
                    o_priority <= cached_level;

                    // Acceptance history uses the programmed array directly.
                    accepted_source <= reference_choice;
                    accepted_priority <= reference_level;

                    // Q opens the monitoring interval; R closes it.
                    // Both events are accepted poll commands, and R wins ties.
                    if (i_end_window)
                        window_active <= 1'b0;
                    else if (i_begin_window)
                        window_active <= 1'b1;
                end
            endcase
        end
    end

    // A newly visible decision must match the earlier accepted poll snapshot.
    // history_valid stays low until a command has actually been accepted.
    always @(posedge clk) begin
        if (history_valid && window_active && o_valid &&
            o_is_decision && $rose(o_valid))
            assert ((o_source == accepted_source) &&
                    (o_priority == accepted_priority));
    end
endmodule
