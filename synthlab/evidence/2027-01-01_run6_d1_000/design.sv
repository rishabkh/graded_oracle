module frame_endpoint_queue #(
   parameter integer WORD_W = 16, DEPTH = 5,
   parameter integer COUNT_W = $clog2(DEPTH+1)
) (
   input  wire clk, i_ce, i_valid,
   input  wire [WORD_W-1:0] i_end,
   output wire o_ready, o_valid,
   output wire [WORD_W-1:0] o_end,
   output reg  [WORD_W-1:0] o_last,
   output reg  [COUNT_W-1:0] o_count,
   output wire [DEPTH*WORD_W-1:0] o_slots
);
   reg [WORD_W-1:0] slots [0:DEPTH-1];
   reg phase;
   integer k;
   wire pop = i_ce && phase && (o_count != 0);
   wire push = i_ce && i_valid && o_ready;
   assign o_ready = (o_count < DEPTH) || pop;
   assign o_valid = pop;
   assign o_end = slots[0];
   genvar g;
   generate for (g = 0; g < DEPTH; g = g+1) begin : export_slots
       assign o_slots[g*WORD_W +: WORD_W] = slots[g];
   end endgenerate
   initial begin
       phase = 1'b0;
       o_last = {WORD_W{1'b0}};
       o_count = 0;
       for (k = 0; k < DEPTH; k = k+1) slots[k] = {WORD_W{1'b0}};
   end
   always @(posedge clk) begin
       if (i_ce) begin
           phase <= !phase;
           if (pop) begin
               o_last <= slots[0];
               for (k = 0; k < DEPTH-1; k = k+1) slots[k] <= slots[k+1];
           end
           if (push) slots[o_count - pop] <= i_end;
           case ({push, pop})
               2'b10: o_count <= o_count + 1'b1;
               2'b01: o_count <= o_count - 1'b1;
               default: o_count <= o_count;
           endcase
       end
   end
endmodule

module frame_layout_divider #(
    parameter integer WORD_W = 16,
    parameter [WORD_W-1:0] FRAME_STRIDE = 16'd5,
    parameter [WORD_W-1:0] SPAN_STEP = 16'd7,
   parameter [WORD_W-1:0] INITIAL_DIVISOR = 16'd5,
   parameter integer DESCRIPTOR_DEPTH = 5
) (
    input  wire                  clk,
    input  wire                  i_ce,
    output wire [WORD_W-1:0]      o_frame_end,
    output reg  [WORD_W-1:0]      o_quotient,
   output reg  [WORD_W-1:0]      o_remainder,
   output wire                  o_descriptor_valid,
   output wire [WORD_W-1:0]      o_descriptor_end,
   output wire [WORD_W-1:0]      o_descriptor_last,
   output wire [$clog2(DESCRIPTOR_DEPTH+1)-1:0] o_descriptor_pending,
   output wire                  o_completion_ready
);
    localparam [WORD_W-1:0] ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] ONE = 16'd1;
    localparam [WORD_W-1:0] DIV_ZERO_RESULT = {WORD_W{1'b1}};

    // Autonomous layout sweep: there are no incoming requests or handshakes.
    // Each completed trial immediately launches the next span/divisor trial.
    // FRAME_STRIDE is a nonzero modular endpoint pitch.
    reg [WORD_W-1:0] remainder;
    reg [WORD_W-1:0] divisor;
    reg [WORD_W-1:0] quotient;
    reg [WORD_W-1:0] removed;
    reg [WORD_W-1:0] dividend_shadow;
    reg [WORD_W-1:0] window_base;
    reg [WORD_W-1:0] walk_cursor;

    // Captures the earlier trial's reconstructed endpoint when it completes.
    reg [WORD_W-1:0] endpoint_shadow;
    reg past_valid;

    wire [WORD_W-1:0] completed_endpoint;
    wire [WORD_W-1:0] next_dividend;
    wire [WORD_W-1:0] next_base;
   wire trial_done = (divisor == ZERO) || (remainder < divisor);
   wire descriptor_ready;
   wire [DESCRIPTOR_DEPTH*WORD_W-1:0] descriptor_slots;
   assign o_completion_ready = i_ce && descriptor_ready;
   frame_endpoint_queue #(.WORD_W(WORD_W), .DEPTH(DESCRIPTOR_DEPTH))
   descriptor_queue (
       .clk(clk), .i_ce(i_ce), .i_valid(trial_done), .i_end(completed_endpoint),
       .o_ready(descriptor_ready), .o_valid(o_descriptor_valid),
       .o_end(o_descriptor_end), .o_last(o_descriptor_last),
       .o_count(o_descriptor_pending), .o_slots(descriptor_slots)
   );

    assign completed_endpoint = walk_cursor + remainder;
    assign next_dividend = dividend_shadow + SPAN_STEP;
    assign next_base = completed_endpoint + FRAME_STRIDE - next_dividend;
    assign o_frame_end = endpoint_shadow;

    initial begin
        remainder = FRAME_STRIDE;
        divisor = INITIAL_DIVISOR;
        quotient = ZERO;
        removed = ZERO;
        dividend_shadow = FRAME_STRIDE;
        window_base = ZERO;
        walk_cursor = ZERO;
        endpoint_shadow = ZERO;
        o_quotient = ZERO;
        o_remainder = ZERO;
        past_valid = 1'b0;
    end

    always @(posedge clk) begin
        if (i_ce) begin
            past_valid <= 1'b1;

           if (trial_done && descriptor_ready) begin
                // Zero divisor has a defined sentinel quotient and preserves
                // the undivided dividend as its remainder.
                o_quotient <= (divisor == ZERO) ? DIV_ZERO_RESULT : quotient;
                o_remainder <= remainder;
                endpoint_shadow <= completed_endpoint;

                // Launch the next autonomous trial. Arithmetic wraps at WORD_W.
                dividend_shadow <= next_dividend;
                remainder <= next_dividend;
                divisor <= divisor + ONE;
                quotient <= ZERO;
                removed <= ZERO;
                window_base <= next_base;
                walk_cursor <= next_base;
           end else if (!trial_done) begin
                // Genuine repeated-subtraction division, one subtraction/tick.
                remainder <= remainder - divisor;
                quotient <= quotient + ONE;
                removed <= removed + divisor;
                walk_cursor <= walk_cursor + divisor;
            end
        end
    end

    // A published result change requires a newly captured earlier endpoint.
    always @(posedge clk)
        if (past_valid && $stable(endpoint_shadow))
            assert ($stable(o_quotient) && $stable(o_remainder));

   always @(posedge clk)
       if (past_valid && o_descriptor_valid)
           assert (o_descriptor_end + (o_descriptor_pending - 1'b1) * FRAME_STRIDE == endpoint_shadow);
endmodule
