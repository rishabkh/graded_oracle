module cell_report_age_cam #(
    parameter integer ENTRIES = 32,
    parameter [63:0] MARKER_CELL = 64'hffffffffffffffff
) (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        in_valid,
    output wire        in_ready,
    input  wire [63:0] in_cell,
    output wire        out_valid,
    input  wire        out_ready,
    output wire [63:0] out_cell,
    output wire [63:0] out_stamp,
    output reg  [63:0] resident_count,
    output reg  [63:0] bank_low_count,
    output reg  [63:0] bank_high_count
);
    // Two physical banks; the default gives sixteen entries per bank.
    localparam integer LOW_ENTRIES = ENTRIES / 2;
    localparam integer INDEX_W = (ENTRIES <= 2) ? 1 : $clog2(ENTRIES);
    localparam [63:0] CAPACITY = ENTRIES;

    reg [63:0] cell_mem [0:ENTRIES-1];
    reg [63:0] stamp_mem [0:ENTRIES-1];
    reg [ENTRIES-1:0] valid_bits;
    reg [63:0] next_stamp;
    reg before_first_marker;

    reg free_found;
    reg oldest_found;
    reg key_present;
    reg [INDEX_W-1:0] free_index;
    reg [INDEX_W-1:0] oldest_index;
    reg [63:0] oldest_cell;
    reg [63:0] oldest_stamp;

    // Each population expression examines only one physical bank.
    reg [63:0] lower_population;
    reg [63:0] upper_population;
    integer population_index;
    always @* begin
        lower_population = 64'd0;
        upper_population = 64'd0;
        for (population_index = 0;
             population_index < LOW_ENTRIES;
             population_index = population_index + 1)
            lower_population = lower_population
                + {{63{1'b0}}, valid_bits[population_index]};
        for (population_index = LOW_ENTRIES;
             population_index < ENTRIES;
             population_index = population_index + 1)
            upper_population = upper_population
                + {{63{1'b0}}, valid_bits[population_index]};
    end

    // Associative membership check, free-slot search, and oldest-entry report.
    integer scan_index;
    always @* begin
        free_found = 1'b0;
        oldest_found = 1'b0;
        key_present = 1'b0;
        free_index = {INDEX_W{1'b0}};
        oldest_index = {INDEX_W{1'b0}};
        oldest_cell = 64'd0;
        oldest_stamp = 64'd0;
        for (scan_index = 0; scan_index < ENTRIES;
             scan_index = scan_index + 1) begin
            if (valid_bits[scan_index]) begin
                if (cell_mem[scan_index] == in_cell)
                    key_present = 1'b1;
                if (!oldest_found || stamp_mem[scan_index] < oldest_stamp) begin
                    oldest_found = 1'b1;
                    oldest_index = scan_index;
                    oldest_cell = cell_mem[scan_index];
                    oldest_stamp = stamp_mem[scan_index];
                end
            end else if (!free_found) begin
                free_found = 1'b1;
                free_index = scan_index;
            end
        end
    end

    // Duplicate keys and full storage apply back-pressure, never overwrite.
    // Stop allocating before timestamp wrap; draining the CAM restarts time.
    assign in_ready = free_found && !key_present
                   && (next_stamp != 64'hffffffffffffffff);
    assign out_valid = oldest_found;
    assign out_cell = oldest_cell;
    assign out_stamp = oldest_stamp;

    wire push = in_valid && in_ready;
    wire pop = out_valid && out_ready;
    wire push_low = push && (free_index < LOW_ENTRIES);
    wire push_high = push && (free_index >= LOW_ENTRIES);
    wire pop_low = pop && (oldest_index < LOW_ENTRIES);
    wire pop_high = pop && (oldest_index >= LOW_ENTRIES);

    integer initial_index;
    initial begin
        valid_bits = {ENTRIES{1'b0}};
        resident_count = 64'd0;
        bank_low_count = 64'd0;
        bank_high_count = 64'd0;
        next_stamp = 64'd0;
        before_first_marker = 1'b1;
        for (initial_index = 0; initial_index < ENTRIES;
             initial_index = initial_index + 1) begin
            cell_mem[initial_index] = 64'd0;
            stamp_mem[initial_index] = 64'd0;
        end
    end

    integer reset_index;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            valid_bits <= {ENTRIES{1'b0}};
            resident_count <= 64'd0;
            bank_low_count <= 64'd0;
            bank_high_count <= 64'd0;
            next_stamp <= 64'd0;
            before_first_marker <= 1'b1;
            for (reset_index = 0; reset_index < ENTRIES;
                 reset_index = reset_index + 1) begin
                cell_mem[reset_index] <= 64'd0;
                stamp_mem[reset_index] <= 64'd0;
            end
        end else begin
            if (pop)
                valid_bits[oldest_index] <= 1'b0;
            if (push) begin
                valid_bits[free_index] <= 1'b1;
                cell_mem[free_index] <= in_cell;
                stamp_mem[free_index] <= next_stamp;
            end

            case ({push, pop})
                2'b10: resident_count <= resident_count + 64'd1;
                2'b01: resident_count <= resident_count - 64'd1;
                default: begin end
            endcase
            case ({push_low, pop_low})
                2'b10: bank_low_count <= bank_low_count + 64'd1;
                2'b01: bank_low_count <= bank_low_count - 64'd1;
                default: begin end
            endcase
            case ({push_high, pop_high})
                2'b10: bank_high_count <= bank_high_count + 64'd1;
                2'b01: bank_high_count <= bank_high_count - 64'd1;
                default: begin end
            endcase

            if (push)
                next_stamp <= next_stamp + 64'd1;
            else if (pop && resident_count == 64'd1)
                next_stamp <= 64'd0;

            if (pop && out_cell == MARKER_CELL)
                before_first_marker <= 1'b0;
        end
    end

    // Bounded existence before the first marker cell is reported.
    assert property (!before_first_marker || resident_count <= CAPACITY);
endmodule