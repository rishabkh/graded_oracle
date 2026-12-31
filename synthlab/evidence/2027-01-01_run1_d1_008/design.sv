module completion_command_queue #(
    parameter integer DEPTH = 8, WORD_W = 32, LIMIT = 32
) (
    input wire clk, rst_n,
    input wire offer,
    output wire ready,
    input wire [WORD_W-1:0] word,
    output wire valid,
    input wire accept,
    output wire [WORD_W-1:0] cmd, projected,
    output reg [$clog2(DEPTH):0] used,
    output reg [$clog2(DEPTH)-1:0] head, tail,
    output reg [WORD_W-1:0] forecast,
    output wire [DEPTH*WORD_W-1:0] command_state, result_state
);
    localparam [WORD_W-1:0] ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] ONE = {{(WORD_W-1){1'b0}}, 1'b1};
    reg [WORD_W-1:0] commands [0:DEPTH-1];
    reg [WORD_W-1:0] results [0:DEPTH-1];
    integer slot;
    wire pop = valid && accept;
    wire push = offer && ready;
    wire [WORD_W-1:0] next_forecast = (word == ZERO) ? ZERO :
        ((word == ONE) ? forecast + ONE : forecast);
    assign valid = (used != 0);
    assign ready = ((used < DEPTH) || pop) &&
                   ((word != ONE) || (forecast < LIMIT));
    assign cmd = commands[head];
    assign projected = results[head];
    genvar g;
    generate for (g = 0; g < DEPTH; g = g + 1) begin : export_slots
        assign command_state[g*WORD_W +: WORD_W] = commands[g];
        assign result_state[g*WORD_W +: WORD_W] = results[g];
    end endgenerate
    initial begin
        head = 0; tail = 0; used = 0; forecast = ZERO;
        for (slot = 0; slot < DEPTH; slot = slot + 1) begin
            commands[slot] = ZERO; results[slot] = ZERO;
        end
    end
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            head <= 0; tail <= 0; used <= 0; forecast <= ZERO;
            for (slot = 0; slot < DEPTH; slot = slot + 1) begin
                commands[slot] <= ZERO; results[slot] <= ZERO;
            end
        end else begin
            if (push) begin
                commands[tail] <= word;
                results[tail] <= next_forecast;
                forecast <= next_forecast;
                tail <= (tail == DEPTH-1) ? 0 : tail + 1'b1;
            end
            if (pop)
                head <= (head == DEPTH-1) ? 0 : head + 1'b1;
            case ({push, pop})
                2'b10: used <= used + 1'b1;
                2'b01: used <= used - 1'b1;
                default: used <= used;
            endcase
        end
    end
endmodule

module completion_therm_encoder #(
    parameter integer LANES = 32,
    parameter integer WORD_W = 32,
    parameter integer COMMAND_DEPTH = 8
) (
    input  wire                  clk,
    input  wire                  rst_n,
    input  wire                  in_valid,
    output wire                  in_ready,
    input  wire [WORD_W-1:0]     in_cmd,
    output reg                   out_valid,
    input  wire                  out_ready,
    output reg  [WORD_W-1:0]     count,
    output wire                  finish,
    output wire [$clog2(COMMAND_DEPTH):0] queued,
    output wire [WORD_W-1:0]      planned_count
);
    // Supported parameters: LANES >= 3, with WORD_W large enough for LANES.
    localparam [WORD_W-1:0] WORD_ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] WORD_ONE  = {{(WORD_W-1){1'b0}}, 1'b1};
    localparam [WORD_W-1:0] WORD_TWO  = {{(WORD_W-2){1'b0}}, 2'b10};
    localparam [WORD_W-1:0] COUNT_LIMIT = LANES;
    localparam [WORD_W-1:0] CMD_OPEN    = WORD_ZERO;
    localparam [WORD_W-1:0] CMD_ADVANCE = WORD_ONE;
    localparam [WORD_W-1:0] CMD_CLOSE   = WORD_TWO;
    localparam [LANES-1:0] THERM_ZERO = {LANES{1'b0}};
    localparam [LANES-1:0] THERM_ONE  = {{(LANES-1){1'b0}}, 1'b1};

    reg [LANES-1:0] thermometer;
    reg arm_seen;
    reg start_seen;
    reg scope_window;
    reg past_valid;

    // A thermometer-to-binary population encoder. Its result is registered
    // whenever an ADVANCE command appends another unary completion.
    function automatic [WORD_W-1:0] encode_therm;
        input [LANES-1:0] value;
        integer bit_index;
        reg [WORD_W-1:0] total;
        begin
            total = WORD_ZERO;
            for (bit_index = 32'd0; bit_index < LANES;
                 bit_index = bit_index + 32'd1)
                total = total + {{(WORD_W-1){1'b0}}, value[bit_index]};
            encode_therm = total;
        end
    endfunction

    wire [LANES-1:0] thermometer_next =
        (thermometer << 32'd1) | THERM_ONE;
    wire [WORD_W-1:0] encoded_current = encode_therm(thermometer);
    wire [WORD_W-1:0] encoded_next = encode_therm(thermometer_next);

    // Commands issue in order into the original single response slot.
    // Admission reserves batch capacity and caches the post-command count.
    wire queued_valid;
    wire execute_ready = !out_valid || out_ready;
    wire [WORD_W-1:0] queued_cmd, queued_count;
    wire [$clog2(COMMAND_DEPTH)-1:0] queue_head, queue_tail;
    wire [COMMAND_DEPTH*WORD_W-1:0] queue_commands, queue_results;
    completion_command_queue #(.DEPTH(COMMAND_DEPTH), .WORD_W(WORD_W),
                               .LIMIT(LANES)) command_queue (
        .clk(clk), .rst_n(rst_n), .offer(in_valid), .ready(in_ready),
        .word(in_cmd), .valid(queued_valid), .accept(execute_ready),
        .cmd(queued_cmd), .projected(queued_count), .used(queued),
        .head(queue_head), .tail(queue_tail), .forecast(planned_count),
        .command_state(queue_commands), .result_state(queue_results)
    );
    wire take = queued_valid && execute_ready;
    assign finish = out_valid && (count == COUNT_LIMIT);

    initial begin
        thermometer = THERM_ZERO;
        count = WORD_ZERO;
        out_valid = 1'b0;
        arm_seen = 1'b0;
        start_seen = 1'b0;
        scope_window = 1'b0;
        past_valid = 1'b0;
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            thermometer <= THERM_ZERO;
            count <= WORD_ZERO;
            out_valid <= 1'b0;
            arm_seen <= 1'b0;
            start_seen <= 1'b0;
            scope_window <= 1'b0;
            past_valid <= 1'b0;
        end else begin
            if (out_valid && out_ready)
                out_valid <= 1'b0;

            if (take) begin
                out_valid <= 1'b1;
                past_valid <= 1'b1;
                case (queued_cmd)
                    CMD_OPEN: begin
                        // Q opens the persistent scope and resets its history.
                        scope_window <= 1'b1;
                        thermometer <= THERM_ZERO;
                        count <= WORD_ZERO;
                        arm_seen <= 1'b0;
                        start_seen <= 1'b0;
                    end
                    CMD_ADVANCE: begin
                        thermometer <= thermometer_next;
                        count <= queued_count;

                        // Ordering FSM: empty -> armed -> started.
                        // The first completion arms; the second starts.
                        if (count == WORD_ZERO)
                            arm_seen <= 1'b1;
                        if ((count == WORD_ONE) && arm_seen)
                            start_seen <= 1'b1;
                    end
                    CMD_CLOSE: begin
                        // R closes the scope; its arrival is not required.
                        scope_window <= 1'b0;
                    end
                    default: begin
                        // Other command words request a count snapshot.
                    end
                endcase
            end
        end
    end

    // One chain-precedence property: start follows arm, and a finish edge
    // follows an already-recorded start. OPEN resets both history flags.
    always @(posedge clk) begin
        if (past_valid && scope_window)
            assert ((!$rose(start_seen) || $past(arm_seen)) &&
                    (!$rose(finish) ||
                     (arm_seen && start_seen && $past(start_seen))));
    end
endmodule