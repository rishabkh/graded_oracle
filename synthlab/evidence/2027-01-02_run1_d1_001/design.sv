module usb_endpoint_buffer_sequencer #(
    parameter integer WORD_W = 16,
    parameter integer ENDPOINTS = 4,
    parameter integer BUFFER_WORDS = 32,
parameter [WORD_W-1:0] SEQ_BASE = 16'h0040,
parameter integer LOG_DEPTH = 6
) (
    input  wire                  clk,
    input  wire                  i_ce,
    input  wire                  i_scope_end,
    input  wire                  i_cfg_we,
    input  wire [WORD_W-1:0]     i_cfg_ep,
    input  wire [WORD_W-1:0]     i_cfg_word,
    output reg                   o_arm,
    output reg                   o_start,
    output reg                   o_finish,
    output reg  [WORD_W-1:0]     o_endpoint,
    output reg  [WORD_W-1:0]     o_word,
    output reg                   o_toggle,
output wire [WORD_W-1:0]     o_completed,
output wire                  o_retire_ready,
output wire [$clog2(LOG_DEPTH+2)-1:0] o_log_level,
output wire [WORD_W-1:0]     o_logged,
output reg                   o_log_valid,
output reg  [WORD_W-1:0]     o_log_seq,
output reg  [WORD_W-1:0]     o_log_word
);
    localparam [WORD_W-1:0] ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] ONE = {{(WORD_W-1){1'b0}}, 1'b1};
    localparam [WORD_W-1:0] EP_COUNT = ENDPOINTS;
    localparam [WORD_W-1:0] WORDS_PER_EP = BUFFER_WORDS / ENDPOINTS;
localparam integer LOG_AW = $clog2(LOG_DEPTH);
localparam integer LOG_CW = $clog2(LOG_DEPTH+1);
localparam integer LOG_HW = $clog2(LOG_DEPTH+2);
localparam [LOG_AW-1:0] LOG_LAST = LOG_DEPTH-1;

    // Autonomous one-word packet source: no incoming payload can be refused.
    // Configuration writes are always accepted on an enabled clock edge.
    // Event outputs describe enabled cycles; i_ce is a global clock enable.
    reg [WORD_W-1:0] ep_config [0:ENDPOINTS-1];
    reg [WORD_W-1:0] ep_ptr [0:ENDPOINTS-1];
    reg [ENDPOINTS-1:0] ep_toggle;
    reg [WORD_W-1:0] packet_buffer [0:BUFFER_WORDS-1];
    reg [WORD_W-1:0] transfer_word;

    reg [1:0] phase;
    reg [WORD_W-1:0] buffer_seq;
    reg [WORD_W-1:0] armed_count;
    reg [WORD_W-1:0] started_count;
    reg [WORD_W-1:0] retired_count;
    reg before_close;
    reg pv;

// Completion journal with a prefetched record for the paced log port.
reg [WORD_W-1:0] log_seq [0:LOG_DEPTH-1];
reg [WORD_W-1:0] log_data [0:LOG_DEPTH-1];
reg [WORD_W-1:0] log_stage_seq;
reg [WORD_W-1:0] log_stage_word;
reg [LOG_AW:0] log_rd;
reg [LOG_AW:0] log_wr;
reg [2:0] log_divider;
reg log_stage_valid;
reg [WORD_W-1:0] log_reported;

    // buffer_seq selects endpoints in round-robin order. Each endpoint has
    // a free-running logical pointer into its own circular buffer partition.
    wire [WORD_W-1:0] active_ep =
        (buffer_seq - SEQ_BASE) % EP_COUNT;
    wire [WORD_W-1:0] active_address =
        active_ep * WORDS_PER_EP + (ep_ptr[active_ep] % WORDS_PER_EP);
    wire [WORD_W-1:0] config_ep = i_cfg_ep % EP_COUNT;

wire [LOG_AW-1:0] log_raddr = log_rd[LOG_AW-1:0];
wire [LOG_AW-1:0] log_waddr = log_wr[LOG_AW-1:0];
wire log_empty = (log_rd == log_wr);
wire log_full =
    (log_rd[LOG_AW] != log_wr[LOG_AW]) &&
    (log_raddr == log_waddr);
wire [LOG_AW:0] log_distance =
    (log_rd[LOG_AW] == log_wr[LOG_AW])
        ? ({1'b0, log_waddr} - {1'b0, log_raddr})
        : (LOG_DEPTH + {1'b0, log_waddr} - {1'b0, log_raddr});
wire [LOG_CW-1:0] log_used =
    log_distance[LOG_CW-1:0];
wire [LOG_HW-1:0] log_held =
    log_used + log_stage_valid;
wire log_emit =
    i_ce && log_stage_valid && (log_divider == 3'd7);
wire log_pop =
    i_ce && !log_empty && (!log_stage_valid || log_emit);
wire log_push = (phase == 2'd2) && o_retire_ready;
wire [LOG_AW:0] log_rd_next =
    (log_raddr == LOG_LAST)
        ? {!log_rd[LOG_AW], {LOG_AW{1'b0}}}
        : log_rd + {{LOG_AW{1'b0}}, 1'b1};
wire [LOG_AW:0] log_wr_next =
    (log_waddr == LOG_LAST)
        ? {!log_wr[LOG_AW], {LOG_AW{1'b0}}}
        : log_wr + {{LOG_AW{1'b0}}, 1'b1};

    assign o_completed = retired_count;
assign o_retire_ready = i_ce && (!log_full || log_pop);
assign o_log_level = log_held;
assign o_logged = log_reported;

    initial begin
        phase = 2'd0;
        buffer_seq = SEQ_BASE;
        armed_count = ZERO;
        started_count = ZERO;
        retired_count = ZERO;
        transfer_word = ZERO;
        before_close = 1'b1;
        pv = 1'b0;
        o_arm = 1'b0;
        o_start = 1'b0;
        o_finish = 1'b0;
        o_endpoint = ZERO;
        o_word = ZERO;
        o_toggle = 1'b0;
log_rd = {(LOG_AW+1){1'b0}};
log_wr = {(LOG_AW+1){1'b0}};
log_divider = 3'd0;
log_stage_valid = 1'b0;
log_stage_seq = ZERO;
log_stage_word = ZERO;
log_reported = ZERO;
o_log_valid = 1'b0;
o_log_seq = ZERO;
o_log_word = ZERO;
    end

    genvar e;
    generate
        for (e = 0; e < ENDPOINTS; e = e + 1) begin : init_endpoint
            initial begin
                ep_config[e] = ZERO;
                ep_ptr[e] = ZERO;
                ep_toggle[e] = 1'b0;
            end
        end
    endgenerate

    genvar b;
    generate
        for (b = 0; b < BUFFER_WORDS; b = b + 1) begin : init_buffer
            initial packet_buffer[b] = ZERO;
        end
    endgenerate

genvar j;
generate
    for (j = 0; j < LOG_DEPTH; j = j + 1) begin : init_log
        initial begin
            log_seq[j] = ZERO;
            log_data[j] = ZERO;
        end
    end
endgenerate

// Log events, like packet events, describe enabled transitions.
always @(posedge clk) begin
    if (i_ce) begin
        log_divider <= log_divider + 3'd1;
        o_log_valid <= 1'b0;
        if (log_push) begin
            log_seq[log_waddr] <= buffer_seq;
            log_data[log_waddr] <= transfer_word;
            log_wr <= log_wr_next;
        end
        if (log_pop) begin
            log_stage_seq <= log_seq[log_raddr];
            log_stage_word <= log_data[log_raddr];
            log_rd <= log_rd_next;
        end
        if (log_emit) begin
            o_log_seq <= log_stage_seq;
            o_log_word <= log_stage_word;
            o_log_valid <= 1'b1;
            log_reported <= log_reported + ONE;
        end
        if (log_pop || log_emit)
            log_stage_valid <= log_pop;
    end
end

    always @(posedge clk) begin
        if (i_ce) begin
            pv <= 1'b1;
            if (i_scope_end)
                before_close <= 1'b0;

            if (i_cfg_we)
                ep_config[config_ep] <= i_cfg_word;

            o_arm <= 1'b0;
            o_start <= 1'b0;
            o_finish <= 1'b0;

            case (phase)
                2'd0: begin
                    // ARM: reserve and populate this endpoint's next word.
                    packet_buffer[active_address] <=
                        armed_count ^ ep_config[active_ep] ^
                        {{(WORD_W-1){1'b0}}, ep_toggle[active_ep]};
                    armed_count <= armed_count + ONE;
                    o_arm <= 1'b1;
                    phase <= 2'd1;
                end
                2'd1: begin
                    // START: move the armed buffer word to the transfer latch.
                    transfer_word <= packet_buffer[active_address];
                    started_count <= started_count + ONE;
                    o_start <= 1'b1;
                    phase <= 2'd2;
                end
                2'd2: begin
if (o_retire_ready) begin
                    // FINISH: publish exactly one word and advance ownership.
                    o_word <= transfer_word;
                    o_endpoint <= active_ep;
                    o_toggle <= ep_toggle[active_ep];
                    ep_toggle[active_ep] <= !ep_toggle[active_ep];
                    ep_ptr[active_ep] <= ep_ptr[active_ep] + ONE;
                    retired_count <= retired_count + ONE;
                    buffer_seq <= buffer_seq + ONE;
                    o_finish <= 1'b1;
                    phase <= 2'd0;
end
                end
                default: phase <= 2'd0;
            endcase
        end
    end

always @(posedge clk) begin
    if (pv && log_emit)
        assert (log_stage_seq == (SEQ_BASE + log_reported));
end

    // Event outputs report the preceding enabled transition. START requires
    // an unmatched ARM; FINISH requires both ARM and START for that word.
    always @(posedge clk) begin
        if (pv && before_close && $past(i_ce))
            assert (
                (!o_start ||
                    ($past(armed_count) == ($past(started_count) + ONE))) &&
                (!o_finish ||
                    (($past(armed_count) == ($past(retired_count) + ONE)) &&
                     ($past(started_count) == ($past(retired_count) + ONE))))
            );
    end
endmodule
