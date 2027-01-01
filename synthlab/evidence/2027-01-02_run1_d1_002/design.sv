module snapshot_frame_queue #(
    parameter integer WORD_BITS = 64, DEPTH = 5
) (
    input wire clk, push, pop,
    input wire [WORD_BITS-1:0] data,
    output wire ready,
    output wire [WORD_BITS-1:0] head_word, head_inverse,
    output reg [$clog2(DEPTH)-1:0] read_ptr, write_ptr,
    output reg [$clog2(DEPTH+1)-1:0] count,
    output reg [DEPTH*WORD_BITS-1:0] words_flat, inverses_flat
);
    localparam integer PTR_BITS = $clog2(DEPTH);
    reg [WORD_BITS-1:0] words [0:DEPTH-1];
    reg [WORD_BITS-1:0] inverses [0:DEPTH-1];
    integer j, k;
    assign ready = (count < DEPTH);
    assign head_word = words[read_ptr];
    assign head_inverse = inverses[read_ptr];
    always @(*) begin
        for (k = 0; k < DEPTH; k = k + 1) begin
            words_flat[k*WORD_BITS +: WORD_BITS] = words[k];
            inverses_flat[k*WORD_BITS +: WORD_BITS] = inverses[k];
        end
    end
    initial begin
        read_ptr = {PTR_BITS{1'b0}};
        write_ptr = {PTR_BITS{1'b0}};
        count = {$clog2(DEPTH+1){1'b0}};
        for (j = 0; j < DEPTH; j = j + 1) begin
            words[j] = {WORD_BITS{1'b0}};
            inverses[j] = {WORD_BITS{1'b1}};
        end
    end
    always @(posedge clk) begin
        if (push) begin
            words[write_ptr] <= data;
            inverses[write_ptr] <= ~data;
            write_ptr <= (write_ptr == DEPTH-1) ? {PTR_BITS{1'b0}} : write_ptr + 1'b1;
        end
        if (pop)
            read_ptr <= (read_ptr == DEPTH-1) ? {PTR_BITS{1'b0}} : read_ptr + 1'b1;
        case ({push, pop})
            2'b10: count <= count + 1'b1;
            2'b01: count <= count - 1'b1;
        endcase
    end
endmodule
module status_snapshot_serializer #(
    parameter integer WORD_BITS = 64,
    parameter integer COUNT_BITS = 64,
    parameter integer QUEUE_DEPTH = 5
) (
    input  wire                  clk,
    input  wire                  i_ce,
    input  wire [WORD_BITS-1:0]  i_status,
    output wire                  o_busy,
    output wire                  o_capture,
    output wire                  o_bit_strobe,
    output wire                  o_mark,
    output wire                  o_space,
    output reg  [COUNT_BITS-1:0] frame_number,
    output wire [QUEUE_DEPTH*WORD_BITS-1:0] q_words, q_inverses,
    output wire [$clog2(QUEUE_DEPTH)-1:0] q_read, q_write,
    output wire [$clog2(QUEUE_DEPTH+1)-1:0] q_count
);
    localparam [COUNT_BITS-1:0] WORD_COUNT = WORD_BITS;
    localparam [COUNT_BITS-1:0] COUNT_ONE =
        {{(COUNT_BITS-1){1'b0}}, 1'b1};
    localparam [WORD_BITS-1:0] ALL_BITS = {WORD_BITS{1'b1}};

    reg [WORD_BITS-1:0] shift_word;
    reg [WORD_BITS-1:0] shift_inverse;
    reg [WORD_BITS-1:0] live_mask;
    reg [COUNT_BITS-1:0] sent_count;
    reg [COUNT_BITS-1:0] remaining;
    reg window;
    reg pv;
    wire [WORD_BITS-1:0] q_word, q_inverse;
    wire q_ready, q_retire;
    assign q_retire = i_ce && window && (remaining == {COUNT_BITS{1'b0}})
                      && (q_count != 0);
    snapshot_frame_queue #(.WORD_BITS(WORD_BITS), .DEPTH(QUEUE_DEPTH)) sample_queue (
        .clk(clk), .push(o_capture), .pop(q_retire), .data(i_status),
        .ready(q_ready), .head_word(q_word), .head_inverse(q_inverse),
        .read_ptr(q_read), .write_ptr(q_write), .count(q_count),
        .words_flat(q_words), .inverses_flat(q_inverses)
    );

    wire active;
    assign active = window && (remaining != {COUNT_BITS{1'b0}});

    // Accepted status samples wait in the dual-rail frame queue.
    // o_capture identifies acceptance; frame_number counts these captures.
    // Each frame retains its queue head through the trailing cycle.
    assign o_capture = i_ce && q_ready;
    assign o_busy = !o_capture;
    assign o_bit_strobe = i_ce && active;
    assign o_mark = active && shift_word[0];
    assign o_space = active && shift_inverse[0];

    initial begin
        shift_word = {WORD_BITS{1'b0}};
        shift_inverse = {WORD_BITS{1'b0}};
        live_mask = {WORD_BITS{1'b0}};
        sent_count = WORD_COUNT;
        remaining = {COUNT_BITS{1'b0}};
        frame_number = {COUNT_BITS{1'b0}};
        window = 1'b0;
        pv = 1'b0;
    end

    always @(posedge clk) begin
        if (i_ce) begin
            if (o_capture) frame_number <= frame_number + COUNT_ONE;
            pv <= 1'b1;
            if (!window && (q_count != 0)) begin
                // Q: start the oldest snapshot without releasing its slot.
                shift_word <= q_word;
                shift_inverse <= q_inverse;
                live_mask <= ALL_BITS;
                sent_count <= {COUNT_BITS{1'b0}};
                remaining <= WORD_COUNT;
                window <= 1'b1;
            end else if (remaining != {COUNT_BITS{1'b0}}) begin
                // The low bit is transmitted on this edge. All three
                // chains retain their partly shifted contents.
                shift_word <= shift_word >> COUNT_ONE;
                shift_inverse <= shift_inverse >> COUNT_ONE;
                live_mask <= live_mask >> COUNT_ONE;
                sent_count <= sent_count + COUNT_ONE;
                remaining <= remaining - COUNT_ONE;
            end else begin
                // R: close after the final bit, retaining a trailing cycle
                // inside the window so the last shift is also checked.
                window <= 1'b0;
            end
        end
    end

    // Within an established frame, the forbidden simultaneous-drive
    // condition must remain unchanged and inactive.
    always @(posedge clk) begin
        if (pv && window && $stable(frame_number))
            assert ($stable(o_mark && o_space) && !(o_mark && o_space));
    end
endmodule
