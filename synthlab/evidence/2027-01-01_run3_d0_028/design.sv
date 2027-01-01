module tone_ahb_split_controller #(
    parameter integer WORD_W   = 32'd16,
    parameter integer MASTERS  = 32'd8,
    parameter integer MASTER_W = (MASTERS <= 32'd1) ? 32'd1 : $clog2(MASTERS)
) (
    input  wire                         clk,
    input  wire                         i_ce,
    input  wire                         i_req_valid,
    output wire                         o_req_ready,
    input  wire [MASTER_W-1:0]          i_master,
    input  wire [WORD_W-1:0]            i_work_ticks,
    input  wire [WORD_W-1:0]            i_tone_word,
    output wire                         o_split_response,
    output reg  [MASTERS-1:0]           hsplit,
    output wire [MASTERS*WORD_W-1:0]    o_tone_words,
    output reg  [WORD_W-1:0]            pending_count,
    output reg  [WORD_W-1:0]            active_count,
    input  wire                         i_begin_window,
    input  wire                         i_end_window
);
    // Bookkeeping side of a tone-register AHB slave. An accepted request
    // issues SPLIT and reserves its master's bank entry. Autonomous service
    // later raises that master's HSPLIT bit to release it to the arbiter.
    // HSPLIT is an AHB level indication, not a valid/ready packet interface.
    // i_ce is the bus clock enable; low freezes every state register.
    // WORD_W must be large enough to represent MASTERS.
    localparam [WORD_W-1:0] WORD_ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] WORD_ONE  = {{(WORD_W-1){1'b0}}, 1'b1};
    localparam [WORD_W-1:0] CAPACITY  = MASTERS;
    localparam [MASTERS-1:0] MASK_ZERO = {MASTERS{1'b0}};

    typedef enum logic [1:0] {
        IDLE      = 2'b00,
        WAIT_WORK = 2'b01,
        RESUME    = 2'b10
    } state_t;
    state_t state;

    reg window_open;
    reg [MASTERS-1:0] split_pending;
    reg [WORD_W-1:0] work_ticks [0:MASTERS-1];
    reg [WORD_W-1:0] tone_word  [0:MASTERS-1];

    wire [MASTERS-1:0] occupied_mask = split_pending | hsplit;
    wire master_in_range = (i_master < MASTERS);

    // A master cannot overwrite an outstanding request. The RESUME state
    // also inserts a release bubble when only HSPLIT indications remain.
    assign o_req_ready = i_ce && master_in_range &&
                         ((state == IDLE) || (state == WAIT_WORK)) &&
                         !occupied_mask[i_master];
    wire take_request = i_req_valid && o_req_ready;
    assign o_split_response = take_request;

    reg [MASTERS-1:0] admit_mask;
    reg [MASTERS-1:0] complete_mask;
    integer scan;
    always @(*) begin
        admit_mask = MASK_ZERO;
        complete_mask = MASK_ZERO;
        if (take_request)
            admit_mask[i_master] = 1'b1;
        for (scan = 32'd0; scan < MASTERS; scan = scan + 32'd1) begin
            if (split_pending[scan] && (work_ticks[scan] == WORD_ZERO))
                complete_mask[scan] = 1'b1;
        end
    end

    wire [MASTERS-1:0] pending_next =
        (split_pending & ~complete_mask) | admit_mask;

    // Explicitly widened population sums avoid one-bit addition truncation.
    // The population equalities supplied externally bound the 16-bit counts.
    reg [WORD_W-1:0] pending_population;
    reg [WORD_W-1:0] occupied_population;
    reg [WORD_W-1:0] completion_population;
    reg [WORD_W-1:0] hsplit_population;
    integer bit_index;
    always @(*) begin
        pending_population = WORD_ZERO;
        occupied_population = WORD_ZERO;
        completion_population = WORD_ZERO;
        hsplit_population = WORD_ZERO;
        for (bit_index = 32'd0; bit_index < MASTERS; bit_index = bit_index + 32'd1) begin
            pending_population = pending_population +
                {{(WORD_W-1){1'b0}}, split_pending[bit_index]};
            occupied_population = occupied_population +
                {{(WORD_W-1){1'b0}}, occupied_mask[bit_index]};
            completion_population = completion_population +
                {{(WORD_W-1){1'b0}}, complete_mask[bit_index]};
            hsplit_population = hsplit_population +
                {{(WORD_W-1){1'b0}}, hsplit[bit_index]};
        end
    end

    genvar bank;
    generate
        for (bank = 32'd0; bank < MASTERS; bank = bank + 32'd1) begin : g_words
            // A master's word remains stored through its HSPLIT indication.
            assign o_tone_words[bank*WORD_W +: WORD_W] = tone_word[bank];
        end
    endgenerate

    integer init_index;
    initial begin
        state = IDLE;
        window_open = 1'b0;
        split_pending = MASK_ZERO;
        hsplit = MASK_ZERO;
        pending_count = WORD_ZERO;
        active_count = WORD_ZERO;
        for (init_index = 32'd0; init_index < MASTERS; init_index = init_index + 32'd1) begin
            work_ticks[init_index] = WORD_ZERO;
            tone_word[init_index] = WORD_ZERO;
        end
    end

    integer entry;
    always @(posedge clk) begin
        if (i_ce) begin
            // Completed masters spend one enabled cycle in HSPLIT before
            // their reservations disappear. New allocations cannot collide
            // with either pending work or an existing HSPLIT indication.
            split_pending <= pending_next;
            hsplit <= complete_mask;
            pending_count <= pending_count +
                (take_request ? WORD_ONE : WORD_ZERO) - completion_population;
            active_count <= active_count +
                (take_request ? WORD_ONE : WORD_ZERO) - hsplit_population;

            for (entry = 32'd0; entry < MASTERS; entry = entry + 32'd1) begin
                if (take_request && (i_master == entry)) begin
                    work_ticks[entry] <= i_work_ticks;
                    tone_word[entry] <= i_tone_word;
                end else if (split_pending[entry] &&
                             (work_ticks[entry] != WORD_ZERO)) begin
                    work_ticks[entry] <= work_ticks[entry] - WORD_ONE;
                end
            end

            if (pending_next != MASK_ZERO)
                state <= WAIT_WORK;
            else if (complete_mask != MASK_ZERO)
                state <= RESUME;
            else
                state <= IDLE;

            // Re-openable between-events scope; the end event has priority.
            if (i_end_window)
                window_open <= 1'b0;
            else if (i_begin_window)
                window_open <= 1'b1;
        end
    end

    always @(*) begin
        if (window_open)
            assert (pending_count <= CAPACITY);
    end

    always @(*) begin
        if (window_open)
            assert (active_count <= CAPACITY);
    end
endmodule
