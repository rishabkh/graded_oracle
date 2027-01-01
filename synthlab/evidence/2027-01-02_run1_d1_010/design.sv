module rom_fill_checksum #(
    parameter integer WORD_WIDTH = 64,
    parameter [WORD_WIDTH-1:0] BLOCK_WORDS = 64'd64
) (
    input  wire                  clk,
    input  wire                  i_ce,
    input  wire                  in_valid,
    input  wire [WORD_WIDTH-1:0] in_word,
    output wire                  in_ready,
    output wire                  out_valid,
    output wire [WORD_WIDTH-1:0] out_checksum,
    output wire [WORD_WIDTH-1:0] out_corrections,
    input  wire                  peer_in_valid,
    input  wire [WORD_WIDTH-1:0] peer_in_word,
    output wire                  peer_in_ready,
    output wire                  peer_out_valid,
    output wire [WORD_WIDTH-1:0] peer_out_checksum
);
    // Each accepted command checksums BLOCK_WORDS repetitions of in_word.
    // The result interface is an unbackpressured completion strobe:
    // the receiver samples both result words whenever out_valid is high.
    // i_ce qualifies both interfaces and freezes all registers when low.
    localparam [WORD_WIDTH-1:0] ZERO = {WORD_WIDTH{1'b0}};
    localparam [WORD_WIDTH-1:0] ONE = {{(WORD_WIDTH-1){1'b0}}, 1'b1};
    localparam [WORD_WIDTH-1:0] NEG_ZERO = {WORD_WIDTH{1'b1}};
    localparam integer CHANNELS = 2, PEER_DEPTH = 7;
    localparam integer PEER_PTR_W = $clog2(PEER_DEPTH);

    typedef enum logic [1:0] {
        IDLE = 2'b00,
        RUN  = 2'b01,
        DONE = 2'b10
    } state_t;

    state_t state;
    reg [WORD_WIDTH-1:0] fill_word;
    reg [WORD_WIDTH-1:0] checksum;
    reg [WORD_WIDTH-1:0] correction_count;
    reg [WORD_WIDTH-1:0] processed;
    reg [WORD_WIDTH-1:0] remaining;
    reg [WORD_WIDTH-1:0] peer_q [0:PEER_DEPTH-1];
    reg [WORD_WIDTH-1:0] peer_checksum;
    reg [PEER_PTR_W-1:0] peer_rd, peer_wr;
    reg [$clog2(PEER_DEPTH+1)-1:0] peer_count;
    reg [$clog2(CHANNELS)-1:0] turn;
    reg peer_busy, add_cin;
    integer pi;
    wire peer_push = peer_in_valid && peer_in_ready;
    wire peer_start = !peer_busy && (peer_count != 0) && (turn || (state != RUN));
    wire main_grant = !peer_busy && !peer_start;

    // Stateless one's-complement end-around-carry adder.
    wire [WORD_WIDTH:0] raw_sum;
    wire [WORD_WIDTH:0] folded_sum;
    wire [WORD_WIDTH-1:0] carry_events;

    assign raw_sum = {1'b0, (peer_busy ? peer_checksum : checksum)}
                   + {1'b0, (peer_busy ? (add_cin ? ~peer_q[peer_rd] : peer_q[peer_rd]) : fill_word)}
                   + {{WORD_WIDTH{1'b0}}, add_cin};
    assign folded_sum = {1'b0, raw_sum[WORD_WIDTH-1:0]}
                      + {{WORD_WIDTH{1'b0}}, raw_sum[WORD_WIDTH]};

    // A carry at either addition boundary is counted. For two operands,
    // the first carry and the folding carry cannot both occur.
    assign carry_events = {{(WORD_WIDTH-1){1'b0}}, raw_sum[WORD_WIDTH]}
                        + {{(WORD_WIDTH-1){1'b0}}, folded_sum[WORD_WIDTH]};

    assign in_ready = i_ce && (state == IDLE);
    assign out_valid = i_ce && (state == DONE);
    assign out_checksum = checksum;
    assign out_corrections = correction_count;
    assign peer_in_ready = i_ce && (peer_count < PEER_DEPTH);
    assign peer_out_valid = i_ce && peer_busy;
    assign peer_out_checksum = folded_sum[WORD_WIDTH-1:0];

    initial begin
        state = IDLE;
        fill_word = ZERO;
        checksum = NEG_ZERO;
        correction_count = ZERO;
        processed = ZERO;
        remaining = BLOCK_WORDS;
        peer_checksum = NEG_ZERO;
        peer_rd = 0;
        peer_wr = 0;
        peer_count = 0;
        turn = 0;
        peer_busy = 1'b0;
        add_cin = 1'b0;
        for (pi = 0; pi < PEER_DEPTH; pi = pi + 1) peer_q[pi] = ZERO;
    end

    always @(posedge clk) begin
        if (i_ce) begin
            case (state)
                IDLE: begin
                    if (in_valid && in_ready) begin
                        fill_word <= in_word;
                        // All ones is the negative-zero representation.
                        checksum <= NEG_ZERO;
                        correction_count <= ZERO;
                        processed <= ZERO;
                        remaining <= BLOCK_WORDS;
                        state <= RUN;
                    end
                end
                RUN: if (main_grant) begin
                    // Progress needs neither another command nor a reader.
                    if (remaining != ZERO) begin
                        checksum <= folded_sum[WORD_WIDTH-1:0];
                        correction_count <= correction_count + carry_events;
                        processed <= processed + ONE;
                        remaining <= remaining - ONE;
                        if (remaining == ONE)
                            state <= DONE;
                    end else begin
                        state <= DONE;
                    end
                end
                DONE: begin
                    state <= IDLE;
                end
                default: begin
                    state <= IDLE;
                end
            endcase
        end
    end
    always @(posedge clk) begin
        if (i_ce) begin
            add_cin <= 1'b0;
            peer_busy <= peer_start;
            if (state == RUN && main_grant) turn <= 1'b1;
            if (peer_start) add_cin <= peer_q[peer_rd][WORD_WIDTH-1];
            if (peer_push) begin
                peer_q[peer_wr] <= peer_in_word;
                peer_wr <= (peer_wr == PEER_DEPTH-1) ? 0 : peer_wr + 1'b1;
            end
            if (peer_busy) begin
                peer_checksum <= folded_sum[WORD_WIDTH-1:0];
                peer_rd <= (peer_rd == PEER_DEPTH-1) ? 0 : peer_rd + 1'b1;
                turn <= 1'b0;
            end
            if (peer_push != peer_busy)
                peer_count <= peer_busy ? peer_count - 1'b1 : peer_count + 1'b1;
        end
    end

    always @(posedge clk)
        if (state == RUN || state == DONE)
            assert (correction_count <= BLOCK_WORDS);
endmodule
