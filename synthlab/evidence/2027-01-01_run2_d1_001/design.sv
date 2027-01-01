module welch_power_averager #(
    parameter integer DATA_W = 128,
    parameter integer BINS = 16,
    parameter integer FRAMES = 4,
    parameter integer BIN_W = (BINS <= 1) ? 1 : $clog2(BINS),
parameter integer FRAME_W = (FRAMES <= 1) ? 1 : $clog2(FRAMES),
parameter integer QUEUE_DEPTH = 7,
parameter integer QUEUE_AW = (QUEUE_DEPTH <= 1) ? 1 : $clog2(QUEUE_DEPTH),
parameter integer QUEUE_CW = $clog2(QUEUE_DEPTH + 1)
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
output reg                   out_last,
output wire [QUEUE_CW-1:0]   queued_words,
output wire [DATA_W-1:0]     queued_remainder
);
    // Input words are unsigned squared FFT-bin magnitudes, in bin order.
    // Supported FRAMES values are powers of two, with 2 <= FRAMES <= DATA_W.
    // Accumulation uses DATA_W-bit wrapping arithmetic.
// An elastic input queue preserves bin order through backpressure.
// Each queued bin produces one running sum / FRAMES result;
// out_final_frame marks completed averages;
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

localparam [QUEUE_AW-1:0] QUEUE_LAST = QUEUE_DEPTH - 1;
localparam [QUEUE_AW:0] QUEUE_CAPACITY = QUEUE_DEPTH;
reg [DATA_W-1:0] power_queue [0:QUEUE_DEPTH-1];
reg [QUEUE_AW:0] q_read_ptr;
reg [QUEUE_AW:0] q_write_ptr;
reg [DATA_W-1:0] head_ram_sum;
reg [DATA_W-1:0] head_quotient;
reg [DATA_W-1:0] head_remainder;
wire [QUEUE_AW-1:0] q_read_addr = q_read_ptr[QUEUE_AW-1:0];
wire [QUEUE_AW-1:0] q_write_addr = q_write_ptr[QUEUE_AW-1:0];
wire q_empty = (q_read_ptr == q_write_ptr);
wire q_full =
    (q_read_addr == q_write_addr) &&
    (q_read_ptr[QUEUE_AW] != q_write_ptr[QUEUE_AW]);
wire [QUEUE_AW:0] q_read_next =
    (q_read_addr == QUEUE_LAST) ?
    {!q_read_ptr[QUEUE_AW], {QUEUE_AW{1'b0}}} :
    q_read_ptr + 1'b1;
wire [QUEUE_AW:0] q_write_next =
    (q_write_addr == QUEUE_LAST) ?
    {!q_write_ptr[QUEUE_AW], {QUEUE_AW{1'b0}}} :
    q_write_ptr + 1'b1;
wire [QUEUE_AW:0] q_distance =
    (q_read_ptr[QUEUE_AW] == q_write_ptr[QUEUE_AW]) ?
    ({1'b0, q_write_addr} - {1'b0, q_read_addr}) :
    (QUEUE_CAPACITY + {1'b0, q_write_addr} - {1'b0, q_read_addr});
assign queued_words = q_distance[QUEUE_CW-1:0];
assign queued_remainder = head_remainder;
wire [QUEUE_CW:0] pending_words =
    {1'b0, queued_words} + {{QUEUE_CW{1'b0}}, out_valid};

    wire take_in = in_valid && in_ready;
    wire take_out = out_valid && out_ready;
wire q_pop = !q_empty && (!out_valid || out_ready);
assign in_ready = !q_full || q_pop;
wire q_single = (q_read_next == q_write_ptr);
wire [DATA_W-1:0] queued_input = power_queue[q_read_addr];

    wire first_frame = (frame_idx == FRAME_ZERO);
    wire [BIN_W-1:0] next_bin =
        (bin_idx == LAST_BIN) ? BIN_ZERO : bin_idx + BIN_ONE;
wire [FRAME_W-1:0] next_frame =
    (bin_idx != LAST_BIN) ? frame_idx :
    (frame_idx == LAST_FRAME) ? FRAME_ZERO : frame_idx + FRAME_ONE;

    wire [DATA_W-1:0] reconstructed_sum =
        (quot_prefetch << FRAME_SHIFT) | rem_prefetch;

// The write uses the raw prefetch; head lookahead retains separate
// RAM and split-normalizer results for the output tag and data.
    wire [DATA_W-1:0] raw_update =
(first_frame ? WORD_ZERO : raw_prefetch) + queued_input;
    wire [DATA_W-1:0] ram_update =
head_ram_sum;
    wire [DATA_W-1:0] split_update =
(head_quotient << FRAME_SHIFT) | head_remainder;

    // Forward the just-written value if a one-bin configuration aliases
    // the current and next addresses.
    wire [DATA_W-1:0] next_prefetch =
        (next_bin == bin_idx) ? raw_update : acc_ram[next_bin];

// Advance lookahead with the accumulator, forwarding a simultaneous
// enqueue when it replaces the sole queued word.
wire refill_head =
    (q_empty && take_in) || (q_pop && (!q_single || take_in));
wire [DATA_W-1:0] refill_power =
    (q_empty || q_single) ? in_power :
    power_queue[q_read_next[QUEUE_AW-1:0]];
wire [DATA_W-1:0] next_base =
    (next_frame == FRAME_ZERO) ? WORD_ZERO : next_prefetch;
wire [DATA_W-1:0] refill_ram_sum =
    (q_pop ? next_base :
        (first_frame ? WORD_ZERO : acc_ram[bin_idx])) + refill_power;
wire [DATA_W-1:0] refill_split_sum =
    (q_pop ? next_base :
        (first_frame ? WORD_ZERO : reconstructed_sum)) + refill_power;

wire start_batch = q_pop &&
        (bin_idx == BIN_ZERO) && (frame_idx == FRAME_ZERO);
    wire finish_batch = take_out && out_last;

    integer init_bin;
integer init_queue;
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
q_read_ptr = {(QUEUE_AW+1){1'b0}};
q_write_ptr = {(QUEUE_AW+1){1'b0}};
head_ram_sum = WORD_ZERO;
head_quotient = WORD_ZERO;
head_remainder = WORD_ZERO;
for (init_queue = 0; init_queue < QUEUE_DEPTH; init_queue = init_queue + 1)
    power_queue[init_queue] = WORD_ZERO;
        for (init_bin = 0; init_bin < BINS; init_bin = init_bin + 1)
            acc_ram[init_bin] = WORD_ZERO;
    end

always @(posedge clk) begin
    if (take_in) begin
        power_queue[q_write_addr] <= in_power;
        q_write_ptr <= q_write_next;
    end
    if (q_pop)
        q_read_ptr <= q_read_next;
    if (refill_head) begin
        head_ram_sum <= refill_ram_sum;
        head_quotient <= refill_split_sum >> FRAME_SHIFT;
        head_remainder <= refill_split_sum & FRAME_MASK;
    end else if (q_pop) begin
        head_ram_sum <= WORD_ZERO;
        head_quotient <= WORD_ZERO;
        head_remainder <= WORD_ZERO;
    end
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

if (q_pop) begin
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
