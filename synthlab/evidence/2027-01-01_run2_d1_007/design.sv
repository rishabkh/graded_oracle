module reciprocal_response_queue #(
    parameter DEPTH = 4,
    parameter PTR_W = $clog2(DEPTH),
    parameter COUNT_W = $clog2(DEPTH + 1)
) (
    input wire clk, rst_n, ce,
    input wire in_valid,
    output wire in_ready,
    input wire [31:0] in_data, in_ticket,
    output wire out_valid,
    input wire out_ready,
    output wire [31:0] out_data, out_ticket,
    output reg [COUNT_W-1:0] count,
    output reg [PTR_W-1:0] rd_ptr, wr_ptr,
    output reg [31:0] retired,
    output reg [DEPTH*32-1:0] tickets
);
    reg [31:0] data [0:DEPTH-1];
    reg [31:0] ticket [0:DEPTH-1];
    wire push, pop;
    integer i, j;
    assign in_ready = rst_n && ce && (count < DEPTH);
    assign out_valid = ce && (count != 0);
    assign out_data = data[rd_ptr];
    assign out_ticket = ticket[rd_ptr];
    assign push = in_valid && in_ready;
    assign pop = out_valid && out_ready;
    always @(*) begin
        for (j = 0; j < DEPTH; j = j + 1)
            tickets[32*j +: 32] = ticket[j];
    end
    initial begin
        count = {COUNT_W{1'b0}};
        rd_ptr = {PTR_W{1'b0}};
        wr_ptr = {PTR_W{1'b0}};
        retired = 32'd0;
        for (i = 0; i < DEPTH; i = i + 1) begin
            data[i] = 32'd0;
            ticket[i] = 32'd0;
        end
    end
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            count <= {COUNT_W{1'b0}};
            rd_ptr <= {PTR_W{1'b0}};
            wr_ptr <= {PTR_W{1'b0}};
            retired <= 32'd0;
            for (i = 0; i < DEPTH; i = i + 1) begin
                data[i] <= 32'd0;
                ticket[i] <= 32'd0;
            end
        end else if (ce) begin
            case ({push, pop})
                2'b10: count <= count + 1'b1;
                2'b01: count <= count - 1'b1;
                default: count <= count;
            endcase
            if (push) begin
                data[wr_ptr] <= in_data;
                ticket[wr_ptr] <= in_ticket;
                wr_ptr <= (wr_ptr == DEPTH - 1) ?
                          {PTR_W{1'b0}} : wr_ptr + 1'b1;
            end
            if (pop) begin
                rd_ptr <= (rd_ptr == DEPTH - 1) ?
                          {PTR_W{1'b0}} : rd_ptr + 1'b1;
                retired <= retired + 32'd1;
            end
        end
    end
endmodule

module cache_weight_reciprocal #(
    parameter [31:0] ITERATIONS = 32'd4,
    parameter RESPONSE_DEPTH = 4
) (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        ce,
    input  wire        req_valid,
    output wire        req_ready,
    input  wire [31:0] req_x,
    input  wire [31:0] req_seed,
    output wire        resp_valid,
    input  wire        resp_ready,
    output reg  [31:0] resp_reciprocal,
    output reg  [31:0] completed_requests,
    output wire [31:0] monitor_ops,
    output wire [31:0] monitor_multiplies,
    output wire [31:0] response_ticket,
    output wire [31:0] retired_requests,
    output wire [$clog2(RESPONSE_DEPTH+1)-1:0] buffered_responses
);
    // Reciprocal refinement for cache-service weighting.
    // ITERATIONS must be at least one. Requests supply a Q2.30 operand
    // and an initial Q2.30 reciprocal estimate. Each iteration computes
    // y_next = y * (2 - x*y), truncating each product back to 32 bits.
    // Arithmetic is defined for every input encoding; no accuracy claim
    // is made for operands or seeds outside the useful numerical range.
    reg active;
    reg pending;
    reg [31:0] phase;
    reg [31:0] iteration;
    reg [31:0] x_reg;
    reg [31:0] estimate;
    reg [31:0] xy_scaled;
    reg [31:0] correction;

    // Cumulative hardware-work telemetry, modulo 2^32.
    reg [31:0] mul_steps;
    reg [31:0] corr_steps;
    reg [31:0] update_steps;
    reg [31:0] finish_reciprocal;
    wire fifo_ready;
    wire [31:0] queued_reciprocal;
    wire [$clog2(RESPONSE_DEPTH)-1:0] fifo_rd, fifo_wr;
    wire [RESPONSE_DEPTH*32-1:0] fifo_tickets;

    reciprocal_response_queue #(.DEPTH(RESPONSE_DEPTH)) response_queue (
        .clk(clk), .rst_n(rst_n), .ce(ce),
        .in_valid(pending), .in_ready(fifo_ready),
        .in_data(finish_reciprocal), .in_ticket(completed_requests),
        .out_valid(resp_valid), .out_ready(resp_ready),
        .out_data(queued_reciprocal), .out_ticket(response_ticket),
        .count(buffered_responses), .rd_ptr(fifo_rd), .wr_ptr(fifo_wr),
        .retired(retired_requests), .tickets(fifo_tickets)
    );
    always @(*) begin
        resp_reciprocal = queued_reciprocal;
    end

    // Only combinational products are double-width; all stored words
    // and counters are 32 bits.
    wire [63:0] xy_full;
    wire [63:0] refine_full;
    assign xy_full = x_reg * estimate;
    assign refine_full = estimate * correction;

    assign req_ready = rst_n && ce && !active && !pending;
    // Qualifying valid with ce prevents a transfer while state is frozen.
    // It is independent of the receiver's readiness.
    assign monitor_ops = mul_steps + corr_steps + update_steps;
    assign monitor_multiplies = mul_steps + update_steps;

    initial begin
        active = 1'b0;
        pending = 1'b0;
        phase = 32'd0;
        iteration = 32'd0;
        x_reg = 32'd0;
        estimate = 32'd0;
        xy_scaled = 32'd0;
        correction = 32'd0;
        finish_reciprocal = 32'd0;
        completed_requests = 32'd0;
        mul_steps = 32'd0;
        corr_steps = 32'd0;
        update_steps = 32'd0;
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            active <= 1'b0;
            pending <= 1'b0;
            phase <= 32'd0;
            iteration <= 32'd0;
            x_reg <= 32'd0;
            estimate <= 32'd0;
            xy_scaled <= 32'd0;
            correction <= 32'd0;
            finish_reciprocal <= 32'd0;
            completed_requests <= 32'd0;
            mul_steps <= 32'd0;
            corr_steps <= 32'd0;
            update_steps <= 32'd0;
        end else if (ce) begin
            if (pending && fifo_ready)
                pending <= 1'b0;

            if (!active) begin
                if (req_valid && req_ready) begin
                    x_reg <= req_x;
                    estimate <= req_seed;
                    iteration <= 32'd0;
                    phase <= 32'd0;
                    active <= 1'b1;
                end
            end else begin
                case (phase)
                    32'd0: begin
                        xy_scaled <= xy_full[61:30];
                        mul_steps <= mul_steps + 32'd1;
                        phase <= 32'd1;
                    end
                    32'd1: begin
                        correction <= 32'h80000000 - xy_scaled;
                        corr_steps <= corr_steps + 32'd1;
                        phase <= 32'd2;
                    end
                    32'd2: begin
                        estimate <= refine_full[61:30];
                        update_steps <= update_steps + 32'd1;
                        phase <= 32'd0;
                        if (iteration == ITERATIONS - 32'd1) begin
                            iteration <= 32'd0;
                            completed_requests <= completed_requests + 32'd1;
                            finish_reciprocal <= refine_full[61:30];
                            pending <= 1'b1;
                            active <= 1'b0;
                        end else begin
                            iteration <= iteration + 32'd1;
                        end
                    end
                    default: begin
                        // Unreachable from initialization or reset.
                    end
                endcase
            end
        end
    end

    always @(posedge clk) begin
        if (resp_valid) begin
            assert (response_ticket == retired_requests + 32'd1);
        end
    end

    // Between refinement iterations, each completed iteration accounts
    // for three micro-operations, of which two are multiplications.
    // Both equalities use 32-bit modular arithmetic.
    always @(posedge clk) begin
        if (phase == 32'd0) begin
            assert (monitor_ops ==
                    32'd3 * ((ITERATIONS * completed_requests) + iteration));
            assert (monitor_multiplies ==
                    32'd2 * ((ITERATIONS * completed_requests) + iteration));
        end
    end
endmodule