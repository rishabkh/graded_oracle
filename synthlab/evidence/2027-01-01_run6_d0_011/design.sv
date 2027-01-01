module banked_multipop_chain_fifo #(
    parameter integer DEPTH   = 64,
    parameter integer LANES   = 4,
    parameter integer DATA_W  = 32,
    parameter integer COUNT_W = 32
) (
    input  wire                         clk,
    input  wire                         i_ce,
    input  wire                         in_valid,
    output wire                         in_ready,
    input  wire [DATA_W-1:0]            in_data,
    input  wire                         pop,
    output wire                         head_valid,
    output wire [COUNT_W-1:0]           head_words,
    output reg  [LANES*DATA_W-1:0]      head_data
);
    // Supported configurations have power-of-two DEPTH and LANES,
    // DEPTH > LANES, and COUNT_W large enough to represent DEPTH.
    // The ingress uses valid/ready. The egress is a clock-enabled
    // group-pop interface: i_ce && pop && head_valid consumes head_words.
    // Lane zero contains the oldest word. A published group is immutable
    // until consumed. All state, including interface state, freezes at !i_ce.
    localparam integer ADDR_W = $clog2(DEPTH);
    localparam integer BANK_W = $clog2(LANES);
    localparam integer ROWS   = DEPTH / LANES;

    localparam [COUNT_W-1:0] ZERO = {COUNT_W{1'b0}};
    localparam [COUNT_W-1:0] ONE = {{(COUNT_W-1){1'b0}}, 1'b1};
    localparam [COUNT_W-1:0] DEPTH_COUNT = COUNT_W'(DEPTH);
    localparam [COUNT_W-1:0] MAX_BURST = COUNT_W'(LANES);

    localparam [1:0] PH_IDLE    = 2'd0;
    localparam [1:0] PH_ARMED   = 2'd1;
    localparam [1:0] PH_STARTED = 2'd2;

    reg [DATA_W-1:0] banks [0:LANES-1][0:ROWS-1];
    reg [COUNT_W-1:0] wr_ptr;
    reg [COUNT_W-1:0] rd_ptr;
    reg [COUNT_W-1:0] issue_ptr;
    reg [COUNT_W-1:0] used_words;
    reg [COUNT_W-1:0] waiting_words;
    reg [COUNT_W-1:0] burst_words;
    reg [1:0] burst_phase;
    reg scope_window;

    // used_words includes the published group; waiting_words does not.
    // Availability is decoded from these independently maintained credits,
    // rather than being gated directly by the sequencing FSM.
    assign in_ready = i_ce && (used_words < DEPTH_COUNT);
    assign head_valid = used_words > waiting_words;
    assign head_words = burst_words;

    wire push = in_valid && in_ready;
    wire arm_event = i_ce && (burst_phase == PH_IDLE)
                         && (waiting_words != ZERO);
    wire start_event = i_ce && (burst_phase == PH_ARMED);
    wire finish_event = i_ce && pop && head_valid;

    // Q: an accepted word changes an empty FIFO into an active FIFO.
    // R: a pop drains the FIFO without a simultaneous replacement word.
    // If R never occurs, the scope remains open indefinitely.
    wire scope_enter = push && (used_words == ZERO);
    wire scope_exit = finish_event && !push
                                    && (used_words == burst_words);

    function automatic [DATA_W-1:0] read_word;
        input [COUNT_W-1:0] position;
        reg [ADDR_W-1:0] address;
        begin
            address = position[ADDR_W-1:0];
            read_word = banks[address[BANK_W-1:0]]
                             [address[ADDR_W-1:BANK_W]];
        end
    endfunction

    integer bank_init;
    integer row_init;
    initial begin
        wr_ptr = ZERO;
        rd_ptr = ZERO;
        issue_ptr = ZERO;
        used_words = ZERO;
        waiting_words = ZERO;
        burst_words = ONE;
        burst_phase = PH_IDLE;
        scope_window = 1'b0;
        head_data = {(LANES*DATA_W){1'b0}};
        for (bank_init = 32'd0; bank_init < LANES;
             bank_init = bank_init + 32'd1) begin
            for (row_init = 32'd0; row_init < ROWS;
                 row_init = row_init + 32'd1) begin
                banks[bank_init][row_init] = {DATA_W{1'b0}};
            end
        end
    end

    always @(posedge clk) begin
        if (i_ce) begin
            if (scope_exit)
                scope_window <= 1'b0;
            else if (scope_enter)
                scope_window <= 1'b1;

            used_words <= used_words
                        + (push ? ONE : ZERO)
                        - (finish_event ? burst_words : ZERO);
            waiting_words <= waiting_words
                           + (push ? ONE : ZERO)
                           - (start_event ? burst_words : ZERO);

            if (push) begin
                banks[wr_ptr[BANK_W-1:0]]
                     [wr_ptr[ADDR_W-1:BANK_W]] <= in_data;
                wr_ptr <= wr_ptr + ONE;
            end

            if (finish_event)
                rd_ptr <= rd_ptr + burst_words;

            case (burst_phase)
                PH_IDLE: begin
                    if (arm_event) begin
                        // ARM reserves up to LANES consecutive head words.
                        burst_words <= (waiting_words < MAX_BURST)
                                     ? waiting_words : MAX_BURST;
                        burst_phase <= PH_ARMED;
                    end
                end

                PH_ARMED: begin
                    // START fetches the reserved group without waiting for pop.
                    for (integer lane = 32'd0; lane < LANES;
                         lane = lane + 32'd1) begin
                        if (COUNT_W'(lane) < burst_words)
                            head_data[lane*DATA_W +: DATA_W]
                                <= read_word(issue_ptr + COUNT_W'(lane));
                        else
                            head_data[lane*DATA_W +: DATA_W]
                                <= {DATA_W{1'b0}};
                    end
                    issue_ptr <= issue_ptr + burst_words;
                    burst_phase <= PH_STARTED;
                end

                PH_STARTED: begin
                    // FINISH retires exactly the advertised group.
                    if (finish_event)
                        burst_phase <= PH_IDLE;
                end

                default: burst_phase <= PH_IDLE;
            endcase
        end
    end

    // Within the latched Q-until-R window, FINISH requires the state
    // reached only by ARM followed by START.
    assert property (!scope_window || !finish_event
                     || (burst_phase == PH_STARTED));
endmodule
