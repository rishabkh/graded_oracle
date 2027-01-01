module row_field_product_engine #(
    parameter integer FIELD_WIDTH = 64,
    parameter integer PEER_DEPTH = 6,
    parameter [FIELD_WIDTH-1:0] POLY_FORWARD = 64'h000000000000001b,
    parameter [FIELD_WIDTH-1:0] POLY_RECIPROCAL = 64'hb000000000000001
) (
    input  wire                   clk,
    input  wire                   i_ce,
    input  wire                   window_open,
    input  wire                   window_close,

    input  wire                   cfg_valid,
    output wire                   cfg_ready,
    input  wire                   cfg_reciprocal,

    input  wire                   in_valid,
    output wire                   in_ready,
    input  wire [FIELD_WIDTH-1:0] in_left,
    input  wire [FIELD_WIDTH-1:0] in_right,
    input  wire [63:0]            in_row,

    output reg                    busy,
    output reg                    out_valid,
    input  wire                   out_ready,
    output reg  [FIELD_WIDTH-1:0] out_product,
    output reg  [63:0]            out_row,
    output reg  [63:0]            processed_bits,
    output reg  [63:0]            remaining_bits,
    input  wire                   peer_valid,
    output wire                   peer_ready,
    input  wire [FIELD_WIDTH-1:0] peer_left, peer_right,
    output reg                    peer_out_valid,
    input  wire                   peer_out_ready,
    output reg  [FIELD_WIDTH-1:0] peer_product,
    output wire [63:0]            active_work_bits
);

    localparam [63:0] FIELD_BITS = FIELD_WIDTH;

    reg [FIELD_WIDTH-1:0] lhs_shift;
    reg [FIELD_WIDTH-1:0] rhs_shift;
    reg [FIELD_WIDTH-1:0] accumulator;
    reg [FIELD_WIDTH-1:0] polynomial;

    reg [63:0] base_cursor;
    reg [63:0] cursor;
    reg [63:0] end_cursor;
    reg        scope_active;
    reg        pv;
    localparam integer CHANNELS = 2, PEER_CW = $clog2(PEER_DEPTH + 1);
    localparam integer PEER_BW = $clog2(FIELD_WIDTH + 1);
    reg [FIELD_WIDTH-1:0] peer_lq [0:PEER_DEPTH-1], peer_rq [0:PEER_DEPTH-1];
    reg [FIELD_WIDTH-1:0] peer_lhs, peer_rhs, peer_acc, peer_poly;
    reg [PEER_CW-1:0] peer_count;
    reg [PEER_BW-1:0] peer_remaining;
    reg [$clog2(CHANNELS*FIELD_WIDTH + 1)-1:0] work_debt;
    reg peer_turn;
    integer peer_idx;
    wire peer_busy = (peer_remaining != 0);
    wire peer_push = peer_valid && peer_ready;
    wire peer_start = i_ce && !peer_busy && (peer_count != 0) && (!peer_out_valid || peer_out_ready);
    wire primary_step = i_ce && busy && (cursor != end_cursor) && (!peer_busy || !peer_turn);
    wire peer_step = i_ce && peer_busy && (!busy || (cursor == end_cursor) || peer_turn);
    assign peer_ready = i_ce && (peer_count < PEER_DEPTH);
    assign active_work_bits = work_debt;

    // Default configurations represent the irreducible degree-64
    // polynomial x^64+x^4+x^3+x+1 and its reciprocal. The leading
    // coefficient is implicit. Other field widths require suitable
    // polynomial parameter overrides.
    wire [FIELD_WIDTH-1:0] accumulated_next;
    wire [FIELD_WIDTH-1:0] lhs_next;

    assign accumulated_next = (peer_step ? peer_acc : accumulator) ^
        ((peer_step ? peer_rhs[0] : rhs_shift[0]) ?
         (peer_step ? peer_lhs : lhs_shift) : {FIELD_WIDTH{1'b0}});
    assign lhs_next = ((peer_step ? peer_lhs : lhs_shift) << 64'd1) ^
        ((peer_step ? peer_lhs[FIELD_WIDTH-1] : lhs_shift[FIELD_WIDTH-1]) ?
         (peer_step ? peer_poly : polynomial) : {FIELD_WIDTH{1'b0}});

    // All channel transfers occur on enabled clock edges. Configuration
    // has priority over accepting a new row. A pending result is retained
    // until its receiver accepts it.
    assign cfg_ready = i_ce && !busy;
    assign in_ready = i_ce && !busy && !cfg_valid &&
                      (!out_valid || out_ready);

    initial begin
        lhs_shift     = {FIELD_WIDTH{1'b0}};
        rhs_shift     = {FIELD_WIDTH{1'b0}};
        accumulator   = {FIELD_WIDTH{1'b0}};
        polynomial    = POLY_FORWARD;
        base_cursor   = 64'd0;
        cursor        = 64'd0;
        end_cursor    = FIELD_BITS;
        processed_bits = 64'd0;
        remaining_bits = FIELD_BITS;
        busy          = 1'b0;
        out_valid     = 1'b0;
        out_product   = {FIELD_WIDTH{1'b0}};
        out_row       = 64'd0;
        scope_active  = 1'b0;
        pv            = 1'b0;
        peer_lhs = 0; peer_rhs = 0; peer_acc = 0; peer_poly = POLY_FORWARD;
        peer_count = 0; peer_remaining = 0; peer_turn = 0;
        peer_out_valid = 0; peer_product = 0; work_debt = 0;
        for (peer_idx = 0; peer_idx < PEER_DEPTH; peer_idx = peer_idx + 1) begin
            peer_lq[peer_idx] = 0; peer_rq[peer_idx] = 0;
        end
    end

    always @(posedge clk) begin
        if (i_ce) begin
            pv <= 1'b1;

            // These events delimit repeatable monitoring windows.
            if (window_close)
                scope_active <= 1'b0;
            else if (window_open)
                scope_active <= 1'b1;

            if (out_valid && out_ready)
                out_valid <= 1'b0;

            if (cfg_valid && cfg_ready)
                polynomial <= cfg_reciprocal ?
                              POLY_RECIPROCAL : POLY_FORWARD;

            if (in_valid && in_ready) begin
                lhs_shift      <= in_left;
                rhs_shift      <= in_right;
                accumulator    <= {FIELD_WIDTH{1'b0}};
                base_cursor    <= in_row;
                cursor         <= in_row;
                end_cursor     <= in_row + FIELD_BITS;
                processed_bits <= 64'd0;
                remaining_bits <= FIELD_BITS;
                busy           <= 1'b1;
            end else if (primary_step) begin
                // One polynomial-reduced binary-field multiply step.
                // Processing is autonomous: neither another request nor
                // receiver readiness is needed to advance this operation.
                lhs_shift      <= lhs_next;
                rhs_shift      <= rhs_shift >> 64'd1;
                accumulator    <= accumulated_next;
                cursor         <= cursor + 64'd1;
                processed_bits <= processed_bits + 64'd1;
                remaining_bits <= remaining_bits - 64'd1;

                if ((cursor + 64'd1) == end_cursor) begin
                    busy        <= 1'b0;
                    out_valid   <= 1'b1;
                    out_product <= accumulated_next;
                    out_row     <= base_cursor;
                end
            end
        end
    end
    always @(posedge clk) begin
        if (i_ce) begin
            if (primary_step || peer_step) peer_turn <= primary_step;
            work_debt <= work_debt + ((in_valid && in_ready) ? FIELD_BITS : 64'd0) +
                         (peer_start ? FIELD_BITS : 64'd0) - (primary_step || peer_step);
            peer_count <= peer_count + peer_push - peer_start;
            if (peer_out_valid && peer_out_ready) peer_out_valid <= 1'b0;
            if (peer_start) begin
                for (peer_idx = 0; peer_idx < PEER_DEPTH-1; peer_idx = peer_idx + 1) begin
                    peer_lq[peer_idx] <= peer_lq[peer_idx+1]; peer_rq[peer_idx] <= peer_rq[peer_idx+1];
                end
                peer_lhs <= peer_lq[0]; peer_rhs <= peer_rq[0];
                peer_acc <= {FIELD_WIDTH{1'b0}}; peer_poly <= polynomial;
                peer_remaining <= FIELD_WIDTH;
            end else if (peer_step) begin
                peer_lhs <= lhs_next; peer_rhs <= peer_rhs >> 64'd1;
                peer_acc <= accumulated_next; peer_remaining <= peer_remaining - 1'b1;
                if (peer_remaining == 1) begin
                    peer_out_valid <= 1'b1; peer_product <= accumulated_next;
                end
            end
            if (peer_push) begin
                peer_lq[peer_count-peer_start] <= peer_left; peer_rq[peer_count-peer_start] <= peer_right;
            end
        end
    end
    always @(posedge clk) begin
        if (primary_step || peer_step)
            assert (work_debt != 0);
    end

    // Inside each latched window, the previous cycle must report no
    // more than one field word's worth of multiplication steps.
    always @(posedge clk) begin
        if (pv && scope_active)
            assert ($past(processed_bits) <= FIELD_BITS);
    end

endmodule
