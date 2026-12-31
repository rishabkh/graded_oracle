module fetch_completion_queue #(
    parameter integer DEPTH = 4,
    parameter [31:0] PACKET_BYTES = 32'd8,
    parameter integer SERVICE_PERIOD = 8
) (
    input wire clk, i_reset, i_ce,
    input wire i_valid,
    input wire [31:0] i_resume_pc,
    output wire o_ready, o_valid,
    output wire [31:0] o_resume_pc,
    output reg [31:0] o_retired_bytes,
    output reg [$clog2(DEPTH+1)-1:0] o_count,
    output reg [$clog2(SERVICE_PERIOD)-1:0] o_tick,
    output reg [DEPTH*32-1:0] o_entries
);
    reg [31:0] entries [0:DEPTH-1];
    wire due = (o_count != 0) && (o_tick == SERVICE_PERIOD - 1);
    wire push = i_valid && o_ready;
    assign o_ready = (o_count < DEPTH) || due;
    assign o_valid = i_ce && due;
    assign o_resume_pc = entries[0];
    always @(*) begin
        for (integer n = 32'd0; n < DEPTH; n = n + 32'd1)
            o_entries[n*32 +: 32] = entries[n];
    end
    initial begin
        o_retired_bytes = 32'd0;
        o_count = 0;
        o_tick = 0;
        for (integer n = 32'd0; n < DEPTH; n = n + 32'd1)
            entries[n] = 32'd0;
    end
    always @(posedge clk) begin
        if (i_ce) begin
            if (i_reset) begin
                o_retired_bytes <= 32'd0;
                o_count <= 0;
                o_tick <= 0;
                for (integer n = 32'd0; n < DEPTH; n = n + 32'd1)
                    entries[n] <= 32'd0;
            end else begin
                if (o_tick == SERVICE_PERIOD - 1) o_tick <= 0;
                else o_tick <= o_tick + 1'b1;
                case ({push, due})
                    2'b10: o_count <= o_count + 1'b1;
                    2'b01: o_count <= o_count - 1'b1;
                    default: begin end
                endcase
                if (due) begin
                    o_retired_bytes <= o_retired_bytes + PACKET_BYTES;
                    for (integer n = 32'd0; n < DEPTH-1; n = n + 32'd1)
                        entries[n] <= entries[n+1];
                end
                if (push)
                    entries[o_count - (due ? 1'b1 : 1'b0)] <= i_resume_pc;
            end
        end
    end
endmodule

module fetch_pingpong_order #(
    parameter integer ENTRIES = 32'd4
) (
    input  wire        clk,
    input  wire        i_reset,
    input  wire        i_ce,
    output reg         o_arm,
    output reg         o_start,
    output reg         o_finish,
    output reg         o_word_valid,
    output reg  [31:0] o_word,
    output wire        o_completion_valid,
    output wire [31:0] o_completion_pc,
    output wire [31:0] o_retired_bytes,
    output wire        o_fetch_wait
);
    // ENTRIES is even and at least four. Each half holds a fetch packet.
    // Words are generated internally; there is no request handshake.
    // Outputs and event flags are sampled on enabled clock cycles.
    localparam [31:0] HALF_WORDS = ENTRIES / 32'd2;
    localparam integer COMPLETION_DEPTH = 4;
    localparam integer COMPLETION_PERIOD = 8;
    localparam [31:0] PACKET_BYTES = 32'd4 * HALF_WORDS;

    reg [31:0] packet [32'd0:ENTRIES-32'd1];
    reg [31:0] next_pc;
    reg [31:0] read_index;
    reg [31:0] phase;
    reg write_sel;
    reg read_sel;
    reg [1:0] bank_armed;
    reg [1:0] bank_started;

    // Phase 0: initial arm; 1: exchange; 2: start; 3: drain/finish.
    wire [31:0] write_base = write_sel ? HALF_WORDS : 32'd0;
    wire [31:0] read_base  = read_sel  ? HALF_WORDS : 32'd0;
    wire arm_cycle = (phase == 32'd0) ||
                     ((phase == 32'd3) &&
                      (read_index == HALF_WORDS - 32'd1));
    wire finish_offer = (phase == 32'd3) &&
                        (read_index == HALF_WORDS - 32'd1);
    wire completion_ready;
    wire [$clog2(COMPLETION_DEPTH+1)-1:0] completion_count;
    wire [$clog2(COMPLETION_PERIOD)-1:0] completion_tick;
    wire [COMPLETION_DEPTH*32-1:0] completion_entries;
    wire fetch_step = !finish_offer || completion_ready;
    assign o_fetch_wait = finish_offer && !completion_ready;

    // Completion reporting has its own service cadence and keeps running
    // while the fetch stream waits for descriptor space.
    fetch_completion_queue #(
        .DEPTH(COMPLETION_DEPTH), .PACKET_BYTES(PACKET_BYTES),
        .SERVICE_PERIOD(COMPLETION_PERIOD)
    ) completion_queue (
        .clk(clk), .i_reset(i_reset), .i_ce(i_ce),
        .i_valid(finish_offer), .i_resume_pc(next_pc),
        .o_ready(completion_ready), .o_valid(o_completion_valid),
        .o_resume_pc(o_completion_pc), .o_retired_bytes(o_retired_bytes),
        .o_count(completion_count), .o_tick(completion_tick),
        .o_entries(completion_entries)
    );

    initial begin
        next_pc = 32'd0;
        read_index = 32'd0;
        phase = 32'd0;
        write_sel = 1'b0;
        read_sel = 1'b1;
        bank_armed = 2'b00;
        bank_started = 2'b00;
        o_arm = 1'b0;
        o_start = 1'b0;
        o_finish = 1'b0;
        o_word_valid = 1'b0;
        o_word = 32'd0;
        for (integer n = 32'd0; n < ENTRIES; n = n + 32'd1)
            packet[n] = 32'd0;
    end

    always @(posedge clk) begin
        // Even synchronous reset waits for the global clock enable.
        if (i_ce) begin
            if (i_reset) begin
                next_pc <= 32'd0;
                read_index <= 32'd0;
                phase <= 32'd0;
                write_sel <= 1'b0;
                read_sel <= 1'b1;
                bank_armed <= 2'b00;
                bank_started <= 2'b00;
                o_arm <= 1'b0;
                o_start <= 1'b0;
                o_finish <= 1'b0;
                o_word_valid <= 1'b0;
                o_word <= 32'd0;
                for (integer n = 32'd0; n < ENTRIES; n = n + 32'd1)
                    packet[n] <= 32'd0;
            end else begin
                o_arm <= 1'b0;
                o_start <= 1'b0;
                o_finish <= 1'b0;
                o_word_valid <= 1'b0;
                if (fetch_step) begin

                // Arming creates a fresh packet and invalidates its old start.
                // During steady operation this overlaps the other half's finish.
                if (arm_cycle) begin
                    for (integer n = 32'd0; n < HALF_WORDS; n = n + 32'd1)
                        packet[write_base + n] <= next_pc + (32'd4 * n);
                    next_pc <= next_pc + (32'd4 * HALF_WORDS);
                    bank_armed[write_sel] <= 1'b1;
                    bank_started[write_sel] <= 1'b0;
                    o_arm <= 1'b1;
                end

                case (phase)
                    32'd0: begin
                        phase <= 32'd1;
                    end
                    32'd1: begin
                        write_sel <= ~write_sel;
                        read_sel <= ~read_sel;
                        read_index <= 32'd0;
                        phase <= 32'd2;
                    end
                    32'd2: begin
                        // A start records that this half was already armed.
                        bank_started[read_sel] <= bank_armed[read_sel];
                        o_start <= 1'b1;
                        o_word_valid <= 1'b1;
                        o_word <= packet[read_base];
                        read_index <= 32'd1;
                        phase <= 32'd3;
                    end
                    32'd3: begin
                        o_word_valid <= 1'b1;
                        o_word <= packet[read_base + read_index];
                        if (read_index == HALF_WORDS - 32'd1) begin
                            o_finish <= 1'b1;
                            read_index <= 32'd0;
                            phase <= 32'd1;
                        end else begin
                            read_index <= read_index + 32'd1;
                        end
                    end
                    default: begin
                        phase <= 32'd0;
                    end
                endcase
                end
            end
        end
    end

    // Globally, a finishing half must have been armed and then started.
    always @(posedge clk)
        assert (!o_finish ||
                (bank_armed[read_sel] && bank_started[read_sel]));

    always @(posedge clk)
        assert (!o_completion_valid ||
                (o_completion_pc == o_retired_bytes + PACKET_BYTES));
endmodule
