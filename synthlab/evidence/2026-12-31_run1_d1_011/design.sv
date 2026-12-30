module frame_token_hybrid_fifo #(
    parameter integer WORD_W = 32'd32,
    parameter integer SRAM_DEPTH = 32'd32
) (
    input  wire                  clk,
    input  wire                  i_ce,
    input  wire                  capture,
    input  wire [WORD_W-1:0]     frame_word,
    output wire                  full,
    output wire                  feature_valid,
    output wire [WORD_W-1:0]     feature_word,
output reg  [31:0]           finish_count,
output wire                  record_valid,
output reg  [WORD_W-1:0]     record_word,
output wire [1:0]            record_kind,
output wire                  record_last
);
    localparam [31:0] SRAM_LIMIT = SRAM_DEPTH;
    localparam [1:0] PH_EMPTY   = 2'd0;
    localparam [1:0] PH_ARMED   = 2'd1;
    localparam [1:0] PH_STARTED = 2'd2;

    // Front flop FIFO, central synchronous SRAM, and rear flop FIFO.
    reg [WORD_W-1:0] tail_data;
    reg tail_valid;
    reg [WORD_W-1:0] sram [0:SRAM_DEPTH-1];
    reg [31:0] sram_rptr, sram_wptr, sram_count;

    // Separate registered RAM and bypass lanes feed the rear-stage mux.
    reg [WORD_W-1:0] head_ram_data, head_bypass_data;
    reg bypass_select;
    reg head_valid, head_started;
    reg [WORD_W-1:0] head_result;
    reg [1:0] head_phase;
    reg pv;
    integer init_index;
    localparam integer RECORD_DEPTH = 4;
    localparam integer RECORD_AW = $clog2(RECORD_DEPTH);
    localparam integer RECORD_PW = RECORD_AW + 1;
    localparam [1:0] PK_IDLE    = 2'd0;
    localparam [1:0] PK_RAW     = 2'd1;
    localparam [1:0] PK_FEATURE = 2'd2;
    localparam [1:0] PK_CHECK   = 2'd3;
    reg [WORD_W-1:0] record_raw [0:RECORD_DEPTH-1];
    reg [WORD_W-1:0] record_feature [0:RECORD_DEPTH-1];
    reg [RECORD_PW-1:0] record_rptr, record_wptr;
    reg [WORD_W-1:0] packet_raw, packet_feature, packet_check;
    reg [1:0] packet_phase;
    integer record_init_index;
    wire [RECORD_AW-1:0] record_raddr =
                                 record_rptr[RECORD_AW-1:0];
    wire [RECORD_AW-1:0] record_waddr =
                                 record_wptr[RECORD_AW-1:0];
    wire [RECORD_PW-1:0] record_used =
                                 record_wptr - record_rptr;
    wire record_empty = (record_rptr == record_wptr);
    wire record_full = (record_rptr[RECORD_AW] != record_wptr[RECORD_AW])
                    && (record_raddr == record_waddr);
    wire release_record = (packet_phase == PK_CHECK);

    wire [WORD_W-1:0] head_word = bypass_select
                                              ? head_bypass_data
                                              : head_ram_data;

    // Pulse interface: capture counts only when full is low.
    // No receiver handshake is needed; results retire automatically.
    assign full = !i_ce || tail_valid;
    wire take_input = capture && !full;
wire read_sram = !head_valid && !record_full
                           && (sram_count != 32'd0);
wire take_bypass = !head_valid && !record_full
                             && (sram_count == 32'd0)
                                  && tail_valid;
    wire load_head = read_sram || take_bypass;
    wire write_sram = tail_valid && !take_bypass
                                 && (sram_count < SRAM_LIMIT);
    wire retire_head = head_valid && head_started;

    // feature_valid denotes a result on an enabled rising edge.
    assign feature_valid = i_ce && retire_head;
    assign feature_word = head_result;
    assign record_valid = i_ce && (packet_phase != PK_IDLE);
    assign record_kind = packet_phase;
    assign record_last = record_valid && release_record;
    always @(*) begin
        case (packet_phase)
            PK_RAW: record_word = packet_raw;
            PK_FEATURE: record_word = packet_feature;
            PK_CHECK: record_word = packet_check;
            default: record_word = {WORD_W{1'b0}};
        endcase
    end
    initial begin
        record_rptr = {RECORD_PW{1'b0}};
        record_wptr = {RECORD_PW{1'b0}};
        packet_raw = {WORD_W{1'b0}};
        packet_feature = {WORD_W{1'b0}};
        packet_check = {WORD_W{1'b0}};
        packet_phase = PK_IDLE;
        for (record_init_index = 32'd0;
             record_init_index < RECORD_DEPTH;
             record_init_index = record_init_index + 32'd1) begin
            record_raw[record_init_index] = {WORD_W{1'b0}};
            record_feature[record_init_index] = {WORD_W{1'b0}};
        end
    end
    // Reserve the raw half on ARM; publish the pair only on FINISH.
    always @(posedge clk) begin
        if (i_ce) begin
            if (load_head) begin
                if (read_sram)
                    record_raw[record_waddr] <= sram[sram_rptr];
                else
                    record_raw[record_waddr] <= tail_data;
            end
            if (retire_head) begin
                record_feature[record_waddr] <= head_result;
                record_wptr <= record_wptr + 1'b1;
            end
            if (release_record)
                record_rptr <= record_rptr + 1'b1;
        end
    end
    // Keep ownership of the RAM slot through the packet's check beat.
    always @(posedge clk) begin
        if (i_ce) begin
            case (packet_phase)
                PK_IDLE: begin
                    if (!record_empty) begin
                        packet_raw <= record_raw[record_raddr];
                        packet_feature <= record_feature[record_raddr];
                        packet_phase <= PK_RAW;
                    end
                end
                PK_RAW: begin
                    packet_check <= packet_raw;
                    packet_phase <= PK_FEATURE;
                end
                PK_FEATURE: begin
                    packet_check <= packet_check ^ packet_feature;
                    packet_phase <= PK_CHECK;
                end
                PK_CHECK: packet_phase <= PK_IDLE;
                default: packet_phase <= PK_IDLE;
            endcase
        end
    end
    always @(posedge clk) begin
        if (pv && record_valid && ((packet_phase == PK_FEATURE) ||
                                   (packet_phase == PK_CHECK)))
            assert (record_word == ((packet_phase == PK_FEATURE)
                    ? (packet_raw ^ (packet_raw >> 32'd8))
                    : (packet_raw >> 32'd8)));
    end

    initial begin
        tail_data = {WORD_W{1'b0}};
        tail_valid = 1'b0;
        sram_rptr = 32'd0;
        sram_wptr = 32'd0;
        sram_count = 32'd0;
        head_ram_data = {WORD_W{1'b0}};
        head_bypass_data = {WORD_W{1'b0}};
        bypass_select = 1'b0;
        head_valid = 1'b0;
        head_started = 1'b0;
        head_result = {WORD_W{1'b0}};
        head_phase = PH_EMPTY;
        finish_count = 32'd0;
        pv = 1'b0;
        for (init_index = 32'd0; init_index < SRAM_DEPTH;
             init_index = init_index + 32'd1)
            sram[init_index] = {WORD_W{1'b0}};
    end

    always @(posedge clk) begin
        if (i_ce) begin
            pv <= 1'b1;

            if (take_input) begin
                tail_data <= frame_word;
                tail_valid <= 1'b1;
            end else if (write_sram || take_bypass) begin
                tail_valid <= 1'b0;
            end

            if (write_sram) begin
                sram[sram_wptr] <= tail_data;
                sram_wptr <= (sram_wptr == SRAM_LIMIT - 32'd1)
                           ? 32'd0 : sram_wptr + 32'd1;
            end
            if (read_sram) begin
                sram_rptr <= (sram_rptr == SRAM_LIMIT - 32'd1)
                           ? 32'd0 : sram_rptr + 32'd1;
            end
            case ({write_sram, read_sram})
                2'b10: sram_count <= sram_count + 32'd1;
                2'b01: sram_count <= sram_count - 32'd1;
                default: sram_count <= sram_count;
            endcase

            // ARM: register a queued word in the rear stage.
            if (read_sram) begin
                head_ram_data <= sram[sram_rptr];
                bypass_select <= 1'b0;
                head_valid <= 1'b1;
                head_started <= 1'b0;
            end else if (take_bypass) begin
                head_bypass_data <= tail_data;
                bypass_select <= 1'b1;
                head_valid <= 1'b1;
                head_started <= 1'b0;
            end else if (retire_head) begin
                head_valid <= 1'b0;
                head_started <= 1'b0;
                bypass_select <= 1'b0;
            end

            // START: execute the registered feature operation.
            if (head_phase == PH_ARMED) begin
                head_result <= head_word ^ (head_word >> 32'd8);
                head_started <= 1'b1;
            end

            // FINISH: retire the datapath's completed rear-stage item.
            if (retire_head)
                finish_count <= finish_count + 32'd1;

            case (head_phase)
                PH_EMPTY: begin
                    if (load_head)
                        head_phase <= PH_ARMED;
                end
                PH_ARMED: head_phase <= PH_STARTED;
                PH_STARTED: head_phase <= PH_EMPTY;
                default: head_phase <= PH_EMPTY;
            endcase
        end
    end

    // Global chain precedence: completion cannot change without a
    // controller transition whose preceding state records START.
    // START itself is reached only through the ARM state.
    always @(posedge clk) begin
        if (pv && ($stable(head_phase) ||
                   ($past(head_phase) != PH_STARTED)))
            assert ($stable(finish_count));
    end
endmodule