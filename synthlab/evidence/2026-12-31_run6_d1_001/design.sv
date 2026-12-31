module pixel_request_egress #(
    parameter integer ENTRIES = 6,
    parameter integer DATA_W = 64
) (
    input  wire                         clk,
    input  wire                         rst_n,
    input  wire                         in_valid,
    output wire                         in_ready,
    input  wire [DATA_W-1:0]            in_data,
    output wire                         out_valid,
    input  wire                         out_ready,
    output reg  [DATA_W-1:0]            out_data,
    output reg  [ENTRIES-1:0]           live,
    output reg  [$clog2(ENTRIES+1)-1:0] used
);
    localparam integer COUNT_W = $clog2(ENTRIES + 1);
    reg [DATA_W-1:0] data [0:ENTRIES-1];
    reg [ENTRIES-1:0] head_mask;
    wire occupied = |live;
    integer pick;
    always @(*) begin
        head_mask = {ENTRIES{1'b0}};
        out_data = in_data;
        for (pick = 0; pick < ENTRIES; pick = pick + 1) begin
            if (live[pick]) begin
                head_mask = {ENTRIES{1'b0}};
                head_mask[pick] = 1'b1;
                out_data = data[pick];
            end
        end
    end
    assign out_valid = occupied || in_valid;
    assign in_ready = (used < ENTRIES) || out_ready;
    wire take = in_valid && in_ready;
    wire bypass = take && !occupied && out_ready;
    wire pop = occupied && out_ready;
    wire push = take && !bypass;
    wire [ENTRIES-1:0] survivors = live
        & ~(pop ? head_mask : {ENTRIES{1'b0}});
    wire [ENTRIES-1:0] next_live = push
        ? {survivors[ENTRIES-2:0], 1'b1} : survivors;
    integer init_entry;
    initial begin
        live = {ENTRIES{1'b0}};
        used = {COUNT_W{1'b0}};
        for (init_entry = 0; init_entry < ENTRIES; init_entry = init_entry + 1)
            data[init_entry] = {DATA_W{1'b0}};
    end
    integer entry;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            live <= {ENTRIES{1'b0}};
            used <= {COUNT_W{1'b0}};
            for (entry = 0; entry < ENTRIES; entry = entry + 1)
                data[entry] <= {DATA_W{1'b0}};
        end else begin
            if (push || pop)
                live <= next_live;
            case ({push, pop})
                2'b10: used <= used + 1'b1;
                2'b01: used <= used - 1'b1;
                default: used <= used;
            endcase
            if (push) begin
                data[0] <= in_data;
                for (entry = 1; entry < ENTRIES; entry = entry + 1)
                    data[entry] <= data[entry-1];
            end
        end
    end
endmodule

module pixel_request_shiftq #(
    parameter integer DEPTH = 64,
    parameter integer DATA_W = 64,
    parameter integer EGRESS_DEPTH = 6
) (
    input  wire                  clk,
    input  wire                  rst_n,
    input  wire                  in_valid,
    output wire                  in_ready,
    input  wire [DATA_W-1:0]     in_pixel_request,
    output wire                  out_valid,
    input  wire                  out_ready,
    output reg  [DATA_W-1:0]     out_pixel_request,
    output reg  [63:0]           pending_count,
    output wire [EGRESS_DEPTH-1:0] egress_live,
    output wire [$clog2(EGRESS_DEPTH+1)-1:0] egress_count
);
    // Supported DEPTH values are multiples of four from 4 through 64.
    localparam integer GROUP_SIZE = DEPTH / 4;
    localparam integer WEIGHT_W = $clog2(GROUP_SIZE + 1);
    localparam [63:0] GROUP_CAP = GROUP_SIZE;
    localparam [63:0] DEPTH_CAP = DEPTH;
    localparam [63:0] TOTAL_CAP = DEPTH + EGRESS_DEPTH;

    // Each accepted request shifts both its payload and its flight bit.
    // The highest occupied position is the oldest request.
    reg [DEPTH-1:0] flight;
    reg [DATA_W-1:0] payload [0:DEPTH-1];
    reg [63:0] group_count [0:3];
    reg armed;
    reg [DATA_W-1:0] flight_pixel;
    wire [DATA_W-1:0] egress_pixel;
    wire egress_ready;
    wire dispatch = (|flight) && egress_ready;
    pixel_request_egress #(
        .ENTRIES(EGRESS_DEPTH),
        .DATA_W(DATA_W)
    ) egress (
        .clk(clk),
        .rst_n(rst_n),
        .in_valid(|flight),
        .in_ready(egress_ready),
        .in_data(flight_pixel),
        .out_valid(out_valid),
        .out_ready(out_ready),
        .out_data(egress_pixel),
        .live(egress_live),
        .used(egress_count)
    );
    always @(*) begin
        out_pixel_request = egress_pixel;
    end

    reg [DEPTH-1:0] oldest_mask;
    integer scan;
    always @(*) begin
        oldest_mask = {DEPTH{1'b0}};
        flight_pixel = {DATA_W{1'b0}};
        for (scan = 0; scan < DEPTH; scan = scan + 1) begin
            if (flight[scan]) begin
                oldest_mask = {DEPTH{1'b0}};
                oldest_mask[scan] = 1'b1;
                flight_pixel = payload[scan];
            end
        end
    end

    assign in_ready = !flight[DEPTH-1] || egress_ready;

    wire accept = in_valid && in_ready;
    wire retire = out_valid && out_ready;
    wire [DEPTH-1:0] retire_mask = dispatch ? oldest_mask : {DEPTH{1'b0}};
    wire [DEPTH-1:0] after_retire = flight & ~retire_mask;
    wire [DEPTH-1:0] next_flight = accept
        ? {after_retire[DEPTH-2:0], 1'b1}
        : after_retire;

    function automatic [WEIGHT_W-1:0] count_group_bits;
        input [GROUP_SIZE-1:0] bits;
        integer bit_number;
        begin
            count_group_bits = {WEIGHT_W{1'b0}};
            for (bit_number = 0; bit_number < GROUP_SIZE; bit_number = bit_number + 1)
                count_group_bits = count_group_bits
                    + {{(WEIGHT_W-1){1'b0}}, bits[bit_number]};
        end
    endfunction

    wire [WEIGHT_W-1:0] group_weight [0:3];
    wire [3:0] group_enter;
    wire [3:0] group_leave;
    wire [3:0] group_retire;

    genvar g;
    generate
        for (g = 0; g < 4; g = g + 1) begin : group_wiring
            assign group_weight[g] = count_group_bits(
                flight[g*GROUP_SIZE +: GROUP_SIZE]);
            assign group_retire[g] = |retire_mask[g*GROUP_SIZE +: GROUP_SIZE];
            assign group_leave[g] = after_retire[(g+1)*GROUP_SIZE-1];
            if (g == 0) begin : first_group
                assign group_enter[g] = 1'b1;
            end else begin : later_group
                assign group_enter[g] = after_retire[g*GROUP_SIZE-1];
            end
        end
    endgenerate

    integer init_slot;
    integer init_group;
    initial begin
        flight = {DEPTH{1'b0}};
        pending_count = 64'd0;
        armed = 1'b0;
        for (init_slot = 0; init_slot < DEPTH; init_slot = init_slot + 1)
            payload[init_slot] = {DATA_W{1'b0}};
        for (init_group = 0; init_group < 4; init_group = init_group + 1)
            group_count[init_group] = 64'd0;
    end

    integer slot;
    integer bank;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            flight <= {DEPTH{1'b0}};
            pending_count <= 64'd0;
            armed <= 1'b0;
            for (slot = 0; slot < DEPTH; slot = slot + 1)
                payload[slot] <= {DATA_W{1'b0}};
            for (bank = 0; bank < 4; bank = bank + 1)
                group_count[bank] <= 64'd0;
        end else begin
            if (accept) begin
                armed <= 1'b1;
                payload[0] <= in_pixel_request;
                for (slot = 1; slot < DEPTH; slot = slot + 1)
                    payload[slot] <= payload[slot-1];
            end

            if (accept || dispatch || retire) begin
                flight <= next_flight;
                pending_count <= pending_count
                    + (accept ? 64'd1 : 64'd0)
                    - (retire ? 64'd1 : 64'd0);
                for (bank = 0; bank < 4; bank = bank + 1)
                    group_count[bank] <= group_count[bank]
                        - (group_retire[bank] ? 64'd1 : 64'd0)
                        + ((accept && group_enter[bank]) ? 64'd1 : 64'd0)
                        - ((accept && group_leave[bank]) ? 64'd1 : 64'd0);
            end
        end
    end

    always @(posedge clk)
        if (armed)
            assert (out_valid == (pending_count != 64'd0));
endmodule