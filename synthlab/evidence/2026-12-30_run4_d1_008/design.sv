module burst_dbi_fifo #(
    parameter integer DATA_BITS = 16,
    parameter integer DEPTH = 2,
    parameter integer RESERVOIR_DEPTH = 6
) (
    input  wire                 clk,
    input  wire                 in_valid,
    output wire                 in_ready,
    input  wire [DATA_BITS-1:0]  in_data,
    input  wire                 in_last,
    output wire                 out_valid,
    input  wire                 out_ready,
    output wire [DATA_BITS-1:0]  out_encoded,
    output wire [1:0]           out_dbi,
    output wire [DATA_BITS-1:0]  out_data,
    output wire                 out_last,
    output wire [$clog2(RESERVOIR_DEPTH):0] reservoir_used
);
    // Two equal DBI lanes: two byte lanes at the default word width.
    localparam integer LANE_BITS = DATA_BITS / 2;
    localparam [15:0] HALF_LANE = LANE_BITS / 16'd2;
    localparam [15:0] MIN_ONES = LANE_BITS - HALF_LANE;
    localparam [15:0] DEPTH_COUNT = DEPTH;
    localparam integer R_ADDR_BITS = $clog2(RESERVOIR_DEPTH);
    localparam [R_ADDR_BITS-1:0] R_LAST = RESERVOIR_DEPTH - 1;
    localparam [R_ADDR_BITS:0] R_CAPACITY = RESERVOIR_DEPTH;


    reg [DATA_BITS-1:0] data_mem [0:DEPTH-1];
    reg [1:0] dbi_mem [0:DEPTH-1];
    reg last_mem [0:DEPTH-1];
    reg [15:0] count;
    reg before_first_burst_end;
    reg [DATA_BITS-1:0] reservoir_delta [0:RESERVOIR_DEPTH-1];
    reg [1:0] reservoir_dbi [0:RESERVOIR_DEPTH-1];
    reg reservoir_last [0:RESERVOIR_DEPTH-1];
    reg [R_ADDR_BITS:0] reservoir_read;
    reg [R_ADDR_BITS:0] reservoir_write;
    reg [DATA_BITS-1:0] encode_history;

    function automatic [R_ADDR_BITS:0] reservoir_next;
        input [R_ADDR_BITS:0] ptr;
        begin
            if (ptr[R_ADDR_BITS-1:0] == R_LAST)
                reservoir_next = {!ptr[R_ADDR_BITS], {R_ADDR_BITS{1'b0}}};
            else
                reservoir_next = ptr + {{R_ADDR_BITS{1'b0}}, 1'b1};
        end
    endfunction


    function automatic [15:0] lane_ones;
        input [LANE_BITS-1:0] lane;
        integer b;
        begin
            lane_ones = 16'd0;
            for (b = 0; b < LANE_BITS; b = b + 1)
                lane_ones = lane_ones + {{15{1'b0}}, lane[b]};
        end
    endfunction

    wire [1:0] incoming_dbi;
    wire [DATA_BITS-1:0] incoming_encoded;
    wire push;
    wire pop;
    wire reservoir_empty;
    wire reservoir_full;
    wire reservoir_accept;
    wire [15:0] tail_slot;
    wire [DATA_BITS-1:0] refill_encoded;
    wire [1:0] refill_dbi;
    wire refill_last;


    // Invert exactly when more than half of a lane would be low.
    assign incoming_dbi[0] =
        lane_ones(in_data[LANE_BITS-1:0]) < MIN_ONES;
    assign incoming_dbi[1] =
        lane_ones(in_data[DATA_BITS-1:LANE_BITS]) < MIN_ONES;
    assign incoming_encoded = in_data ^
        {{LANE_BITS{incoming_dbi[1]}}, {LANE_BITS{incoming_dbi[0]}}};
    assign reservoir_empty = (reservoir_read == reservoir_write);
    assign reservoir_full =
        (reservoir_read[R_ADDR_BITS-1:0] == reservoir_write[R_ADDR_BITS-1:0]) &&
        (reservoir_read[R_ADDR_BITS] != reservoir_write[R_ADDR_BITS]);
    assign reservoir_used =
        (reservoir_write[R_ADDR_BITS] == reservoir_read[R_ADDR_BITS]) ?
        ({1'b0, reservoir_write[R_ADDR_BITS-1:0]} -
         {1'b0, reservoir_read[R_ADDR_BITS-1:0]}) :
        (R_CAPACITY - {1'b0, reservoir_read[R_ADDR_BITS-1:0]} +
         {1'b0, reservoir_write[R_ADDR_BITS-1:0]});
    assign reservoir_accept = in_valid && in_ready;
    assign tail_slot = (count != 16'd0) ? count - 16'd1 : 16'd0;
    assign refill_encoded = data_mem[tail_slot] ^
        reservoir_delta[reservoir_read[R_ADDR_BITS-1:0]];
    assign refill_dbi =
        reservoir_dbi[reservoir_read[R_ADDR_BITS-1:0]];
    assign refill_last =
        reservoir_last[reservoir_read[R_ADDR_BITS-1:0]];


    assign out_valid = (count != 16'd0);
    assign pop = out_valid && out_ready;
    assign push = !reservoir_empty && ((count < DEPTH_COUNT) || pop);
    assign in_ready = !reservoir_full || push;

    // The head is visible without waiting for receiver readiness.
    assign out_encoded = data_mem[0];
    assign out_dbi = dbi_mem[0];
    assign out_last = last_mem[0];
    // Restore the original word on the read side.
    assign out_data = out_encoded ^
        {{LANE_BITS{out_dbi[1]}}, {LANE_BITS{out_dbi[0]}}};

    initial begin
        count = 16'd0;
        before_first_burst_end = 1'b1;
        reservoir_read = {(R_ADDR_BITS+1){1'b0}};
        reservoir_write = {(R_ADDR_BITS+1){1'b0}};
        encode_history = {DATA_BITS{1'b1}};
    end

    integer r_init;
    initial begin
        for (r_init = 0; r_init < RESERVOIR_DEPTH; r_init = r_init + 1) begin
            reservoir_delta[r_init] = {DATA_BITS{1'b0}};
            reservoir_dbi[r_init] = 2'b00;
            reservoir_last[r_init] = 1'b0;
        end
    end

    // These combinational predicates describe legal stored DBI codewords.
    // An asserted DBI flag also excludes a tied, exactly-half-ones lane.
    wire [DEPTH-1:0] slot_dbi_legal;
    genvar g;
    generate
        for (g = 0; g < DEPTH; g = g + 1) begin : slots
            wire [15:0] low_ones;
            wire [15:0] high_ones;
            assign low_ones = lane_ones(data_mem[g][LANE_BITS-1:0]);
            assign high_ones = lane_ones(data_mem[g][DATA_BITS-1:LANE_BITS]);
            assign slot_dbi_legal[g] =
                (low_ones >= MIN_ONES) &&
                (high_ones >= MIN_ONES) &&
                (!dbi_mem[g][0] || (low_ones > HALF_LANE)) &&
                (!dbi_mem[g][1] || (high_ones > HALF_LANE));
            initial begin
                data_mem[g] = {DATA_BITS{1'b1}};
                dbi_mem[g] = 2'b00;
                last_mem[g] = 1'b0;
            end
        end
    endgenerate

    always @(posedge clk) begin
        if (reservoir_accept) begin
            reservoir_delta[reservoir_write[R_ADDR_BITS-1:0]] <=
                incoming_encoded ^ encode_history;
            reservoir_dbi[reservoir_write[R_ADDR_BITS-1:0]] <=
                incoming_dbi;
            reservoir_last[reservoir_write[R_ADDR_BITS-1:0]] <=
                in_last;
            encode_history <= incoming_encoded;
            reservoir_write <= reservoir_next(reservoir_write);
        end
        if (push)
            reservoir_read <= reservoir_next(reservoir_read);
    end


    integer s;
    always @(posedge clk) begin
        // Shift only when the receiver actually consumes the head.
        if (pop) begin
            for (s = 0; s < DEPTH-1; s = s + 1) begin
                if (s + 1 < count) begin
                data_mem[s] <= data_mem[s+1];
                dbi_mem[s] <= dbi_mem[s+1];
                last_mem[s] <= last_mem[s+1];
                end
            end
        end

        // A simultaneous dequeue frees the last occupied position.
        if (push) begin
            if (pop) begin
                data_mem[count - 16'd1] <= refill_encoded;
                dbi_mem[count - 16'd1] <= refill_dbi;
                last_mem[count - 16'd1] <= refill_last;
            end else begin
                data_mem[count] <= refill_encoded;
                dbi_mem[count] <= refill_dbi;
                last_mem[count] <= refill_last;
            end
        end

        case ({push, pop})
            2'b10: count <= count + 16'd1;
            2'b01: count <= count - 16'd1;
            default: begin end
        endcase

        // Scope ends permanently at the first accepted burst-end beat.
        if (reservoir_accept && in_last)
            before_first_burst_end <= 1'b0;
    end

    always @(posedge clk) begin
        if (push) begin
            assert ((!refill_dbi[0] ||
                     (lane_ones(refill_encoded[LANE_BITS-1:0]) > HALF_LANE)) &&
                    (!refill_dbi[1] ||
                     (lane_ones(refill_encoded[DATA_BITS-1:LANE_BITS]) > HALF_LANE)));
        end
    end

    wire low_lane_low_majority;
    wire high_lane_low_majority;
    assign low_lane_low_majority =
        lane_ones(out_encoded[LANE_BITS-1:0]) < MIN_ONES;
    assign high_lane_low_majority =
        lane_ones(out_encoded[DATA_BITS-1:LANE_BITS]) < MIN_ONES;

    // Absence: a valid driven beat never has a low-majority lane.
    always @(posedge clk) begin
        if (before_first_burst_end) begin
            assert (!(out_valid && low_lane_low_majority));
            assert (!(out_valid && high_lane_low_majority));
        end
    end
endmodule
