module cam_match_activity_encoder #(
    parameter integer ENTRIES = 16
) (
    input  wire                   clk,
    input  wire                   i_ce,
    input  wire                   i_open,
    input  wire                   i_close,
    input  wire [ENTRIES-1:0]     i_match,
    output reg  [63:0]            out_addr,
    output reg                   out_hit,
    output reg                   out_multi,
    output reg  [63:0]            match_count
);
    // Four equal banks; ENTRIES is a positive multiple of four.
    localparam integer BANK_SIZE = ENTRIES / 4;
    localparam [63:0] BANK_LIMIT = 64'(BANK_SIZE);
    localparam [63:0] ENTRY_LIMIT = 64'(ENTRIES);

    // Each enabled edge accepts a complete match vector. The result appears
    // on the following enabled edge, even if that next vector is all zero.
    // i_ce is a global clock enable, not a request-valid or ready handshake.
    reg [63:0] total_a, total_b, total_c, total_d;
    reg [63:0] prior_a, prior_b, prior_c, prior_d;
    reg [63:0] pipe_addr;
    reg pipe_hit, pipe_multi;
    reg window;
    reg past_valid;

    reg [63:0] inc_a, inc_b, inc_c, inc_d;
    reg [63:0] encoded_addr;
    reg encoded_hit, encoded_multi;

    initial begin
        total_a = 64'd0;
        total_b = 64'd0;
        total_c = 64'd0;
        total_d = 64'd0;
        prior_a = 64'd0;
        prior_b = 64'd0;
        prior_c = 64'd0;
        prior_d = 64'd0;
        pipe_addr = 64'd0;
        pipe_hit = 1'b0;
        pipe_multi = 1'b0;
        out_addr = 64'd0;
        out_hit = 1'b0;
        out_multi = 1'b0;
        match_count = 64'd0;
        window = 1'b0;
        past_valid = 1'b0;
    end

    always @(*) begin
        inc_a = 64'd0;
        inc_b = 64'd0;
        inc_c = 64'd0;
        inc_d = 64'd0;
        for (integer j = 0; j < BANK_SIZE; j = j + 1) begin
            inc_a = inc_a + (i_match[j]                 ? 64'd1 : 64'd0);
            inc_b = inc_b + (i_match[BANK_SIZE+j]       ? 64'd1 : 64'd0);
            inc_c = inc_c + (i_match[2*BANK_SIZE+j]     ? 64'd1 : 64'd0);
            inc_d = inc_d + (i_match[3*BANK_SIZE+j]     ? 64'd1 : 64'd0);
        end

        // Lowest-address match wins; subsequent matches set the multi flag.
        encoded_addr = 64'd0;
        encoded_hit = 1'b0;
        encoded_multi = 1'b0;
        for (integer k = 0; k < ENTRIES; k = k + 1) begin
            if (i_match[k]) begin
                if (!encoded_hit)
                    encoded_addr = 64'(k);
                else
                    encoded_multi = 1'b1;
                encoded_hit = 1'b1;
            end
        end
    end

    always @(posedge clk) begin
        if (i_ce) begin
            past_valid <= 1'b1;

            // Close has priority when both scope controls are asserted.
            if (i_close)
                window <= 1'b0;
            else if (i_open)
                window <= 1'b1;

            // Free-running bank activity totals and their preceding snapshots.
            // Subtraction recovers this vector's population, including at wrap.
            total_a <= total_a + inc_a;
            total_b <= total_b + inc_b;
            total_c <= total_c + inc_c;
            total_d <= total_d + inc_d;
            prior_a <= total_a;
            prior_b <= total_b;
            prior_c <= total_c;
            prior_d <= total_d;

            pipe_addr <= encoded_addr;
            pipe_hit <= encoded_hit;
            pipe_multi <= encoded_multi;

            out_addr <= pipe_addr;
            out_hit <= pipe_hit;
            out_multi <= pipe_multi;
            match_count <= (total_a - prior_a)
                         + (total_b - prior_b)
                         + (total_c - prior_c)
                         + (total_d - prior_d);
        end
    end

    always @(posedge clk) begin
        if (past_valid && window && $rose(out_hit))
            assert (match_count <= ENTRY_LIMIT);
    end
endmodule
