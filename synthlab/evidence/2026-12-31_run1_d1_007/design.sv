module clamp_request_queue #(
    parameter integer DATA_W = 64,
    parameter integer DEPTH = 4,
    parameter integer PTR_W = $clog2(DEPTH),
    parameter integer COUNT_W = $clog2(DEPTH+1)
) (
    input wire clk, rst_n, i_ce,
    input wire in_valid,
    output wire in_ready,
    input wire [DATA_W-1:0] pixel_in, lower_in, upper_in,
    input wire retire,
    output wire head_valid,
    output wire [DATA_W-1:0] head_pixel, head_lower, head_upper,
    output reg [PTR_W-1:0] read_ptr, write_ptr,
    output reg [COUNT_W-1:0] count
);
    reg [DATA_W-1:0] pixel_mem [0:DEPTH-1];
    reg [DATA_W-1:0] lower_mem [0:DEPTH-1];
    reg [DATA_W-1:0] upper_mem [0:DEPTH-1];
    integer k;
    wire push, pop;
    assign in_ready = i_ce && (count < DEPTH);
    assign push = in_valid && in_ready;
    assign pop = retire && head_valid;
    assign head_valid = (count != 0);
    assign head_pixel = pixel_mem[read_ptr];
    assign head_lower = (lower_mem[read_ptr] <= upper_mem[read_ptr]) ?
                        lower_mem[read_ptr] : upper_mem[read_ptr];
    assign head_upper = (lower_mem[read_ptr] <= upper_mem[read_ptr]) ?
                        upper_mem[read_ptr] : lower_mem[read_ptr];
    initial begin
        read_ptr = {PTR_W{1'b0}};
        write_ptr = {PTR_W{1'b0}};
        count = {COUNT_W{1'b0}};
        for (k = 0; k < DEPTH; k = k + 1) begin
            pixel_mem[k] = {DATA_W{1'b0}};
            lower_mem[k] = {DATA_W{1'b0}};
            upper_mem[k] = {DATA_W{1'b1}};
        end
    end
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            read_ptr <= {PTR_W{1'b0}};
            write_ptr <= {PTR_W{1'b0}};
            count <= {COUNT_W{1'b0}};
            for (k = 0; k < DEPTH; k = k + 1) begin
                pixel_mem[k] <= {DATA_W{1'b0}};
                lower_mem[k] <= {DATA_W{1'b0}};
                upper_mem[k] <= {DATA_W{1'b1}};
            end
        end else if (i_ce) begin
            if (push) begin
                pixel_mem[write_ptr] <= pixel_in;
                lower_mem[write_ptr] <= lower_in;
                upper_mem[write_ptr] <= upper_in;
                write_ptr <= (write_ptr == DEPTH-1) ? {PTR_W{1'b0}} :
                             write_ptr + 1'b1;
            end
            if (pop)
                read_ptr <= (read_ptr == DEPTH-1) ? {PTR_W{1'b0}} :
                            read_ptr + 1'b1;
            case ({push, pop})
                2'b10: count <= count + 1'b1;
                2'b01: count <= count - 1'b1;
                default: count <= count;
            endcase
        end
    end
endmodule

module pixel_clamp_chain #(
    parameter integer DATA_W = 64,
    parameter integer QUEUE_DEPTH = 4
) (
    input  wire                  clk,
    input  wire                  rst_n,
    input  wire                  i_ce,
    input  wire                  in_valid,
    output wire                  in_ready,
    input  wire [DATA_W-1:0]     pixel_in,
    input  wire [DATA_W-1:0]     lower_in,
    input  wire [DATA_W-1:0]     upper_in,
    output wire                  out_valid,
    input  wire                  out_ready,
    output reg  [DATA_W-1:0]     result,
    output reg                   clipped,
    output reg                   arm_done,
    output reg                   start_done,
    output wire [$clog2(QUEUE_DEPTH+1)-1:0] queue_count
);

    localparam [1:0] ST_IDLE       = 2'd0;
    localparam [1:0] ST_ARMED      = 2'd1;
    localparam [1:0] ST_CLASSIFIED = 2'd2;
    localparam [1:0] ST_FINISHED   = 2'd3;

    reg [1:0] phase;
    reg scope_window;
    reg [DATA_W-1:0] lower_limit;
    reg [DATA_W-1:0] upper_limit;
    reg [DATA_W-1:0] sample;
    reg below_limit;
    reg above_limit;

    wire queue_valid, queue_ready, queue_retire;
    wire [DATA_W-1:0] queue_pixel, queue_lower, queue_upper;
    wire [$clog2(QUEUE_DEPTH)-1:0] queue_read, queue_write;
    assign queue_retire = out_valid && out_ready;
    clamp_request_queue #(.DATA_W(DATA_W), .DEPTH(QUEUE_DEPTH)) requests (
        .clk(clk), .rst_n(rst_n), .i_ce(i_ce),
        .in_valid(in_valid), .in_ready(queue_ready),
        .pixel_in(pixel_in), .lower_in(lower_in), .upper_in(upper_in),
        .retire(queue_retire), .head_valid(queue_valid),
        .head_pixel(queue_pixel), .head_lower(queue_lower), .head_upper(queue_upper),
        .read_ptr(queue_read), .write_ptr(queue_write), .count(queue_count)
    );

    // Gating both handshake outputs prevents transfers on disabled edges.
    // Output validity never depends on receiver readiness.
    assign in_ready  = queue_ready;
    assign out_valid = i_ce && (phase == ST_FINISHED);

    initial begin
        phase        = ST_IDLE;
        scope_window = 1'b0;
        lower_limit  = {DATA_W{1'b0}};
        upper_limit  = {DATA_W{1'b1}};
        sample       = {DATA_W{1'b0}};
        below_limit  = 1'b0;
        above_limit  = 1'b0;
        result       = {DATA_W{1'b0}};
        clipped      = 1'b0;
        arm_done     = 1'b0;
        start_done   = 1'b0;
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            phase        <= ST_IDLE;
            scope_window <= 1'b0;
            lower_limit  <= {DATA_W{1'b0}};
            upper_limit  <= {DATA_W{1'b1}};
            sample       <= {DATA_W{1'b0}};
            below_limit  <= 1'b0;
            above_limit  <= 1'b0;
            result       <= {DATA_W{1'b0}};
            clipped      <= 1'b0;
            arm_done     <= 1'b0;
            start_done   <= 1'b0;
        end else if (i_ce) begin
            case (phase)
                ST_IDLE: begin
                    if (queue_valid) begin
                        // ARM: reserve the head until its result is accepted.
                        lower_limit <= queue_lower;
                        upper_limit <= queue_upper;
                        sample       <= queue_pixel;
                        below_limit  <= 1'b0;
                        above_limit  <= 1'b0;
                        arm_done     <= 1'b1;
                        start_done   <= 1'b0;
                        phase        <= ST_ARMED;
                        // Q: acceptance opens the transaction scope.
                        scope_window <= 1'b1;
                    end
                end

                ST_ARMED: begin
                    // START: classify autonomously after arming.
                    below_limit <= (sample < lower_limit);
                    above_limit <= (sample > upper_limit);
                    start_done  <= 1'b1;
                    phase       <= ST_CLASSIFIED;
                end

                ST_CLASSIFIED: begin
                    // FINISH: register the selected value and clipping status.
                    result  <= below_limit ? lower_limit :
                               (above_limit ? upper_limit : sample);
                    clipped <= below_limit || above_limit;
                    phase   <= ST_FINISHED;
                end

                ST_FINISHED: begin
                    if (out_ready) begin
                        phase        <= ST_IDLE;
                        arm_done     <= 1'b0;
                        start_done   <= 1'b0;
                        // R: output acceptance closes the scope.
                        scope_window <= 1'b0;
                    end
                end
            endcase
        end
    end

    // Within the latched scope: START requires ARM, and FINISH requires both.
    always @(posedge clk)
        if (scope_window)
            assert ((!start_done || arm_done) &&
                    ((phase != ST_FINISHED) || (arm_done && start_done)));

    always @(posedge clk)
        if (out_valid)
            assert ((result == ((queue_pixel < queue_lower) ? queue_lower :
                                ((queue_pixel > queue_upper) ? queue_upper : queue_pixel))) &&
                    (clipped == ((queue_pixel < queue_lower) || (queue_pixel > queue_upper))));

endmodule
