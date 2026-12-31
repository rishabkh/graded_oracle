module key_schedule_sequencer #(
    parameter integer DEPTH = 64
) (
    input  wire        clk,
    input  wire        i_ce,
    input  wire        key_valid,
    output wire        key_ready,
    input  wire [31:0] key_word0,
    input  wire [31:0] key_word1,
    input  wire [31:0] key_word2,
    input  wire [31:0] key_word3,
    output wire        out_valid,
    input  wire        out_ready,
    output wire [31:0] out_word,
    output wire        finish
);
    // AES-128 has eleven four-word round keys, including the cipher key.
    // DEPTH must be at least 44. Circular placement uses all 64 default slots
    // across successive commands, without overlapping an outstanding result.
    localparam [31:0] BANK_WORDS = DEPTH;

    typedef enum logic [2:0] {
        IDLE   = 3'd0,
        ARMED  = 3'd1,
        EXPAND = 3'd2,
        DRAIN  = 3'd3,
        DONE   = 3'd4
    } state_t;

    state_t state;
    reg [31:0] current0, current1, current2, current3;
    reg [31:0] round_index;
    reg [31:0] round_constant;
    reg [31:0] bank [0:DEPTH-1];
    reg [31:0] write_cursor;
    reg [31:0] out_remaining;

    // Cumulative word tickets identify the same command at arm, start,
    // generation, and retirement. Arithmetic is modulo 2^32.
    reg [31:0] arm_words, start_words, generated_words, finish_words;
    reg arm_seen, start_seen;
    reg scope_armed;
    reg past_valid;
    integer init_index;

    initial begin
        state = IDLE;
        current0 = 32'd0;
        current1 = 32'd0;
        current2 = 32'd0;
        current3 = 32'd0;
        round_index = 32'd0;
        round_constant = 32'h01000000;
        write_cursor = 32'd0;
        out_remaining = 32'd0;
        arm_words = 32'd0;
        start_words = 32'd0;
        generated_words = 32'd0;
        finish_words = 32'd0;
        arm_seen = 1'b0;
        start_seen = 1'b0;
        scope_armed = 1'b0;
        past_valid = 1'b0;
        for (init_index = 32'd0; init_index < DEPTH;
             init_index = init_index + 32'd1)
            bank[init_index] = 32'd0;
    end

    // Standard AES substitution table, grouped into 32-bit combinational rows.
    function automatic [7:0] sub_byte;
        input [7:0] x;
        reg [31:0] row;
        begin
            case (x[7:2])
                6'h00: row = 32'h637c777b;
                6'h01: row = 32'hf26b6fc5;
                6'h02: row = 32'h3001672b;
                6'h03: row = 32'hfed7ab76;
                6'h04: row = 32'hca82c97d;
                6'h05: row = 32'hfa5947f0;
                6'h06: row = 32'hadd4a2af;
                6'h07: row = 32'h9ca472c0;
                6'h08: row = 32'hb7fd9326;
                6'h09: row = 32'h363ff7cc;
                6'h0a: row = 32'h34a5e5f1;
                6'h0b: row = 32'h71d83115;
                6'h0c: row = 32'h04c723c3;
                6'h0d: row = 32'h1896059a;
                6'h0e: row = 32'h071280e2;
                6'h0f: row = 32'heb27b275;
                6'h10: row = 32'h09832c1a;
                6'h11: row = 32'h1b6e5aa0;
                6'h12: row = 32'h523bd6b3;
                6'h13: row = 32'h29e32f84;
                6'h14: row = 32'h53d100ed;
                6'h15: row = 32'h20fcb15b;
                6'h16: row = 32'h6acbbe39;
                6'h17: row = 32'h4a4c58cf;
                6'h18: row = 32'hd0efaafb;
                6'h19: row = 32'h434d3385;
                6'h1a: row = 32'h45f9027f;
                6'h1b: row = 32'h503c9fa8;
                6'h1c: row = 32'h51a3408f;
                6'h1d: row = 32'h929d38f5;
                6'h1e: row = 32'hbcb6da21;
                6'h1f: row = 32'h10fff3d2;
                6'h20: row = 32'hcd0c13ec;
                6'h21: row = 32'h5f974417;
                6'h22: row = 32'hc4a77e3d;
                6'h23: row = 32'h645d1973;
                6'h24: row = 32'h60814fdc;
                6'h25: row = 32'h222a9088;
                6'h26: row = 32'h46eeb814;
                6'h27: row = 32'hde5e0bdb;
                6'h28: row = 32'he0323a0a;
                6'h29: row = 32'h4906245c;
                6'h2a: row = 32'hc2d3ac62;
                6'h2b: row = 32'h9195e479;
                6'h2c: row = 32'he7c8376d;
                6'h2d: row = 32'h8dd54ea9;
                6'h2e: row = 32'h6c56f4ea;
                6'h2f: row = 32'h657aae08;
                6'h30: row = 32'hba78252e;
                6'h31: row = 32'h1ca6b4c6;
                6'h32: row = 32'he8dd741f;
                6'h33: row = 32'h4bbd8b8a;
                6'h34: row = 32'h703eb566;
                6'h35: row = 32'h4803f60e;
                6'h36: row = 32'h613557b9;
                6'h37: row = 32'h86c11d9e;
                6'h38: row = 32'he1f89811;
                6'h39: row = 32'h69d98e94;
                6'h3a: row = 32'h9b1e87e9;
                6'h3b: row = 32'hce5528df;
                6'h3c: row = 32'h8ca1890d;
                6'h3d: row = 32'hbfe64268;
                6'h3e: row = 32'h41992d0f;
                6'h3f: row = 32'hb054bb16;
                default: row = 32'd0;
            endcase
            case (x[1:0])
                2'd0: sub_byte = row[31:24];
                2'd1: sub_byte = row[23:16];
                2'd2: sub_byte = row[15:8];
                2'd3: sub_byte = row[7:0];
                default: sub_byte = 8'd0;
            endcase
        end
    endfunction

    function automatic [31:0] sub_word;
        input [31:0] x;
        begin
            sub_word = {sub_byte(x[31:24]), sub_byte(x[23:16]),
                        sub_byte(x[15:8]), sub_byte(x[7:0])};
        end
    endfunction

    wire [31:0] transformed =
        sub_word({current3[23:0], current3[31:24]}) ^ round_constant;
    wire [31:0] next0 = current0 ^ transformed;
    wire [31:0] next1 = current1 ^ next0;
    wire [31:0] next2 = current2 ^ next1;
    wire [31:0] next3 = current3 ^ next2;
    wire [31:0] next_constant =
        {round_constant[30:24], 1'b0, 24'd0} ^
        (round_constant[31] ? 32'h1b000000 : 32'd0);

    wire [31:0] address0 = write_cursor;
    wire [31:0] address1 = (write_cursor + 32'd1) % BANK_WORDS;
    wire [31:0] address2 = (write_cursor + 32'd2) % BANK_WORDS;
    wire [31:0] address3 = (write_cursor + 32'd3) % BANK_WORDS;
    wire [31:0] next_cursor = (write_cursor + 32'd4) % BANK_WORDS;
    wire [31:0] read_address =
        (write_cursor + BANK_WORDS - out_remaining) % BANK_WORDS;

    // Both interfaces transfer only on enabled cycles. Output availability
    // never depends on out_ready, and generation needs no further command.
    assign key_ready = i_ce && state == IDLE;
    assign out_valid = i_ce && state == DRAIN;
    assign out_word = bank[read_address];
    assign finish = state == DONE;

    always @(posedge clk) begin
        if (i_ce) begin
            past_valid <= 1'b1;
            case (state)
                IDLE: begin
                    if (key_valid) begin
                        current0 <= key_word0;
                        current1 <= key_word1;
                        current2 <= key_word2;
                        current3 <= key_word3;
                        round_index <= 32'd0;
                        round_constant <= 32'h01000000;
                        arm_words <= arm_words + 32'd44;
                        arm_seen <= 1'b1;
                        start_seen <= 1'b0;
                        // Q is acceptance of a key command. Its scope is sticky.
                        scope_armed <= 1'b1;
                        state <= ARMED;
                    end
                end
                ARMED: begin
                    bank[address0] <= current0;
                    bank[address1] <= current1;
                    bank[address2] <= current2;
                    bank[address3] <= current3;
                    write_cursor <= next_cursor;
                    start_words <= start_words + 32'd44;
                    generated_words <= generated_words + 32'd4;
                    start_seen <= 1'b1;
                    round_index <= 32'd0;
                    state <= EXPAND;
                end
                EXPAND: begin
                    current0 <= next0;
                    current1 <= next1;
                    current2 <= next2;
                    current3 <= next3;
                    bank[address0] <= next0;
                    bank[address1] <= next1;
                    bank[address2] <= next2;
                    bank[address3] <= next3;
                    write_cursor <= next_cursor;
                    generated_words <= generated_words + 32'd4;
                    round_constant <= next_constant;
                    round_index <= round_index + 32'd1;
                    if (round_index == 32'd9) begin
                        out_remaining <= 32'd44;
                        state <= DRAIN;
                    end
                end
                DRAIN: begin
                    if (out_ready) begin
                        finish_words <= finish_words + 32'd1;
                        out_remaining <= out_remaining - 32'd1;
                        if (out_remaining == 32'd1)
                            state <= DONE;
                    end
                end
                DONE: begin
                    arm_seen <= 1'b0;
                    start_seen <= 1'b0;
                    state <= IDLE;
                end
                default: begin
                    state <= IDLE;
                    arm_seen <= 1'b0;
                    start_seen <= 1'b0;
                    round_index <= 32'd0;
                    out_remaining <= 32'd0;
                end
            endcase
        end
    end

    // Chain precedence after Q: a rising completion must carry this
    // command's earlier arm and start receipts, with matching word tickets.
    always @(posedge clk) begin
        if (past_valid && scope_armed && $rose(finish))
            assert (arm_seen && start_seen &&
                    arm_words == finish_words &&
                    start_words == finish_words);
    end
endmodule