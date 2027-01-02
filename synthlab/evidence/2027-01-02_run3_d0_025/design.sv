module elastic_edge_doubler #(
    parameter integer WIDTH = 32,
    parameter integer DELAY_DEPTH = 48,
    parameter [WIDTH-1:0] DEFAULT_DELAY = 32'd4
) (
    input  wire                 clk,
    input  wire                 rst_n,
    input  wire                 in_valid,
    output wire                 in_ready,
    input  wire [WIDTH-1:0]     in_word,
    input  wire [WIDTH-1:0]     in_delay,
    output reg                  out_valid,
    input  wire                 out_ready,
    output reg  [WIDTH-1:0]     out_word,
    output reg  [WIDTH-1:0]     delayed_word,
    output wire                 doubled_clk,
    output wire                 rise_drive,
    output wire                 fall_drive
);
    localparam [WIDTH-1:0] ZERO = {WIDTH{1'b0}};
    localparam [WIDTH-1:0] ONE = {{(WIDTH-1){1'b0}}, 1'b1};
    localparam [WIDTH-1:0] MAX_DELAY = DELAY_DEPTH;
    localparam [WIDTH-1:0] RESET_DELAY =
        (DEFAULT_DELAY < ONE) ? ONE :
        ((DEFAULT_DELAY > MAX_DELAY) ? MAX_DELAY : DEFAULT_DELAY);

    reg [WIDTH-1:0] delay_mem [0:DELAY_DEPTH-1];
    reg [WIDTH-1:0] delay_select;
    reg [WIDTH-1:0] lead_epoch;
    reg [WIDTH-1:0] lag_epoch;
    reg [WIDTH-1:0] source_tag;
    reg [WIDTH-1:0] delay_tag;
    reg armed;
    reg past_valid;

    wire delay_legal;
    wire take_in;
    wire take_out;
    wire [WIDTH-1:0] tap_word;

    assign delay_legal = (in_delay >= ONE) && (in_delay <= MAX_DELAY);
    assign in_ready = (!out_valid || out_ready) && delay_legal;
    assign take_in = in_valid && in_ready;
    assign take_out = out_valid && out_ready;
    assign tap_word = delay_mem[delay_select - ONE];

    // Bit zero carries a sampled source clock; other bits are sample payload.
    // One accepted input advances sample time by one delay-line position.
    // With uniform sampling and a fixed delay shorter than a half-period,
    // this XOR produces one pulse on each source-clock edge.
    assign doubled_clk = out_word[0] ^ delayed_word[0];

    // The two polarity lanes use phase-coded sample cursors.  The leading
    // cursor includes the programmed tap displacement; the delayed cursor
    // counts sample beats.  Each tag adds its lane's sampled logic level.
    // Cross-referenced cursors qualify the two physical drive directions.
    assign rise_drive = out_valid && doubled_clk &&
                        (source_tag != (lag_epoch + delay_select));
    assign fall_drive = out_valid && doubled_clk &&
                        (delay_tag != (lead_epoch - delay_select));

    initial begin
        out_valid = 1'b0;
        out_word = ZERO;
        delayed_word = ZERO;
        delay_select = RESET_DELAY;
        lead_epoch = RESET_DELAY;
        lag_epoch = ZERO;
        source_tag = RESET_DELAY;
        delay_tag = ZERO;
        armed = 1'b0;
        past_valid = 1'b0;
    end

    // This is sample history, not a queue of undelivered requests.  Every
    // accepted current word is returned immediately in the output slot;
    // delayed_word is additional historical context for that same item.
    genvar g;
    generate
        for (g = 0; g < DELAY_DEPTH; g = g + 1) begin : history
            initial delay_mem[g] = ZERO;
            if (g == 0) begin : first_stage
                always @(posedge clk or negedge rst_n) begin
                    if (!rst_n)
                        delay_mem[g] <= ZERO;
                    else if (take_in)
                        delay_mem[g] <= in_word;
                end
            end else begin : later_stage
                always @(posedge clk or negedge rst_n) begin
                    if (!rst_n)
                        delay_mem[g] <= ZERO;
                    else if (take_in)
                        delay_mem[g] <= delay_mem[g-1];
                end
            end
        end
    endgenerate

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            out_valid <= 1'b0;
            out_word <= ZERO;
            delayed_word <= ZERO;
            delay_select <= RESET_DELAY;
            lead_epoch <= RESET_DELAY;
            lag_epoch <= ZERO;
            source_tag <= RESET_DELAY;
            delay_tag <= ZERO;
            armed <= 1'b0;
            past_valid <= 1'b0;
        end else begin
            // Keeping both handshake inputs low freezes every register,
            // including this checker-history validity bit.
            if (take_in || take_out)
                past_valid <= 1'b1;

            if (take_in) begin
                out_valid <= 1'b1;
                out_word <= in_word;
                delayed_word <= tap_word;

                // The newly accepted setting controls subsequent samples.
                // Unsupported settings are refused through in_ready.
                delay_select <= in_delay;
                lag_epoch <= lag_epoch + ONE;
                lead_epoch <= lead_epoch + ONE + in_delay - delay_select;

                source_tag <= source_tag + ONE + in_delay - delay_select
                              + (in_word[0] ? ONE : ZERO)
                              - (out_word[0] ? ONE : ZERO);
                delay_tag <= delay_tag + ONE
                             + (tap_word[0] ? ONE : ZERO)
                             - (delayed_word[0] ? ONE : ZERO);

                // Q: the first accepted transition of the sampled source.
                if (in_word[0] != out_word[0])
                    armed <= 1'b1;
            end else if (take_out) begin
                out_valid <= 1'b0;
            end
        end
    end

    // After Q, launching a doubled-clock pulse must never enable both
    // polarity drivers together.
    always @(posedge clk) begin
        if (past_valid && armed && $rose(doubled_clk))
            assert (!(rise_drive && fall_drive));
    end
endmodule
