module strided_word_mover #(
    parameter integer WORD_WIDTH = 32
) (
    input  wire                  clk,
    input  wire                  i_ce,

    input  wire                  i_cmd_valid,
    output wire                  o_cmd_ready,
    input  wire [WORD_WIDTH-1:0] i_src_base,
    input  wire [WORD_WIDTH-1:0] i_dst_base,
    input  wire [WORD_WIDTH-1:0] i_row_len,
    input  wire [WORD_WIDTH-1:0] i_row_count,
    input  wire [WORD_WIDTH-1:0] i_src_stride,
    input  wire [WORD_WIDTH-1:0] i_dst_stride,

    output wire                  o_rd_req_valid,
    input  wire                  i_rd_req_ready,
    output wire [WORD_WIDTH-1:0] o_rd_addr,

    input  wire                  i_rd_rsp_valid,
    output wire                  o_rd_rsp_ready,
    input  wire [WORD_WIDTH-1:0] i_rd_data,

    output wire                  o_wr_valid,
    input  wire                  i_wr_ready,
    output wire [WORD_WIDTH-1:0] o_wr_addr,
    output wire [WORD_WIDTH-1:0] o_wr_data,
    output wire                  o_busy
);
    localparam logic [WORD_WIDTH-1:0] ZERO = {WORD_WIDTH{1'b0}};
    localparam logic [WORD_WIDTH-1:0] ONE = {{(WORD_WIDTH-1){1'b0}}, 1'b1};

    typedef enum logic [1:0] {
        IDLE      = 2'd0,
        READ_REQ  = 2'd1,
        READ_WAIT = 2'd2,
        WRITE_REQ = 2'd3
    } state_t;
    state_t state;

    logic [WORD_WIDTH-1:0] row_len, row_count;
    logic [WORD_WIDTH-1:0] src_stride, dst_stride;
    logic [WORD_WIDTH-1:0] row, col;
    logic [WORD_WIDTH-1:0] src_origin, dst_origin;
    logic [WORD_WIDTH-1:0] src_row_base, dst_row_base;
    logic [WORD_WIDTH-1:0] src_row_disp, dst_row_disp;
    logic [WORD_WIDTH-1:0] src_ptr, dst_ptr;
    logic [WORD_WIDTH-1:0] src_progress, dst_progress;
    logic [WORD_WIDTH-1:0] issued_src, issued_dst;
    logic [WORD_WIDTH-1:0] issued_src_offset, issued_dst_offset;
    logic [WORD_WIDTH-1:0] write_data;

    // Addresses and strides are measured in words. Strides specify the
    // number of words skipped after each complete row. Address arithmetic
    // wraps at WORD_WIDTH bits. There is at most one outstanding read.
    // Empty rectangles are refused through command ready.
    assign o_cmd_ready = i_ce && (state == IDLE) &&
                         (i_row_len != ZERO) && (i_row_count != ZERO);
    assign o_busy = (state != IDLE);
    assign o_rd_req_valid = i_ce && (state == READ_REQ);
    assign o_rd_addr = src_ptr;
    assign o_rd_rsp_ready = i_ce && (state == READ_WAIT);
    assign o_wr_valid = i_ce && (state == WRITE_REQ);
    assign o_wr_addr = issued_dst;
    assign o_wr_data = write_data;

    initial begin
        state = IDLE;
        row_len = ONE;
        row_count = ONE;
        src_stride = ZERO;
        dst_stride = ZERO;
        row = ZERO;
        col = ZERO;
        src_origin = ZERO;
        dst_origin = ZERO;
        src_row_base = ZERO;
        dst_row_base = ZERO;
        src_row_disp = ZERO;
        dst_row_disp = ZERO;
        src_ptr = ZERO;
        dst_ptr = ZERO;
        src_progress = ZERO;
        dst_progress = ZERO;
        issued_src = ZERO;
        issued_dst = ZERO;
        issued_src_offset = ZERO;
        issued_dst_offset = ZERO;
        write_data = ZERO;
    end

    always @(posedge clk) begin
        if (i_ce) begin
            case (state)
                IDLE: begin
                    if (i_cmd_valid && o_cmd_ready) begin
                        row_len <= i_row_len;
                        row_count <= i_row_count;
                        src_stride <= i_src_stride;
                        dst_stride <= i_dst_stride;
                        row <= ZERO;
                        col <= ZERO;
                        // Shadows of the previously accepted descriptor.
                        src_origin <= i_src_base;
                        dst_origin <= i_dst_base;
                        src_row_base <= i_src_base;
                        dst_row_base <= i_dst_base;
                        src_row_disp <= ZERO;
                        dst_row_disp <= ZERO;
                        src_ptr <= i_src_base;
                        dst_ptr <= i_dst_base;
                        src_progress <= ZERO;
                        dst_progress <= ZERO;
                        state <= READ_REQ;
                    end
                end

                READ_REQ: begin
                    if (i_rd_req_ready) begin
                        // Record the accepted read and its descriptor-relative
                        // offsets before waiting for its data or issuing a write.
                        issued_src <= src_ptr;
                        issued_dst <= dst_ptr;
                        issued_src_offset <= src_progress;
                        issued_dst_offset <= dst_progress;
                        state <= READ_WAIT;
                    end
                end

                READ_WAIT: begin
                    if (i_rd_rsp_valid) begin
                        write_data <= i_rd_data;
                        state <= WRITE_REQ;
                    end
                end

                WRITE_REQ: begin
                    if (i_wr_ready) begin
                        if ((col == row_len - ONE) &&
                            (row == row_count - ONE)) begin
                            state <= IDLE;
                        end else begin
                            state <= READ_REQ;
                            if (col == row_len - ONE) begin
                                row <= row + ONE;
                                col <= ZERO;
                                src_row_base <= src_row_base + row_len + src_stride;
                                dst_row_base <= dst_row_base + row_len + dst_stride;
                                src_ptr <= src_row_base + row_len + src_stride;
                                dst_ptr <= dst_row_base + row_len + dst_stride;
                                src_row_disp <= src_row_disp + row_len + src_stride;
                                dst_row_disp <= dst_row_disp + row_len + dst_stride;
                                src_progress <= src_row_disp + row_len + src_stride;
                                dst_progress <= dst_row_disp + row_len + dst_stride;
                            end else begin
                                col <= col + ONE;
                                src_ptr <= src_ptr + ONE;
                                dst_ptr <= dst_ptr + ONE;
                                src_progress <= src_progress + ONE;
                                dst_progress <= dst_progress + ONE;
                            end
                        end
                    end
                end
            endcase
        end
    end

    // Every outstanding word must refer back to the descriptor accepted
    // earlier, using offsets saved when its read request was accepted.
    always @(*) begin
        if ((state == READ_WAIT) || (state == WRITE_REQ))
            assert ((issued_src == src_origin + issued_src_offset) &&
                    (issued_dst == dst_origin + issued_dst_offset));
    end
endmodule
