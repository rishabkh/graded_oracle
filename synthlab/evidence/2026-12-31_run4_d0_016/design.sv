module debug_stream_realigner #(
    parameter integer DEPTH = 32,
    parameter integer DATA_WIDTH = 32
) (
    input  wire                  clk,
    input  wire                  i_ce,
    input  wire                  scope_open,
    input  wire                  scope_close,

    input  wire                  in_valid,
    output wire                  in_ready,
    input  wire [DATA_WIDTH-1:0] in_data,
    input  wire [31:0]           in_nbytes,

    output wire                  out_valid,
    input  wire                  out_ready,
    output wire [DATA_WIDTH-1:0] out_data,
    output wire [31:0]           out_nbytes
);
    // DATA_WIDTH is a positive multiple of eight, with at least two lanes.
    // Accepted input beats contain in_nbytes low-order bytes. Output beats
    // contain the same byte stream, packed into low-order byte lanes.
    // A gap after the input queue drains autonomously flushes any residue.
    localparam integer BYTE_LANES = DATA_WIDTH / 8;
    localparam [31:0] CAPACITY = DEPTH;
    localparam [31:0] LANES = BYTE_LANES;
    localparam [31:0] RESIDUE_LIMIT = LANES - 32'd1;

    reg [DATA_WIDTH-1:0] data_mem [0:DEPTH-1];
    reg [31:0] len_mem [0:DEPTH-1];
    reg [31:0] rd_ptr;
    reg [31:0] wr_ptr;
    reg [31:0] fifo_count;

    reg [DATA_WIDTH-1:0] residue_data;
    reg [BYTE_LANES-1:0] residue_keep;
    reg [31:0] byte_offset;

    reg output_valid;
    reg [DATA_WIDTH-1:0] output_data;
    reg [31:0] output_nbytes;
    reg window;

    wire input_fire;
    wire output_space;
    wire process_head;
    wire flush_residue;
    wire [DATA_WIDTH-1:0] input_mask;
    wire [31:0] head_nbytes;
    wire [BYTE_LANES-1:0] head_keep;
    wire [(2*DATA_WIDTH)-1:0] merged_data;
    wire [(2*BYTE_LANES)-1:0] merged_keep;
    wire emits_full_word;

    assign in_ready = i_ce && (fifo_count < CAPACITY)
                    && (in_nbytes >= 32'd1) && (in_nbytes <= LANES);
    assign input_fire = in_valid && in_ready;
    assign input_mask = {DATA_WIDTH{1'b1}}
                      >> ((LANES - in_nbytes) << 32'd3);

    // The clock enable qualifies both interface handshakes.
    assign out_valid = i_ce && output_valid;
    assign out_data = output_data;
    assign out_nbytes = output_nbytes;
    assign output_space = !output_valid || out_ready;
    assign process_head = i_ce && output_space
                        && (fifo_count != 32'd0);
    assign flush_residue = i_ce && output_space
                         && (fifo_count == 32'd0)
                         && (residue_keep != {BYTE_LANES{1'b0}});

    assign head_nbytes = len_mem[rd_ptr];
    assign head_keep = {BYTE_LANES{1'b1}} >> (LANES - head_nbytes);

    // Shift an incoming bus beat past the carried low-order residue bytes.
    assign merged_data = {{DATA_WIDTH{1'b0}}, residue_data}
                       | ({{DATA_WIDTH{1'b0}}, data_mem[rd_ptr]}
                          << (byte_offset << 32'd3));
    assign merged_keep = {{BYTE_LANES{1'b0}}, residue_keep}
                       | ({{BYTE_LANES{1'b0}}, head_keep} << byte_offset);

    // Byte-valid geometry, rather than the binary offset, selects emission.
    assign emits_full_word = merged_keep[BYTE_LANES-1];

    // Combinational structural witnesses; none controls FIFO occupancy.
    wire [31:0] keep_population [0:BYTE_LANES];
    assign keep_population[0] = 32'd0;
    genvar lane;
    generate
        for (lane = 0; lane < BYTE_LANES; lane = lane + 1) begin : keep_weights
            assign keep_population[lane+1] = keep_population[lane]
                                            + {{31{1'b0}}, residue_keep[lane]};
        end
    endgenerate

    wire [DEPTH-1:0] occupied;
    wire [DEPTH-1:0] slot_ok;
    genvar slot;
    generate
        for (slot = 0; slot < DEPTH; slot = slot + 1) begin : storage_slots
            localparam [31:0] INDEX = slot;
            wire [31:0] distance_from_head;
            assign distance_from_head = (INDEX >= rd_ptr)
                                      ? INDEX - rd_ptr
                                      : CAPACITY - rd_ptr + INDEX;
            assign occupied[slot] = distance_from_head < fifo_count;
            assign slot_ok[slot] = !occupied[slot]
                                || ((len_mem[slot] >= 32'd1)
                                 && (len_mem[slot] <= LANES)
                                 && ((data_mem[slot]
                                      >> (len_mem[slot] << 32'd3))
                                     == {DATA_WIDTH{1'b0}}));
            initial begin
                data_mem[slot] = {DATA_WIDTH{1'b0}};
                len_mem[slot] = 32'd0;
            end
        end
    endgenerate

    initial begin
        rd_ptr = 32'd0;
        wr_ptr = 32'd0;
        fifo_count = 32'd0;
        residue_data = {DATA_WIDTH{1'b0}};
        residue_keep = {BYTE_LANES{1'b0}};
        byte_offset = 32'd0;
        output_valid = 1'b0;
        output_data = {DATA_WIDTH{1'b0}};
        output_nbytes = 32'd0;
        window = 1'b0;
    end

    always @(posedge clk) begin
        if (i_ce) begin
            // Q opens the scope; R closes it, with closing taking priority.
            if (scope_close)
                window <= 1'b0;
            else if (scope_open)
                window <= 1'b1;

            if (input_fire) begin
                data_mem[wr_ptr] <= in_data & input_mask;
                len_mem[wr_ptr] <= in_nbytes;
                if (wr_ptr == CAPACITY - 32'd1)
                    wr_ptr <= 32'd0;
                else
                    wr_ptr <= wr_ptr + 32'd1;
            end

            if (process_head) begin
                if (rd_ptr == CAPACITY - 32'd1)
                    rd_ptr <= 32'd0;
                else
                    rd_ptr <= rd_ptr + 32'd1;
            end

            case ({input_fire, process_head})
                2'b10: fifo_count <= fifo_count + 32'd1;
                2'b01: fifo_count <= fifo_count - 32'd1;
                default: begin end
            endcase

            if (output_valid && out_ready)
                output_valid <= 1'b0;

            if (process_head) begin
                if (emits_full_word) begin
                    output_valid <= 1'b1;
                    output_data <= merged_data[DATA_WIDTH-1:0];
                    output_nbytes <= LANES;
                    residue_data <= merged_data[(2*DATA_WIDTH)-1:DATA_WIDTH];
                    residue_keep <= merged_keep[(2*BYTE_LANES)-1:BYTE_LANES];
                    byte_offset <= byte_offset + head_nbytes - LANES;
                end else begin
                    residue_data <= merged_data[DATA_WIDTH-1:0];
                    residue_keep <= merged_keep[BYTE_LANES-1:0];
                    byte_offset <= byte_offset + head_nbytes;
                end
            end else if (flush_residue) begin
                // No subsequent input or receiver-ready is needed to create
                // a valid output when the output register is empty.
                output_valid <= 1'b1;
                output_data <= residue_data;
                output_nbytes <= byte_offset;
                residue_data <= {DATA_WIDTH{1'b0}};
                residue_keep <= {BYTE_LANES{1'b0}};
                byte_offset <= 32'd0;
            end
        end
    end

    // Between scope_open and scope_close, fewer than one whole word's
    // worth of bytes may remain in the realignment residue register.
    assert property (!window || (byte_offset <= RESIDUE_LIMIT));
endmodule
