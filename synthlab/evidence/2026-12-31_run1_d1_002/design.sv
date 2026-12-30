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
    output wire out_last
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
   assign in_ready = (row_count == 64'd0);
   assign out_valid = stage_valid;
   assign out_decoded = stage_data;
   assign out_last = out_valid && (row_count == 64'd1);

    wire predecessor_choice;
    assign predecessor_choice = (read_ptr < DEPTH) ?
        survivor_mem[read_ptr][trace_state[5:0]] : 1'b0;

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
