module binary_ladder_queue #(
    parameter integer WORD_W = 8,
    parameter integer DEPTH = 32,
    parameter [WORD_W-1:0] REDUCTION = 8'h1b
) (
    input  wire                  clk,
    input  wire                  i_run,
    input  wire                  i_valid,
    output wire                  o_ready,
    input  wire [WORD_W-1:0]     i_scalar,
    input  wire [WORD_W-1:0]     i_u,
    input  wire                  i_fence,
    output wire                  o_valid,
    input  wire                  i_ready,
    output wire [WORD_W-1:0]     o_x,
    output wire [WORD_W-1:0]     o_z
);
    localparam [WORD_W-1:0] ZERO = WORD_W'(0);
    localparam [WORD_W-1:0] ONE = WORD_W'(1);
    localparam [WORD_W-1:0] WORD_BITS = WORD_W'(WORD_W);
    localparam [WORD_W-1:0] DEPTH_WORD = WORD_W'(DEPTH);
    localparam [WORD_W-1:0] LAST_SLOT = WORD_W'(DEPTH - 1);

    // Default arithmetic is GF(2^8), reduced by t^8+t^4+t^3+t+1.
    // The x-only Montgomery ladder uses the binary curve
    // y^2 + x*y = x^3 + x^2 + 1. Results are projective (X:Z).
    // DEPTH must fit in the WORD_W-bit occupancy counter.
    function automatic [WORD_W-1:0] xtime(
        input [WORD_W-1:0] a
    );
        begin
            xtime = (a << 1'b1)
                  ^ (a[WORD_W-1] ? REDUCTION : ZERO);
        end
    endfunction

    function automatic [WORD_W-1:0] field_mul(
        input [WORD_W-1:0] a,
        input [WORD_W-1:0] b
    );
        reg [WORD_W-1:0] product;
        reg [WORD_W-1:0] shifted;
        begin
            product = ZERO;
            shifted = a;
            for (integer k = 0; k < WORD_W; k = k + 1) begin
                if (b[k])
                    product = product ^ shifted;
                shifted = xtime(shifted);
            end
            field_mul = product;
        end
    endfunction

    // Squaring is a linear XOR map, not another variable-word multiply.
    function automatic [WORD_W-1:0] field_square(
        input [WORD_W-1:0] a
    );
        reg [WORD_W-1:0] result;
        reg [WORD_W-1:0] basis;
        begin
            result = ZERO;
            basis = ONE;
            for (integer k = 0; k < WORD_W; k = k + 1) begin
                if (a[k])
                    result = result ^ basis;
                basis = xtime(xtime(basis));
            end
            field_square = result;
        end
    endfunction

    reg busy;
    reg before_first_fence;
    reg [WORD_W-1:0] scalar;
    reg [WORD_W-1:0] remaining;
    reg [WORD_W-1:0] base_u;

    // The two ladder point registers.
    reg [WORD_W-1:0] x0, z0;
    reg [WORD_W-1:0] x1, z1;

    // Registered squares shorten the next ladder step's arithmetic path.
    reg [WORD_W-1:0] c_x0_sq, c_z0_sq;
    reg [WORD_W-1:0] c_x1_sq, c_z1_sq;

    // An uncached next-state checker reconstructs the arithmetic operands
    // directly from the current point registers on every enabled step.
    reg [WORD_W-1:0] check_x0, check_z0;
    reg [WORD_W-1:0] check_x1, check_z1;

    reg [WORD_W-1:0] result_x [0:DEPTH-1];
    reg [WORD_W-1:0] result_z [0:DEPTH-1];
    reg [WORD_W-1:0] rd_ptr, wr_ptr;
    reg [WORD_W-1:0] fill;

    wire [WORD_W-1:0] direct_x0_sq = field_square(x0);
    wire [WORD_W-1:0] direct_z0_sq = field_square(z0);
    wire [WORD_W-1:0] direct_x1_sq = field_square(x1);
    wire [WORD_W-1:0] direct_z1_sq = field_square(z1);

    wire bit_value = scalar[WORD_W-1];
    wire [WORD_W-1:0] selected_x_sq = bit_value ? c_x1_sq : c_x0_sq;
    wire [WORD_W-1:0] selected_z_sq = bit_value ? c_z1_sq : c_z0_sq;
    wire [WORD_W-1:0] direct_selected_x_sq =
        bit_value ? direct_x1_sq : direct_x0_sq;
    wire [WORD_W-1:0] direct_selected_z_sq =
        bit_value ? direct_z1_sq : direct_z0_sq;

    // Differential addition, with the original input point as difference.
    // (X0*Z1 + X1*Z0)^2 is evaluated using the registered squares.
    wire [WORD_W-1:0] cross_product =
        field_mul(field_mul(x0, z1), field_mul(x1, z0));
    wire [WORD_W-1:0] add_z =
        field_mul(c_x0_sq, c_z1_sq) ^ field_mul(c_x1_sq, c_z0_sq);
    wire [WORD_W-1:0] add_x =
        field_mul(base_u, add_z) ^ cross_product;
    wire [WORD_W-1:0] direct_add_z =
        field_mul(direct_x0_sq, direct_z1_sq)
        ^ field_mul(direct_x1_sq, direct_z0_sq);
    wire [WORD_W-1:0] direct_add_x =
        field_mul(base_u, direct_add_z) ^ cross_product;

    // Doubling for curve coefficient b=1:
    // X' = X^4 + Z^4, Z' = X^2*Z^2.
    wire [WORD_W-1:0] double_x =
        field_square(selected_x_sq) ^ field_square(selected_z_sq);
    wire [WORD_W-1:0] double_z =
        field_mul(selected_x_sq, selected_z_sq);
    wire [WORD_W-1:0] direct_double_x =
        field_square(direct_selected_x_sq)
        ^ field_square(direct_selected_z_sq);
    wire [WORD_W-1:0] direct_double_z =
        field_mul(direct_selected_x_sq, direct_selected_z_sq);

    // Every scalar bit performs one differential add and one double.
    wire [WORD_W-1:0] next_x0 = bit_value ? add_x : double_x;
    wire [WORD_W-1:0] next_z0 = bit_value ? add_z : double_z;
    wire [WORD_W-1:0] next_x1 = bit_value ? double_x : add_x;
    wire [WORD_W-1:0] next_z1 = bit_value ? double_z : add_z;
    wire [WORD_W-1:0] checked_next_x0 =
        bit_value ? direct_add_x : direct_double_x;
    wire [WORD_W-1:0] checked_next_z0 =
        bit_value ? direct_add_z : direct_double_z;
    wire [WORD_W-1:0] checked_next_x1 =
        bit_value ? direct_double_x : direct_add_x;
    wire [WORD_W-1:0] checked_next_z1 =
        bit_value ? direct_double_z : direct_add_z;

    // Reserve one result slot before accepting a scalar operation.
    assign o_ready = i_run && !busy && (fill < DEPTH_WORD);
    assign o_valid = (fill != ZERO);
    assign o_x = result_x[rd_ptr];
    assign o_z = result_z[rd_ptr];

    wire accept = i_valid && o_ready;
    wire pop = o_valid && i_ready;
    wire finish = i_run && busy && (remaining == ONE);

    // This extra bit belongs to a pointer/count sum, not a data word.
    wire [WORD_W:0] pointer_sum = {1'b0, rd_ptr} + {1'b0, fill};
    wire [WORD_W-1:0] tail_from_head =
        (pointer_sum >= (WORD_W+1)'(DEPTH))
        ? WORD_W'(pointer_sum - (WORD_W+1)'(DEPTH))
        : WORD_W'(pointer_sum);

    initial begin
        busy = 1'b0;
        before_first_fence = 1'b1;
        scalar = ZERO;
        remaining = ZERO;
        base_u = ONE;
        x0 = ONE;
        z0 = ZERO;
        x1 = ONE;
        z1 = ONE;
        c_x0_sq = ONE;
        c_z0_sq = ZERO;
        c_x1_sq = ONE;
        c_z1_sq = ONE;
        check_x0 = ONE;
        check_z0 = ZERO;
        check_x1 = ONE;
        check_z1 = ONE;
        rd_ptr = ZERO;
        wr_ptr = ZERO;
        fill = ZERO;
        for (integer n = 0; n < DEPTH; n = n + 1) begin
            result_x[n] = ZERO;
            result_z[n] = ZERO;
        end
    end

    // Complete idle condition: i_run=0, i_valid=0, i_ready=0.
    // Output transfers remain ordinary valid/ready transfers even when the
    // arithmetic engine is paused. A stalled output keeps its data and valid.
    always @(posedge clk) begin
        if (pop) begin
            if (rd_ptr == LAST_SLOT)
                rd_ptr <= ZERO;
            else
                rd_ptr <= rd_ptr + ONE;
        end

        if (finish) begin
            result_x[wr_ptr] <= next_x0;
            result_z[wr_ptr] <= next_z0;
            if (wr_ptr == LAST_SLOT)
                wr_ptr <= ZERO;
            else
                wr_ptr <= wr_ptr + ONE;
        end

        case ({finish, pop})
            2'b10: fill <= fill + ONE;
            2'b01: fill <= fill - ONE;
            default: begin end
        endcase

        if (accept) begin
            busy <= 1'b1;
            scalar <= i_scalar;
            remaining <= WORD_BITS;
            base_u <= i_u;
            x0 <= ONE;
            z0 <= ZERO;
            x1 <= i_u;
            z1 <= ONE;
            c_x0_sq <= ONE;
            c_z0_sq <= ZERO;
            c_x1_sq <= field_square(i_u);
            c_z1_sq <= ONE;
            check_x0 <= ONE;
            check_z0 <= ZERO;
            check_x1 <= i_u;
            check_z1 <= ONE;

            // R-event: the first accepted fence-tagged scalar request.
            // It is still processed normally; only the checking scope ends.
            if (i_fence)
                before_first_fence <= 1'b0;
        end else if (i_run && busy) begin
            x0 <= next_x0;
            z0 <= next_z0;
            x1 <= next_x1;
            z1 <= next_z1;
            c_x0_sq <= field_square(next_x0);
            c_z0_sq <= field_square(next_z0);
            c_x1_sq <= field_square(next_x1);
            c_z1_sq <= field_square(next_z1);
            check_x0 <= checked_next_x0;
            check_z0 <= checked_next_z0;
            check_x1 <= checked_next_x1;
            check_z1 <= checked_next_z1;
            scalar <= scalar << 1'b1;
            remaining <= remaining - ONE;
            if (remaining == ONE)
                busy <= 1'b0;
        end
    end

    // Before the first fence, cached and independently reconstructed ladder
    // arithmetic must agree in every state, including idle states.
    always @(*) begin
        if (before_first_fence)
            assert ((x0 == check_x0) && (z0 == check_z0)
                 && (x1 == check_x1) && (z1 == check_z1));
    end
endmodule
