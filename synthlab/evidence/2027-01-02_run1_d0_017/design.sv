module parallel_memory_controller #(
    parameter integer CHIP_SELECTS = 48,
    parameter integer WORD_W = 8,
    parameter integer WAIT_W = 8,
    parameter integer SEL_W = (CHIP_SELECTS <= 1) ? 1 : $clog2(CHIP_SELECTS)
) (
    input  wire                    clk,
    input  wire                    ce,
    input  wire                    scope_open,
    input  wire                    scope_close,

    input  wire                    cmd_stb,
    input  wire [SEL_W-1:0]        cmd_cs,
    input  wire                    cmd_write,
    input  wire [WORD_W-1:0]       cmd_addr,
    input  wire [WORD_W-1:0]       cmd_wdata,
    output wire                    cmd_busy,

    input  wire                    cfg_stb,
    input  wire [SEL_W-1:0]        cfg_cs,
    input  wire [WAIT_W-1:0]       cfg_setup,
    input  wire [WAIT_W-1:0]       cfg_access,
    input  wire [WAIT_W-1:0]       cfg_hold,
    output wire                    cfg_busy,

    output wire [CHIP_SELECTS-1:0] mem_cs_n,
    output wire                    mem_oe_n,
    output wire                    mem_we_n,
    output wire                    mem_drive,
    output wire [WORD_W-1:0]       mem_addr,
    output wire [WORD_W-1:0]       mem_wdata,
    input  wire [WORD_W-1:0]        mem_rdata,
    output reg                     done,
    output reg  [WORD_W-1:0]       read_data
);
    localparam integer TOTAL_W = WAIT_W + 2;
    localparam [1:0] ST_IDLE   = 2'd0;
    localparam [1:0] ST_SETUP  = 2'd1;
    localparam [1:0] ST_ACCESS = 2'd2;
    localparam [1:0] ST_HOLD   = 2'd3;
    localparam [WAIT_W-1:0] T_ZERO = WAIT_W'(0);
    localparam [WAIT_W-1:0] T_ONE  = WAIT_W'(1);
    localparam [TOTAL_W-1:0] D_ZERO  = TOTAL_W'(0);
    localparam [TOTAL_W-1:0] D_ONE   = TOTAL_W'(1);
    localparam [TOTAL_W-1:0] D_TWO   = TOTAL_W'(2);
    localparam [TOTAL_W-1:0] D_THREE = TOTAL_W'(3);
    localparam [TOTAL_W-1:0] MAX_DEADLINE = {2'b11, {WAIT_W{1'b0}}};
    localparam [SEL_W:0] CHIP_LIMIT = CHIP_SELECTS;

    reg [WAIT_W-1:0] setup_cfg  [0:CHIP_SELECTS-1];
    reg [WAIT_W-1:0] access_cfg [0:CHIP_SELECTS-1];
    reg [WAIT_W-1:0] hold_cfg   [0:CHIP_SELECTS-1];

    reg [1:0] phase;
    reg [WAIT_W-1:0] phase_ticks;
    reg [WAIT_W-1:0] access_ticks;
    reg [WAIT_W-1:0] hold_ticks;
    reg [TOTAL_W-1:0] deadline;
    reg [SEL_W-1:0] selected_cs;
    reg [WORD_W-1:0] address_latched;
    reg [WORD_W-1:0] data_latched;
    reg write_latched;
    reg window;

    integer k;
    initial begin
        phase = ST_IDLE;
        phase_ticks = T_ZERO;
        access_ticks = T_ZERO;
        hold_ticks = T_ZERO;
        deadline = D_ZERO;
        selected_cs = {SEL_W{1'b0}};
        address_latched = {WORD_W{1'b0}};
        data_latched = {WORD_W{1'b0}};
        write_latched = 1'b0;
        window = 1'b0;
        done = 1'b0;
        read_data = {WORD_W{1'b0}};
        for (k = 0; k < CHIP_SELECTS; k = k + 1) begin
            setup_cfg[k] = WAIT_W'(2);
            access_cfg[k] = WAIT_W'(4);
            hold_cfg[k] = WAIT_W'(1);
        end
    end

    // A command/configuration strobe counts only when its busy output is low.
    assign cmd_busy = !ce || (phase != ST_IDLE) ||
                      !({1'b0, cmd_cs} < CHIP_LIMIT);
    assign cfg_busy = !ce || !({1'b0, cfg_cs} < CHIP_LIMIT);

    assign mem_cs_n = (phase == ST_IDLE)
                    ? {CHIP_SELECTS{1'b1}}
                    : ~({{(CHIP_SELECTS-1){1'b0}}, 1'b1} << selected_cs);
    assign mem_oe_n = !((phase == ST_ACCESS) && !write_latched);
    assign mem_we_n = !((phase == ST_ACCESS) && write_latched);
    assign mem_drive = (phase != ST_IDLE) && write_latched;
    assign mem_addr = address_latched;
    assign mem_wdata = data_latched;

    // Wait settings are additional cycles: every phase lasts setting + 1.
    // The deadline counts enabled clocks, including the final completion edge.
    // ce=0 freezes every state register and all active bus strobes.
    always @(posedge clk) begin
        if (ce) begin
            if (scope_close)
                window <= 1'b0;
            else if (scope_open)
                window <= 1'b1;

            done <= 1'b0;

            if (cfg_stb && !cfg_busy) begin
                setup_cfg[cfg_cs] <= cfg_setup;
                access_cfg[cfg_cs] <= cfg_access;
                hold_cfg[cfg_cs] <= cfg_hold;
            end

            if (phase != ST_IDLE)
                deadline <= deadline - D_ONE;

            case (phase)
                ST_IDLE: begin
                    deadline <= D_ZERO;
                    if (cmd_stb && !cmd_busy) begin
                        selected_cs <= cmd_cs;
                        address_latched <= cmd_addr;
                        data_latched <= cmd_wdata;
                        write_latched <= cmd_write;
                        phase <= ST_SETUP;
                        phase_ticks <= setup_cfg[cmd_cs];
                        access_ticks <= access_cfg[cmd_cs];
                        hold_ticks <= hold_cfg[cmd_cs];
                        deadline <= {2'b00, setup_cfg[cmd_cs]}
                                  + {2'b00, access_cfg[cmd_cs]}
                                  + {2'b00, hold_cfg[cmd_cs]} + D_THREE;
                    end
                end
                ST_SETUP: begin
                    if (phase_ticks == T_ZERO) begin
                        phase <= ST_ACCESS;
                        phase_ticks <= access_ticks;
                    end else begin
                        phase_ticks <= phase_ticks - T_ONE;
                    end
                end
                ST_ACCESS: begin
                    if (phase_ticks == T_ZERO) begin
                        if (!write_latched)
                            read_data <= mem_rdata;
                        phase <= ST_HOLD;
                        phase_ticks <= hold_ticks;
                    end else begin
                        phase_ticks <= phase_ticks - T_ONE;
                    end
                end
                ST_HOLD: begin
                    if (phase_ticks == T_ZERO) begin
                        phase <= ST_IDLE;
                        deadline <= D_ZERO;
                        done <= 1'b1;
                    end else begin
                        phase_ticks <= phase_ticks - T_ONE;
                    end
                end
            endcase
        end
    end

    assert property (!(window && (phase != ST_IDLE)) || (deadline != D_ZERO));
endmodule
