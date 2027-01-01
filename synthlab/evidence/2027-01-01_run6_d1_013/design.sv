module sm4_byte_round_chain #(
    parameter integer STORAGE_ENTRIES = 32'd32,
    parameter [7:0] ROUND_COUNT = 8'd32
) (
    input wire clk,
    input wire i_ce,
    input wire in_valid,
    output wire in_ready,
    input wire [7:0] in_b00, in_b01, in_b02, in_b03,
    input wire [7:0] in_b04, in_b05, in_b06, in_b07,
    input wire [7:0] in_b08, in_b09, in_b10, in_b11,
    input wire [7:0] in_b12, in_b13, in_b14, in_b15,
    input wire [7:0] in_b16, in_b17, in_b18, in_b19,
    input wire [7:0] in_b20, in_b21, in_b22, in_b23,
    input wire [7:0] in_b24, in_b25, in_b26, in_b27,
    input wire [7:0] in_b28, in_b29, in_b30, in_b31,
    input wire peer_valid,
    output wire peer_ready,
    input wire [7:0] peer_data_in,
    input wire [7:0] peer_tag_in,
    input wire peer_last_in,
    output wire out_valid,
    output wire out_last,
    output wire [7:0] out_data,
    output wire [7:0] out_tag,
    output wire out_peer
);
    localparam [7:0] IDLE     = 8'd0;
    localparam [7:0] ACCEPTED = 8'd1;
    localparam [7:0] ARMED    = 8'd2;
    localparam [7:0] STARTED  = 8'd3;
    localparam [7:0] RUN      = 8'd4;
    localparam [7:0] DONE     = 8'd5;
    localparam [7:0] BLOCK_BYTES = STORAGE_ENTRIES / 32'd2;
    localparam [7:0] LAST_ROUND = ROUND_COUNT - 8'd1;
    localparam [7:0] LAST_OUT = BLOCK_BYTES - 8'd1;
    localparam integer CHANNELS = 32'd2;
    localparam integer PEER_DEPTH = 32'd8;
    localparam integer PEER_PTR_BITS = $clog2(PEER_DEPTH);
    localparam integer PEER_COUNT_BITS = $clog2(PEER_DEPTH + 32'd1);
    localparam integer OWNER_BITS = $clog2(CHANNELS + 32'd1);
    localparam [OWNER_BITS-1:0] PORT_MAIN = 2'd0;
    localparam [OWNER_BITS-1:0] PORT_PEER = 2'd1;
    localparam [OWNER_BITS-1:0] PORT_NONE = CHANNELS;

    // Fixed SM4 geometry: 32 byte entries implement four state words
    // and four key-schedule words. Each word is stored least-significant
    // byte first. Inputs 00..15 are plaintext; 16..31 are the master key.
    reg [7:0] bank [0:STORAGE_ENTRIES-1];
    reg [7:0] phase;
    reg [7:0] round_index;
    reg [7:0] out_index;
    reg [7:0] issue_tag;
    reg [7:0] arm_tag;
    reg [7:0] start_tag;
    reg [7:0] key_stamp;
    reg [7:0] done_tag;
    reg window;
    reg arm_seen;
    reg start_seen;

    wire [7:0] key_tau [0:3];
    wire [7:0] round_key [0:3];
    wire [7:0] data_tau [0:3];
    wire [7:0] next_word [0:3];
    integer init_index;
    integer lane_index;

    reg [7:0] peer_data [0:PEER_DEPTH-1];
    reg [7:0] peer_tag [0:PEER_DEPTH-1];
    reg peer_last [0:PEER_DEPTH-1];
    reg [PEER_PTR_BITS-1:0] peer_rd;
    reg [PEER_PTR_BITS-1:0] peer_wr;
    reg [PEER_COUNT_BITS-1:0] peer_count;
    reg [PEER_COUNT_BITS-1:0] peer_count_next;
    reg [OWNER_BITS-1:0] port_owner;
    reg [OWNER_BITS-1:0] port_owner_next;
    reg turn;
    reg turn_next;
    reg main_waiting_next;
    wire main_emit;
    wire peer_emit;
    wire peer_push;
    integer peer_init;

    initial begin
        phase = IDLE;
        round_index = 8'd0;
        out_index = 8'd0;
        issue_tag = 8'd0;
        arm_tag = 8'd0;
        start_tag = 8'd0;
        key_stamp = 8'd0;
        done_tag = 8'd0;
        window = 1'b0;
        arm_seen = 1'b0;
        start_seen = 1'b0;
        lane_index = 32'd0;
        port_owner = PORT_NONE;
        turn = 1'b0;
        peer_rd = {PEER_PTR_BITS{1'b0}};
        peer_wr = {PEER_PTR_BITS{1'b0}};
        peer_count = {PEER_COUNT_BITS{1'b0}};
        for (peer_init = 32'd0; peer_init < PEER_DEPTH;
             peer_init = peer_init + 32'd1) begin
            peer_data[peer_init] = 8'd0;
            peer_tag[peer_init] = 8'd0;
            peer_last[peer_init] = 1'b0;
        end
        for (init_index = 32'd0; init_index < STORAGE_ENTRIES;
             init_index = init_index + 32'd1)
            bank[init_index] = 8'd0;
    end

    function [7:0] sm4_sbox;
        input [7:0] a;
        begin
            case (a)
                8'h00: sm4_sbox=8'hd6; 8'h01: sm4_sbox=8'h90; 8'h02: sm4_sbox=8'he9; 8'h03: sm4_sbox=8'hfe;
                8'h04: sm4_sbox=8'hcc; 8'h05: sm4_sbox=8'he1; 8'h06: sm4_sbox=8'h3d; 8'h07: sm4_sbox=8'hb7;
                8'h08: sm4_sbox=8'h16; 8'h09: sm4_sbox=8'hb6; 8'h0a: sm4_sbox=8'h14; 8'h0b: sm4_sbox=8'hc2;
                8'h0c: sm4_sbox=8'h28; 8'h0d: sm4_sbox=8'hfb; 8'h0e: sm4_sbox=8'h2c; 8'h0f: sm4_sbox=8'h05;
                8'h10: sm4_sbox=8'h2b; 8'h11: sm4_sbox=8'h67; 8'h12: sm4_sbox=8'h9a; 8'h13: sm4_sbox=8'h76;
                8'h14: sm4_sbox=8'h2a; 8'h15: sm4_sbox=8'hbe; 8'h16: sm4_sbox=8'h04; 8'h17: sm4_sbox=8'hc3;
                8'h18: sm4_sbox=8'haa; 8'h19: sm4_sbox=8'h44; 8'h1a: sm4_sbox=8'h13; 8'h1b: sm4_sbox=8'h26;
                8'h1c: sm4_sbox=8'h49; 8'h1d: sm4_sbox=8'h86; 8'h1e: sm4_sbox=8'h06; 8'h1f: sm4_sbox=8'h99;
                8'h20: sm4_sbox=8'h9c; 8'h21: sm4_sbox=8'h42; 8'h22: sm4_sbox=8'h50; 8'h23: sm4_sbox=8'hf4;
                8'h24: sm4_sbox=8'h91; 8'h25: sm4_sbox=8'hef; 8'h26: sm4_sbox=8'h98; 8'h27: sm4_sbox=8'h7a;
                8'h28: sm4_sbox=8'h33; 8'h29: sm4_sbox=8'h54; 8'h2a: sm4_sbox=8'h0b; 8'h2b: sm4_sbox=8'h43;
                8'h2c: sm4_sbox=8'hed; 8'h2d: sm4_sbox=8'hcf; 8'h2e: sm4_sbox=8'hac; 8'h2f: sm4_sbox=8'h62;
                8'h30: sm4_sbox=8'he4; 8'h31: sm4_sbox=8'hb3; 8'h32: sm4_sbox=8'h1c; 8'h33: sm4_sbox=8'ha9;
                8'h34: sm4_sbox=8'hc9; 8'h35: sm4_sbox=8'h08; 8'h36: sm4_sbox=8'he8; 8'h37: sm4_sbox=8'h95;
                8'h38: sm4_sbox=8'h80; 8'h39: sm4_sbox=8'hdf; 8'h3a: sm4_sbox=8'h94; 8'h3b: sm4_sbox=8'hfa;
                8'h3c: sm4_sbox=8'h75; 8'h3d: sm4_sbox=8'h8f; 8'h3e: sm4_sbox=8'h3f; 8'h3f: sm4_sbox=8'ha6;
                8'h40: sm4_sbox=8'h47; 8'h41: sm4_sbox=8'h07; 8'h42: sm4_sbox=8'ha7; 8'h43: sm4_sbox=8'hfc;
                8'h44: sm4_sbox=8'hf3; 8'h45: sm4_sbox=8'h73; 8'h46: sm4_sbox=8'h17; 8'h47: sm4_sbox=8'hba;
                8'h48: sm4_sbox=8'h83; 8'h49: sm4_sbox=8'h59; 8'h4a: sm4_sbox=8'h3c; 8'h4b: sm4_sbox=8'h19;
                8'h4c: sm4_sbox=8'he6; 8'h4d: sm4_sbox=8'h85; 8'h4e: sm4_sbox=8'h4f; 8'h4f: sm4_sbox=8'ha8;
                8'h50: sm4_sbox=8'h68; 8'h51: sm4_sbox=8'h6b; 8'h52: sm4_sbox=8'h81; 8'h53: sm4_sbox=8'hb2;
                8'h54: sm4_sbox=8'h71; 8'h55: sm4_sbox=8'h64; 8'h56: sm4_sbox=8'hda; 8'h57: sm4_sbox=8'h8b;
                8'h58: sm4_sbox=8'hf8; 8'h59: sm4_sbox=8'heb; 8'h5a: sm4_sbox=8'h0f; 8'h5b: sm4_sbox=8'h4b;
                8'h5c: sm4_sbox=8'h70; 8'h5d: sm4_sbox=8'h56; 8'h5e: sm4_sbox=8'h9d; 8'h5f: sm4_sbox=8'h35;
                8'h60: sm4_sbox=8'h1e; 8'h61: sm4_sbox=8'h24; 8'h62: sm4_sbox=8'h0e; 8'h63: sm4_sbox=8'h5e;
                8'h64: sm4_sbox=8'h63; 8'h65: sm4_sbox=8'h58; 8'h66: sm4_sbox=8'hd1; 8'h67: sm4_sbox=8'ha2;
                8'h68: sm4_sbox=8'h25; 8'h69: sm4_sbox=8'h22; 8'h6a: sm4_sbox=8'h7c; 8'h6b: sm4_sbox=8'h3b;
                8'h6c: sm4_sbox=8'h01; 8'h6d: sm4_sbox=8'h21; 8'h6e: sm4_sbox=8'h78; 8'h6f: sm4_sbox=8'h87;
                8'h70: sm4_sbox=8'hd4; 8'h71: sm4_sbox=8'h00; 8'h72: sm4_sbox=8'h46; 8'h73: sm4_sbox=8'h57;
                8'h74: sm4_sbox=8'h9f; 8'h75: sm4_sbox=8'hd3; 8'h76: sm4_sbox=8'h27; 8'h77: sm4_sbox=8'h52;
                8'h78: sm4_sbox=8'h4c; 8'h79: sm4_sbox=8'h36; 8'h7a: sm4_sbox=8'h02; 8'h7b: sm4_sbox=8'he7;
                8'h7c: sm4_sbox=8'ha0; 8'h7d: sm4_sbox=8'hc4; 8'h7e: sm4_sbox=8'hc8; 8'h7f: sm4_sbox=8'h9e;
                8'h80: sm4_sbox=8'hea; 8'h81: sm4_sbox=8'hbf; 8'h82: sm4_sbox=8'h8a; 8'h83: sm4_sbox=8'hd2;
                8'h84: sm4_sbox=8'h40; 8'h85: sm4_sbox=8'hc7; 8'h86: sm4_sbox=8'h38; 8'h87: sm4_sbox=8'hb5;
                8'h88: sm4_sbox=8'ha3; 8'h89: sm4_sbox=8'hf7; 8'h8a: sm4_sbox=8'hf2; 8'h8b: sm4_sbox=8'hce;
                8'h8c: sm4_sbox=8'hf9; 8'h8d: sm4_sbox=8'h61; 8'h8e: sm4_sbox=8'h15; 8'h8f: sm4_sbox=8'ha1;
                8'h90: sm4_sbox=8'he0; 8'h91: sm4_sbox=8'hae; 8'h92: sm4_sbox=8'h5d; 8'h93: sm4_sbox=8'ha4;
                8'h94: sm4_sbox=8'h9b; 8'h95: sm4_sbox=8'h34; 8'h96: sm4_sbox=8'h1a; 8'h97: sm4_sbox=8'h55;
                8'h98: sm4_sbox=8'had; 8'h99: sm4_sbox=8'h93; 8'h9a: sm4_sbox=8'h32; 8'h9b: sm4_sbox=8'h30;
                8'h9c: sm4_sbox=8'hf5; 8'h9d: sm4_sbox=8'h8c; 8'h9e: sm4_sbox=8'hb1; 8'h9f: sm4_sbox=8'he3;
                8'ha0: sm4_sbox=8'h1d; 8'ha1: sm4_sbox=8'hf6; 8'ha2: sm4_sbox=8'he2; 8'ha3: sm4_sbox=8'h2e;
                8'ha4: sm4_sbox=8'h82; 8'ha5: sm4_sbox=8'h66; 8'ha6: sm4_sbox=8'hca; 8'ha7: sm4_sbox=8'h60;
                8'ha8: sm4_sbox=8'hc0; 8'ha9: sm4_sbox=8'h29; 8'haa: sm4_sbox=8'h23; 8'hab: sm4_sbox=8'hab;
                8'hac: sm4_sbox=8'h0d; 8'had: sm4_sbox=8'h53; 8'hae: sm4_sbox=8'h4e; 8'haf: sm4_sbox=8'h6f;
                8'hb0: sm4_sbox=8'hd5; 8'hb1: sm4_sbox=8'hdb; 8'hb2: sm4_sbox=8'h37; 8'hb3: sm4_sbox=8'h45;
                8'hb4: sm4_sbox=8'hde; 8'hb5: sm4_sbox=8'hfd; 8'hb6: sm4_sbox=8'h8e; 8'hb7: sm4_sbox=8'h2f;
                8'hb8: sm4_sbox=8'h03; 8'hb9: sm4_sbox=8'hff; 8'hba: sm4_sbox=8'h6a; 8'hbb: sm4_sbox=8'h72;
                8'hbc: sm4_sbox=8'h6d; 8'hbd: sm4_sbox=8'h6c; 8'hbe: sm4_sbox=8'h5b; 8'hbf: sm4_sbox=8'h51;
                8'hc0: sm4_sbox=8'h8d; 8'hc1: sm4_sbox=8'h1b; 8'hc2: sm4_sbox=8'haf; 8'hc3: sm4_sbox=8'h92;
                8'hc4: sm4_sbox=8'hbb; 8'hc5: sm4_sbox=8'hdd; 8'hc6: sm4_sbox=8'hbc; 8'hc7: sm4_sbox=8'h7f;
                8'hc8: sm4_sbox=8'h11; 8'hc9: sm4_sbox=8'hd9; 8'hca: sm4_sbox=8'h5c; 8'hcb: sm4_sbox=8'h41;
                8'hcc: sm4_sbox=8'h1f; 8'hcd: sm4_sbox=8'h10; 8'hce: sm4_sbox=8'h5a; 8'hcf: sm4_sbox=8'hd8;
                8'hd0: sm4_sbox=8'h0a; 8'hd1: sm4_sbox=8'hc1; 8'hd2: sm4_sbox=8'h31; 8'hd3: sm4_sbox=8'h88;
                8'hd4: sm4_sbox=8'ha5; 8'hd5: sm4_sbox=8'hcd; 8'hd6: sm4_sbox=8'h7b; 8'hd7: sm4_sbox=8'hbd;
                8'hd8: sm4_sbox=8'h2d; 8'hd9: sm4_sbox=8'h74; 8'hda: sm4_sbox=8'hd0; 8'hdb: sm4_sbox=8'h12;
                8'hdc: sm4_sbox=8'hb8; 8'hdd: sm4_sbox=8'he5; 8'hde: sm4_sbox=8'hb4; 8'hdf: sm4_sbox=8'hb0;
                8'he0: sm4_sbox=8'h89; 8'he1: sm4_sbox=8'h69; 8'he2: sm4_sbox=8'h97; 8'he3: sm4_sbox=8'h4a;
                8'he4: sm4_sbox=8'h0c; 8'he5: sm4_sbox=8'h96; 8'he6: sm4_sbox=8'h77; 8'he7: sm4_sbox=8'h7e;
                8'he8: sm4_sbox=8'h65; 8'he9: sm4_sbox=8'hb9; 8'hea: sm4_sbox=8'hf1; 8'heb: sm4_sbox=8'h09;
                8'hec: sm4_sbox=8'hc5; 8'hed: sm4_sbox=8'h6e; 8'hee: sm4_sbox=8'hc6; 8'hef: sm4_sbox=8'h84;
                8'hf0: sm4_sbox=8'h18; 8'hf1: sm4_sbox=8'hf0; 8'hf2: sm4_sbox=8'h7d; 8'hf3: sm4_sbox=8'hec;
                8'hf4: sm4_sbox=8'h3a; 8'hf5: sm4_sbox=8'hdc; 8'hf6: sm4_sbox=8'h4d; 8'hf7: sm4_sbox=8'h20;
                8'hf8: sm4_sbox=8'h79; 8'hf9: sm4_sbox=8'hee; 8'hfa: sm4_sbox=8'h5f; 8'hfb: sm4_sbox=8'h3e;
                8'hfc: sm4_sbox=8'hd7; 8'hfd: sm4_sbox=8'hcb; 8'hfe: sm4_sbox=8'h39; 8'hff: sm4_sbox=8'h48;
                default: sm4_sbox=8'h00;
            endcase
        end
    endfunction

    // A byte of L(B)=B xor rol2(B) xor rol10(B) xor rol18(B) xor rol24(B).
    // a,b,c,d are consecutive bytes in cyclic little-endian order.
    function [7:0] data_l;
        input [7:0] a, b, c, d;
        begin
            data_l = a ^ {a[5:0],d[7:6]} ^ {d[5:0],c[7:6]}
                       ^ {c[5:0],b[7:6]} ^ b;
        end
    endfunction

    // A byte of the key-schedule transform L'(B)=B xor rol13(B) xor rol23(B).
    function [7:0] key_l;
        input [7:0] a, b, c, d;
        begin
            key_l = a ^ {d[2:0],c[7:3]} ^ {c[0],b[7:1]};
        end
    endfunction

    function [7:0] ck_byte;
        input [7:0] r;
        input [7:0] lane;
        begin
            ck_byte = ((r << 8'd2) + (8'd3 - lane)) * 8'd7;
        end
    endfunction

    genvar g;
    generate
        for (g = 32'd0; g < 32'd4; g = g + 32'd1) begin : round_bytes
            localparam [7:0] LANE = g;
            assign key_tau[g] = sm4_sbox(
                bank[32'd20+g] ^ bank[32'd24+g] ^ bank[32'd28+g]
                ^ ck_byte(round_index, LANE));
            assign round_key[g] = bank[32'd16+g] ^ key_l(
                key_tau[g], key_tau[(g+32'd1)%32'd4],
                key_tau[(g+32'd2)%32'd4], key_tau[(g+32'd3)%32'd4]);
            assign data_tau[g] = sm4_sbox(
                bank[32'd4+g] ^ bank[32'd8+g] ^ bank[32'd12+g] ^ round_key[g]);
            assign next_word[g] = bank[g] ^ data_l(
                data_tau[g], data_tau[(g+32'd1)%32'd4],
                data_tau[(g+32'd2)%32'd4], data_tau[(g+32'd3)%32'd4]);
        end
    endgenerate

    assign in_ready = i_ce && (phase == IDLE);
    // Each enabled output reservation emits one byte without backpressure.
    assign main_emit = i_ce && (port_owner == PORT_MAIN);
    assign peer_emit = i_ce && (port_owner == PORT_PEER);
    assign peer_ready = i_ce &&
                        ((peer_count < PEER_DEPTH) || peer_emit);
    assign peer_push = peer_valid && peer_ready;
    assign out_valid = i_ce && (port_owner != PORT_NONE);
    assign out_last = out_valid && ((port_owner == PORT_PEER) ?
                      peer_last[peer_rd] : (out_index == LAST_OUT));
    assign out_tag = (port_owner == PORT_PEER) ? peer_tag[peer_rd] : done_tag;
    assign out_peer = (port_owner == PORT_PEER);
    // SM4 reverses the four result words; bytes within a word remain LSB-first.
    assign out_data = (port_owner == PORT_PEER) ? peer_data[peer_rd] :
                     bank[((8'd3 - (out_index >> 8'd2)) << 8'd2)
                          + (out_index & 8'd3)];

    // Reserve against the occupancy and main demand after this transfer.
    always @(*) begin
        peer_count_next = peer_count;
        case ({peer_push, peer_emit})
            2'b10: peer_count_next = peer_count + 1'b1;
            2'b01: peer_count_next = peer_count - 1'b1;
            default: peer_count_next = peer_count;
        endcase

        main_waiting_next = (phase == DONE);
        if (main_emit && (out_index == LAST_OUT))
            main_waiting_next = 1'b0;
        if ((phase == RUN) && (round_index == LAST_ROUND))
            main_waiting_next = 1'b1;

        turn_next = turn;
        if (main_emit)
            turn_next = 1'b1;
        else if (peer_emit)
            turn_next = 1'b0;

        port_owner_next = PORT_NONE;
        if (main_waiting_next && (peer_count_next != 0)) begin
            if (turn_next)
                port_owner_next = PORT_PEER;
            else
                port_owner_next = PORT_MAIN;
        end else if (main_waiting_next) begin
            port_owner_next = PORT_MAIN;
        end else if (peer_count_next != 0) begin
            port_owner_next = PORT_PEER;
        end
    end

    always @(posedge clk) begin
        if (i_ce) begin
            port_owner <= port_owner_next;
            turn <= turn_next;
            peer_count <= peer_count_next;
            if (peer_push) begin
                peer_data[peer_wr] <= peer_data_in;
                peer_tag[peer_wr] <= peer_tag_in;
                peer_last[peer_wr] <= peer_last_in;
                peer_wr <= peer_wr + 1'b1;
            end
            if (peer_emit)
                peer_rd <= peer_rd + 1'b1;
        end
    end

    always @(posedge clk) begin
        if (i_ce) begin
            case (phase)
                IDLE: begin
                    if (in_valid && in_ready) begin
                        bank[0] <= in_b00; bank[1] <= in_b01;
                        bank[2] <= in_b02; bank[3] <= in_b03;
                        bank[4] <= in_b04; bank[5] <= in_b05;
                        bank[6] <= in_b06; bank[7] <= in_b07;
                        bank[8] <= in_b08; bank[9] <= in_b09;
                        bank[10] <= in_b10; bank[11] <= in_b11;
                        bank[12] <= in_b12; bank[13] <= in_b13;
                        bank[14] <= in_b14; bank[15] <= in_b15;
                        bank[16] <= in_b16; bank[17] <= in_b17;
                        bank[18] <= in_b18; bank[19] <= in_b19;
                        bank[20] <= in_b20; bank[21] <= in_b21;
                        bank[22] <= in_b22; bank[23] <= in_b23;
                        bank[24] <= in_b24; bank[25] <= in_b25;
                        bank[26] <= in_b26; bank[27] <= in_b27;
                        bank[28] <= in_b28; bank[29] <= in_b29;
                        bank[30] <= in_b30; bank[31] <= in_b31;
                        issue_tag <= issue_tag + 8'd1;
                        arm_seen <= 1'b0;
                        start_seen <= 1'b0;
                        round_index <= 8'd0;
                        out_index <= 8'd0;
                        window <= 1'b1;
                        phase <= ACCEPTED;
                    end
                end
                ACCEPTED: begin
                    // Arm the key context by applying the four SM4 FK words.
                    bank[16] <= bank[16] ^ 8'hc6;
                    bank[17] <= bank[17] ^ 8'hba;
                    bank[18] <= bank[18] ^ 8'hb1;
                    bank[19] <= bank[19] ^ 8'ha3;
                    bank[20] <= bank[20] ^ 8'h50;
                    bank[21] <= bank[21] ^ 8'h33;
                    bank[22] <= bank[22] ^ 8'haa;
                    bank[23] <= bank[23] ^ 8'h56;
                    bank[24] <= bank[24] ^ 8'h97;
                    bank[25] <= bank[25] ^ 8'h91;
                    bank[26] <= bank[26] ^ 8'h7d;
                    bank[27] <= bank[27] ^ 8'h67;
                    bank[28] <= bank[28] ^ 8'hdc;
                    bank[29] <= bank[29] ^ 8'h22;
                    bank[30] <= bank[30] ^ 8'h70;
                    bank[31] <= bank[31] ^ 8'hb2;
                    arm_tag <= issue_tag;
                    arm_seen <= 1'b1;
                    phase <= ARMED;
                end
                ARMED: begin
                    start_tag <= arm_tag;
                    start_seen <= 1'b1;
                    phase <= STARTED;
                end
                STARTED: begin
                    // The active key stamp advances with the round schedule.
                    key_stamp <= start_tag;
                    round_index <= 8'd0;
                    phase <= RUN;
                end
                RUN: begin
                    for (lane_index = 32'd0; lane_index < 32'd4;
                         lane_index = lane_index + 32'd1) begin
                        bank[lane_index] <= bank[32'd4+lane_index];
                        bank[32'd4+lane_index] <= bank[32'd8+lane_index];
                        bank[32'd8+lane_index] <= bank[32'd12+lane_index];
                        bank[32'd12+lane_index] <= next_word[lane_index];
                        bank[32'd16+lane_index] <= bank[32'd20+lane_index];
                        bank[32'd20+lane_index] <= bank[32'd24+lane_index];
                        bank[32'd24+lane_index] <= bank[32'd28+lane_index];
                        bank[32'd28+lane_index] <= round_key[lane_index];
                    end
                    if (round_index == LAST_ROUND) begin
                        done_tag <= key_stamp - round_index;
                        out_index <= 8'd0;
                        phase <= DONE;
                    end else begin
                        round_index <= round_index + 8'd1;
                        key_stamp <= key_stamp + 8'd1;
                    end
                end
                DONE: begin
                    if (main_emit) begin
                    if (out_index == LAST_OUT) begin
                        phase <= IDLE;
                        window <= 1'b0;
                        arm_seen <= 1'b0;
                        start_seen <= 1'b0;
                    end else begin
                        out_index <= out_index + 8'd1;
                    end
                    end
                end
                default: begin
                    phase <= IDLE;
                    window <= 1'b0;
                    arm_seen <= 1'b0;
                    start_seen <= 1'b0;
                    round_index <= 8'd0;
                    out_index <= 8'd0;
                end
            endcase
        end
    end

    // Between acceptance and final-byte retirement, finish must belong to
    // the command whose key was armed and whose execution was then started.
    always @(*) begin
        if (window && (phase == DONE))
            assert (arm_seen && start_seen && (done_tag == issue_tag));
    end

    always @(*) begin
        if (i_ce && (port_owner == PORT_MAIN))
            assert (window && arm_seen && start_seen);
    end
endmodule
