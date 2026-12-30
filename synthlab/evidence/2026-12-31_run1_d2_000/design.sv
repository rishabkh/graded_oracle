module sector_survivor_traceback #(
    parameter [63:0] DEPTH = 64'd16
) (
    input  wire clk,
    input  wire rst_n,
    // One request contains DEPTH survivor words, each exactly 64 bits.
    input  wire [DEPTH*64'd64-64'd1:0] in_survivor_block,
    input  wire [63:0] in_terminal_state,
    input  wire in_valid,
    output wire in_ready,
    output wire [63:0] out_decoded,
    output wire out_valid,
    input  wire out_ready,
    output wire out_last,
    output wire census_tx_valid,
    output wire census_tx_data,
    output wire census_tx_first,
    output wire census_tx_last,
    output wire census_pending
);
    localparam [63:0] ROW_MASK =
        64'hffffffffffffffff >> (64'd64 - DEPTH);
   localparam FIFO_DEPTH = 7;
   localparam FIFO_AW = $clog2(FIFO_DEPTH);
   reg [63:0] decoded_fifo [0:FIFO_DEPTH-1];
   reg [FIFO_AW:0] fifo_rd, fifo_wr;
   reg [63:0] stage_data;
   reg stage_valid;
   wire [FIFO_AW-1:0] fifo_used;
   wire fifo_empty, fifo_full, stage_ready;
   wire trace_valid, trace_take, fifo_pop, output_take;
   integer fifo_i;
    localparam CENSUS_DEPTH = 4;
    localparam CENSUS_AW = $clog2(CENSUS_DEPTH);
    localparam CENSUS_COUNT_W =
        $clog2(DEPTH + 64'd1);
    localparam CENSUS_DATA_BITS = 64;
    localparam CENSUS_BIT_W = $clog2(CENSUS_DATA_BITS + 1);
    reg [63:0] census_mem [0:CENSUS_DEPTH-1];
    reg [CENSUS_AW:0] census_rd, census_wr;
    reg [CENSUS_COUNT_W-1:0] census_ones;
    reg [63:0] census_shift;
    reg census_tx_busy;
    reg census_parity;
    reg [CENSUS_BIT_W-1:0] census_bit;
    wire [CENSUS_AW:0] census_used;
    wire census_empty, census_full;
    wire census_commit, census_load, census_done;
    wire [63:0] census_word;
    integer census_i;

    // Each memory row contains one predecessor decision per trellis state.
    reg [63:0] survivor_mem [0:DEPTH-64'd1];
    reg [63:0] resident_rows;
    reg [63:0] row_count;
    reg [63:0] read_ptr;
    reg [63:0] trace_state;

    // Parameterized, explicitly widened population sum.
    wire [63:0] population [0:DEPTH];
    wire [63:0] resident_count;
    assign population[0] = 64'd0;
    assign resident_count = population[DEPTH];

   assign fifo_empty = (fifo_wr == fifo_rd);
   assign fifo_full = (fifo_wr[FIFO_AW] != fifo_rd[FIFO_AW]) &&
                     (fifo_wr[FIFO_AW-1:0] == fifo_rd[FIFO_AW-1:0]);
   assign fifo_used = (fifo_wr[FIFO_AW] == fifo_rd[FIFO_AW]) ?
       fifo_wr[FIFO_AW-1:0] - fifo_rd[FIFO_AW-1:0] :
       FIFO_DEPTH + fifo_wr[FIFO_AW-1:0] - fifo_rd[FIFO_AW-1:0];
   assign trace_valid = (read_ptr < DEPTH) &&
                       ((resident_rows & (64'd1 << read_ptr)) != 64'd0);
   assign trace_take = trace_valid && !fifo_full;
   assign stage_ready = !stage_valid || out_ready;
   assign fifo_pop = !fifo_empty && stage_ready;
   assign output_take = out_valid && out_ready;
   assign in_ready = (row_count == 64'd0) && !census_full;
   assign out_valid = stage_valid;
   assign out_decoded = stage_data;
   assign out_last = out_valid && (row_count == 64'd1);
    assign census_used = census_wr - census_rd;
    assign census_empty = (census_wr == census_rd);
    assign census_full = (census_wr[CENSUS_AW] != census_rd[CENSUS_AW]) &&
        (census_wr[CENSUS_AW-1:0] == census_rd[CENSUS_AW-1:0]);
    assign census_commit = output_take &&
        (row_count == 64'd1);
    assign census_load = !census_empty &&
        (!census_tx_busy || census_done);
    assign census_done = census_tx_last;
    assign census_word =
        {{(64-CENSUS_COUNT_W){1'b0}}, census_ones} + stage_data;
    assign census_tx_valid = census_tx_busy;
    assign census_tx_data = (census_bit == CENSUS_DATA_BITS) ?
        census_parity : census_shift[0];
    assign census_tx_first = census_tx_busy &&
        (census_bit == {CENSUS_BIT_W{1'b0}});
    assign census_tx_last = census_tx_busy && (census_bit == CENSUS_DATA_BITS);
    assign census_pending = (row_count != 64'd0) ||
        !census_empty || census_tx_busy;

    wire predecessor_choice;
    assign predecessor_choice = (read_ptr < DEPTH) ?
        survivor_mem[read_ptr][trace_state[5:0]] : 1'b0;

    initial begin
        census_rd = {(CENSUS_AW+1){1'b0}};
        census_wr = {(CENSUS_AW+1){1'b0}};
        census_ones = {CENSUS_COUNT_W{1'b0}};
        census_shift = 64'd0;
        census_tx_busy = 1'b0;
        census_parity = 1'b0;
        census_bit = {CENSUS_BIT_W{1'b0}};
        for (census_i = 0; census_i < CENSUS_DEPTH; census_i = census_i + 1)
            census_mem[census_i] = 64'd0;
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            census_ones <= {CENSUS_COUNT_W{1'b0}};
        end else if (in_valid && in_ready) begin
            census_ones <= {CENSUS_COUNT_W{1'b0}};
        end else if (output_take) begin
            if (row_count == 64'd1) begin
                census_ones <= {CENSUS_COUNT_W{1'b0}};
            end else begin
                census_ones <= census_word[CENSUS_COUNT_W-1:0];
            end
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            census_rd <= {(CENSUS_AW+1){1'b0}};
            census_wr <= {(CENSUS_AW+1){1'b0}};
            for (census_i = 0; census_i < CENSUS_DEPTH; census_i = census_i + 1)
                census_mem[census_i] <= 64'd0;
        end else begin
            if (census_commit) begin
                census_mem[census_wr[CENSUS_AW-1:0]] <= census_word;
                if (census_wr[CENSUS_AW-1:0] == CENSUS_DEPTH-1)
                    census_wr <= {~census_wr[CENSUS_AW], {CENSUS_AW{1'b0}}};
                else
                    census_wr <= census_wr + 1'b1;
            end
            if (census_load) begin
                if (census_rd[CENSUS_AW-1:0] == CENSUS_DEPTH-1)
                    census_rd <= {~census_rd[CENSUS_AW], {CENSUS_AW{1'b0}}};
                else
                    census_rd <= census_rd + 1'b1;
            end
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            census_shift <= 64'd0;
            census_tx_busy <= 1'b0;
            census_bit <= {CENSUS_BIT_W{1'b0}};
            census_parity <= 1'b0;
        end else if (census_load) begin
            census_shift <= census_mem[census_rd[CENSUS_AW-1:0]];
            census_tx_busy <= 1'b1;
            census_bit <= {CENSUS_BIT_W{1'b0}};
            census_parity <= 1'b0;
        end else if (census_tx_busy) begin
            census_shift <= census_shift >> 1;
            if (census_bit == CENSUS_DATA_BITS) begin
                census_tx_busy <= 1'b0;
            end else begin
                census_parity <= census_parity ^ census_shift[0];
                census_bit <= census_bit + 1'b1;
            end
        end
    end

    always @(*) assert (
        (!census_commit || (!census_full && (census_word <= DEPTH))) &&
        (!census_tx_valid || (census_shift <= DEPTH)));

    genvar g;
    generate
        for (g = 64'd0; g < DEPTH; g = g + 64'd1) begin : survivor_rows
            assign population[g+64'd1] =
                population[g] + {63'd0, resident_rows[g]};

            initial survivor_mem[g] = 64'd0;

            always @(posedge clk or negedge rst_n) begin
                if (!rst_n)
                    survivor_mem[g] <= 64'd0;
                else if (in_valid && in_ready)
                    survivor_mem[g] <=
                        in_survivor_block[g*64'd64 +: 64];
            end
        end
    endgenerate
   initial begin
       fifo_rd = {(FIFO_AW+1){1'b0}};
       fifo_wr = {(FIFO_AW+1){1'b0}};
       stage_data = 64'd0;
       stage_valid = 1'b0;
       for (fifo_i = 0; fifo_i < FIFO_DEPTH; fifo_i = fifo_i + 1)
           decoded_fifo[fifo_i] = 64'd0;
   end
   always @(posedge clk or negedge rst_n) begin
       if (!rst_n) begin
           fifo_rd <= {(FIFO_AW+1){1'b0}};
           fifo_wr <= {(FIFO_AW+1){1'b0}};
           stage_data <= 64'd0;
           stage_valid <= 1'b0;
           for (fifo_i = 0; fifo_i < FIFO_DEPTH; fifo_i = fifo_i + 1)
               decoded_fifo[fifo_i] <= 64'd0;
       end else begin
           if (stage_ready) begin
               stage_valid <= !fifo_empty;
               if (!fifo_empty)
                   stage_data <= decoded_fifo[fifo_rd[FIFO_AW-1:0]];
           end
           if (trace_take) begin
               decoded_fifo[fifo_wr[FIFO_AW-1:0]] <= {63'd0, trace_state[0]};
               if (fifo_wr[FIFO_AW-1:0] == FIFO_DEPTH-1)
                   fifo_wr <= {~fifo_wr[FIFO_AW], {FIFO_AW{1'b0}}};
               else
                   fifo_wr <= fifo_wr + 1'b1;
           end
           if (fifo_pop) begin
               if (fifo_rd[FIFO_AW-1:0] == FIFO_DEPTH-1)
                   fifo_rd <= {~fifo_rd[FIFO_AW], {FIFO_AW{1'b0}}};
               else
                   fifo_rd <= fifo_rd + 1'b1;
           end
       end
   end

    initial begin
        resident_rows = 64'd0;
        row_count = 64'd0;
        read_ptr = 64'd0;
        trace_state = 64'd0;
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            resident_rows <= 64'd0;
            row_count <= 64'd0;
            read_ptr <= 64'd0;
            trace_state <= 64'd0;
        end else if (in_valid && in_ready) begin
            resident_rows <= ROW_MASK;
            row_count <= row_count + DEPTH;
            read_ptr <= DEPTH - 64'd1;
            trace_state <= {58'd0, in_terminal_state[5:0]};
       end else begin
           if (trace_take) begin
               resident_rows <= resident_rows & ~(64'd1 << read_ptr);
               if (read_ptr != 64'd0)
                   read_ptr <= read_ptr - 64'd1;
               trace_state <= {58'd0, predecessor_choice, trace_state[5:1]};
           end
           if (output_take)
               row_count <= row_count - 64'd1;
        end
    end

    // Globally, at most DEPTH survivor rows await decoded output.
    always @(*) assert (row_count <= DEPTH);
   always @(*) assert (!out_valid || (out_decoded <= 64'd1));
endmodule
