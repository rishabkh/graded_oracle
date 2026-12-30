module weight_spi_master #(
    parameter integer WORD_BITS = 16,
    parameter integer COUNT_BITS = 16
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
    output reg  [WORD_BITS-1:0]     completed_word
);
    localparam [COUNT_BITS-1:0] COUNT_ZERO = {COUNT_BITS{1'b0}};
    localparam [COUNT_BITS-1:0] COUNT_ONE = {{(COUNT_BITS-1){1'b0}}, 1'b1};
    localparam [COUNT_BITS-1:0] WORD_COUNT = WORD_BITS;
    localparam [COUNT_BITS-1:0] LAST_BIT_COUNT = WORD_COUNT - COUNT_ONE;

    reg [WORD_BITS-1:0] command_word;
    reg [WORD_BITS-1:0] tx_shift;
    reg [COUNT_BITS-1:0] bit_count;
    reg mode_cpol;
    reg mode_cpha;
    reg phase;
    reg pv;

    wire [WORD_BITS-1:0] advanced_tx;
    assign advanced_tx = tx_shift << COUNT_ONE;
    assign cmd_ready = i_ce && !busy;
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
                if (cmd_valid && cmd_ready) begin
                    command_word <= cmd_word;
                    tx_shift <= cmd_word;
                    completed_word <= {WORD_BITS{1'b0}};
                    bit_count <= COUNT_ZERO;
                    mode_cpol <= cmd_cpol;
                    mode_cpha <= cmd_cpha;
                    phase <= 1'b0;
                    spi_sclk <= cmd_cpol;
                    spi_mosi <= cmd_cpha ? 1'b0 : cmd_word[WORD_BITS-1];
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
                completed_word <= (completed_word << COUNT_ONE)
                                  | {{(WORD_BITS-1){1'b0}}, spi_mosi};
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

    // done and its report remain available until the next accepted command.
    // The completed serial word equals the previously latched command.
    always @(posedge clk)
        if (pv && done)
            assert (completed_word == $past(command_word));
endmodule