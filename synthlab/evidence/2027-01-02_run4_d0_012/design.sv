module raster_frame_scanout #(
    parameter [31:0] LINE_PIXELS = 32'd8,
    parameter [31:0] FRAME_LINES = 32'd4
) (
    input  wire        clk,

    input  wire        frame_valid,
    output wire        frame_ready,
    input  wire [31:0] frame_base,
    input  wire [31:0] frame_stride,

    output wire        mem_read_en,
    output wire [31:0] mem_read_addr,
    input  wire [31:0] mem_read_data,

    output wire        pixel_valid,
    input  wire        pixel_ready,
    output logic [31:0] pixel_data,
    output wire [31:0] pixel_addr,
    output wire [31:0] pixel_line,
    output wire [31:0] pixel_column,
    output wire        pixel_last
);
    // Dimensions are positive. Addresses and stride use 32-bit word units;
    // address arithmetic wraps modulo 2^32.
    localparam [31:0] LAST_COL  = LINE_PIXELS - 32'd1;
    localparam [31:0] LAST_LINE = FRAME_LINES - 32'd1;

    typedef enum logic [0:0] {
        IDLE = 1'b0,
        SCAN = 1'b1
    } state_t;
    state_t state;

    logic [31:0] base_addr;
    logic [31:0] accepted_base_shadow;
    logic [31:0] stride_reg;
    logic [31:0] row_offset;
    logic [31:0] line_addr;
    logic [31:0] current_addr;
    logic [31:0] line_count;
    logic [31:0] column_count;

    wire last_column;
    wire [31:0] next_addr;

    assign frame_ready = (state == IDLE);
    assign pixel_valid = (state == SCAN);
    assign pixel_addr = current_addr;
    assign pixel_line = line_count;
    assign pixel_column = column_count;
    assign last_column = (column_count == LAST_COL);
    assign pixel_last = last_column && (line_count == LAST_LINE);

    assign next_addr = last_column
                     ? (current_addr + stride_reg - LAST_COL)
                     : (current_addr + 32'd1);

    // Zero-wait, combinational framebuffer read port. On an enabled edge,
    // mem_read_data is the word at mem_read_addr. The output pixel is buffered,
    // so neither its valid nor its data depends on receiver readiness.
    assign mem_read_addr = (state == IDLE) ? frame_base : next_addr;
    assign mem_read_en = (frame_valid && frame_ready)
                      || (pixel_valid && pixel_ready && !pixel_last);

    initial begin
        state = IDLE;
        base_addr = 32'd0;
        accepted_base_shadow = 32'd0;
        stride_reg = 32'd0;
        row_offset = 32'd0;
        line_addr = 32'd0;
        current_addr = 32'd0;
        line_count = 32'd0;
        column_count = 32'd0;
        pixel_data = 32'd0;
    end

    always @(posedge clk) begin
        case (state)
            IDLE: begin
                if (frame_valid && frame_ready) begin
                    base_addr <= frame_base;
                    accepted_base_shadow <= frame_base;
                    stride_reg <= frame_stride;
                    row_offset <= 32'd0;
                    line_addr <= frame_base;
                    current_addr <= frame_base;
                    line_count <= 32'd0;
                    column_count <= 32'd0;
                    pixel_data <= mem_read_data;
                    state <= SCAN;
                end
            end

            SCAN: begin
                if (pixel_valid && pixel_ready) begin
                    if (pixel_last) begin
                        state <= IDLE;
                    end else begin
                        pixel_data <= mem_read_data;
                        current_addr <= next_addr;
                        if (last_column) begin
                            column_count <= 32'd0;
                            line_count <= line_count + 32'd1;
                            row_offset <= row_offset + stride_reg;
                            line_addr <= line_addr + stride_reg;
                        end else begin
                            column_count <= column_count + 32'd1;
                        end
                    end
                end
            end
        endcase
    end

    // Every line's first displayed address traces back to the base captured
    // by the earlier accepted frame command, plus its accumulated row offset.
    always @(posedge clk)
        if (pixel_valid && (column_count == 32'd0))
            assert (pixel_addr == (accepted_base_shadow + row_offset));
endmodule
