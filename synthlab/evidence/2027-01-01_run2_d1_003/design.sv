module radio_requant_serial_tail #(
    parameter integer WORD_W = 16,
    parameter integer ENTRIES = 7
) (
    input  wire clk,
    input  wire i_ce,
    input  wire i_reset,
    input  wire i_valid,
    input  wire [WORD_W-1:0] i_word,
    output wire o_ready,
    output wire [WORD_W-1:0] o_word,
    output wire o_word_valid,
    output wire o_serial_bit,
    output wire o_serial_valid,
    output reg [$clog2(ENTRIES+1)-1:0] o_count,
    output reg [WORD_W-1:0] o_loaded_count
);
    localparam integer BIT_W = (WORD_W > 1) ? $clog2(WORD_W) : 1;
    reg [WORD_W-1:0] words [0:ENTRIES-1];
    reg [BIT_W-1:0] bit_index;
    wire push;
    wire pop;
    integer init_index;
    integer queue_index;

    assign o_word = words[0];
    assign o_serial_valid = (o_count != 0);
    assign o_serial_bit = words[0][bit_index];
    assign o_word_valid = o_serial_valid &&
        (bit_index == BIT_W'(WORD_W-1));
    assign o_ready = i_ce && !i_reset &&
        ((o_count < ENTRIES) || o_word_valid);
    assign push = i_valid && o_ready;
    assign pop = i_ce && o_word_valid;

    initial begin
        o_count = 0;
        o_loaded_count = {WORD_W{1'b0}};
        bit_index = 0;
        for (init_index = 0; init_index < ENTRIES;
             init_index = init_index + 1)
            words[init_index] = {WORD_W{1'b0}};
    end

    always @(posedge clk) begin
        if (i_ce) begin
            if (i_reset) begin
                o_count <= 0;
                o_loaded_count <= {WORD_W{1'b0}};
                bit_index <= 0;
                for (queue_index = 0; queue_index < ENTRIES;
                     queue_index = queue_index + 1)
                    words[queue_index] <= {WORD_W{1'b0}};
            end else begin
                if (o_serial_valid) begin
                    if (o_word_valid)
                        bit_index <= 0;
                    else
                        bit_index <= bit_index + 1'b1;
                end
                if (pop)
                    for (queue_index = 0; queue_index < ENTRIES-1;
                         queue_index = queue_index + 1)
                        words[queue_index] <= words[queue_index+1];
                if (push) begin
                    words[o_count - (pop ? 1'b1 : 1'b0)] <= i_word;
                    o_loaded_count <= o_loaded_count + 1'b1;
                end
                case ({push, pop})
                    2'b10: o_count <= o_count + 1'b1;
                    2'b01: o_count <= o_count - 1'b1;
                    default: o_count <= o_count;
                endcase
            end
        end
    end
endmodule

module radio_requant_alignment #(
    parameter integer WORD_W = 16,
parameter integer DEPTH = 32,
parameter integer SERIAL_ENTRIES = 7
) (
    input  wire                  clk,
    input  wire                  i_ce,
    input  wire                  i_reset,
    input  wire                  i_arm,
    input  wire                  i_close,
    input  wire                  i_cfg_write,
    input  wire [WORD_W-1:0]     i_multiplier,
    input  wire [WORD_W-1:0]     i_shift,
    input  wire [WORD_W-1:0]     i_acc_hi,
    input  wire [WORD_W-1:0]     i_acc_lo,
    output wire [WORD_W-1:0]     o_sample,
    output wire                  o_valid,
    output wire [WORD_W-1:0]     o_pending,
    output reg  [WORD_W-1:0]     accepted_count,
    output reg  [WORD_W-1:0]     checkpoint_a_count,
    output reg  [WORD_W-1:0]     checkpoint_b_count,
output reg  [WORD_W-1:0]     emitted_count,
output wire                  o_input_ready,
output wire                  o_serial_bit,
output wire                  o_serial_valid,
output wire [WORD_W-1:0]     o_serial_accepted,
output wire [$clog2(SERIAL_ENTRIES+1)-1:0] o_serial_occupancy
);
    localparam integer PIPE_DEPTH = DEPTH - SERIAL_ENTRIES;
    localparam integer FRONT_LEN = (DEPTH + 2) / 3;
    localparam integer MIDDLE_LEN = (DEPTH + 1) / 3;
    localparam integer SECOND_CUT = FRONT_LEN + MIDDLE_LEN;
    localparam [WORD_W-1:0] ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] ONE = {{(WORD_W-1){1'b0}}, 1'b1};
    localparam [WORD_W-1:0] WORD_MAX = {WORD_W{1'b1}};
    localparam [WORD_W-1:0] CAPACITY = WORD_W'(DEPTH);

    reg [WORD_W-1:0] multiplier_cfg;
    reg [WORD_W-1:0] shift_cfg;
    reg [WORD_W-1:0] sample_pipe [0:PIPE_DEPTH-1];
    reg [PIPE_DEPTH-1:0] valid_pipe;
    reg window;

    reg [WORD_W-1:0] front_population;
    reg [WORD_W-1:0] middle_population;
    reg [WORD_W-1:0] tail_population;
    wire [WORD_W-1:0] next_sample;
    wire serial_ready;
    wire pipe_advance;

    integer init_index;
    integer pipe_index;
    integer population_index;

    // The accumulator arrives as two WORD_W-bit words. Arithmetic is
    // unsigned: saturate((accumulator * multiplier_cfg) >> shift_cfg).
    // The expression retains the complete three-word product, while all
    // stored data words remain WORD_W bits wide.
    assign next_sample =
        ((({ {WORD_W{1'b0}}, i_acc_hi, i_acc_lo } * multiplier_cfg)
          >> shift_cfg) > {{(2*WORD_W){1'b0}}, WORD_MAX})
        ? WORD_MAX
        : (({ {WORD_W{1'b0}}, i_acc_hi, i_acc_lo } * multiplier_cfg)
           >> shift_cfg);

    radio_requant_serial_tail #(
        .WORD_W(WORD_W),
        .ENTRIES(SERIAL_ENTRIES)
    ) serial_tail (
        .clk(clk),
        .i_ce(i_ce),
        .i_reset(i_reset),
        .i_valid(valid_pipe[PIPE_DEPTH-1]),
        .i_word(sample_pipe[PIPE_DEPTH-1]),
        .o_ready(serial_ready),
        .o_word(o_sample),
        .o_word_valid(o_valid),
        .o_serial_bit(o_serial_bit),
        .o_serial_valid(o_serial_valid),
        .o_count(o_serial_occupancy),
        .o_loaded_count(o_serial_accepted)
    );
    assign pipe_advance = !valid_pipe[PIPE_DEPTH-1] || serial_ready;
    assign o_input_ready = i_ce && !i_reset && pipe_advance;
    assign o_pending = accepted_count - emitted_count;

    // Three short population sums describe the three alignment segments.
    always @(*) begin
        front_population = ZERO;
        middle_population = ZERO;
        tail_population = ZERO;
        for (population_index = 0;
             population_index < FRONT_LEN;
             population_index = population_index + 1)
            front_population = front_population +
                {{(WORD_W-1){1'b0}}, valid_pipe[population_index]};
        for (population_index = FRONT_LEN;
             population_index < SECOND_CUT;
             population_index = population_index + 1)
            middle_population = middle_population +
                {{(WORD_W-1){1'b0}}, valid_pipe[population_index]};
        for (population_index = SECOND_CUT;
             population_index < PIPE_DEPTH;
             population_index = population_index + 1)
            tail_population = tail_population +
                {{(WORD_W-1){1'b0}}, valid_pipe[population_index]};
    end

    initial begin
        multiplier_cfg = ONE;
        shift_cfg = ZERO;
        accepted_count = ZERO;
        checkpoint_a_count = ZERO;
        checkpoint_b_count = ZERO;
        emitted_count = ZERO;
        valid_pipe = {PIPE_DEPTH{1'b0}};
        window = 1'b0;
        for (init_index = 0; init_index < PIPE_DEPTH;
             init_index = init_index + 1)
            sample_pipe[init_index] = ZERO;
    end

    // Accumulators wait on o_input_ready; configuration writes do not stall.
    // o_valid marks the enabled edge carrying the last serialized bit.
    // A configuration write affects samples accepted on subsequent edges.
    always @(posedge clk) begin
        if (i_ce) begin
            if (i_reset) begin
                multiplier_cfg <= ONE;
                shift_cfg <= ZERO;
                accepted_count <= ZERO;
                checkpoint_a_count <= ZERO;
                checkpoint_b_count <= ZERO;
                emitted_count <= ZERO;
                valid_pipe <= {PIPE_DEPTH{1'b0}};
                window <= 1'b0;
                for (pipe_index = 0; pipe_index < PIPE_DEPTH;
                     pipe_index = pipe_index + 1)
                    sample_pipe[pipe_index] <= ZERO;
            end else begin
                if (i_cfg_write) begin
                    multiplier_cfg <= i_multiplier;
                    shift_cfg <= i_shift;
                end


                if (pipe_advance) begin
                    sample_pipe[0] <= next_sample;
                    for (pipe_index = 1; pipe_index < PIPE_DEPTH;
                         pipe_index = pipe_index + 1)
                        sample_pipe[pipe_index] <= sample_pipe[pipe_index-1];
                    valid_pipe <= {valid_pipe[PIPE_DEPTH-2:0], 1'b1};
                    accepted_count <= accepted_count + ONE;
                    if (valid_pipe[FRONT_LEN-1])
                        checkpoint_a_count <= checkpoint_a_count + ONE;
                    if (valid_pipe[SECOND_CUT-1])
                        checkpoint_b_count <= checkpoint_b_count + ONE;
                end
                if (o_valid)
                    emitted_count <= emitted_count + ONE;

                if (i_close)
                    window <= 1'b0;
                else if (i_arm)
                    window <= 1'b1;
            end
        end
    end

    always @(*) begin
        if (window)
            assert (o_pending <= CAPACITY);
    end
endmodule