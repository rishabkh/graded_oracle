module scoped_region_router #(
    parameter integer WORD_W = 32,
    parameter integer REGIONS = 3
) (
    input  wire                  clk,
    input  wire                  i_valid,
    output wire                  o_ready,
    input  wire                  i_program,
    input  wire [WORD_W-1:0]     i_addr,
    input  wire [WORD_W-1:0]     i_cfg_index,
    input  wire [WORD_W-1:0]     i_cfg_base,
    input  wire [WORD_W-1:0]     i_cfg_limit,
    input  wire                  i_begin_window,
    input  wire                  i_end_window,
    output reg                   o_valid,
    input  wire                  i_ready,
    output reg                   o_is_program,
    output reg  [WORD_W-1:0]     o_addr,
    output reg  [WORD_W-1:0]     o_target,
    output reg                   o_fault
);
    localparam [WORD_W-1:0] NO_TARGET = {WORD_W{1'b1}};
    localparam [WORD_W-1:0] REGION_COUNT = WORD_W'(REGIONS);
    localparam [WORD_W-1:0] DEFAULT_STRIDE = WORD_W'(32'h00001000);
    localparam [WORD_W-1:0] DEFAULT_SPAN = WORD_W'(32'h00000fff);

    // Inclusive programmed descriptors and their cached comparison spans.
    reg [WORD_W-1:0] region_base  [0:REGIONS-1];
    reg [WORD_W-1:0] region_limit [0:REGIONS-1];
    reg [WORD_W-1:0] region_span  [0:REGIONS-1];

    reg window_active;
    reg [REGIONS-1:0] accepted_hits;

    reg [REGIONS-1:0] decode_hits;
    reg [REGIONS-1:0] canonical_hits;
    reg [WORD_W-1:0] decoded_target;
    reg [WORD_W-1:0] shadow_target;

    wire config_legal;
    assign config_legal = (i_cfg_index < REGION_COUNT)
                       && (i_cfg_base <= i_cfg_limit);

    // One response slot, with simultaneous consumption and replacement.
    // Illegal programming commands are refused, rather than discarded.
    assign o_ready = (!o_valid || i_ready)
                  && (!i_program || config_legal);

    initial begin
        for (integer n = 0; n < REGIONS; n = n + 1) begin
            region_base[n] = WORD_W'(n) * DEFAULT_STRIDE;
            region_limit[n] = WORD_W'(n) * DEFAULT_STRIDE + DEFAULT_SPAN;
            region_span[n] = DEFAULT_SPAN;
        end
        window_active = 1'b0;
        accepted_hits = {REGIONS{1'b0}};
        o_valid = 1'b0;
        o_is_program = 1'b0;
        o_addr = {WORD_W{1'b0}};
        o_target = NO_TARGET;
        o_fault = 1'b0;
    end

    always @(*) begin
        decode_hits = {REGIONS{1'b0}};
        canonical_hits = {REGIONS{1'b0}};
        decoded_target = NO_TARGET;

        for (integer n = 0; n < REGIONS; n = n + 1) begin
            // Routing datapath: subtract the programmed base and use its cache.
            decode_hits[n] = (i_addr >= region_base[n])
                          && ((i_addr - region_base[n]) <= region_span[n]);
            // Acceptance history records the original descriptor comparison.
            canonical_hits[n] = (i_addr >= region_base[n])
                             && (i_addr <= region_limit[n]);
        end

        // Overlapping regions select the lowest-numbered slave.
        for (integer n = REGIONS - 1; n >= 0; n = n - 1)
            if (decode_hits[n])
                decoded_target = WORD_W'(n);
    end

    always @(*) begin
        shadow_target = NO_TARGET;
        for (integer n = REGIONS - 1; n >= 0; n = n - 1)
            if (accepted_hits[n])
                shadow_target = WORD_W'(n);
    end

    // With i_valid and i_ready both low, every state register holds.
    // Every accepted command immediately creates a registered response;
    // programming commands receive acknowledgments through the same slot.
    always @(posedge clk) begin
        if (o_valid && i_ready)
            o_valid <= 1'b0;

        if (i_valid && o_ready) begin
            o_valid <= 1'b1;
            o_is_program <= i_program;
            o_addr <= i_addr;

            if (i_program) begin
                region_base[i_cfg_index] <= i_cfg_base;
                region_limit[i_cfg_index] <= i_cfg_limit;
                region_span[i_cfg_index] <= i_cfg_limit - i_cfg_base;
                o_target <= NO_TARGET;
                o_fault <= 1'b0;
            end else begin
                o_target <= decoded_target;
                o_fault <= (decode_hits == {REGIONS{1'b0}});
                accepted_hits <= canonical_hits;

                // Q: accepted begin-tagged decode request.
                // R: accepted end-tagged decode request; closing wins ties.
                if (i_end_window)
                    window_active <= 1'b0;
                else if (i_begin_window)
                    window_active <= 1'b1;
            end
        end
    end

    // A response must reflect the descriptor events recorded at acceptance.
    always @(*) begin
        if (window_active && o_valid && !o_is_program) begin
            assert (o_fault == (accepted_hits == {REGIONS{1'b0}}));
            assert (o_target == shadow_target);
        end
    end
endmodule
