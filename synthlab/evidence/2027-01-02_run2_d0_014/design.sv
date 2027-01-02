module stream_dfi_aligner #(
    parameter integer WORD_BITS = 64,
    parameter integer PIPE_STAGES = 32
) (
    input  wire                     clk,
    input  wire                     i_ce,

    input  wire                     cfg_valid,
    output wire                     cfg_ready,
    input  wire [WORD_BITS-1:0]     cfg_cmd_delay_in,
    input  wire [WORD_BITS-1:0]     cfg_write_latency_in,
    input  wire [WORD_BITS-1:0]     cfg_read_delay_in,

    input  wire                     req_valid,
    output wire                     req_ready,
    input  wire                     req_write,
    input  wire [WORD_BITS-1:0]     req_command,
    input  wire [WORD_BITS-1:0]     req_write_data,

    input  wire                     scope_open,
    input  wire                     scope_close,
    output reg                      scope_active,

    output wire                     dfi_cmd_valid,
    output wire                     dfi_cmd_write,
    output wire [WORD_BITS-1:0]     dfi_command,
    output wire                     dfi_wrdata_en,
    output wire [WORD_BITS-1:0]     dfi_wrdata,
    output wire                     dfi_rddata_en,
    output wire [WORD_BITS-1:0]     resident_count
);
    // Single-outstanding DFI aligner for a streamed block-transfer engine.
    // Parameters require WORD_BITS >= 2 and PIPE_STAGES >= 1.
    // Each delay code selects a tap modulo PIPE_STAGES. Code zero means
    // one enabled clock from capture to command, or command to data enable.
    // The PHY consumes each asserted command/data-enable pulse directly.
    localparam [WORD_BITS-1:0] WORD_ONE =
        {{(WORD_BITS-1){1'b0}}, 1'b1};
    localparam [PIPE_STAGES-1:0] OUTPUT_TAP =
        {1'b1, {(PIPE_STAGES-1){1'b0}}};

    reg [WORD_BITS-1:0] cmd_delay_cfg;
    reg [WORD_BITS-1:0] write_latency_cfg;
    reg [WORD_BITS-1:0] read_delay_cfg;

    reg [PIPE_STAGES-1:0] command_delay_pipe;
    reg [PIPE_STAGES-1:0] write_enable_pipe;
    reg [PIPE_STAGES-1:0] read_enable_pipe;

    // One transaction is held until its command and associated enable
    // have both reached the PHY. No subsequent request advances it.
    reg [WORD_BITS-1:0] held_command;
    reg [WORD_BITS-1:0] held_write_data;
    reg                 held_write;
    reg                 pending_cmd;
    reg                 flight_active;

    // Modular lifetime totals: accepted, command delivered, enable delivered.
    reg [WORD_BITS-1:0] accepted_total;
    reg [WORD_BITS-1:0] command_total;
    reg [WORD_BITS-1:0] completed_total;

    wire take_request;
    wire finish_alignment;

    function automatic [PIPE_STAGES-1:0] delay_token;
        input [WORD_BITS-1:0] raw_delay;
        begin
            delay_token = OUTPUT_TAP >> (raw_delay % PIPE_STAGES);
        end
    endfunction

    // Configuration has priority when both sources offer work while idle.
    // Neither interface acknowledges anything while the aligner is busy.
    assign cfg_ready = i_ce && !pending_cmd && !flight_active;
    assign req_ready = cfg_ready && !cfg_valid;
    assign take_request = req_valid && req_ready;

    assign dfi_command = held_command;
    assign dfi_cmd_write = held_write;
    assign dfi_wrdata = held_write_data;

    assign dfi_cmd_valid = i_ce && pending_cmd &&
                           command_delay_pipe[PIPE_STAGES-1];
    assign dfi_wrdata_en = i_ce && flight_active && held_write &&
                           write_enable_pipe[PIPE_STAGES-1];
    assign dfi_rddata_en = i_ce && flight_active && !held_write &&
                           read_enable_pipe[PIPE_STAGES-1];
    assign finish_alignment = dfi_wrdata_en || dfi_rddata_en;

    // Subtraction is WORD_BITS-wide, so lifetime-total wrap is harmless.
    assign resident_count = accepted_total - completed_total;

    initial begin
        cmd_delay_cfg = {WORD_BITS{1'b0}};
        write_latency_cfg = {WORD_BITS{1'b0}};
        read_delay_cfg = {WORD_BITS{1'b0}};
        command_delay_pipe = {PIPE_STAGES{1'b0}};
        write_enable_pipe = {PIPE_STAGES{1'b0}};
        read_enable_pipe = {PIPE_STAGES{1'b0}};
        held_command = {WORD_BITS{1'b0}};
        held_write_data = {WORD_BITS{1'b0}};
        held_write = 1'b0;
        pending_cmd = 1'b0;
        flight_active = 1'b0;
        accepted_total = {WORD_BITS{1'b0}};
        command_total = {WORD_BITS{1'b0}};
        completed_total = {WORD_BITS{1'b0}};
        scope_active = 1'b0;
    end

    always @(posedge clk) begin
        if (i_ce) begin
            command_delay_pipe <= command_delay_pipe << 1'b1;
            write_enable_pipe <= write_enable_pipe << 1'b1;
            read_enable_pipe <= read_enable_pipe << 1'b1;

            // Q opens the checking window; R closes it, with close priority.
            if (scope_close)
                scope_active <= 1'b0;
            else if (scope_open)
                scope_active <= 1'b1;

            if (cfg_valid && cfg_ready) begin
                cmd_delay_cfg <= cfg_cmd_delay_in;
                write_latency_cfg <= cfg_write_latency_in;
                read_delay_cfg <= cfg_read_delay_in;
            end

            if (take_request) begin
                held_command <= req_command;
                held_write_data <= req_write_data;
                held_write <= req_write;
                pending_cmd <= 1'b1;
                command_delay_pipe <= delay_token(cmd_delay_cfg);
                accepted_total <= accepted_total + WORD_ONE;
            end

            if (dfi_cmd_valid) begin
                pending_cmd <= 1'b0;
                flight_active <= 1'b1;
                command_total <= command_total + WORD_ONE;
                if (held_write)
                    write_enable_pipe <= delay_token(write_latency_cfg);
                else
                    read_enable_pipe <= delay_token(read_delay_cfg);
            end

            if (finish_alignment) begin
                flight_active <= 1'b0;
                completed_total <= completed_total + WORD_ONE;
            end
        end
    end

    always @(*) begin
        if (scope_active)
            assert (resident_count <= WORD_ONE);
    end
endmodule