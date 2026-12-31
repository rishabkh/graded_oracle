module can_tile_frame_tx #(
    parameter [15:0] WORDS = 16'd4,
    parameter [15:0] BIT_CYCLES = 16'd4
) (
    input  wire clk,
    input  wire rst_n,
    input  wire i_ce,
    input  wire in_valid,
    output wire in_ready,
    input  wire [15:0] in_id,
    input  wire [WORDS*16-1:0] in_tile,
    input  wire can_rx,
    output wire can_tx,
    output reg  out_valid,
    input  wire out_ready,
    output reg  [15:0] out_status,
    output reg  [15:0] out_crc
);
    // Supported configurations: WORDS=1..4, BIT_CYCLES=1..255.
    // One buffered standard-format CAN data-frame attempt, carrying tile words.
    // Arbitration loss and transmission faults produce explicit results rather
    // than retries. Active error-frame generation is outside this controller.
    // Status: 0=acknowledged, 1=arbitration lost, 2=bit fault, 3=no ACK.
    // All timing, including the response bound, counts enabled clock cycles.
    // i_ce=0 freezes every state register independently of bus/handshake inputs.

    localparam [15:0] HEADER_BITS = 16'd19;
    localparam [15:0] CRC_START = HEADER_BITS + WORDS * 16'd16;
    localparam [15:0] RAW_BITS = CRC_START + 16'd15;
    // CRC delimiter, ACK slot, ACK delimiter, seven EOF and three intermission bits.
    localparam [15:0] TAIL_BITS = 16'd13;
    localparam [15:0] MAX_SLOTS = 16'd2 * RAW_BITS + TAIL_BITS;
    localparam [15:0] MAX_SLACK = BIT_CYCLES * RAW_BITS;
    localparam [15:0] MAX_DEADLINE = BIT_CYCLES * MAX_SLOTS + 16'd1;

    reg [15:0] tile_words [0:WORDS-1];
    reg [15:0] id_reg;
    reg active;
    reg window;
    reg [15:0] deadline;
    reg [15:0] bit_timer;
    reg [15:0] raw_left;
    reg [15:0] raw_pos;
    reg [15:0] tail_left;
    reg [15:0] tail_sent;
    reg [15:0] slot_budget;
    reg [15:0] slack;
    reg [15:0] run_count;
    reg last_bit;
    reg stuff_pending;
    reg [15:0] crc_reg;
    reg ack_seen;
    reg [15:0] arbitration_losses;
    reg [15:0] ack_failures;
    reg [15:0] tx_error_count;

    wire [15:0] dlc_value = WORDS * 16'd2;
    assign in_ready = i_ce && !window;
    wire accept_frame = in_valid && in_ready;
    wire raw_region = (raw_left != 16'd0) || stuff_pending;

    reg raw_bit;
    always @(*) begin
        raw_bit = 1'b1;
        if (raw_pos == 16'd0)
            raw_bit = 1'b0;
        else if (raw_pos <= 16'd11)
            raw_bit = id_reg[16'd11 - raw_pos];
        else if (raw_pos <= 16'd14)
            raw_bit = 1'b0; // RTR, IDE, reserved bit
        else if (raw_pos < HEADER_BITS)
            raw_bit = dlc_value[16'd18 - raw_pos];
        else if (raw_pos < CRC_START)
            raw_bit = tile_words[(raw_pos - HEADER_BITS) >> 16'd4]
                                [16'd15 - ((raw_pos - HEADER_BITS) & 16'h000f)];
        else if (raw_pos < RAW_BITS)
            raw_bit = crc_reg[16'd14 - (raw_pos - CRC_START)];
    end

    assign can_tx = !active ? 1'b1 :
                    raw_region ? (stuff_pending ? !last_bit : raw_bit) : 1'b1;

    wire need_stuff = (raw_bit == last_bit) && (run_count >= 16'd4);
    wire ack_slot = active && !raw_region && (tail_sent == 16'd1);
    wire arbitration_bit = active && !stuff_pending &&
                           (raw_left != 16'd0) &&
                           (raw_pos >= 16'd1) && (raw_pos <= 16'd11);
    wire arbitration_lost = arbitration_bit && can_tx && !can_rx;
    wire bit_fault = active && (can_tx != can_rx) && !ack_slot &&
                     !arbitration_lost &&
                     (raw_region || (tail_sent < 16'd10));

    // CAN CRC-15, held in a 16-bit register with an unused zero MSB.
    wire crc_feedback = crc_reg[14] ^ raw_bit;
    wire [15:0] crc_next = {1'b0, crc_reg[13:0], 1'b0} ^
                          (crc_feedback ? 16'h4599 : 16'h0000);

    genvar g;
    generate
        for (g = 0; g < WORDS; g = g + 1) begin : payload_storage
            initial tile_words[g] = 16'd0;
            always @(posedge clk or negedge rst_n) begin
                if (!rst_n)
                    tile_words[g] <= 16'd0;
                else if (accept_frame)
                    tile_words[g] <= in_tile[g*16 +: 16];
            end
        end
    endgenerate

    initial begin
        id_reg = 16'd0;
        active = 1'b0;
        window = 1'b0;
        deadline = 16'd0;
        bit_timer = 16'd0;
        raw_left = 16'd0;
        raw_pos = 16'd0;
        tail_left = 16'd0;
        tail_sent = 16'd0;
        slot_budget = 16'd0;
        slack = 16'd0;
        run_count = 16'd0;
        last_bit = 1'b1;
        stuff_pending = 1'b0;
        crc_reg = 16'd0;
        ack_seen = 1'b0;
        arbitration_losses = 16'd0;
        ack_failures = 16'd0;
        tx_error_count = 16'd0;
        out_valid = 1'b0;
        out_status = 16'd0;
        out_crc = 16'd0;
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            id_reg <= 16'd0;
            active <= 1'b0;
            window <= 1'b0;
            deadline <= 16'd0;
            bit_timer <= 16'd0;
            raw_left <= 16'd0;
            raw_pos <= 16'd0;
            tail_left <= 16'd0;
            tail_sent <= 16'd0;
            slot_budget <= 16'd0;
            slack <= 16'd0;
            run_count <= 16'd0;
            last_bit <= 1'b1;
            stuff_pending <= 1'b0;
            crc_reg <= 16'd0;
            ack_seen <= 1'b0;
            arbitration_losses <= 16'd0;
            ack_failures <= 16'd0;
            tx_error_count <= 16'd0;
            out_valid <= 1'b0;
            out_status <= 16'd0;
            out_crc <= 16'd0;
        end else if (i_ce) begin
            // R: consuming the completion closes the scoped window.
            if (out_valid && out_ready) begin
                out_valid <= 1'b0;
                window <= 1'b0;
            end

            // Q: accepting a command opens a new scoped window.
            if (accept_frame) begin
                id_reg <= in_id;
                active <= 1'b1;
                window <= 1'b1;
                deadline <= MAX_DEADLINE;
                bit_timer <= 16'd0;
                raw_left <= RAW_BITS;
                raw_pos <= 16'd0;
                tail_left <= TAIL_BITS;
                tail_sent <= 16'd0;
                slot_budget <= MAX_SLOTS;
                slack <= 16'd0;
                run_count <= 16'd0;
                last_bit <= 1'b1;
                stuff_pending <= 1'b0;
                crc_reg <= 16'd0;
                ack_seen <= 1'b0;
            end else if (active) begin
                // Completion never depends on another command or out_ready.
                deadline <= deadline - 16'd1;
                if (bit_timer != BIT_CYCLES - 16'd1) begin
                    bit_timer <= bit_timer + 16'd1;
                end else begin
                    bit_timer <= 16'd0;
                    if (arbitration_lost) begin
                        active <= 1'b0;
                        out_valid <= 1'b1;
                        out_status <= 16'd1;
                        out_crc <= crc_reg;
                        if (arbitration_losses != 16'hffff)
                            arbitration_losses <= arbitration_losses + 16'd1;
                    end else if (bit_fault) begin
                        active <= 1'b0;
                        out_valid <= 1'b1;
                        out_status <= 16'd2;
                        out_crc <= crc_reg;
                        if (tx_error_count > 16'hfff7)
                            tx_error_count <= 16'hffff;
                        else
                            tx_error_count <= tx_error_count + 16'd8;
                    end else if (stuff_pending) begin
                        // A complementary inserted bit starts a fresh run.
                        stuff_pending <= 1'b0;
                        last_bit <= !last_bit;
                        run_count <= 16'd1;
                        slot_budget <= slot_budget - 16'd1;
                    end else if (raw_left != 16'd0) begin
                        raw_left <= raw_left - 16'd1;
                        raw_pos <= raw_pos + 16'd1;
                        last_bit <= raw_bit;
                        if (raw_pos < CRC_START)
                            crc_reg <= crc_next;

                        if (need_stuff) begin
                            stuff_pending <= 1'b1;
                            run_count <= 16'd5;
                            slot_budget <= slot_budget - 16'd1;
                        end else begin
                            stuff_pending <= 1'b0;
                            if (raw_bit == last_bit)
                                run_count <= run_count + 16'd1;
                            else
                                run_count <= 16'd1;
                            // An unused stuffing reservation becomes time slack.
                            slot_budget <= slot_budget - 16'd2;
                            slack <= slack + BIT_CYCLES;
                        end
                    end else begin
                        slot_budget <= slot_budget - 16'd1;
                        tail_left <= tail_left - 16'd1;
                        tail_sent <= tail_sent + 16'd1;

                        if (tail_sent == 16'd1) begin
                            ack_seen <= !can_rx;
                            if (can_rx) begin
                                if (ack_failures != 16'hffff)
                                    ack_failures <= ack_failures + 16'd1;
                                if (tx_error_count > 16'hfff7)
                                    tx_error_count <= 16'hffff;
                                else
                                    tx_error_count <= tx_error_count + 16'd8;
                            end
                        end

                        if (tail_sent == TAIL_BITS - 16'd1) begin
                            active <= 1'b0;
                            out_valid <= 1'b1;
                            out_status <= ack_seen ? 16'd0 : 16'd3;
                            out_crc <= crc_reg;
                            if (ack_seen && (tx_error_count != 16'd0))
                                tx_error_count <= tx_error_count - 16'd1;
                        end
                    end
                end
            end
        end
    end

    // Inside the acceptance-to-result-consumption window, an outstanding
    // transmission attempt must complete before its countdown expires.
    always @(posedge clk)
        if (window && active)
            assert (deadline != 16'd0);
endmodule