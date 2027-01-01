module row_field_product_engine #(
    parameter integer FIELD_WIDTH = 64,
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
    output reg  [63:0]            remaining_bits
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

    // Default configurations represent the irreducible degree-64
    // polynomial x^64+x^4+x^3+x+1 and its reciprocal. The leading
    // coefficient is implicit. Other field widths require suitable
    // polynomial parameter overrides.
    wire [FIELD_WIDTH-1:0] accumulated_next;
    wire [FIELD_WIDTH-1:0] lhs_next;

    assign accumulated_next = accumulator ^
        (rhs_shift[0] ? lhs_shift : {FIELD_WIDTH{1'b0}});
    assign lhs_next = (lhs_shift << 64'd1) ^
        (lhs_shift[FIELD_WIDTH-1] ? polynomial : {FIELD_WIDTH{1'b0}});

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
            end else if (busy && (cursor != end_cursor)) begin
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

    // Inside each latched window, the previous cycle must report no
    // more than one field word's worth of multiplication steps.
    always @(posedge clk) begin
        if (pv && scope_active)
            assert ($past(processed_bits) <= FIELD_BITS);
    end

endmodule
