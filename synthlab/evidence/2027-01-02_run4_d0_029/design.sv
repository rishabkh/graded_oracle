module laser_sample_sram_scan #(
    parameter integer WORD_W = 32'd32,
    parameter integer DEPTH  = 32'd64
) (
    input  wire                  clk,
    input  wire                  i_reset,
    input  wire                  i_ce,
    input  wire                  i_scope_open,
    input  wire                  i_scope_close,
    input  wire [WORD_W-1:0]     i_error_a,
    input  wire [WORD_W-1:0]     i_error_b,
    output wire                  o_capture,
    output reg                   o_sample_done,
    output reg  [WORD_W-1:0]     o_a_data,
    output reg  [WORD_W-1:0]     o_b_data
);
    localparam integer ADDR_W = $clog2(DEPTH);
    localparam [WORD_W-1:0] ZERO  = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] ONE   = {{(WORD_W-1){1'b0}}, 1'b1};
    localparam [WORD_W-1:0] TWO   = {{(WORD_W-2){1'b0}}, 2'd2};
    localparam [WORD_W-1:0] THREE = {{(WORD_W-2){1'b0}}, 2'd3};
    localparam [WORD_W-1:0] FOUR  = {{(WORD_W-3){1'b0}}, 3'd4};
    localparam [WORD_W-1:0] DEPTH_WORD = DEPTH;
    localparam [WORD_W-1:0] BANK_SIZE = DEPTH / 32'd2;
    localparam [WORD_W-1:0] LAST_ADDR = DEPTH_WORD - ONE;
    localparam [WORD_W-1:0] PH_IDLE  = ZERO;
    localparam [WORD_W-1:0] PH_WRITE = ONE;
    localparam [WORD_W-1:0] PH_READ  = TWO;
    localparam [WORD_W-1:0] PH_CHECK = THREE;

    reg [WORD_W-1:0] sram [0:DEPTH-1];
    reg [WORD_W-1:0] port_a_addr, port_b_addr;
    reg [WORD_W-1:0] write_a, write_b;
    reg [WORD_W-1:0] phase, countdown;
    reg outstanding;
    reg window_active;

    // The inputs are continuous sensor levels, not queued requests.
    // Each capture strobe initiates one autonomous two-channel sample.
    assign o_capture = i_ce && !i_reset && (phase == PH_IDLE);

    initial begin
        port_a_addr = ZERO;
        port_b_addr = BANK_SIZE;
        write_a = ZERO;
        write_b = ZERO;
        o_a_data = ZERO;
        o_b_data = ZERO;
        phase = PH_IDLE;
        countdown = ZERO;
        outstanding = 1'b0;
        window_active = 1'b0;
        o_sample_done = 1'b0;
        for (integer j = 32'd0; j < DEPTH; j = j + 32'd1)
            sram[j] = ZERO;
    end

    // Both SRAM ports have independent address, write-data and output
    // registers. Opposite-direction scans keep the ports in disjoint banks.
    // A captured sample completes after three enabled clock edges.
    always @(posedge clk) begin
        if (i_ce) begin
            if (i_reset) begin
                port_a_addr <= ZERO;
                port_b_addr <= BANK_SIZE;
                write_a <= ZERO;
                write_b <= ZERO;
                o_a_data <= ZERO;
                o_b_data <= ZERO;
                phase <= PH_IDLE;
                countdown <= ZERO;
                outstanding <= 1'b0;
                window_active <= 1'b0;
                o_sample_done <= 1'b0;
            end else begin
                if (i_scope_close)
                    window_active <= 1'b0;
                else if (i_scope_open)
                    window_active <= 1'b1;

                o_sample_done <= 1'b0;
                case (phase)
                    PH_IDLE: begin
                        if (port_a_addr == BANK_SIZE - ONE)
                            port_a_addr <= ZERO;
                        else
                            port_a_addr <= port_a_addr + ONE;

                        if (port_b_addr == BANK_SIZE)
                            port_b_addr <= LAST_ADDR;
                        else
                            port_b_addr <= port_b_addr - ONE;

                        write_a <= i_error_a;
                        write_b <= i_error_b;
                        outstanding <= 1'b1;
                        countdown <= THREE;
                        phase <= PH_WRITE;
                    end

                    PH_WRITE: begin
                        sram[port_a_addr[ADDR_W-1:0]] <= write_a;
                        sram[port_b_addr[ADDR_W-1:0]] <= write_b;
                        countdown <= countdown - ONE;
                        phase <= PH_READ;
                    end

                    PH_READ: begin
                        o_a_data <= sram[port_a_addr[ADDR_W-1:0]];
                        o_b_data <= sram[port_b_addr[ADDR_W-1:0]];
                        countdown <= countdown - ONE;
                        phase <= PH_CHECK;
                    end

                    PH_CHECK: begin
                        if ((o_a_data == write_a) &&
                            (o_b_data == write_b)) begin
                            outstanding <= 1'b0;
                            countdown <= ZERO;
                            o_sample_done <= 1'b1;
                            phase <= PH_IDLE;
                        end else if (countdown != ZERO) begin
                            countdown <= countdown - ONE;
                        end
                    end

                    default: begin
                        phase <= PH_IDLE;
                        outstanding <= 1'b0;
                        countdown <= ZERO;
                    end
                endcase
            end
        end
    end

    always @(posedge clk)
        if (window_active && outstanding)
            assert (countdown != ZERO);
endmodule
