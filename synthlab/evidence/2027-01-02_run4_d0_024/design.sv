module command_fwft_fifo #(
    parameter integer DEPTH = 8,
    parameter integer WORD_W = 64,
    parameter integer COUNT_W = 64
) (
    input  wire                 clk,
    input  wire                 i_ce,
    input  wire                 i_push,
    input  wire                 i_pop,
    input  wire                 i_program_mode,
    input  wire [WORD_W-1:0]    i_command,
    input  wire                 i_begin_window,
    input  wire                 i_end_window,
    output wire                 o_full,
    output wire                 o_empty,
    output wire [WORD_W-1:0]    o_command,
    output wire [COUNT_W-1:0]   o_level,
    output wire [COUNT_W-1:0]   o_manual_accepted,
    output wire [COUNT_W-1:0]   o_program_accepted,
    output wire [COUNT_W-1:0]   o_retired
);
    // DEPTH must be a power of two, at least two.
    // COUNT_W must accommodate the RAM address and DEPTH.
    // Conventional FIFO strobes, not a request/response protocol:
    // a push is accepted on an enabled edge when o_full is low;
    // a pop consumes the visible word on an enabled edge when o_empty is low.
    localparam integer ADDR_W = $clog2(DEPTH);
    localparam [COUNT_W-1:0] C_ZERO = {COUNT_W{1'b0}};
    localparam [COUNT_W-1:0] C_ONE = {{(COUNT_W-1){1'b0}}, 1'b1};
    localparam [COUNT_W-1:0] CAPACITY = DEPTH;

    reg [WORD_W-1:0] ram [0:DEPTH-1];
    reg [WORD_W-1:0] head_data;
    reg head_valid;
    reg scope_active;

    // Sequence counters also supply the circular RAM addresses.
    reg [COUNT_W-1:0] tail_seq;
    reg [COUNT_W-1:0] fetch_seq;
    reg [COUNT_W-1:0] ram_count;

    // Modulo-2**COUNT_W command profiling counters.
    reg [COUNT_W-1:0] manual_total;
    reg [COUNT_W-1:0] program_total;
    reg [COUNT_W-1:0] retired_total;

    wire [COUNT_W-1:0] occupancy;
    wire do_push;
    wire do_pop;
    wire refill;

    assign occupancy = ram_count + (head_valid ? C_ONE : C_ZERO);
    // Admission conservatively limits RAM plus prefetched head to DEPTH.
    assign o_full = !i_ce || (occupancy >= CAPACITY);
    assign o_empty = !head_valid;
    assign o_command = head_data;
    assign o_level = occupancy;
    assign o_manual_accepted = manual_total;
    assign o_program_accepted = program_total;
    assign o_retired = retired_total;

    assign do_push = i_ce && i_push && !o_full;
    assign do_pop = i_ce && i_pop && head_valid;
    // Prefetch proceeds without another push or a receiver pop.
    assign refill = i_ce && (ram_count != C_ZERO)
                         && (!head_valid || do_pop);

    integer init_index;
    initial begin
        head_data = {WORD_W{1'b0}};
        head_valid = 1'b0;
        scope_active = 1'b0;
        tail_seq = C_ZERO;
        fetch_seq = C_ZERO;
        ram_count = C_ZERO;
        manual_total = C_ZERO;
        program_total = C_ZERO;
        retired_total = C_ZERO;
        for (init_index = 32'd0; init_index < DEPTH;
             init_index = init_index + 32'd1)
            ram[init_index] = {WORD_W{1'b0}};
    end

    always @(posedge clk) begin
        if (i_ce) begin
            if (i_end_window)
                scope_active <= 1'b0;
            else if (i_begin_window)
                scope_active <= 1'b1;

            if (do_push) begin
                ram[tail_seq[ADDR_W-1:0]] <= i_command;
                tail_seq <= tail_seq + C_ONE;
                if (i_program_mode)
                    program_total <= program_total + C_ONE;
                else
                    manual_total <= manual_total + C_ONE;
            end

            if (refill) begin
                head_data <= ram[fetch_seq[ADDR_W-1:0]];
                head_valid <= 1'b1;
                fetch_seq <= fetch_seq + C_ONE;
            end else if (do_pop) begin
                head_valid <= 1'b0;
            end

            if (do_pop)
                retired_total <= retired_total + C_ONE;

            case ({do_push, refill})
                2'b10: ram_count <= ram_count + C_ONE;
                2'b01: ram_count <= ram_count - C_ONE;
                default: begin end
            endcase
        end
    end

    // Universality between the latched begin/end events:
    // empty and full boundaries must agree with the source accounting.
    always @(posedge clk) begin
        if (scope_active) begin
            assert ((occupancy != C_ZERO) ||
                    ((manual_total + program_total) == retired_total));
            assert ((occupancy != CAPACITY) ||
                    ((manual_total + program_total) ==
                     (retired_total + CAPACITY)));
        end
    end
endmodule