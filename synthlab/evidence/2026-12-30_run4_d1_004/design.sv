module weight_spi_command_queue #(
    parameter integer WORD_BITS = 16,
    parameter integer DEPTH = 8,
    parameter integer PTR_BITS = $clog2(DEPTH),
    parameter integer LEVEL_BITS = $clog2(DEPTH+1)
) (
    input  wire clk, rst_n, ce,
    input  wire in_valid,
    output wire in_ready,
    input  wire [WORD_BITS-1:0] in_word,
    input  wire [1:0] in_mode,
    input  wire launch, sample, retire, mosi,
    output wire head_valid,
    output wire [WORD_BITS-1:0] head_word, audit_next,
    output wire [1:0] head_mode,
    output reg [PTR_BITS-1:0] rd_ptr, wr_ptr,
    output reg [LEVEL_BITS-1:0] count
);
    // A launched head slot is reused to accumulate the actual MOSI audit.
    reg [WORD_BITS-1:0] words [0:DEPTH-1];
    reg [1:0] modes [0:DEPTH-1];
    wire push = in_valid && in_ready;
    integer k;

    assign in_ready = ce && (count < DEPTH);
    assign head_valid = (count != 0);
    assign head_word = words[rd_ptr];
    assign head_mode = modes[rd_ptr];
    assign audit_next = (head_word << 1) | {{(WORD_BITS-1){1'b0}}, mosi};

    initial begin
        rd_ptr = 0;
        wr_ptr = 0;
        count = 0;
        for (k = 0; k < DEPTH; k = k + 1) begin
            words[k] = {WORD_BITS{1'b0}};
            modes[k] = 2'b00;
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rd_ptr <= 0;
            wr_ptr <= 0;
            count <= 0;
            for (k = 0; k < DEPTH; k = k + 1) begin
                words[k] <= {WORD_BITS{1'b0}};
                modes[k] <= 2'b00;
            end
        end else if (ce) begin
            case ({push, retire})
                2'b10: count <= count + 1'b1;
                2'b01: count <= count - 1'b1;
            endcase
            if (push) begin
                words[wr_ptr] <= in_word;
                modes[wr_ptr] <= in_mode;
                wr_ptr <= (wr_ptr == DEPTH-1) ? {PTR_BITS{1'b0}} : wr_ptr + 1'b1;
            end
            if (launch)
                words[rd_ptr] <= {WORD_BITS{1'b0}};
            else if (sample)
                words[rd_ptr] <= audit_next;
            if (retire)
                rd_ptr <= (rd_ptr == DEPTH-1) ? {PTR_BITS{1'b0}} : rd_ptr + 1'b1;
        end
    end
endmodule

module weight_spi_master #(
    parameter integer WORD_BITS = 16,
    parameter integer COUNT_BITS = 16,
    parameter integer QUEUE_DEPTH = 8
) (
    input  wire                     clk,
    input  wire                     rst_n,
    input  wire                     i_ce,
    input  wire                     cmd_valid,
    output wire                     cmd_ready,
    input  wire [WORD_BITS-1:0]     cmd_word,
    input  wire                     cmd_cpol,
    input  wire                     cmd_cpha,
    output wire                     spi_cs_n,
    output reg                      spi_sclk,
    output reg                      spi_mosi,
    output reg                      busy,
    output reg                      done,
    output reg  [WORD_BITS-1:0]     completed_word,
    output wire [$clog2(QUEUE_DEPTH+1)-1:0] queue_count
);
    localparam [COUNT_BITS-1:0] COUNT_ZERO = {COUNT_BITS{1'b0}};
    localparam [COUNT_BITS-1:0] COUNT_ONE = {{(COUNT_BITS-1){1'b0}}, 1'b1};
    localparam [COUNT_BITS-1:0] WORD_COUNT = WORD_BITS;
    localparam [COUNT_BITS-1:0] LAST_BIT_COUNT = WORD_COUNT - COUNT_ONE;
    localparam integer QUEUE_PTR_BITS = $clog2(QUEUE_DEPTH);
    wire [QUEUE_PTR_BITS-1:0] queue_rd, queue_wr;
    wire [WORD_BITS-1:0] queue_word, queue_audit_next;
    wire [1:0] queue_mode;
    wire queue_valid, queue_launch, queue_sample, queue_retire;

    reg [WORD_BITS-1:0] command_word;
    reg [WORD_BITS-1:0] tx_shift;
    reg [COUNT_BITS-1:0] bit_count;
    reg mode_cpol;
    reg mode_cpha;
    reg phase;
    reg pv;

    wire [WORD_BITS-1:0] advanced_tx;
    assign advanced_tx = tx_shift << COUNT_ONE;
    assign queue_launch = i_ce && !busy && queue_valid;
    assign queue_sample = i_ce && busy && phase;
    assign queue_retire = queue_sample && (bit_count == LAST_BIT_COUNT);
    weight_spi_command_queue #(
        .WORD_BITS(WORD_BITS), .DEPTH(QUEUE_DEPTH)
    ) command_queue (
        .clk(clk), .rst_n(rst_n), .ce(i_ce),
        .in_valid(cmd_valid), .in_ready(cmd_ready),
        .in_word(cmd_word), .in_mode({cmd_cpol, cmd_cpha}),
        .launch(queue_launch), .sample(queue_sample),
        .retire(queue_retire), .mosi(spi_mosi),
        .head_valid(queue_valid), .head_word(queue_word),
        .audit_next(queue_audit_next), .head_mode(queue_mode),
        .rd_ptr(queue_rd), .wr_ptr(queue_wr), .count(queue_count)
    );
    assign spi_cs_n = !busy;

    initial begin
        command_word = {WORD_BITS{1'b0}};
        tx_shift = {WORD_BITS{1'b0}};
        completed_word = {WORD_BITS{1'b0}};
        bit_count = COUNT_ZERO;
        mode_cpol = 1'b0;
        mode_cpha = 1'b0;
        phase = 1'b0;
        spi_sclk = 1'b0;
        spi_mosi = 1'b0;
        busy = 1'b0;
        done = 1'b0;
        pv = 1'b0;
    end

    // A command is accepted only through the valid/ready handshake.
    // i_ce is a global clock enable: low freezes every state register.
    // Once accepted, a command finishes without any further command input.
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            command_word <= {WORD_BITS{1'b0}};
            tx_shift <= {WORD_BITS{1'b0}};
            completed_word <= {WORD_BITS{1'b0}};
            bit_count <= COUNT_ZERO;
            mode_cpol <= 1'b0;
            mode_cpha <= 1'b0;
            phase <= 1'b0;
            spi_sclk <= 1'b0;
            spi_mosi <= 1'b0;
            busy <= 1'b0;
            done <= 1'b0;
            pv <= 1'b0;
        end else if (i_ce) begin
            pv <= 1'b1;

            if (!busy) begin
                if (queue_launch) begin
                    command_word <= queue_word;
                    tx_shift <= queue_word;
                    completed_word <= {WORD_BITS{1'b0}};
                    bit_count <= COUNT_ZERO;
                    mode_cpol <= queue_mode[1];
                    mode_cpha <= queue_mode[0];
                    phase <= 1'b0;
                    spi_sclk <= queue_mode[1];
                    spi_mosi <= queue_mode[0] ? 1'b0 : queue_word[WORD_BITS-1];
                    busy <= 1'b1;
                    done <= 1'b0;
                end
            end else if (!phase) begin
                // Leading edge: CPHA=0 samples; CPHA=1 launches.
                spi_sclk <= !mode_cpol;
                phase <= 1'b1;
                if (mode_cpha)
                    spi_mosi <= tx_shift[WORD_BITS-1];
            end else begin
                // Trailing edge completes one serial bit in either mode.
                // Record the actual MOSI level as a transmission audit.
                spi_sclk <= mode_cpol;
                phase <= 1'b0;
                completed_word <= queue_audit_next;
                tx_shift <= advanced_tx;
                bit_count <= bit_count + COUNT_ONE;

                if (bit_count == LAST_BIT_COUNT) begin
                    busy <= 1'b0;
                    done <= 1'b1;
                end else if (!mode_cpha) begin
                    spi_mosi <= advanced_tx[WORD_BITS-1];
                end
            end
        end
    end

    // done and its report remain available until the next queued command starts.
    // The completed serial word equals the previously latched command.
    always @(posedge clk)
        if (pv && done)
            assert (completed_word == $past(command_word));
endmodule