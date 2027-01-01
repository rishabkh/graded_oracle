module manchester_audit_reporter #(
   parameter integer WORD_BITS = 8,
   parameter integer DEPTH = 4
) (
   input wire clk, i_ce,
   input wire capture_start, capture_tick, capture_finish,
   input wire first_half, line_sample,
   output wire capture_ready, report_valid, report_bit, report_last,
   output wire [$clog2(DEPTH):0] report_count,
   output reg [$clog2(DEPTH):0] write_ptr, read_ptr,
   output wire [WORD_BITS-1:0] capture_word,
   output wire [$clog2(WORD_BITS+1)-1:0] capture_high, report_high,
   output reg [DEPTH*$clog2(WORD_BITS+1)-1:0] high_counts,
   output reg [$clog2(WORD_BITS+$clog2(WORD_BITS+1))-1:0] report_pos
);
   localparam integer ADDR_BITS = $clog2(DEPTH);
   localparam integer HIGH_BITS = $clog2(WORD_BITS+1);
   localparam integer REPORT_BITS = WORD_BITS + HIGH_BITS;
   localparam integer POS_BITS = $clog2(REPORT_BITS);
   reg [WORD_BITS-1:0] samples [0:DEPTH-1];
   reg [HIGH_BITS-1:0] highs [0:DEPTH-1];
   reg [1:0] subcycle;
   wire [ADDR_BITS-1:0] write_index, read_index;
   integer init_slot, view_slot;
   assign write_index = write_ptr[ADDR_BITS-1:0];
   assign read_index = read_ptr[ADDR_BITS-1:0];
   assign report_count = write_ptr - read_ptr;
   assign capture_ready = (report_count < DEPTH);
   assign capture_word = samples[write_index];
   assign capture_high = highs[write_index];
   assign report_high = highs[read_index];
   assign report_valid = i_ce && (report_count != 0) && (subcycle == 2'd3);
   assign report_last = report_valid && (report_pos == REPORT_BITS-1);
   assign report_bit = (report_pos < WORD_BITS)
                     ? samples[read_index][report_pos]
                     : highs[read_index][report_pos - WORD_BITS];
   always @(*) begin
       for (view_slot = 0; view_slot < DEPTH; view_slot = view_slot + 1) begin
           high_counts[view_slot*HIGH_BITS +: HIGH_BITS] = highs[view_slot];
       end
   end
   initial begin
       write_ptr = {(ADDR_BITS+1){1'b0}};
       read_ptr = {(ADDR_BITS+1){1'b0}};
       subcycle = 2'd0;
       report_pos = {POS_BITS{1'b0}};
       for (init_slot = 0; init_slot < DEPTH; init_slot = init_slot + 1) begin
           samples[init_slot] = {WORD_BITS{1'b0}};
           highs[init_slot] = {HIGH_BITS{1'b0}};
       end
   end
   always @(posedge clk) begin
       if (capture_start) begin
           samples[write_index] <= {WORD_BITS{1'b0}};
           highs[write_index] <= {HIGH_BITS{1'b0}};
       end else if (capture_tick) begin
           if (first_half)
               samples[write_index] <= (samples[write_index] << 1'b1) | line_sample;
           highs[write_index] <= highs[write_index] + line_sample;
       end
       if (capture_finish)
           write_ptr <= write_ptr + 1'b1;
       if (i_ce) begin
           if (report_count == 0) begin
               subcycle <= 2'd0;
               report_pos <= {POS_BITS{1'b0}};
           end else if (subcycle == 2'd3) begin
               subcycle <= 2'd0;
               if (report_last) begin
                   read_ptr <= read_ptr + 1'b1;
                   report_pos <= {POS_BITS{1'b0}};
               end else begin
                   report_pos <= report_pos + 1'b1;
               end
           end else begin
               subcycle <= subcycle + 1'b1;
           end
       end
   end
endmodule
module manchester_deadline_encoder #(
   parameter integer WORD_BITS = 8,
   parameter integer FIFO_DEPTH = 8,
   parameter integer AUDIT_DEPTH = 4
) (
    input  wire                 clk,
    input  wire                 i_ce,
    input  wire                 word_valid,
    output wire                 word_ready,
    input  wire [WORD_BITS-1:0]  word_data,
    output wire                 tx_active,
   output wire                 tx_line,
   output wire [$clog2(FIFO_DEPTH):0] queued_words,
   output wire [WORD_BITS-1:0]  queued_head,
   output wire                 queue_empty,
   output wire                 queue_full,
   output wire                 word_done,
   output reg [$clog2(FIFO_DEPTH * WORD_BITS * 2 + 1)-1:0] pending_ticks,
   output wire                 audit_ready,
   output wire                 audit_bit_valid, audit_bit, audit_bit_last,
   output wire [$clog2(AUDIT_DEPTH):0] audit_reports
);
    // Supported WORD_BITS range: 1 through 127.
    // Each enabled cycle consumes one Manchester half-bit period.
    localparam [7:0] WORD_COUNT  = WORD_BITS;
    localparam [7:0] FRAME_TICKS = WORD_BITS * 8'd2;
   localparam integer FIFO_ADDR_BITS = $clog2(FIFO_DEPTH);
   localparam integer PENDING_BITS = $clog2(FIFO_DEPTH * WORD_BITS * 2 + 1);
   localparam integer AUDIT_ADDR_BITS = $clog2(AUDIT_DEPTH);
   localparam integer AUDIT_HIGH_BITS = $clog2(WORD_BITS+1);
   localparam integer AUDIT_POS_BITS = $clog2(WORD_BITS + AUDIT_HIGH_BITS);

    reg [WORD_BITS-1:0] shift_reg;
    reg [7:0] bits_left;
    reg [7:0] frame_ticks;
    reg [7:0] bit_ticks;
    reg half_phase;
    reg busy;
    reg window;
   reg [WORD_BITS-1:0] fifo_words [0:FIFO_DEPTH-1];
   reg [FIFO_ADDR_BITS:0] fifo_rd_ptr;
   reg [FIFO_ADDR_BITS:0] fifo_wr_ptr;
   wire [FIFO_ADDR_BITS-1:0] fifo_read_index;
   wire [FIFO_ADDR_BITS-1:0] fifo_write_index;
   wire fifo_push;
   wire fifo_pop;
   wire fifo_start;
   integer fifo_slot;
   wire fifo_request;
   wire [WORD_BITS-1:0] audit_capture_word;
   wire [AUDIT_HIGH_BITS-1:0] audit_capture_high, audit_report_high;
   wire [AUDIT_DEPTH*AUDIT_HIGH_BITS-1:0] audit_high_counts;
   wire [AUDIT_ADDR_BITS:0] audit_wr_ptr, audit_rd_ptr;
   wire [AUDIT_POS_BITS-1:0] audit_report_pos;
   manchester_audit_reporter #(
       .WORD_BITS(WORD_BITS), .DEPTH(AUDIT_DEPTH)
   ) audit_reporter (
       .clk(clk), .i_ce(i_ce),
       .capture_start(fifo_start), .capture_tick(i_ce && busy),
       .capture_finish(fifo_pop), .first_half(!half_phase),
       .line_sample(tx_line), .capture_ready(audit_ready),
       .report_valid(audit_bit_valid), .report_bit(audit_bit),
       .report_last(audit_bit_last), .report_count(audit_reports),
       .write_ptr(audit_wr_ptr), .read_ptr(audit_rd_ptr),
       .capture_word(audit_capture_word),
       .capture_high(audit_capture_high), .report_high(audit_report_high),
       .high_counts(audit_high_counts), .report_pos(audit_report_pos)
   );

   assign fifo_read_index = fifo_rd_ptr[FIFO_ADDR_BITS-1:0];
   assign fifo_write_index = fifo_wr_ptr[FIFO_ADDR_BITS-1:0];
   assign queued_words = fifo_wr_ptr - fifo_rd_ptr;
   assign queued_head = fifo_words[fifo_read_index];
   assign queue_empty = (fifo_wr_ptr == fifo_rd_ptr);
   assign queue_full =
       (fifo_wr_ptr[FIFO_ADDR_BITS] != fifo_rd_ptr[FIFO_ADDR_BITS]) &&
       (fifo_write_index == fifo_read_index);
   assign fifo_push = word_valid && word_ready;
   assign fifo_pop = i_ce && busy && half_phase &&
                     (bits_left == 8'd1);
   assign fifo_request = !busy && !queue_empty;
   assign fifo_start = i_ce && fifo_request && audit_ready;
   assign word_done = fifo_pop;

   assign word_ready = i_ce && !queue_full;
    assign tx_active = busy;
    assign tx_line = half_phase ? ~shift_reg[WORD_BITS-1]
                                :  shift_reg[WORD_BITS-1];

    initial begin
        shift_reg   = {WORD_BITS{1'b0}};
        bits_left   = 8'd0;
        frame_ticks = 8'd0;
        bit_ticks   = 8'd0;
        half_phase  = 1'b0;
        busy        = 1'b0;
        window      = 1'b0;
       fifo_rd_ptr = {(FIFO_ADDR_BITS+1){1'b0}};
       fifo_wr_ptr = {(FIFO_ADDR_BITS+1){1'b0}};
       pending_ticks = {PENDING_BITS{1'b0}};
       for (fifo_slot = 0; fifo_slot < FIFO_DEPTH; fifo_slot = fifo_slot + 1) begin
           fifo_words[fifo_slot] = {WORD_BITS{1'b0}};
       end
    end

   always @(posedge clk) begin
       if (fifo_push) begin
           fifo_words[fifo_write_index] <= word_data;
           fifo_wr_ptr <= fifo_wr_ptr + 1'b1;
       end
       if (fifo_pop)
           fifo_rd_ptr <= fifo_rd_ptr + 1'b1;
       case ({fifo_push, (i_ce && busy)})
           2'b10: pending_ticks <= pending_ticks + FRAME_TICKS;
           2'b01: pending_ticks <= pending_ticks - 1'b1;
           2'b11: pending_ticks <= pending_ticks + FRAME_TICKS - 1'b1;
           default: pending_ticks <= pending_ticks;
       endcase
   end

    always @(posedge clk) begin
        if (i_ce) begin
           if (fifo_start) begin
               shift_reg   <= queued_head;
                bits_left   <= WORD_COUNT;
                frame_ticks <= FRAME_TICKS;
                bit_ticks   <= 8'd2;
                half_phase  <= 1'b0;
                busy        <= 1'b1;
                // Q: accepting a word opens the checking window.
                window      <= 1'b1;
            end else if (busy) begin
                frame_ticks <= frame_ticks - 8'd1;
                if (!half_phase) begin
                    // First half carries the data bit.
                    half_phase <= 1'b1;
                    bit_ticks  <= bit_ticks - 8'd1;
                end else begin
                    // Second half carries its complement, then shift.
                    shift_reg  <= shift_reg << 1'b1;
                    half_phase <= 1'b0;
                    bits_left  <= bits_left - 8'd1;
                    if (bits_left == 8'd1) begin
                        frame_ticks <= 8'd0;
                        bit_ticks   <= 8'd0;
                        busy        <= 1'b0;
                        // R: completing the word closes the window.
                        window      <= 1'b0;
                    end else begin
                        // The next bit starts its two-tick deadline.
                        bit_ticks <= 8'd2;
                    end
                end
            end
        end
    end

    // An accepted frame must finish before its enabled-cycle budget expires.
    always @(posedge clk)
        if (window && busy)
            assert (frame_ticks != 8'd0);

    // Each outstanding bit must finish before its two-half-period budget expires.
    always @(posedge clk)
        if (window && busy)
            assert (bit_ticks != 8'd0);

   always @(posedge clk)
       if (i_ce && window && busy)
           assert ((tx_line ==
                    (half_phase ? ~queued_head[bits_left - 8'd1]
                                : queued_head[bits_left - 8'd1])) &&
                   (pending_ticks >= frame_ticks));
   always @(posedge clk)
       if (i_ce)
           assert ((!fifo_pop || (audit_capture_word == queued_head)) &&
                   (!audit_bit_valid || (audit_report_high == WORD_COUNT)));
endmodule
