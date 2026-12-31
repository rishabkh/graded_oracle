module retirement_trace_fletcher #(
    parameter logic [63:0] DEPTH = 64'd128
) (
    input  wire        clk,
    input  wire        i_ce,
    input  wire        in_valid,
    output wire        in_ready,
    input  wire [63:0] in_data,
    input  wire        in_last,
    output wire        out_valid,
    output wire [63:0] out_sum1,
    output wire [63:0] out_sum2,
    output wire        out_last
);
    // Each input word contains eight little-endian trace-stream bytes.
    // The input FIFO provides back-pressure. The output is an
    // unbackpressured result interface: every out_valid beat is delivered.
    // There is exactly one prefix-checksum result per accepted word.
    // in_last marks a packet's final word; its result precedes sum clearing.
    // i_ce is the global clock enable, including output delivery.
    localparam logic [63:0] WORD_BYTES = 64'd8;
    localparam logic [63:0] MAX_PENDING = DEPTH + 64'd1;
    localparam logic [63:0] MODULUS = 64'hffffffffffffffff;

    typedef enum logic [1:0] {
        IDLE  = 2'b00,
        ADD_A = 2'b01,
        ADD_B = 2'b10,
        EMIT  = 2'b11
    } state_t;

    state_t state;
    logic [63:0] fifo_words [0:DEPTH-64'd1];
    logic        fifo_last  [0:DEPTH-64'd1];
    logic [63:0] wptr, rptr, queued;
    logic [63:0] current_word, lane;
    logic        current_last;
    logic [63:0] sum1, sum2;

    // Cumulative ingress, execution-dispatch and result-retirement ledgers.
    // These counters use ordinary 64-bit wraparound arithmetic.
    logic [63:0] accepted_total;
    logic [63:0] dispatched_total;
    logic [63:0] retired_total;
    logic [63:0] outstanding;
    logic        before_first_packet;

    wire take_input;
    wire dispatch_word;
    wire emit_word;

    assign in_ready = i_ce && (queued < DEPTH);
    assign take_input = in_valid && in_ready;
    assign dispatch_word = i_ce && (state == IDLE) &&
                           (queued != 64'd0);
    assign emit_word = i_ce && (state == EMIT);

    // No receiver action is required to deliver an enabled result beat.
    assign out_valid = emit_word;
    assign out_sum1 = sum1;
    assign out_sum2 = sum2;
    assign out_last = current_last;

    // Canonical modular addition modulo 2^64 - 1, using end-around carry.
    function automatic logic [63:0] fletcher_add (
        input logic [63:0] x,
        input logic [63:0] y
    );
        logic [64:0] wide;
        logic [64:0] folded;
        begin
            wide = {1'b0, x} + {1'b0, y};
            folded = {1'b0, wide[63:0]} + {64'd0, wide[64]};
            if (folded >= {1'b0, MODULUS})
                fletcher_add = folded[63:0] - MODULUS;
            else
                fletcher_add = folded[63:0];
        end
    endfunction

    initial begin
        state = IDLE;
        wptr = 64'd0;
        rptr = 64'd0;
        queued = 64'd0;
        current_word = 64'd0;
        current_last = 1'b0;
        lane = 64'd0;
        sum1 = 64'd0;
        sum2 = 64'd0;
        accepted_total = 64'd0;
        dispatched_total = 64'd0;
        retired_total = 64'd0;
        outstanding = 64'd0;
        before_first_packet = 1'b1;
    end

    genvar entry;
    generate
        for (entry = 0; entry < DEPTH; entry = entry + 1) begin : initialize_fifo
            initial begin
                fifo_words[entry] = 64'd0;
                fifo_last[entry] = 1'b0;
            end
        end
    endgenerate

    always @(posedge clk) begin
        if (i_ce) begin
            if (take_input) begin
                fifo_words[wptr] <= in_data;
                fifo_last[wptr] <= in_last;
                accepted_total <= accepted_total + 64'd1;
                if (wptr == DEPTH - 64'd1)
                    wptr <= 64'd0;
                else
                    wptr <= wptr + 64'd1;
            end

            if (dispatch_word) begin
                current_word <= fifo_words[rptr];
                current_last <= fifo_last[rptr];
                dispatched_total <= dispatched_total + 64'd1;
                lane <= 64'd0;
                if (rptr == DEPTH - 64'd1)
                    rptr <= 64'd0;
                else
                    rptr <= rptr + 64'd1;
            end

            case ({take_input, dispatch_word})
                2'b10: queued <= queued + 64'd1;
                2'b01: queued <= queued - 64'd1;
                default: begin end
            endcase

            case ({take_input, emit_word})
                2'b10: outstanding <= outstanding + 64'd1;
                2'b01: outstanding <= outstanding - 64'd1;
                default: begin end
            endcase

            case (state)
                IDLE: begin
                    if (dispatch_word)
                        state <= ADD_A;
                end
                ADD_A: begin
                    sum1 <= fletcher_add(sum1,
                                         {56'd0, current_word[7:0]});
                    state <= ADD_B;
                end
                ADD_B: begin
                    // This uses the first sum updated on the preceding edge.
                    sum2 <= fletcher_add(sum2, sum1);
                    current_word <= current_word >> 64'd8;
                    if (lane == WORD_BYTES - 64'd1) begin
                        state <= EMIT;
                    end else begin
                        lane <= lane + 64'd1;
                        state <= ADD_A;
                    end
                end
                EMIT: begin
                    retired_total <= retired_total + 64'd1;
                    state <= IDLE;
                    if (current_last) begin
                        sum1 <= 64'd0;
                        sum2 <= 64'd0;
                        before_first_packet <= 1'b0;
                    end
                end
            endcase
        end
    end

    // Before the first packet has been emitted, no more than the FIFO
    // capacity plus one executing word may await result retirement.
    always @(posedge clk)
        if (before_first_packet)
            assert (outstanding <= MAX_PENDING);
endmodule
