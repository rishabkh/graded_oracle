module axi_diag_read_slave #(
parameter integer WORD_W = 8,
parameter integer REQUEST_DEPTH = 5
) (
    input  wire                  clk,

    input  wire                  arvalid,
    output wire                  arready,
    input  wire [WORD_W-1:0]     araddr,
    input  wire [WORD_W-1:0]     arlen,
    input  wire [1:0]            arburst,
    input  wire [2:0]            arsize,

    output wire                  rvalid,
    input  wire                  rready,
    output wire [WORD_W-1:0]     rdata,
    output wire [1:0]            rresp,
    output wire                  rlast,

    output reg                   addr_armed,
    output reg                   read_started,
output reg                   burst_finished,
output wire [$clog2(REQUEST_DEPTH+1)-1:0] queued_requests,
output wire [WORD_W-1:0]     rburst_end
);
    localparam [WORD_W-1:0] WORD_ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] WORD_ONE  = {{(WORD_W-1){1'b0}}, 1'b1};
    localparam [1:0] PH_IDLE  = 2'd0;
    localparam [1:0] PH_GRANT = 2'd1;
    localparam [1:0] PH_DATA  = 2'd2;
    localparam [1:0] RESP_OKAY   = 2'b00;
    localparam [1:0] RESP_SLVERR = 2'b10;

    reg [1:0] phase;
    reg [WORD_W-1:0] captured_addr;
    reg [WORD_W-1:0] captured_len;
    reg [1:0] captured_burst;
    reg [2:0] captured_size;
    reg [WORD_W-1:0] cursor;
    reg [WORD_W-1:0] remaining_m1;
    reg [1:0] response_code;
    reg before_upper_completion;
    reg past_valid;

   localparam integer REQUEST_PTR_W = $clog2(REQUEST_DEPTH);
   localparam integer REQUEST_COUNT_W = $clog2(REQUEST_DEPTH + 1);
   reg [WORD_W-1:0] request_addr [0:REQUEST_DEPTH-1];
   reg [WORD_W-1:0] request_len [0:REQUEST_DEPTH-1];
   reg [1:0] request_burst [0:REQUEST_DEPTH-1];
   reg [2:0] request_size [0:REQUEST_DEPTH-1];
   reg [WORD_W-1:0] request_stride [0:REQUEST_DEPTH-1];
   reg [WORD_W-1:0] request_last_addr [0:REQUEST_DEPTH-1];
   reg [1:0] request_response [0:REQUEST_DEPTH-1];
   reg [REQUEST_PTR_W:0] request_rd;
   reg [REQUEST_PTR_W:0] request_wr;
   wire [REQUEST_PTR_W-1:0] request_head = request_rd[REQUEST_PTR_W-1:0];
   wire request_empty = (request_rd == request_wr);
   wire request_full =
       (request_rd[REQUEST_PTR_W-1:0] == request_wr[REQUEST_PTR_W-1:0]) &&
       (request_rd[REQUEST_PTR_W] != request_wr[REQUEST_PTR_W]);
   wire request_push = arvalid && arready;
   wire request_pop = rvalid && rready && rlast;
   wire [REQUEST_PTR_W:0] request_used =
       (request_rd[REQUEST_PTR_W] == request_wr[REQUEST_PTR_W]) ?
       ({1'b0, request_wr[REQUEST_PTR_W-1:0]} -
        {1'b0, request_rd[REQUEST_PTR_W-1:0]}) :
       (REQUEST_DEPTH + {1'b0, request_wr[REQUEST_PTR_W-1:0]} -
        {1'b0, request_rd[REQUEST_PTR_W-1:0]});
   reg [WORD_W-1:0] offered_stride;
   reg [WORD_W-1:0] offered_last_addr;
   reg [1:0] offered_response;
   integer init_request;

   // Decode address progression once, on the request side of the queue.
   always @(*) begin
       offered_stride = WORD_ZERO;
       offered_last_addr = araddr;
       offered_response = RESP_SLVERR;
       if (arburst == 2'b01) begin
           offered_stride = WORD_ONE << arsize;
           offered_last_addr = araddr + (arlen << arsize);
       end
       if ((arsize == 3'd0) &&
           ((arburst == 2'b00) || (arburst == 2'b01)))
           offered_response = RESP_OKAY;
   end

   // Address admission runs independently of response backpressure.
   // Each descriptor owns its slot through the final R handshake.
   assign arready = !request_full;
   assign queued_requests = request_used[REQUEST_COUNT_W-1:0];
   assign rburst_end = request_last_addr[request_head];
    assign rvalid  = (phase == PH_DATA);
    assign rlast   = (remaining_m1 == WORD_ZERO);
    assign rresp   = response_code;

    // Diagnostic payload identifies the current address and captured length.
    assign rdata = cursor ^ captured_len;

    initial begin
        phase                   = PH_IDLE;
        captured_addr           = WORD_ZERO;
        captured_len            = WORD_ZERO;
        captured_burst          = 2'b00;
        captured_size           = 3'd0;
        cursor                  = WORD_ZERO;
        remaining_m1            = WORD_ZERO;
        response_code           = RESP_OKAY;
        addr_armed              = 1'b0;
        read_started            = 1'b0;
        burst_finished          = 1'b0;
        before_upper_completion = 1'b1;
        past_valid              = 1'b0;
       request_rd              = 0;
       request_wr              = 0;
       for (init_request = 0; init_request < REQUEST_DEPTH;
            init_request = init_request + 1) begin
           request_addr[init_request] = WORD_ZERO;
           request_len[init_request] = WORD_ZERO;
           request_burst[init_request] = 2'b00;
           request_size[init_request] = 3'd0;
           request_stride[init_request] = WORD_ZERO;
           request_last_addr[init_request] = WORD_ZERO;
           request_response[init_request] = RESP_OKAY;
       end
    end

   // Retaining the active descriptor also keeps completion metadata stable.
   always @(posedge clk) begin
       if (request_push) begin
           request_addr[request_wr[REQUEST_PTR_W-1:0]] <= araddr;
           request_len[request_wr[REQUEST_PTR_W-1:0]] <= arlen;
           request_burst[request_wr[REQUEST_PTR_W-1:0]] <= arburst;
           request_size[request_wr[REQUEST_PTR_W-1:0]] <= arsize;
           request_stride[request_wr[REQUEST_PTR_W-1:0]] <= offered_stride;
           request_last_addr[request_wr[REQUEST_PTR_W-1:0]] <= offered_last_addr;
           request_response[request_wr[REQUEST_PTR_W-1:0]] <= offered_response;
           if (request_wr[REQUEST_PTR_W-1:0] == REQUEST_DEPTH - 1)
               request_wr <= {~request_wr[REQUEST_PTR_W], {REQUEST_PTR_W{1'b0}}};
           else
               request_wr <= request_wr + 1'b1;
       end
       if (request_pop) begin
           if (request_rd[REQUEST_PTR_W-1:0] == REQUEST_DEPTH - 1)
               request_rd <= {~request_rd[REQUEST_PTR_W], {REQUEST_PTR_W{1'b0}}};
           else
               request_rd <= request_rd + 1'b1;
       end
   end

    always @(posedge clk) begin
        // This history guard also holds during the interface idle condition.
        if (arvalid || rready)
            past_valid <= 1'b1;

        case (phase)
            PH_IDLE: begin
               if (!request_empty) begin
                   // Reserve the oldest descriptor before starting its read.
                    phase          <= PH_GRANT;
                    addr_armed     <= 1'b1;
                    read_started   <= 1'b0;
                    burst_finished <= 1'b0;
                end
            end

            PH_GRANT: begin
               if (!request_empty) begin
                   captured_addr  <= request_addr[request_head];
                   captured_len   <= request_len[request_head];
                   captured_burst <= request_burst[request_head];
                   captured_size  <= request_size[request_head];
                   cursor         <= request_addr[request_head];
                   remaining_m1   <= request_len[request_head];
                    read_started   <= 1'b1;
                    phase          <= PH_DATA;

                   // Unsupported requests still receive every response beat.
                   response_code <= request_response[request_head];
                end
            end

            PH_DATA: begin
                if (rvalid && rready) begin
                    if (remaining_m1 == WORD_ZERO) begin
                        phase          <= PH_IDLE;
                        burst_finished <= 1'b1;

                        // Scope ends permanently on the first completed
                        // transaction whose captured address is upper-half.
                        if (captured_addr[WORD_W-1])
                            before_upper_completion <= 1'b0;
                    end else begin
                        remaining_m1 <= remaining_m1 - WORD_ONE;
                       cursor <= cursor + request_stride[request_head];
                    end
                end
            end

            default: begin end
        endcase
       // A stalled R beat keeps the active descriptor and payload stable.
        // RVALID and its payload do not depend on receiver readiness.
    end

    // Chain precedence: start requires arm; finish requires arm and start.
    // The check applies only before the first upper-half completion.
    always @(posedge clk) begin
        if (past_valid && before_upper_completion)
            assert ((!$rose(read_started) || addr_armed) &&
                    (!$rose(burst_finished) || (addr_armed && read_started)));
    end

   // A completed burst must terminate at its queued address boundary.
   always @(posedge clk) begin
       if (past_valid && rvalid && rready && rlast)
           assert (rdata ==
                   (request_last_addr[request_head] ^ captured_len));
   end
endmodule