module welch_power_averager #(
    parameter integer DATA_W = 128,
    parameter integer BINS = 16,
    parameter integer FRAMES = 4,
    parameter integer BIN_W = (BINS <= 1) ? 1 : $clog2(BINS),
    parameter integer FRAME_W = (FRAMES <= 1) ? 1 : $clog2(FRAMES)
) (
    input  wire                  clk,
    input  wire                  in_valid,
    output wire                  in_ready,
    input  wire [DATA_W-1:0]     in_power,
    output reg                   out_valid,
    input  wire                  out_ready,
    output reg  [DATA_W-1:0]     out_data,
    output reg                   out_zero_sum,
    output reg                   out_final_frame,
    output reg                   out_last
);
    // Input words are unsigned squared FFT-bin magnitudes, in bin order.
    // Supported FRAMES values are powers of two, with 2 <= FRAMES <= DATA_W.
    // Accumulation uses DATA_W-bit wrapping arithmetic.
    // Every accepted bin produces a running sum / FRAMES result immediately
    // in the output register. out_final_frame marks completed averages;
    // out_last marks the final bin of that completed averaging batch.

    localparam integer FRAME_SHIFT = $clog2(FRAMES);
    localparam [DATA_W-1:0] WORD_ZERO = {DATA_W{1'b0}};
    localparam [DATA_W-1:0] WORD_ONES = {DATA_W{1'b1}};
    localparam [DATA_W-1:0] FRAME_MASK =
        WORD_ONES >> (DATA_W - FRAME_SHIFT);
    localparam [BIN_W-1:0] BIN_ZERO = {BIN_W{1'b0}};
    localparam [BIN_W-1:0] BIN_ONE =
        {{(BIN_W-1){1'b0}}, 1'b1};
    localparam [BIN_W-1:0] LAST_BIN = BINS - 1;
    localparam [FRAME_W-1:0] FRAME_ZERO = {FRAME_W{1'b0}};
    localparam [FRAME_W-1:0] FRAME_ONE =
        {{(FRAME_W-1){1'b0}}, 1'b1};
    localparam [FRAME_W-1:0] LAST_FRAME = FRAMES - 1;

    reg [DATA_W-1:0] acc_ram [0:BINS-1];
    reg [BIN_W-1:0] bin_idx;
    reg [FRAME_W-1:0] frame_idx;

    // Prefetched current-bin accumulator, including its quotient/remainder
    // view used by the normalization path.
    reg [DATA_W-1:0] raw_prefetch;
    reg [DATA_W-1:0] quot_prefetch;
    reg [DATA_W-1:0] rem_prefetch;
    reg batch_window;

    wire take_in = in_valid && in_ready;
    wire take_out = out_valid && out_ready;
    assign in_ready = !out_valid || out_ready;

    wire first_frame = (frame_idx == FRAME_ZERO);
    wire [BIN_W-1:0] next_bin =
        (bin_idx == LAST_BIN) ? BIN_ZERO : bin_idx + BIN_ONE;

    wire [DATA_W-1:0] reconstructed_sum =
        (quot_prefetch << FRAME_SHIFT) | rem_prefetch;

    // The RAM write path uses the raw prefetch. The normalized output uses
    // the split prefetch. The zero-sum tag is obtained from the RAM path.
    wire [DATA_W-1:0] raw_update =
        (first_frame ? WORD_ZERO : raw_prefetch) + in_power;
    wire [DATA_W-1:0] ram_update =
        (first_frame ? WORD_ZERO : acc_ram[bin_idx]) + in_power;
    wire [DATA_W-1:0] split_update =
        (first_frame ? WORD_ZERO : reconstructed_sum) + in_power;

    // Forward the just-written value if a one-bin configuration aliases
    // the current and next addresses.
    wire [DATA_W-1:0] next_prefetch =
        (next_bin == bin_idx) ? raw_update : acc_ram[next_bin];

    wire start_batch = take_in &&
        (bin_idx == BIN_ZERO) && (frame_idx == FRAME_ZERO);
    wire finish_batch = take_out && out_last;

    integer init_bin;
    initial begin
        bin_idx = BIN_ZERO;
        frame_idx = FRAME_ZERO;
        raw_prefetch = WORD_ZERO;
        quot_prefetch = WORD_ZERO;
        rem_prefetch = WORD_ZERO;
        batch_window = 1'b0;
        out_valid = 1'b0;
        out_data = WORD_ZERO;
        out_zero_sum = 1'b0;
        out_final_frame = 1'b0;
        out_last = 1'b0;
        for (init_bin = 0; init_bin < BINS; init_bin = init_bin + 1)
            acc_ram[init_bin] = WORD_ZERO;
    end

    always @(posedge clk) begin
        if (take_out)
            out_valid <= 1'b0;

        // Scope: after accepting the first bin of a batch, until the
        // receiver accepts its final result. A simultaneous new batch
        // immediately rearms the window.
        if (finish_batch)
            batch_window <= 1'b0;
        if (start_batch)
            batch_window <= 1'b1;

        if (take_in) begin
            acc_ram[bin_idx] <= raw_update;
            raw_prefetch <= next_prefetch;
            quot_prefetch <= next_prefetch >> FRAME_SHIFT;
            rem_prefetch <= next_prefetch & FRAME_MASK;

            out_valid <= 1'b1;
            out_data <= split_update >> FRAME_SHIFT;
            out_zero_sum <= (ram_update == WORD_ZERO);
            out_final_frame <= (frame_idx == LAST_FRAME);
            out_last <= (bin_idx == LAST_BIN) &&
                        (frame_idx == LAST_FRAME);

            bin_idx <= next_bin;
            if (bin_idx == LAST_BIN) begin
                if (frame_idx == LAST_FRAME)
                    frame_idx <= FRAME_ZERO;
                else
                    frame_idx <= frame_idx + FRAME_ONE;
            end
        end
    end

    // Absence: during an armed batch, a valid zero accumulated sum and a
    // nonzero normalized result must never occur together.
    assert property (!batch_window ||
        !(out_valid && out_zero_sum && (out_data != WORD_ZERO)));
endmodule
