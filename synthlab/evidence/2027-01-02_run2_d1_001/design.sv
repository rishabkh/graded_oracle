module vending_receipt64 #(
    parameter integer WORD_W = 64,
parameter [WORD_W-1:0] MAX_COINS = 64'd8,
parameter integer TALLY_DEPTH = 4
) (
    input  wire                  clk,
    input  wire                  in_valid,
    output reg                   in_ready,
    input  wire [2:0]            in_cmd,
    input  wire [WORD_W-1:0]     in_data,
    output wire                  out_valid,
    input  wire                  out_ready,
    output wire                  out_vend,
    output wire [WORD_W-1:0]     out_change,
output wire [WORD_W-1:0]     out_receipt_value,
output wire [WORD_W-1:0]     out_tallied_value,
output wire [WORD_W-1:0]     out_untallied_value,
output wire [$clog2(TALLY_DEPTH):0] out_tally_pending,
output wire [WORD_W-1:0]     out_coin_one_count,
output wire [WORD_W-1:0]     out_coin_two_count,
output wire [WORD_W-1:0]     out_coin_five_count,
output wire                  out_tally_busy
);
    localparam [2:0] CMD_LOAD   = 3'd0;
    localparam [2:0] CMD_ONE    = 3'd1;
    localparam [2:0] CMD_TWO    = 3'd2;
    localparam [2:0] CMD_FIVE   = 3'd3;
    localparam [2:0] CMD_SELECT = 3'd4;
    localparam [2:0] CMD_RETURN = 3'd5;

   localparam integer TALLY_ADDR_W = $clog2(TALLY_DEPTH);
   localparam integer TALLY_PTR_W = TALLY_ADDR_W + 1;
   localparam [1:0] PROBE_ONE = 2'd0;
   localparam [1:0] PROBE_TWO = 2'd1;
   localparam [1:0] PROBE_FIVE = 2'd2;

    localparam [WORD_W-1:0] ST_COLLECT = 64'd0;
    localparam [WORD_W-1:0] ST_REPLY   = 64'd1;
    localparam [WORD_W-1:0] MAX_CREDIT =
        (MAX_COINS << 3'd2) + MAX_COINS;

    reg [WORD_W-1:0] state;
    reg [WORD_W-1:0] step_count;
    reg [WORD_W-1:0] credit;
    reg [WORD_W-1:0] price;
    reg [WORD_W-1:0] coin_one_count;
    reg [WORD_W-1:0] coin_two_count;
    reg [WORD_W-1:0] coin_five_count;
    reg [WORD_W-1:0] change_reg;
    reg [WORD_W-1:0] receipt_reg;
    reg vend_tag;
    reg pv;

   // Deposit acceptance is decoupled from the serial denomination census.
   reg [WORD_W-1:0] tally_mem [0:TALLY_DEPTH-1];
   reg [TALLY_PTR_W-1:0] tally_rd_ptr;
   reg [TALLY_PTR_W-1:0] tally_wr_ptr;
   reg [WORD_W-1:0] tally_head_word;
   reg tally_head_valid;
   reg [WORD_W-1:0] tally_word;
   reg tally_valid;
   reg [1:0] tally_probe;
   reg [WORD_W-1:0] tally_probe_value;
   reg [TALLY_DEPTH-1:0] tally_live;
   reg [WORD_W+2:0] tally_value_sum;
   integer tally_i;
   integer tally_init_i;

   wire [TALLY_PTR_W-1:0] tally_used = tally_wr_ptr - tally_rd_ptr;
   wire tally_empty = (tally_wr_ptr == tally_rd_ptr);
   wire tally_full =
       (tally_rd_ptr[TALLY_ADDR_W-1:0] == tally_wr_ptr[TALLY_ADDR_W-1:0]) &&
       (tally_rd_ptr[TALLY_ADDR_W] != tally_wr_ptr[TALLY_ADDR_W]);
   wire [TALLY_PTR_W-1:0] tally_pending =
       tally_used + {{(TALLY_PTR_W-1){1'b0}}, tally_head_valid} +
       {{(TALLY_PTR_W-1){1'b0}}, tally_valid};
   wire tally_commit = tally_valid && (tally_word == tally_probe_value);
   wire tally_dispatch = tally_head_valid && (!tally_valid || tally_commit);
   wire tally_pop = !tally_empty && (!tally_head_valid || tally_dispatch);
   wire tally_can_push = !tally_full || tally_pop;
   wire tally_drained = tally_empty && !tally_head_valid && !tally_valid;

   always @(*) begin
       case (tally_probe)
           PROBE_ONE: tally_probe_value = 64'd1;
           PROBE_TWO: tally_probe_value = 64'd2;
           default: tally_probe_value = 64'd5;
       endcase
   end

   always @(*) begin
       tally_live = {TALLY_DEPTH{1'b0}};
       tally_value_sum = {(WORD_W+3){1'b0}};
       for (tally_i = 0; tally_i < TALLY_DEPTH; tally_i = tally_i + 1) begin
           tally_live[tally_i] =
               (((tally_i - tally_rd_ptr[TALLY_ADDR_W-1:0]) &
                 (TALLY_DEPTH-1)) < tally_used);
           if (tally_live[tally_i])
               tally_value_sum = tally_value_sum + {3'b000, tally_mem[tally_i]};
       end
       if (tally_head_valid)
           tally_value_sum = tally_value_sum + {3'b000, tally_head_word};
       if (tally_valid)
           tally_value_sum = tally_value_sum + {3'b000, tally_word};
   end

    // Exact widened audit totals: neither sum can wrap.
    wire [WORD_W+1:0] coin_count_sum =
        {2'b00, coin_one_count} +
        {2'b00, coin_two_count} +
        {2'b00, coin_five_count};

    wire [WORD_W+2:0] coin_value_sum =
        {3'b000, coin_one_count} +
        ({3'b000, coin_two_count} << 2'd1) +
        ({3'b000, coin_five_count} << 3'd2) +
        {3'b000, coin_five_count};

    wire [WORD_W-1:0] coin_amount =
        (in_cmd == CMD_ONE)  ? 64'd1 :
        (in_cmd == CMD_TWO)  ? 64'd2 :
        (in_cmd == CMD_FIVE) ? 64'd5 : 64'd0;

    assign out_valid = (state == ST_REPLY);
    assign out_vend = vend_tag;
    assign out_change = change_reg;
    assign out_receipt_value = receipt_reg;
   assign out_tallied_value = coin_value_sum[WORD_W-1:0];
   assign out_untallied_value = tally_value_sum[WORD_W-1:0];
   assign out_tally_pending = tally_pending;
   assign out_coin_one_count = coin_one_count;
   assign out_coin_two_count = coin_two_count;
   assign out_coin_five_count = coin_five_count;
   assign out_tally_busy = !tally_drained;

    wire in_fire = in_valid && in_ready;
    wire out_fire = out_valid && out_ready;
   wire tally_push = in_fire &&
       ((in_cmd == CMD_ONE) || (in_cmd == CMD_TWO) || (in_cmd == CMD_FIVE));

    // Every accepted command receives one response, including coin receipts.
    // A response occupies the controller until its valid/ready transfer.
    always @(*) begin
        in_ready = 1'b0;
        if (state == ST_COLLECT) begin
            case (in_cmd)
                CMD_LOAD:
                   in_ready = (step_count == 64'd0) && tally_drained;
                CMD_ONE, CMD_TWO, CMD_FIVE:
                   in_ready = (step_count < MAX_COINS) && tally_can_push;
                CMD_SELECT:
                   in_ready = (credit >= price) && tally_drained;
                CMD_RETURN:
                   in_ready = tally_drained;
                default:
                    in_ready = 1'b0;
            endcase
        end
    end

    initial begin
        state = ST_COLLECT;
        step_count = 64'd0;
        credit = 64'd0;
        price = 64'd1;
        coin_one_count = 64'd0;
        coin_two_count = 64'd0;
        coin_five_count = 64'd0;
        change_reg = 64'd0;
        receipt_reg = 64'd0;
        vend_tag = 1'b0;
        pv = 1'b0;
       tally_rd_ptr = {TALLY_PTR_W{1'b0}};
       tally_wr_ptr = {TALLY_PTR_W{1'b0}};
       tally_head_word = 64'd0;
       tally_head_valid = 1'b0;
       tally_word = 64'd0;
       tally_valid = 1'b0;
       tally_probe = PROBE_ONE;
       for (tally_init_i = 0; tally_init_i < TALLY_DEPTH; tally_init_i = tally_init_i + 1) begin
           tally_mem[tally_init_i] = 64'd0;
       end
    end

   // Registered prefetch isolates the memory read from denomination scanning.
   always @(posedge clk) begin
       if (tally_push) begin
           tally_mem[tally_wr_ptr[TALLY_ADDR_W-1:0]] <= coin_amount;
           tally_wr_ptr <= tally_wr_ptr + 1'b1;
       end
       if (tally_commit)
           tally_valid <= 1'b0;
       if (tally_valid && !tally_commit && tally_probe != PROBE_FIVE)
           tally_probe <= tally_probe + 2'd1;
       if (tally_dispatch) begin
           tally_head_valid <= 1'b0;
           tally_word <= tally_head_word;
           tally_valid <= 1'b1;
           tally_probe <= PROBE_ONE;
       end
       if (tally_pop) begin
           tally_head_word <= tally_mem[tally_rd_ptr[TALLY_ADDR_W-1:0]];
           tally_head_valid <= 1'b1;
           tally_rd_ptr <= tally_rd_ptr + 1'b1;
       end
   end

    always @(posedge clk) begin
        // Sampling validity freezes during complete interface inactivity.
        if (in_fire || out_fire)
            pv <= 1'b1;

       if (tally_commit) begin
           case (tally_probe)
               PROBE_ONE:
                   coin_one_count <= coin_one_count + 64'd1;
               PROBE_TWO:
                   coin_two_count <= coin_two_count + 64'd1;
               PROBE_FIVE:
                   coin_five_count <= coin_five_count + 64'd1;
           endcase
       end

        if (out_fire)
            state <= ST_COLLECT;

        if (in_fire) begin
            state <= ST_REPLY;
            vend_tag <= 1'b0;
            change_reg <= 64'd0;

            case (in_cmd)
                CMD_LOAD: begin
                    // Configuration is accepted only with empty escrow.
                    price <= in_data;
                    receipt_reg <= in_data;
                end

                CMD_ONE, CMD_TWO, CMD_FIVE: begin
                    step_count <= step_count + 64'd1;
                    credit <= credit + coin_amount;
                   receipt_reg <= credit + coin_amount;
                end

                CMD_SELECT: begin
                    vend_tag <= 1'b1;
                    change_reg <= credit - price;
                    receipt_reg <= coin_value_sum[WORD_W-1:0];
                    credit <= 64'd0;
                    step_count <= 64'd0;
                    coin_one_count <= 64'd0;
                    coin_two_count <= 64'd0;
                    coin_five_count <= 64'd0;
                end

                CMD_RETURN: begin
                    change_reg <= credit;
                    receipt_reg <= coin_value_sum[WORD_W-1:0];
                    credit <= 64'd0;
                    step_count <= 64'd0;
                    coin_one_count <= 64'd0;
                    coin_two_count <= 64'd0;
                    coin_five_count <= 64'd0;
                end

                default: begin
                    receipt_reg <= 64'd0;
                end
            endcase
        end
    end

    // Globally, every presented vend response checks the preceding escrow.
    // The three monetary facts are all needed to establish this real bound.
    always @(posedge clk)
        if (pv && out_valid && out_vend)
            assert ($past(credit) <= MAX_CREDIT);

   always @(posedge clk)
       if (pv && out_fire && tally_valid)
           assert (tally_word <= credit);
endmodule
