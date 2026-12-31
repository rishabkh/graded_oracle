module field_request_queue #(
    parameter integer WORD_W = 64,
    parameter integer DEPTH = 4
) (
    input  wire clk,
    input  wire rst_n,
    input  wire ce,
    input  wire in_valid,
    output wire in_ready,
    input  wire [WORD_W-1:0] in_a,
    input  wire [WORD_W-1:0] in_b,
    input  wire in_div,
    input  wire issue,
    input  wire retire,
    output wire [WORD_W-1:0] head_a,
    output wire [WORD_W-1:0] head_b,
    output wire head_div,
    output reg [$clog2(DEPTH+1)-1:0] count,
    output reg issued,
    output reg [DEPTH-1:0] entries_div,
    output wire [DEPTH*WORD_W-1:0] entries_a,
    output wire [DEPTH*WORD_W-1:0] entries_b
);
    localparam integer COUNT_W = $clog2(DEPTH+1);
    reg [WORD_W-1:0] operands_a [0:DEPTH-1];
    reg [WORD_W-1:0] operands_b [0:DEPTH-1];
    wire push = in_valid && in_ready;
    wire [COUNT_W-1:0] append_at =
        count - (retire ? COUNT_W'(1) : COUNT_W'(0));
    integer slot;
    assign in_ready = ce && ((count < COUNT_W'(DEPTH)) || retire);
    assign head_a = operands_a[0];
    assign head_b = operands_b[0];
    assign head_div = entries_div[0];
    genvar entry;
    generate
        for (entry = 0; entry < DEPTH; entry = entry + 1) begin : g_entries
            assign entries_a[entry*WORD_W +: WORD_W] = operands_a[entry];
            assign entries_b[entry*WORD_W +: WORD_W] = operands_b[entry];
        end
    endgenerate
    initial begin
        count = COUNT_W'(0);
        issued = 1'b0;
        entries_div = {DEPTH{1'b0}};
        for (slot = 0; slot < DEPTH; slot = slot + 1) begin
            operands_a[slot] = WORD_W'(0);
            operands_b[slot] = WORD_W'(0);
        end
    end
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            count <= COUNT_W'(0);
            issued <= 1'b0;
            entries_div <= {DEPTH{1'b0}};
            for (slot = 0; slot < DEPTH; slot = slot + 1) begin
                operands_a[slot] <= WORD_W'(0);
                operands_b[slot] <= WORD_W'(0);
            end
        end else if (ce) begin
            case ({push, retire})
                2'b10: count <= count + COUNT_W'(1);
                2'b01: count <= count - COUNT_W'(1);
                default: count <= count;
            endcase
            if (issue) issued <= 1'b1;
            if (retire) begin
                issued <= 1'b0;
                for (slot = 0; slot < DEPTH-1; slot = slot + 1) begin
                    operands_a[slot] <= operands_a[slot+1];
                    operands_b[slot] <= operands_b[slot+1];
                    entries_div[slot] <= entries_div[slot+1];
                end
                operands_a[DEPTH-1] <= WORD_W'(0);
                operands_b[DEPTH-1] <= WORD_W'(0);
                entries_div[DEPTH-1] <= 1'b0;
            end
            if (push) begin
                operands_a[append_at] <= in_a;
                operands_b[append_at] <= in_b;
                entries_div[append_at] <= in_div;
            end
        end
    end
endmodule

module field_rom_chain #(
    parameter integer WORD_W = 64,
    parameter integer ENTRIES = 8,
    parameter integer REQUEST_DEPTH = 4,
    parameter [WORD_W-1:0] PRIMITIVE_POLY = WORD_W'(11)
) (
    input  wire                  clk,
    input  wire                  rst_n,
    input  wire                  i_ce,
    input  wire                  scope_open,
    input  wire                  scope_close,
    input  wire                  in_valid,
    output wire                  in_ready,
    input  wire [WORD_W-1:0]     in_a,
    input  wire [WORD_W-1:0]     in_b,
    input  wire                  in_div,
    output wire                  out_valid,
    input  wire                  out_ready,
    output wire [$clog2(REQUEST_DEPTH+1)-1:0] request_count,
    output wire                  request_active,
    output reg  [WORD_W-1:0]     result_data
);
    // Default: GF(8), represented in zero-extended 64-bit words.
    // Other field sizes require a matching primitive polynomial.
    // i_ce qualifies both interfaces; no transfer occurs while disabled.
    localparam [WORD_W-1:0] ZERO = WORD_W'(0);
    localparam [WORD_W-1:0] ONE = WORD_W'(1);
    localparam [WORD_W-1:0] FIELD_ORDER = WORD_W'(ENTRIES - 1);
    localparam [WORD_W-1:0] PH_IDLE = WORD_W'(0);
    localparam [WORD_W-1:0] PH_ARMED = WORD_W'(1);
    localparam [WORD_W-1:0] PH_STARTED = WORD_W'(2);
    localparam [WORD_W-1:0] PH_FINISHED = WORD_W'(3);
    localparam integer REQUEST_COUNT_W = $clog2(REQUEST_DEPTH+1);

    // Constant functions elaborate the two ROMs, not run-time arithmetic.
    function automatic [WORD_W-1:0] rom_antilog(input integer exponent);
        reg [WORD_W-1:0] x;
        integer k;
        begin
            x = ONE;
            for (k = 0; k < exponent; k = k + 1) begin
                if ((x & WORD_W'(ENTRIES / 2)) != ZERO)
                    x = (x << ONE) ^ PRIMITIVE_POLY;
                else
                    x = x << ONE;
            end
            rom_antilog = x;
        end
    endfunction

    function automatic [WORD_W-1:0] rom_log(input integer symbol);
        integer k;
        begin
            // The zero entry is a placeholder; zero results bypass antilog.
            rom_log = ZERO;
            for (k = 0; k < ENTRIES - 1; k = k + 1)
                if (rom_antilog(k) == WORD_W'(symbol))
                    rom_log = WORD_W'(k);
        end
    endfunction

    wire [WORD_W-1:0] log_rom [0:ENTRIES-1];
    wire [WORD_W-1:0] antilog_rom [0:ENTRIES-1];
    genvar entry;
    generate
        for (entry = 0; entry < ENTRIES; entry = entry + 1) begin : g_rom
            assign log_rom[entry] = rom_log(entry);
            assign antilog_rom[entry] = rom_antilog(entry);
        end
    endgenerate

    reg [WORD_W-1:0] phase;
    reg [WORD_W-1:0] log_a, log_b;
    reg [WORD_W-1:0] exponent_sum;
    reg [WORD_W-1:0] divide_mode, zero_result;
    reg [WORD_W-1:0] arm_seen, start_seen;
    reg [WORD_W-1:0] window, past_valid;

    wire [WORD_W-1:0] log_sum = log_a + log_b;
    wire [WORD_W-1:0] combined_exponent =
        (divide_mode == ONE)
        ? ((log_a >= log_b)
            ? (log_a - log_b)
            : (log_a + FIELD_ORDER - log_b))
        : ((log_sum >= FIELD_ORDER)
            ? (log_sum - FIELD_ORDER)
            : log_sum);

    wire request_ready;
    wire [WORD_W-1:0] request_head_a, request_head_b;
    wire request_head_div;
    wire [REQUEST_DEPTH-1:0] request_div;
    wire [REQUEST_DEPTH*WORD_W-1:0] request_words_a, request_words_b;
    wire [WORD_W-1:0] request_a [0:REQUEST_DEPTH-1];
    wire [WORD_W-1:0] request_b [0:REQUEST_DEPTH-1];
    wire legal_request = (in_a < WORD_W'(ENTRIES))
                      && (in_b < WORD_W'(ENTRIES))
                      && (!in_div || (in_b != ZERO));
    wire request_issue = i_ce && (phase == PH_IDLE)
                       && !request_active && (request_count != REQUEST_COUNT_W'(0));
    wire request_retire = out_valid && out_ready;
    assign in_ready = request_ready && legal_request;

    field_request_queue #(.WORD_W(WORD_W), .DEPTH(REQUEST_DEPTH)) requests (
        .clk(clk), .rst_n(rst_n), .ce(i_ce),
        .in_valid(in_valid && legal_request), .in_ready(request_ready),
        .in_a(in_a), .in_b(in_b), .in_div(in_div),
        .issue(request_issue), .retire(request_retire),
        .head_a(request_head_a), .head_b(request_head_b),
        .head_div(request_head_div), .entries_div(request_div),
        .count(request_count), .issued(request_active),
        .entries_a(request_words_a), .entries_b(request_words_b)
    );
    genvar request_entry;
    generate
        for (request_entry = 0; request_entry < REQUEST_DEPTH; request_entry = request_entry + 1) begin : g_requests
            assign request_a[request_entry] =
                request_words_a[request_entry*WORD_W +: WORD_W];
            assign request_b[request_entry] =
                request_words_b[request_entry*WORD_W +: WORD_W];
        end
    endgenerate

    assign out_valid = i_ce && (phase == PH_FINISHED);
    wire start_event = (phase == PH_STARTED);

    initial begin
        phase = PH_IDLE;
        log_a = ZERO;
        log_b = ZERO;
        exponent_sum = ZERO;
        divide_mode = ZERO;
        zero_result = ZERO;
        arm_seen = ZERO;
        start_seen = ZERO;
        window = ZERO;
        past_valid = ZERO;
        result_data = ZERO;
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            phase <= PH_IDLE;
            log_a <= ZERO;
            log_b <= ZERO;
            exponent_sum <= ZERO;
            divide_mode <= ZERO;
            zero_result <= ZERO;
            arm_seen <= ZERO;
            start_seen <= ZERO;
            window <= ZERO;
            past_valid <= ZERO;
            result_data <= ZERO;
        end else if (i_ce) begin
            past_valid <= ONE;
            if (scope_close)
                window <= ZERO;
            else if (scope_open)
                window <= ONE;

            case (phase)
                PH_IDLE: begin
                    if (request_issue) begin
                        // ARM: capture the operand logarithms.
                        log_a <= log_rom[request_head_a];
                        log_b <= log_rom[request_head_b];
                        divide_mode <= request_head_div ? ONE : ZERO;
                        zero_result <= ((request_head_a == ZERO)
                                     || (!request_head_div && (request_head_b == ZERO)))
                                     ? ONE : ZERO;
                        arm_seen <= ONE;
                        start_seen <= ZERO;
                        phase <= PH_ARMED;
                    end
                end
                PH_ARMED: begin
                    // START: combine logarithms modulo the field order.
                    exponent_sum <= combined_exponent;
                    start_seen <= ONE;
                    phase <= PH_STARTED;
                end
                PH_STARTED: begin
                    // FINISH: produce the antilog without waiting for ready.
                    result_data <= (zero_result == ONE)
                                 ? ZERO : antilog_rom[exponent_sum];
                    phase <= PH_FINISHED;
                end
                PH_FINISHED: begin
                    if (out_ready) begin
                        phase <= PH_IDLE;
                        arm_seen <= ZERO;
                        start_seen <= ZERO;
                    end
                end
                default: begin
                    phase <= PH_IDLE;
                    arm_seen <= ZERO;
                    start_seen <= ZERO;
                end
            endcase
        end
    end

    // Inside the latched scope: START requires ARM, and FINISH requires both.
    always @(posedge clk)
        if ((past_valid == ONE) && (window == ONE))
            assert ((!$rose(start_event) || (arm_seen == ONE))
                 && (!$rose(out_valid)
                     || ((arm_seen == ONE) && (start_seen == ONE))));

    // The reserved head remains associated with its result until retirement.
    always @(posedge clk)
        if ((past_valid == ONE) && out_valid)
            assert ((request_count != REQUEST_COUNT_W'(0))
                 && request_active
                 && ((result_data == ZERO)
                     == ((request_head_a == ZERO)
                         || (!request_head_div && (request_head_b == ZERO)))));
endmodule