module retirement_ticket_journal #(
    parameter integer ENTRIES = 6,
    parameter integer PTR_W = $clog2(ENTRIES),
    parameter integer CREDIT_W = $clog2(ENTRIES + 1)
) (
    input  wire                       clk,
    input  wire                       rst_n,
    input  wire                       i_valid,
    output wire                       i_ready,
    input  wire [31:0]                i_ticket,
    output wire                       o_valid,
    input  wire                       o_ready,
    output wire [31:0]                o_ticket,
    output reg  [PTR_W-1:0]           o_read_slot,
    output reg  [PTR_W-1:0]           o_write_slot,
    output reg  [CREDIT_W-1:0]        o_free,
    output wire [ENTRIES*32-1:0]      o_records
);
    localparam [PTR_W-1:0] LAST_SLOT = ENTRIES - 1;
    localparam [CREDIT_W-1:0] CAPACITY = ENTRIES;
    reg [31:0] ticket_mem [0:ENTRIES-1];
    wire push = i_valid && i_ready;
    wire pop = o_valid && o_ready;
    assign i_ready = (o_free != 0);
    assign o_valid = (o_free != CAPACITY);
    assign o_ticket = ticket_mem[o_read_slot];
    initial begin
        o_read_slot = 0;
        o_write_slot = 0;
        o_free = CAPACITY;
        for (integer n = 0; n < ENTRIES; n = n + 1)
            ticket_mem[n] = 32'd0;
    end
    genvar g;
    generate
        for (g = 0; g < ENTRIES; g = g + 1) begin : records
            assign o_records[g*32 +: 32] = ticket_mem[g];
        end
    endgenerate
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            o_read_slot <= 0;
            o_write_slot <= 0;
            o_free <= CAPACITY;
            for (integer n = 0; n < ENTRIES; n = n + 1)
                ticket_mem[n] <= 32'd0;
        end else begin
            case ({push, pop})
                2'b10: o_free <= o_free - 1'b1;
                2'b01: o_free <= o_free + 1'b1;
                default: begin end
            endcase
            if (push) begin
                ticket_mem[o_write_slot] <= i_ticket;
                o_write_slot <= (o_write_slot == LAST_SLOT)
                    ? 0 : o_write_slot + 1'b1;
            end
            if (pop)
                o_read_slot <= (o_read_slot == LAST_SLOT)
                    ? 0 : o_read_slot + 1'b1;
        end
    end
endmodule

module instruction_retirement_fifo #(
    parameter [31:0] DEPTH = 32'd3,
    parameter integer JOURNAL_DEPTH = 6
) (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        in_valid,
    output wire        in_ready,
    input  wire        in_flag,
    input  wire [31:0] in_data,
    output wire [31:0] in_ticket,
    output wire        out_valid,
    input  wire        out_ready,
    output wire        out_flag,
    output wire [31:0] out_data,
    output wire [31:0] out_ticket,
    output wire        full,
    output wire        empty,
    output wire [$clog2(JOURNAL_DEPTH+1)-1:0] ticket_credits
);

    reg [31:0] data_mem [32'd0:DEPTH-32'd1];
    reg        flag_mem [32'd0:DEPTH-32'd1];

    // Logical FIFO pointers and history counters wrap modulo 2^32.
    reg [31:0] write_ptr;
    reg [31:0] read_ptr;
    reg [31:0] occupancy;

    // Separate physical cursors support a non-power-of-two storage depth,
    // including across wraparound of the logical pointers.
    reg [31:0] write_slot;
    reg [31:0] read_slot;

    // Shadows of earlier accepted instructions, separated by opcode class.
    reg [31:0] accepted_mov_shadow;
    reg [31:0] accepted_flag_shadow;
    reg [31:0] retired_mov;
    reg [31:0] retired_flag;
    reg        scope_active;

    wire take_in;
    wire take_out;

    localparam integer JOURNAL_PTR_W = $clog2(JOURNAL_DEPTH);
    localparam integer JOURNAL_CREDIT_W = $clog2(JOURNAL_DEPTH + 1);
    wire ticket_ready, ticket_valid;
    wire [31:0] ticket_head;
    wire [JOURNAL_PTR_W-1:0] ticket_read_slot, ticket_write_slot;
    wire [JOURNAL_DEPTH*32-1:0] ticket_records;
    wire [JOURNAL_CREDIT_W-1:0] ticket_pending = JOURNAL_DEPTH - ticket_credits;

    // Reserve data storage and its acceptance-ticket record together.
    retirement_ticket_journal #(.ENTRIES(JOURNAL_DEPTH)) ticket_journal (
        .clk(clk), .rst_n(rst_n),
        .i_valid(in_valid && !full), .i_ready(ticket_ready),
        .i_ticket(write_ptr),
        .o_valid(ticket_valid), .o_ready(out_ready && !empty),
        .o_ticket(ticket_head),
        .o_read_slot(ticket_read_slot), .o_write_slot(ticket_write_slot),
        .o_free(ticket_credits), .o_records(ticket_records)
    );

    assign full       = (occupancy == DEPTH);
    assign empty      = (occupancy == 32'd0);
    assign in_ready   = !full && ticket_ready;
    assign out_valid  = !empty && ticket_valid;
    assign take_in    = in_valid && in_ready;
    assign take_out   = out_valid && out_ready;

    assign in_ticket  = write_ptr;
    assign out_ticket = ticket_head;
    assign out_data   = data_mem[read_slot];
    assign out_flag   = flag_mem[read_slot];

    // The independently stored tag must accompany the retiring instruction.
    always @(*) begin
        if (take_out)
            assert (out_ticket == read_ptr);
    end

    initial begin
        write_ptr            = 32'd0;
        read_ptr             = 32'd0;
        occupancy            = 32'd0;
        write_slot           = 32'd0;
        read_slot            = 32'd0;
        accepted_mov_shadow  = 32'd0;
        accepted_flag_shadow = 32'd0;
        retired_mov          = 32'd0;
        retired_flag         = 32'd0;
        scope_active         = 1'b0;
        for (integer n = 32'd0; n < DEPTH; n = n + 32'd1) begin
            data_mem[n] = 32'd0;
            flag_mem[n] = 1'b0;
        end
    end

    // With reset inactive, in_valid=0 and out_ready=0 freeze all state.
    // A full FIFO refuses input explicitly, even when an output is consumed.
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            write_ptr            <= 32'd0;
            read_ptr             <= 32'd0;
            occupancy            <= 32'd0;
            write_slot           <= 32'd0;
            read_slot            <= 32'd0;
            accepted_mov_shadow  <= 32'd0;
            accepted_flag_shadow <= 32'd0;
            retired_mov          <= 32'd0;
            retired_flag         <= 32'd0;
            scope_active         <= 1'b0;
            for (integer n = 32'd0; n < DEPTH; n = n + 32'd1) begin
                data_mem[n] <= 32'd0;
                flag_mem[n] <= 1'b0;
            end
        end else begin
            case ({take_in, take_out})
                2'b10: occupancy <= occupancy + 32'd1;
                2'b01: occupancy <= occupancy - 32'd1;
                default: begin end
            endcase

            if (take_in) begin
                data_mem[write_slot] <= in_data;
                flag_mem[write_slot] <= in_flag;
                write_ptr <= write_ptr + 32'd1;
                if (write_slot == DEPTH - 32'd1)
                    write_slot <= 32'd0;
                else
                    write_slot <= write_slot + 32'd1;

                if (in_flag) begin
                    accepted_flag_shadow <= accepted_flag_shadow + 32'd1;
                    // Q: accept FLAG with bit zero set.
                    // R: accept FLAG with bit zero clear.
                    // Without another FLAG, the window remains latched.
                    scope_active <= in_data[0];
                end else begin
                    accepted_mov_shadow <= accepted_mov_shadow + 32'd1;
                end
            end

            if (take_out) begin
                read_ptr <= read_ptr + 32'd1;
                if (read_slot == DEPTH - 32'd1)
                    read_slot <= 32'd0;
                else
                    read_slot <= read_slot + 32'd1;

                if (out_flag)
                    retired_flag <= retired_flag + 32'd1;
                else
                    retired_mov <= retired_mov + 32'd1;
            end
        end
    end

    // Precedence within the latched window: offering an instruction for
    // retirement requires an earlier acceptance not yet matched by retirement.
    // All history sums use the same 32-bit modular arithmetic as the tickets.
    always @(*) begin
        assert (!(scope_active && out_valid) ||
                ((accepted_mov_shadow + accepted_flag_shadow) !=
                 (retired_mov + retired_flag)));
    end

endmodule
