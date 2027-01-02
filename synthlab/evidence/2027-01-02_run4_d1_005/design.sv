module feature_bank_accounting #(
    parameter logic [31:0] BANKS = 32'd8,
    parameter logic [31:0] WORD_BITS = 32'd32
) (
    input logic clk,
    input logic start,
    input logic [$clog2(BANKS)-1:0] start_bank,
    input logic [$clog2(BANKS)-1:0] query_bank,
    input logic [WORD_BITS-1:0] debit_word,
    input logic [WORD_BITS-1:0] credit_word,
    input logic finish,
    output wire ready,
    output wire prepared,
    output wire [WORD_BITS-1:0] query_total,
    output logic [WORD_BITS-1:0] snapshot,
    output logic [1:0] phase,
    output logic [$clog2(BANKS)-1:0] selected_bank
);
    localparam logic [1:0] EMPTY = 2'd0,
                           DEBIT = 2'd1,
                           RESERVED = 2'd2;
    logic [WORD_BITS-1:0] totals [0:BANKS-1];

    assign ready = (phase == EMPTY);
    assign prepared = (phase == RESERVED);
    assign query_total = totals[query_bank];

    integer init_bank;
    initial begin
        phase = EMPTY;
        selected_bank = 0;
        snapshot = {WORD_BITS{1'b0}};
        for (init_bank = 0; init_bank < BANKS;
             init_bank = init_bank + 1)
            totals[init_bank] = {WORD_BITS{1'b0}};
    end

    // Reserve the old contribution before publishing a completion.
    // The replacement contribution is credited only on acceptance.
    always @(posedge clk) begin
        case (phase)
            EMPTY: begin
                if (start && ready) begin
                    selected_bank <= start_bank;
                    snapshot <= totals[start_bank];
                    phase <= DEBIT;
                end
            end
            DEBIT: begin
                totals[selected_bank] <= totals[selected_bank] - debit_word;
                phase <= RESERVED;
            end
            RESERVED: begin
                if (finish) begin
                    totals[selected_bank] <= totals[selected_bank] + credit_word;
                    phase <= EMPTY;
                end
            end
            default: begin
            end
        endcase
    end
endmodule

module feature_bit_alias_ram #(
    parameter logic [31:0] ENTRIES = 32'd48,
    parameter logic [31:0] WORD_BITS = 32'd32,
    parameter logic [31:0] ACCOUNT_BANKS = 32'd8
) (
    input  logic clk,
    input  logic in_valid,
    output wire  in_ready,
    input  logic in_alias,
    input  logic in_write,
    input  logic [31:0] in_addr,
    input  logic [WORD_BITS-1:0] in_wdata,
    input  logic in_last,
    output wire out_valid,
    input  logic out_ready,
    output wire [WORD_BITS-1:0] out_before,
    output wire [WORD_BITS-1:0] out_after,
    output wire [1:0] account_phase,
    output wire [$clog2(ACCOUNT_BANKS)-1:0] account_index,
    output wire [WORD_BITS-1:0] account_snapshot,
    output wire [WORD_BITS-1:0] account_value
);
    typedef enum logic [1:0] {
        IDLE     = 2'b00,
        PENDING  = 2'b01,
        OBSERVED = 2'b10
    } state_t;

    localparam logic [WORD_BITS-1:0] ZERO_WORD = {WORD_BITS{1'b0}};
    localparam logic [WORD_BITS-1:0] ONE_WORD =
        {{(WORD_BITS-32'd1){1'b0}}, 1'b1};

    state_t state;
    logic [WORD_BITS-1:0] words [0:ENTRIES-1];
    logic [31:0] active_word;
    logic [WORD_BITS-1:0] base_word;
    logic [WORD_BITS-1:0] rmw_word;
    logic [WORD_BITS-1:0] shadow_result;
    logic cmd_write;
    logic cmd_alias;
    logic [WORD_BITS-1:0] cmd_mask;
    logic [WORD_BITS-1:0] cmd_data;
    logic before_frame_end;

    // Word-region addresses select words directly. Alias-region addresses
    // select a word and a bit within that word.
    wire [31:0] request_word =
        in_alias ? (in_addr / WORD_BITS) : in_addr;
    wire [31:0] request_bit = in_addr % WORD_BITS;
    wire [WORD_BITS-1:0] request_mask = ONE_WORD << request_bit;
    wire request_address_ok = request_word < ENTRIES;
    wire [WORD_BITS-1:0] request_old =
        request_address_ok ? words[request_word] : ZERO_WORD;

    localparam ACCOUNT_INDEX_BITS = $clog2(ACCOUNT_BANKS);
    wire account_idle;
    wire account_prepared;
    wire account_start = in_valid && in_ready;
    wire account_finish = out_valid && out_ready;
    wire [ACCOUNT_INDEX_BITS-1:0] account_issue_bank =
        request_word % ACCOUNT_BANKS;
    wire [ACCOUNT_INDEX_BITS-1:0] account_query_bank =
        active_word % ACCOUNT_BANKS;

    feature_bank_accounting #(
        .BANKS(ACCOUNT_BANKS),
        .WORD_BITS(WORD_BITS)
    ) accounting (
        .clk(clk),
        .start(account_start),
        .start_bank(account_issue_bank),
        .query_bank(account_query_bank),
        .debit_word(base_word),
        .credit_word(rmw_word),
        .finish(account_finish),
        .ready(account_idle),
        .prepared(account_prepared),
        .query_total(account_value),
        .snapshot(account_snapshot),
        .phase(account_phase),
        .selected_bank(account_index)
    );

    function automatic [WORD_BITS-1:0] update_word(
        input logic [WORD_BITS-1:0] old_word,
        input logic write_enable,
        input logic alias_access,
        input logic [WORD_BITS-1:0] mask,
        input logic [WORD_BITS-1:0] write_data
    );
        begin
            if (!write_enable)
                update_word = old_word;
            else if (!alias_access)
                update_word = write_data;
            else
                update_word = (old_word & ~mask)
                            | (mask & {WORD_BITS{write_data[0]}});
        end
    endfunction

    assign in_ready = ((state == IDLE) || (state == OBSERVED))
                   && request_address_ok && account_idle;
    assign out_valid = (state == PENDING) && account_prepared;
    assign out_before = base_word;
    assign out_after = rmw_word;

    integer init_index;
    initial begin
        state = IDLE;
        active_word = 32'd0;
        base_word = ZERO_WORD;
        rmw_word = ZERO_WORD;
        shadow_result = ZERO_WORD;
        cmd_write = 1'b0;
        cmd_alias = 1'b0;
        cmd_mask = ZERO_WORD;
        cmd_data = ZERO_WORD;
        before_frame_end = 1'b1;
        for (init_index = 32'd0; init_index < ENTRIES;
             init_index = init_index + 32'd1)
            words[init_index] = ZERO_WORD;
    end

    // Command and RAM state change only on their own handshakes;
    // bank accounting prepares the response independently of ready.
    always @(posedge clk) begin
        case (state)
            IDLE, OBSERVED: begin
                if (in_valid && in_ready) begin
                    active_word <= request_word;
                    base_word <= request_old;
                    cmd_write <= in_write;
                    cmd_alias <= in_alias;
                    cmd_mask <= request_mask;
                    cmd_data <= in_wdata;

                    // RMW staging: word access replaces the word; alias
                    // access overrides exactly the addressed bit.
                    rmw_word <= request_old;
                    if (in_write) begin
                        if (in_alias)
                            rmw_word[request_bit] <= in_wdata[0];
                        else
                            rmw_word <= in_wdata;
                    end

                    // Record the result prescribed by this earlier accepted
                    // command for the later committed-word observation.
                    shadow_result <= update_word(
                        request_old, in_write, in_alias,
                        request_mask, in_wdata
                    );
                    if (in_last)
                        before_frame_end <= 1'b0;
                    state <= PENDING;
                end
            end

            PENDING: begin
                // A prepared response is valid independently of ready.
                // Serialization keeps the old RAM word intact until commit.
                if (out_valid && out_ready) begin
                    words[active_word] <= rmw_word;
                    state <= OBSERVED;
                end
            end

            default: begin
            end
        endcase
    end

    // Before the first accepted frame-end marker, an observed completion
    // Completed bank accounting must include the prescribed replacement.
    always @(*) begin
        assert ((state != OBSERVED) ||
                (account_value == account_snapshot - base_word + shadow_result));
    end

    // must contain the result prescribed by the earlier accepted command.
    assert property ((!before_frame_end) || (state != OBSERVED)
                     || (words[active_word] == shadow_result));
endmodule
