module agu_writeback_trace #(
    parameter integer WORD_W = 32,
    parameter integer DEPTH = 6,
    parameter integer COUNT_W = $clog2(DEPTH+1)
) (
    input wire clk, rst_n, in_valid,
    output wire in_ready,
    input wire [WORD_W-1:0] in_base, in_addr,
    output wire out_valid,
    output wire [WORD_W-1:0] out_delta, out_addr,
    output reg [COUNT_W-1:0] count,
    output reg [WORD_W-1:0] replay_base,
    output wire [DEPTH*WORD_W-1:0] queued_deltas
);
    reg [WORD_W-1:0] deltas [0:DEPTH-1];
    reg cooldown;
    wire push = in_valid && in_ready;
    wire pop = out_valid;
    assign in_ready = count < DEPTH;
    assign out_valid = (count != 0) && !cooldown;
    assign out_delta = deltas[0];
    assign out_addr = replay_base + out_delta;
    genvar slot;
    generate for (slot = 0; slot < DEPTH; slot = slot + 1) begin : status
        assign queued_deltas[slot*WORD_W +: WORD_W] = deltas[slot];
    end endgenerate
    integer k;
    initial begin
        count = 0;
        replay_base = {WORD_W{1'b0}};
        cooldown = 1'b0;
        for (k = 0; k < DEPTH; k = k + 1)
            deltas[k] = {WORD_W{1'b0}};
    end
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            count <= 0;
            replay_base <= {WORD_W{1'b0}};
            cooldown <= 1'b0;
            for (k = 0; k < DEPTH; k = k + 1)
                deltas[k] <= {WORD_W{1'b0}};
        end else begin
            // The trace link requires a quiet clock between reports.
            cooldown <= pop;
            case ({push, pop})
                2'b10: count <= count + 1'b1;
                2'b01: count <= count - 1'b1;
            endcase
            if (pop) begin
                replay_base <= out_addr;
                for (k = 0; k < DEPTH-1; k = k + 1)
                    deltas[k] <= deltas[k+1];
            end
            if (push)
                deltas[count - pop] <= in_addr - in_base;
        end
    end
endmodule

module scoped_preindexed_agu #(
    parameter integer WORD_W = 32,
    parameter integer ALIGN_LG2 = 2,
    parameter integer SCALE_W = 2,
    parameter integer TRACE_DEPTH = 6
) (
    input  wire                   clk,
    input  wire                   rst_n,
    input  wire                   i_valid,
    output wire                   o_ready,
    input  wire [WORD_W-1:0]      i_index,
    input  wire [SCALE_W-1:0]     i_scale,
    input  wire [WORD_W-1:0]      i_disp,
    input  wire                   i_writeback,
    input  wire                   i_end_scope,
    output reg                    o_valid,
    input  wire                   i_ready,
    output reg  [WORD_W-1:0]      o_addr,
    output reg                    o_fault,
    output wire                   o_trace_valid,
    output wire [WORD_W-1:0]       o_trace_addr, o_trace_delta,
    output wire [$clog2(TRACE_DEPTH+1)-1:0] o_trace_count
);
    localparam [WORD_W-1:0] ZERO_WORD = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] ALIGN_MASK =
        (WORD_W'(32'd1) << ALIGN_LG2) - WORD_W'(32'd1);

    reg [WORD_W-1:0] base_reg;
    reg [WORD_W-1:0] cached_base_lane;

    // Acceptance history for the request represented by the output slot.
    reg [WORD_W-1:0] accepted_addr;
    reg before_end;

    wire [WORD_W-1:0] scaled_index;
    wire [WORD_W-1:0] effective_addr;
    wire [WORD_W-1:0] lane_sum;
    wire accept;

    wire trace_ready;
    wire [WORD_W-1:0] trace_replay_base;
    wire [TRACE_DEPTH*WORD_W-1:0] trace_deltas;
    agu_writeback_trace #(.WORD_W(WORD_W), .DEPTH(TRACE_DEPTH)) trace_unit (
        .clk(clk), .rst_n(rst_n), .in_valid(accept && i_writeback),
        .in_ready(trace_ready), .in_base(base_reg), .in_addr(effective_addr),
        .out_valid(o_trace_valid), .out_delta(o_trace_delta), .out_addr(o_trace_addr),
        .count(o_trace_count), .replay_base(trace_replay_base),
        .queued_deltas(trace_deltas)
    );

    assign scaled_index = i_index << i_scale;
    assign effective_addr = base_reg + scaled_index + i_disp;

    // Parallel residue datapath avoids using the full address adder's result
    // for alignment detection. All address arithmetic wraps at WORD_W bits.
    assign lane_sum = cached_base_lane
                    + (scaled_index & ALIGN_MASK)
                    + (i_disp & ALIGN_MASK);

    // A full slot may be replaced only when its old response is consumed.
    assign o_ready = (!o_valid || i_ready) && (!i_writeback || trace_ready);
    assign accept = i_valid && o_ready;

    initial begin
        base_reg = ZERO_WORD;
        cached_base_lane = ZERO_WORD;
        accepted_addr = ZERO_WORD;
        before_end = 1'b1;
        o_valid = 1'b0;
        o_addr = ZERO_WORD;
        o_fault = 1'b0;
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            base_reg <= ZERO_WORD;
            cached_base_lane <= ZERO_WORD;
            accepted_addr <= ZERO_WORD;
            before_end <= 1'b1;
            o_valid <= 1'b0;
            o_addr <= ZERO_WORD;
            o_fault <= 1'b0;
        end else begin
            if (o_valid && i_ready)
                o_valid <= 1'b0;

            if (accept) begin
                o_valid <= 1'b1;
                o_addr <= effective_addr;
                o_fault <= ((lane_sum & ALIGN_MASK) != ZERO_WORD);
                accepted_addr <= effective_addr;

                // Pre-indexed writeback supports auto-increment addressing:
                // the accepted effective address becomes the next base.
                if (i_writeback) begin
                    base_reg <= effective_addr;
                    cached_base_lane <= lane_sum & ALIGN_MASK;
                end

                // The first accepted end-tagged request closes the scope.
                // Nothing re-arms it except initialization or reset.
                if (i_end_scope)
                    before_end <= 1'b0;
            end
        end
    end

    // Before the closing event, a reported alignment fault must have been
    // preceded by acceptance of an address with nonzero alignment residue.
    always @(posedge clk)
        if (before_end && o_valid && o_fault)
            assert ((accepted_addr & ALIGN_MASK) != ZERO_WORD);

    always @(posedge clk)
        if (o_trace_valid && (o_trace_count == 1))
            assert (o_trace_addr == base_reg);
endmodule
