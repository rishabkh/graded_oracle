module rate_absorb_squeeze_ctrl #(
    parameter integer RATE_BYTES    = 8,
    parameter integer PAYLOAD_BYTES = 8,
    parameter integer PERM_CYCLES   = 4,
    parameter integer TAG_W         = 64
) (
    input  wire clk,
    input  wire i_ce,

    input  wire in_valid,
    output wire in_ready,
    input  wire [(8*PAYLOAD_BYTES)-1:0] in_payload,
    input  wire [$clog2(PAYLOAD_BYTES+1)-1:0] in_length,
    input  wire [7:0] in_suffix,
    input  wire [TAG_W-1:0] in_tag,
    output wire arm_event,
    output wire start_event,

    output wire rate_xor_valid,
    output reg  [(8*RATE_BYTES)-1:0] rate_xor_word,
    output wire permute_start,
    input  wire [(8*RATE_BYTES)-1:0] rate_word,

    output wire out_valid,
    input  wire out_ready,
    output reg  [(8*RATE_BYTES)-1:0] out_data,
    output reg  [TAG_W-1:0] out_tag
);
    // Supported parameters: RATE_BYTES, PAYLOAD_BYTES, PERM_CYCLES >= 1;
    // TAG_W >= $clog2(PAYLOAD_BYTES+1).
    //
    // Configuration and payload are one atomic command. The low
    // normalized_length bytes are absorbed, least-significant byte first.
    // Length zero and length codes above PAYLOAD_BYTES mean a full payload.
    // Every accepted command therefore contains everything needed to finish:
    // progress never depends on a later message or configuration input.
    //
    // The XOR port is a non-stalling write interface to a separate sponge
    // datapath sharing i_ce. That datapath completes its permutation within
    // PERM_CYCLES enabled cycles after permute_start. The controller samples
    // rate_word on the following enabled cycle.
    //
    // One output is produced per accepted command. Output valid is independent
    // of ready; transfer occurs on an enabled edge with valid and ready high.

    localparam integer LEN_W = $clog2(PAYLOAD_BYTES+1);
    localparam integer OFFSET_W = (RATE_BYTES <= 1)
                                  ? 1 : $clog2(RATE_BYTES);
    localparam integer PERM_W = $clog2(PERM_CYCLES+1);

    localparam [2:0] PH_IDLE    = 3'd0;
    localparam [2:0] PH_ABSORB  = 3'd1;
    localparam [2:0] PH_SUFFIX  = 3'd2;
    localparam [2:0] PH_PAD     = 3'd3;
    localparam [2:0] PH_PERM    = 3'd4;
    localparam [2:0] PH_SQUEEZE = 3'd5;

    localparam [1:0] RS_ABSORB  = 2'd0;
    localparam [1:0] RS_SUFFIX  = 2'd1;
    localparam [1:0] RS_PAD     = 2'd2;
    localparam [1:0] RS_SQUEEZE = 2'd3;

    reg [2:0] phase;
    reg [1:0] resume_phase;
    reg [PERM_W-1:0] perm_left;
    reg [LEN_W-1:0] length_cfg;
    reg [LEN_W-1:0] remaining;
    reg [OFFSET_W-1:0] byte_offset;
    reg [(8*PAYLOAD_BYTES)-1:0] payload_shift;
    reg [7:0] suffix_cfg;

    // The launch cursor reserves a tagged byte interval. The walk cursor
    // advances independently as bytes actually enter the rate datapath.
    reg [TAG_W-1:0] tag_cfg;
    reg [TAG_W-1:0] launch_cursor;
    reg [TAG_W-1:0] walk_cursor;

    wire [LEN_W-1:0] normalized_length;
    wire command_fire;
    wire absorb_fire;

    assign normalized_length = ((in_length == 0)
                                || (in_length > PAYLOAD_BYTES))
                               ? PAYLOAD_BYTES : in_length;
    assign in_ready = i_ce && (phase == PH_IDLE);
    assign command_fire = in_valid && in_ready;
    assign arm_event = command_fire;

    assign absorb_fire = i_ce && (phase == PH_ABSORB)
                         && (remaining != 0);
    assign start_event = absorb_fire && (remaining == length_cfg);

    assign out_valid = (phase == PH_SQUEEZE);
    assign rate_xor_valid = absorb_fire
                            || (i_ce && (phase == PH_SUFFIX))
                            || (i_ce && (phase == PH_PAD));
    assign permute_start = i_ce && (phase == PH_PERM)
                           && (perm_left == PERM_CYCLES);

    always @(*) begin
        rate_xor_word = {(8*RATE_BYTES){1'b0}};
        case (phase)
            PH_ABSORB:
                rate_xor_word[8*byte_offset +: 8] = payload_shift[7:0];
            PH_SUFFIX:
                rate_xor_word[8*byte_offset +: 8] = suffix_cfg;
            PH_PAD:
                rate_xor_word[8*(RATE_BYTES-1) +: 8] = 8'h80;
            default:
                rate_xor_word = {(8*RATE_BYTES){1'b0}};
        endcase
    end

    initial begin
        phase = PH_IDLE;
        resume_phase = RS_ABSORB;
        perm_left = 0;
        length_cfg = 1;
        remaining = 1;
        byte_offset = 0;
        payload_shift = 0;
        suffix_cfg = 8'h06;
        tag_cfg = 0;
        launch_cursor = 1;
        walk_cursor = 0;
        out_data = 0;
        out_tag = 0;
    end

    always @(posedge clk) begin
        if (i_ce) begin
            case (phase)
                PH_IDLE: begin
                    if (command_fire) begin
                        payload_shift <= in_payload;
                        suffix_cfg <= in_suffix;
                        length_cfg <= normalized_length;
                        remaining <= normalized_length;
                        byte_offset <= 0;
                        tag_cfg <= in_tag;
                        launch_cursor <= in_tag + normalized_length;
                        walk_cursor <= in_tag;
                        phase <= PH_ABSORB;
                    end
                end

                PH_ABSORB: begin
                    if (absorb_fire) begin
                        payload_shift <= payload_shift >> 8;
                        remaining <= remaining - 1'b1;
                        walk_cursor <= walk_cursor + 1'b1;

                        if (byte_offset == RATE_BYTES-1) begin
                            byte_offset <= 0;
                            perm_left <= PERM_CYCLES;
                            phase <= PH_PERM;
                            if (remaining == 1)
                                resume_phase <= RS_SUFFIX;
                            else
                                resume_phase <= RS_ABSORB;
                        end else begin
                            byte_offset <= byte_offset + 1'b1;
                            if (remaining == 1)
                                phase <= PH_SUFFIX;
                        end
                    end
                end

                PH_SUFFIX: begin
                    // A suffix whose top bit occupies the final rate byte
                    // needs a permutation before insertion of final padding.
                    if ((byte_offset == RATE_BYTES-1) && suffix_cfg[7]) begin
                        perm_left <= PERM_CYCLES;
                        resume_phase <= RS_PAD;
                        phase <= PH_PERM;
                    end else begin
                        phase <= PH_PAD;
                    end
                end

                PH_PAD: begin
                    perm_left <= PERM_CYCLES;
                    resume_phase <= RS_SQUEEZE;
                    phase <= PH_PERM;
                end

                PH_PERM: begin
                    if (perm_left != 0) begin
                        perm_left <= perm_left - 1'b1;
                    end else begin
                        case (resume_phase)
                            RS_ABSORB: phase <= PH_ABSORB;
                            RS_SUFFIX: phase <= PH_SUFFIX;
                            RS_PAD:    phase <= PH_PAD;
                            RS_SQUEEZE: begin
                                out_data <= rate_word;
                                out_tag <= walk_cursor - length_cfg;
                                phase <= PH_SQUEEZE;
                            end
                        endcase
                    end
                end

                PH_SQUEEZE: begin
                    // No state affecting this output changes while blocked.
                    if (out_ready)
                        phase <= PH_IDLE;
                end

                default: begin
                    // Hold; normal operation uses the six phases above.
                end
            endcase
        end
    end

    // The returned word carries the tag of its accepted atomic command.
    always @(posedge clk)
        if (out_valid)
            assert (out_tag == tag_cfg);
endmodule
