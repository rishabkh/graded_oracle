module heartbeat_watchdog #(
    parameter integer DATA_WIDTH = 128,
    parameter integer TIMEOUT = 6,
    parameter integer DEPTH = 5
) (
    input  wire                  clk,
    input  wire                  i_ce,
    input  wire                  clear,
    input  wire                  kick_valid,
    output wire                  kick_ready,
    input  wire [DATA_WIDTH-1:0] kick_word,
    output reg  [DATA_WIDTH-1:0] last_kick_word,
    output reg                   expired,
    output wire                  trace_valid,
    output wire [DATA_WIDTH-1:0] trace_data,
    output reg  [DATA_WIDTH-1:0] last_trace_word
);
    // Supported timer settings have TIMEOUT >= 1.
    localparam integer CW = (TIMEOUT < 2) ? 1 : $clog2(TIMEOUT + 1);
    localparam logic [CW-1:0] COUNT_ZERO  = {CW{1'b0}};
    localparam logic [CW-1:0] COUNT_ONE   = CW'(1);
    localparam logic [CW-1:0] LIMIT_COUNT = CW'(TIMEOUT);
    localparam logic [CW-1:0] PRE_LIMIT   = CW'(TIMEOUT - 1);

    typedef enum logic [1:0] {
        IDLE    = 2'b00,
        MONITOR = 2'b01,
        TRIPPED = 2'b10
    } state_t;

    state_t state;
    reg [CW-1:0] watch_count;
    reg terminal_next;
    localparam integer AW = (DEPTH < 2) ? 1 : $clog2(DEPTH);
    localparam integer QW = AW + 1;
    reg [DATA_WIDTH-1:0] trace_mem [0:DEPTH-1];
    reg [QW-1:0] trace_rd, trace_wr;
    reg trace_phase;
    integer trace_slot;
    wire [AW-1:0] trace_ri = trace_rd[AW-1:0];
    wire [AW-1:0] trace_wi = trace_wr[AW-1:0];
    wire trace_empty = (trace_rd == trace_wr);
    wire trace_full = (trace_ri == trace_wi) &&
                      (trace_rd[AW] != trace_wr[AW]);
    wire [QW-1:0] trace_count =
        (trace_wr[AW] == trace_rd[AW]) ?
        ({1'b0, trace_wi} - {1'b0, trace_ri}) :
        (QW'(DEPTH) + {1'b0, trace_wi} - {1'b0, trace_ri});
    wire [AW-1:0] trace_tail =
        (trace_wi == AW'(0)) ? AW'(DEPTH - 1) : trace_wi - AW'(1);
    wire trace_push = kick_valid && kick_ready;
    wire trace_pop = trace_valid;
    assign trace_valid = i_ce && !clear && trace_phase && !trace_empty;
    assign trace_data = trace_mem[trace_ri];

    initial begin
        state          = IDLE;
        watch_count    = COUNT_ZERO;
        terminal_next  = (COUNT_ZERO == PRE_LIMIT);
        expired        = 1'b0;
        last_kick_word = {DATA_WIDTH{1'b0}};
        trace_rd        = {QW{1'b0}};
        trace_wr        = {QW{1'b0}};
        trace_phase     = 1'b0;
        last_trace_word = {DATA_WIDTH{1'b0}};
        for (trace_slot = 0; trace_slot < DEPTH; trace_slot = trace_slot + 1)
            trace_mem[trace_slot] = {DATA_WIDTH{1'b0}};
    end

    // Accepted kicks publish immediately; trace copies use a half-rate port.
    // Trace draining continues after a trip, but new kicks require clear.
    // Clear flushes the trace and re-baselines its last-delivered word.
    assign kick_ready = i_ce && !clear && (state != TRIPPED) && !trace_full;
    always @(posedge clk) begin
        if (i_ce) begin
            if (clear) begin
                trace_rd        <= {QW{1'b0}};
                trace_wr        <= {QW{1'b0}};
                trace_phase     <= 1'b0;
                last_trace_word <= last_kick_word;
                for (trace_slot = 0; trace_slot < DEPTH; trace_slot = trace_slot + 1)
                    trace_mem[trace_slot] <= {DATA_WIDTH{1'b0}};
            end else begin
                trace_phase <= !trace_phase;
                if (trace_push) begin
                    trace_mem[trace_wi] <= kick_word;
                    trace_wr <= (trace_wi == AW'(DEPTH - 1)) ?
                        {!trace_wr[AW], {AW{1'b0}}} : trace_wr + QW'(1);
                end
                if (trace_pop) begin
                    last_trace_word <= trace_mem[trace_ri];
                    trace_rd <= (trace_ri == AW'(DEPTH - 1)) ?
                        {!trace_rd[AW], {AW{1'b0}}} : trace_rd + QW'(1);
                end
            end
        end
    end

    always @(posedge clk) begin
        if (i_ce) begin
            if (clear) begin
                state         <= IDLE;
                watch_count   <= COUNT_ZERO;
                terminal_next <= (COUNT_ZERO == PRE_LIMIT);
                expired       <= 1'b0;
            end else if (kick_valid && kick_ready) begin
                state          <= MONITOR;
                watch_count    <= COUNT_ZERO;
                terminal_next  <= (COUNT_ZERO == PRE_LIMIT);
                expired        <= 1'b0;
                last_kick_word <= kick_word;
            end else begin
                case (state)
                    IDLE: begin
                    end
                    MONITOR: begin
                        watch_count <= watch_count + COUNT_ONE;
                        if (terminal_next) begin
                            terminal_next <= 1'b0;
                            expired       <= 1'b1;
                            state         <= TRIPPED;
                        end else begin
                            terminal_next <=
                                ((watch_count + COUNT_ONE) == PRE_LIMIT);
                        end
                    end
                    TRIPPED: begin
                    end
                    default: begin
                    end
                endcase
            end
        end
    end

    always @(posedge clk) assert (expired == (watch_count == LIMIT_COUNT));
    always @(posedge clk) assert ((state != TRIPPED) || !trace_empty ||
                                 (last_trace_word == last_kick_word));
endmodule
