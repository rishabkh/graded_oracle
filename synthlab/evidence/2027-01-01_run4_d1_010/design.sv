module manchester_deadline_encoder #(
   parameter integer WORD_BITS = 8,
   parameter integer FIFO_DEPTH = 8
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
   output reg [$clog2(FIFO_DEPTH * WORD_BITS * 2 + 1)-1:0] pending_ticks
);
    // Supported WORD_BITS range: 1 through 127.
    // Each enabled cycle consumes one Manchester half-bit period.
    localparam [7:0] WORD_COUNT  = WORD_BITS;
    localparam [7:0] FRAME_TICKS = WORD_BITS * 8'd2;
   localparam integer FIFO_ADDR_BITS = $clog2(FIFO_DEPTH);
   localparam integer PENDING_BITS = $clog2(FIFO_DEPTH * WORD_BITS * 2 + 1);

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
   assign fifo_start = i_ce && !busy && !queue_empty;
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
endmodule
