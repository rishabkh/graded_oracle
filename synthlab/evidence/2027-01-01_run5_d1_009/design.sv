module interrupt_trace_serializer #(
    parameter integer WORD_W = 8,
    parameter integer DEPTH = 4,
    parameter integer PTR_W = (DEPTH > 1) ? $clog2(DEPTH) : 1,
    parameter integer COUNT_W = $clog2(DEPTH + 1)
) (
    input  wire                         clk,
    input  wire                         i_valid,
    output wire                         o_ready,
    input  wire [WORD_W-1:0]             i_source,
    input  wire [WORD_W-1:0]             i_priority,
    output wire                         o_valid,
    output reg  [WORD_W-1:0]             o_data,
    output reg  [1:0]                    o_phase,
    output reg  [PTR_W-1:0]              o_read_ptr,
    output reg  [PTR_W-1:0]              o_write_ptr,
    output reg  [COUNT_W-1:0]            o_count,
    output reg  [WORD_W-1:0]             o_input_check,
    output reg  [WORD_W-1:0]             o_output_check,
    output reg  [DEPTH*WORD_W-1:0]       o_sources,
    output reg  [DEPTH*WORD_W-1:0]       o_priorities
);
    // Supported trace depths are powers of two, with at least four entries.
    localparam [WORD_W-1:0] ZERO = {WORD_W{1'b0}};
    localparam [PTR_W-1:0] PTR_ZERO = {PTR_W{1'b0}};
    localparam [PTR_W-1:0] PTR_ONE = PTR_W'(1);
    localparam [PTR_W-1:0] LAST_SLOT = PTR_W'(DEPTH - 1);
    localparam [COUNT_W-1:0] COUNT_ZERO = {COUNT_W{1'b0}};
    localparam [COUNT_W-1:0] COUNT_ONE = COUNT_W'(1);
    localparam [COUNT_W-1:0] CAPACITY = COUNT_W'(DEPTH);
    localparam [1:0] FIELD_SOURCE = 2'd0;
    localparam [1:0] FIELD_PRIORITY = 2'd1;
    localparam [1:0] FIELD_CHECK = 2'd2;
    reg [WORD_W-1:0] saved_source [0:DEPTH-1];
    reg [WORD_W-1:0] saved_priority [0:DEPTH-1];
    wire push = i_valid && o_ready;
    wire pop = o_valid && (o_phase == FIELD_CHECK);
    wire [WORD_W-1:0] head_source = saved_source[o_read_ptr];
    wire [WORD_W-1:0] head_priority = saved_priority[o_read_ptr];

    assign o_valid = (o_count != COUNT_ZERO);
    assign o_ready = (o_count < CAPACITY) || pop;

    initial begin
        o_read_ptr = PTR_ZERO;
        o_write_ptr = PTR_ZERO;
        o_count = COUNT_ZERO;
        o_phase = FIELD_SOURCE;
        o_input_check = ZERO;
        o_output_check = ZERO;
        for (integer n = 0; n < DEPTH; n = n + 1) begin
            saved_source[n] = ZERO;
            saved_priority[n] = ZERO;
        end
    end

    always @(*) begin
        for (integer n = 0; n < DEPTH; n = n + 1) begin
            o_sources[n*WORD_W +: WORD_W] = saved_source[n];
            o_priorities[n*WORD_W +: WORD_W] = saved_priority[n];
        end
        case (o_phase)
            FIELD_SOURCE: o_data = head_source;
            FIELD_PRIORITY: o_data = head_priority;
            default: o_data = head_source ^ head_priority;
        endcase
    end

    // The trace sink samples every valid beat; records retire on their check.
    always @(posedge clk) begin
        if (push) begin
            saved_source[o_write_ptr] <= i_source;
            saved_priority[o_write_ptr] <= i_priority;
            o_input_check <= o_input_check ^ i_source ^ i_priority;
            o_write_ptr <= (o_write_ptr == LAST_SLOT)
                ? PTR_ZERO : o_write_ptr + PTR_ONE;
        end
        if (pop) begin
            o_read_ptr <= (o_read_ptr == LAST_SLOT)
                ? PTR_ZERO : o_read_ptr + PTR_ONE;
            o_output_check <= o_output_check ^ head_source ^ head_priority;
        end
        if (push && !pop)
            o_count <= o_count + COUNT_ONE;
        else if (!push && pop)
            o_count <= o_count - COUNT_ONE;

        if (o_valid) begin
            case (o_phase)
                FIELD_SOURCE: begin
                    o_phase <= FIELD_PRIORITY;
                end
                FIELD_PRIORITY: begin
                    o_phase <= FIELD_CHECK;
                end
                default: begin
                    o_phase <= FIELD_SOURCE;
                end
            endcase
        end
    end
endmodule

module interrupt_priority_monitor #(
    parameter integer WORD_W = 8,
    parameter integer SOURCES = 16,
    parameter integer TRACE_DEPTH = 4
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
    output reg  [WORD_W-1:0]     o_priority,
    output wire                  o_trace_valid,
    output wire [1:0]            o_trace_field,
    output wire [WORD_W-1:0]     o_trace_data,
    output wire [$clog2(TRACE_DEPTH+1)-1:0] o_trace_pending,
    output wire [WORD_W-1:0]     o_trace_enqueued_check,
    output wire [WORD_W-1:0]     o_trace_retired_check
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

    localparam integer TRACE_PTR_W =
        (TRACE_DEPTH > 1) ? $clog2(TRACE_DEPTH) : 1;
    localparam integer TRACE_COUNT_W = $clog2(TRACE_DEPTH + 1);
    wire trace_ready;
    wire trace_offer;
    wire trace_pop;
    wire [TRACE_PTR_W-1:0] trace_read_ptr, trace_write_ptr;
    wire [TRACE_COUNT_W-1:0] trace_count;
    wire [1:0] trace_phase;
    wire [TRACE_DEPTH*WORD_W-1:0] trace_sources, trace_priorities;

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
    assign o_ready = (!o_valid || i_ready) && command_legal &&
                     ((i_command != CMD_POLL) || trace_ready);
    assign accept_command = i_valid && o_ready;

    // Polls also produce an independent, unthrottled three-beat trace record.
    // A full trace queue stalls polls, but does not stall programming traffic.
    assign trace_offer = i_valid && (i_command == CMD_POLL) &&
                         command_legal && (!o_valid || i_ready);
    assign trace_pop = o_trace_valid && (trace_phase == 2'd2);
    assign o_trace_field = trace_phase;
    assign o_trace_pending = trace_count;

    interrupt_trace_serializer #(
        .WORD_W(WORD_W),
        .DEPTH(TRACE_DEPTH)
    ) trace_buffer (
        .clk(clk),
        .i_valid(trace_offer),
        .o_ready(trace_ready),
        .i_source(cached_choice),
        .i_priority(cached_level),
        .o_valid(o_trace_valid),
        .o_data(o_trace_data),
        .o_phase(trace_phase),
        .o_read_ptr(trace_read_ptr),
        .o_write_ptr(trace_write_ptr),
        .o_count(trace_count),
        .o_input_check(o_trace_enqueued_check),
        .o_output_check(o_trace_retired_check),
        .o_sources(trace_sources),
        .o_priorities(trace_priorities)
    );

    always @(posedge clk) begin
        if (o_trace_valid && (trace_count == 1))
            assert ((o_trace_enqueued_check ^ o_trace_retired_check) ==
                    (accepted_source ^ accepted_priority));
    end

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
