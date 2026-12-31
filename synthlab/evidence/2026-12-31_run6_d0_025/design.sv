module fetch_block_interleaver #(
    parameter integer DEPTH = 16,
    parameter integer COLS = 4
) (
    input  wire        clk,
    input  wire        in_valid,
    output wire        in_ready,
    input  wire [15:0] in_symbol,
    output wire        out_valid,
    input  wire        out_ready,
    output wire [15:0] out_symbol,
    output wire [15:0] out_ticket
);
    // Supported geometry: positive COLS dividing DEPTH, with DEPTH <= 65535.
    localparam integer ROWS = DEPTH / COLS;
    localparam [15:0] DEPTH_COUNT = DEPTH;
    localparam [15:0] COL_COUNT = COLS;
    localparam [15:0] ROW_COUNT = ROWS;

    reg [15:0] memory [0:DEPTH-1];
    reg [15:0] fill_count;
    reg [15:0] write_row, write_col;
    reg [15:0] read_row, read_col;
    reg [15:0] write_ticket;
    reg [15:0] block_base;
    reg [15:0] read_ticket;
    reg [15:0] sealed_ticket;
    reg window;

    wire [15:0] write_addr = write_row * COL_COUNT + write_col;
    wire [15:0] read_addr = read_row * COL_COUNT + read_col;
    wire [15:0] next_row_addr =
        (read_row + 16'd1) * COL_COUNT + read_col;

    wire next_row_exists =
        ((read_row + 16'd1) < ROW_COUNT) &&
        (next_row_addr < fill_count);
    wire next_col_exists =
        ((read_col + 16'd1) < COL_COUNT) &&
        ((read_col + 16'd1) < fill_count);

    assign out_valid = (fill_count != 16'd0);
    assign out_symbol = memory[read_addr];
    assign out_ticket = read_ticket;

    // Output transfers take priority, so acceptance and emission never overlap.
    assign in_ready = !window && (fill_count < DEPTH_COUNT) &&
                      !(out_valid && out_ready);

    wire in_fire = in_valid && in_ready;
    wire out_fire = out_valid && out_ready;
    wire [15:0] admission_distance = sealed_ticket - read_ticket;

    initial begin
        fill_count = 16'd0;
        write_row = 16'd0;
        write_col = 16'd0;
        read_row = 16'd0;
        read_col = 16'd0;
        write_ticket = 16'd0;
        block_base = 16'd0;
        read_ticket = 16'd0;
        sealed_ticket = 16'd0;
        window = 1'b0;
        for (integer k = 0; k < DEPTH; k = k + 1)
            memory[k] = 16'd0;
    end

    // A block is the row-major prefix accepted before its first output
    // transfer. That transfer seals the prefix. Column-major draining skips
    // unwritten cells, so even a single accepted symbol needs no later input.
    always @(posedge clk) begin
        if (in_fire) begin
            memory[write_addr] <= in_symbol;
            fill_count <= fill_count + 16'd1;
            write_ticket <= write_ticket + 16'd1;
            if (write_col == COL_COUNT - 16'd1) begin
                write_col <= 16'd0;
                write_row <= write_row + 16'd1;
            end else begin
                write_col <= write_col + 16'd1;
            end
        end else if (out_fire) begin
            // Q: the first output transfer records the earlier admissions.
            if (!window) begin
                sealed_ticket <= write_ticket;
                window <= 1'b1;
            end

            if (next_row_exists) begin
                read_row <= read_row + 16'd1;
                read_ticket <= read_ticket + COL_COUNT;
            end else if (next_col_exists) begin
                read_row <= 16'd0;
                read_col <= read_col + 16'd1;
                read_ticket <= read_ticket + 16'd1 -
                               (read_row * COL_COUNT);
            end else begin
                // R: the final output transfer closes this block's window.
                // For a singleton block, Q and R coincide.
                window <= 1'b0;
                fill_count <= 16'd0;
                write_row <= 16'd0;
                write_col <= 16'd0;
                read_row <= 16'd0;
                read_col <= 16'd0;
                block_base <= write_ticket;
                read_ticket <= write_ticket;
            end
        end
    end

    // Inside the sealed-block window, every observed output ticket must
    // precede the captured admission frontier by between one and DEPTH
    // admissions. Ticket subtraction intentionally wraps at sixteen bits.
    always @(posedge clk)
        if (window && out_valid)
            assert ((admission_distance != 16'd0) &&
                    (admission_distance <= DEPTH_COUNT));
endmodule