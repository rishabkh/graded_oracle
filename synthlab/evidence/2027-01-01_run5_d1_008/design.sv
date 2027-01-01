module completion_prefetch_fifo #(
    parameter integer WORD_W = 8,
    parameter integer ENTRIES = 5,
    parameter integer TICKET_W = 5,
    parameter integer PTR_W = (ENTRIES > 1) ? $clog2(ENTRIES) : 1,
    parameter integer COUNT_W = $clog2(ENTRIES + 1)
) (
    input  wire                         clk,
    input  wire                         i_valid,
    output wire                         o_ready,
    input  wire [WORD_W-1:0]              i_x,
    input  wire [WORD_W-1:0]              i_z,
    input  wire [TICKET_W-1:0]            i_ticket,
    output wire                         o_valid,
    input  wire                         i_ready,
    output reg  [WORD_W-1:0]              o_x,
    output reg  [WORD_W-1:0]              o_z,
    output reg  [TICKET_W-1:0]            o_ticket,
    output reg  [COUNT_W-1:0]             o_queued,
    output wire [COUNT_W-1:0]             o_free,
    output reg  [PTR_W-1:0]               o_read_ptr,
    output reg  [PTR_W-1:0]               o_write_ptr,
    output wire [ENTRIES*TICKET_W-1:0]    o_tickets
);
    localparam [WORD_W-1:0] WORD_ZERO = WORD_W'(0);
    localparam [TICKET_W-1:0] TICKET_ZERO = TICKET_W'(0);
    localparam [PTR_W-1:0] PTR_ZERO = PTR_W'(0);
    localparam [PTR_W-1:0] PTR_ONE = PTR_W'(1);
    localparam [PTR_W-1:0] LAST_ENTRY = PTR_W'(ENTRIES - 1);
    localparam [COUNT_W-1:0] COUNT_ZERO = COUNT_W'(0);
    localparam [COUNT_W-1:0] COUNT_ONE = COUNT_W'(1);
    localparam [COUNT_W-1:0] CAPACITY = COUNT_W'(ENTRIES);

    reg [WORD_W-1:0] saved_x [0:ENTRIES-1];
    reg [WORD_W-1:0] saved_z [0:ENTRIES-1];
    reg [TICKET_W-1:0] saved_ticket [0:ENTRIES-1];

    reg [PTR_W-1:0] read_next;
    reg [PTR_W-1:0] write_next;
    reg [COUNT_W-1:0] queued_next;
    wire push;
    wire pop;

    function automatic [PTR_W-1:0] advance(
        input [PTR_W-1:0] address
    );
        begin
            if (address == LAST_ENTRY)
                advance = PTR_ZERO;
            else
                advance = address + PTR_ONE;
        end
    endfunction

    assign o_valid = (o_queued != COUNT_ZERO);
    assign pop = o_valid && i_ready;
    assign o_ready = (o_queued < CAPACITY) || pop;
    assign push = i_valid && o_ready;
    assign o_free = CAPACITY - o_queued;

    // Invalid buses do not expose coordinates left in unused storage.
    always @(*) begin
        o_x = WORD_ZERO;
        o_z = WORD_ZERO;
        o_ticket = TICKET_ZERO;
        if (o_valid) begin
            o_x = saved_x[o_read_ptr];
            o_z = saved_z[o_read_ptr];
            o_ticket = saved_ticket[o_read_ptr];
        end
    end

    genvar g;
    generate
        for (g = 0; g < ENTRIES; g = g + 1) begin : tickets
            assign o_tickets[g*TICKET_W +: TICKET_W] =
                saved_ticket[g];
        end
    endgenerate

    initial begin
        o_read_ptr = PTR_ZERO;
        o_write_ptr = PTR_ZERO;
        o_queued = COUNT_ZERO;
        for (integer n = 0; n < ENTRIES; n = n + 1) begin
            saved_x[n] = WORD_ZERO;
            saved_z[n] = WORD_ZERO;
            saved_ticket[n] = TICKET_ZERO;
        end
    end

    always @(*) begin
        read_next = o_read_ptr;
        write_next = o_write_ptr;
        queued_next = o_queued;

        if (push)
            write_next = advance(o_write_ptr);
        if (pop)
            read_next = advance(o_read_ptr);

        case ({push, pop})
            2'b10: queued_next = o_queued + COUNT_ONE;
            2'b01: queued_next = o_queued - COUNT_ONE;
            default: begin end
        endcase
    end

    always @(posedge clk) begin
        o_read_ptr <= read_next;
        o_write_ptr <= write_next;
        o_queued <= queued_next;

        for (integer n = 0; n < ENTRIES; n = n + 1) begin
            if (pop && (o_read_ptr == PTR_W'(n))) begin
                saved_x[n] <= WORD_ZERO;
                saved_z[n] <= WORD_ZERO;
                saved_ticket[n] <= TICKET_ZERO;
            end
            // A full FIFO can replace the consumed entry on this edge.
            if (push && (o_write_ptr == PTR_W'(n))) begin
                saved_x[n] <= i_x;
                saved_z[n] <= i_z;
                saved_ticket[n] <= i_ticket;
            end
        end
    end
endmodule

module binary_ladder_queue #(
    parameter integer WORD_W = 8,
    parameter integer DEPTH = 32,
    parameter [WORD_W-1:0] REDUCTION = 8'h1b,
    parameter integer PREFETCH_DEPTH = 5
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
    output wire [WORD_W-1:0]     o_z,
    output wire [(DEPTH > 1 ? $clog2(DEPTH) : 1)-1:0] o_ticket,
    output wire [$clog2(PREFETCH_DEPTH+1)-1:0] o_staged_results,
    output wire [$clog2(PREFETCH_DEPTH+1)-1:0] o_prefetch_free,
    output wire [WORD_W-1:0]     o_pending_results,
    output wire [WORD_W-1:0]     o_unstaged_results
);
    localparam [WORD_W-1:0] ZERO = WORD_W'(0);
    localparam [WORD_W-1:0] ONE = WORD_W'(1);
    localparam [WORD_W-1:0] WORD_BITS = WORD_W'(WORD_W);
    localparam [WORD_W-1:0] DEPTH_WORD = WORD_W'(DEPTH);
    localparam [WORD_W-1:0] LAST_SLOT = WORD_W'(DEPTH - 1);
    localparam integer TICKET_W = (DEPTH > 1) ? $clog2(DEPTH) : 1;
    localparam integer PREFETCH_PTR_W = (PREFETCH_DEPTH > 1)
        ? $clog2(PREFETCH_DEPTH) : 1;
    localparam integer PREFETCH_COUNT_W = $clog2(PREFETCH_DEPTH + 1);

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

    wire [PREFETCH_PTR_W-1:0] prefetch_read_ptr;
    wire [PREFETCH_PTR_W-1:0] prefetch_write_ptr;
    wire [PREFETCH_COUNT_W-1:0] prefetch_used;
    wire [PREFETCH_DEPTH*TICKET_W-1:0] prefetch_tickets;
    wire prefetch_valid;
    wire prefetch_ready;
    wire [WORD_W-1:0] staged_word;
    wire [WORD_W:0] prefetch_sum;
    wire [WORD_W-1:0] prefetch_slot;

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
    assign staged_word = WORD_W'(prefetch_used);
    assign prefetch_valid = (fill > staged_word);
    assign prefetch_sum = {1'b0, rd_ptr} + {1'b0, staged_word};
    assign prefetch_slot =
        (prefetch_sum >= (WORD_W+1)'(DEPTH))
        ? WORD_W'(prefetch_sum - (WORD_W+1)'(DEPTH))
        : WORD_W'(prefetch_sum);

    assign o_staged_results = prefetch_used;
    assign o_pending_results = fill;
    assign o_unstaged_results = fill - staged_word;

    // Reservations remain live until delivery, not merely until staging.
    // Thus a prefetched coordinate cannot be overwritten in the result ring.
    completion_prefetch_fifo #(
        .WORD_W(WORD_W),
        .ENTRIES(PREFETCH_DEPTH),
        .TICKET_W(TICKET_W),
        .PTR_W(PREFETCH_PTR_W),
        .COUNT_W(PREFETCH_COUNT_W)
    ) completion_buffer (
        .clk(clk),
        .i_valid(prefetch_valid),
        .o_ready(prefetch_ready),
        .i_x(result_x[prefetch_slot]),
        .i_z(result_z[prefetch_slot]),
        .i_ticket(TICKET_W'(prefetch_slot)),
        .o_valid(o_valid),
        .i_ready(i_ready),
        .o_x(o_x),
        .o_z(o_z),
        .o_ticket(o_ticket),
        .o_queued(prefetch_used),
        .o_free(o_prefetch_free),
        .o_read_ptr(prefetch_read_ptr),
        .o_write_ptr(prefetch_write_ptr),
        .o_tickets(prefetch_tickets)
    );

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

    // Arithmetic pauses with i_run=0; completed results may still prefetch.
    // Prefetch backpressure holds only the result-to-staging transfer.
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

    // The externally visible ticket identifies the oldest unretired result.
    always @(*) begin
        if (o_valid)
            assert (WORD_W'(o_ticket) == rd_ptr);
    end
endmodule
