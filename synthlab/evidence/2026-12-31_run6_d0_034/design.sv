module activation_ring_dma #(
    parameter [15:0] RESET_BASE = 16'h1000,
    parameter [15:0] RING_WORDS = 16'd8
) (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        i_ce,

    input  wire        cfg_valid,
    output wire        cfg_ready,
    input  wire [15:0] cfg_base,
    input  wire [15:0] cfg_words,

    input  wire        in_valid,
    output wire        in_ready,
    input  wire [15:0] in_data,

    output wire        mem_valid,
    input  wire        mem_ready,
    output wire [15:0] mem_addr,
    output wire [15:0] mem_data,
    output reg  [15:0] wrap_count
);

    // Word-addressed DMA for binary activation words. The exclusive
    // ring limit must fit in 16 bits; reset parameters obey this rule.
    reg [15:0] base_addr;
    reg [15:0] region_size;
    reg [15:0] limit_addr;
    reg [15:0] current_offset;
    reg [15:0] current_addr;

    // One elastic staging register: an accepted word needs no later
    // input word to become a memory request.
    reg        pending;
    reg [15:0] payload;
    reg        before_first_wrap;

    wire [16:0] cfg_limit;
    wire        cfg_fire;
    wire        mem_fire;

    assign cfg_limit = {1'b0, cfg_base} + {1'b0, cfg_words};

    // Configuration is accepted only while the data path is empty.
    // Invalid regions are refused through cfg_ready, not discarded.
    assign cfg_ready = i_ce && !pending && !in_valid &&
                       (cfg_words != 16'd0) &&
                       (cfg_limit <= 17'h0ffff);
    assign cfg_fire = cfg_valid && cfg_ready;

    assign mem_valid = i_ce && pending;
    assign mem_addr = current_addr;
    assign mem_data = payload;
    assign mem_fire = mem_valid && mem_ready;

    // A departing word may be replaced on the same edge.
    assign in_ready = i_ce && (!pending || mem_ready);

    initial begin
        base_addr = RESET_BASE;
        region_size = RING_WORDS;
        limit_addr = RESET_BASE + RING_WORDS;
        current_offset = 16'd0;
        current_addr = RESET_BASE;
        wrap_count = 16'd0;
        pending = 1'b0;
        payload = 16'd0;
        before_first_wrap = 1'b1;
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            base_addr <= RESET_BASE;
            region_size <= RING_WORDS;
            limit_addr <= RESET_BASE + RING_WORDS;
            current_offset <= 16'd0;
            current_addr <= RESET_BASE;
            wrap_count <= 16'd0;
            pending <= 1'b0;
            payload <= 16'd0;
            before_first_wrap <= 1'b1;
        end else if (i_ce) begin
            if (in_ready) begin
                pending <= in_valid;
                if (in_valid)
                    payload <= in_data;
            end

            if (cfg_fire) begin
                base_addr <= cfg_base;
                region_size <= cfg_words;
                limit_addr <= cfg_limit[15:0];
                current_offset <= 16'd0;
                current_addr <= cfg_base;
                wrap_count <= 16'd0;
                // Reconfiguration does not rearm the historical scope.
            end else if (mem_fire) begin
                if (current_offset == (region_size - 16'd1)) begin
                    current_offset <= 16'd0;
                    current_addr <= base_addr;
                    wrap_count <= wrap_count + 16'd1;
                    before_first_wrap <= 1'b0;
                end else begin
                    current_offset <= current_offset + 16'd1;
                    current_addr <= current_addr + 16'd1;
                end
            end
        end
    end

    // Before the first completed lap, an offered memory write and
    // an out-of-region address must never occur together.
    always @(posedge clk)
        if (before_first_wrap)
            assert (!(mem_valid &&
                     ((current_addr < base_addr) ||
                      (current_addr >= limit_addr))));

endmodule