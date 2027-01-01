module breakpoint_ternary_reply #(
    parameter integer WORD_W = 64
) (
    input  wire                  clk,
    input  wire                  req_valid,
    output wire                  req_ready,
    input  wire                  req_program,
    input  wire [WORD_W-1:0]     req_address,
    input  wire [WORD_W-1:0]     req_mask,
    input  wire [WORD_W-1:0]     req_control,
    output wire                  rsp_valid,
    input  wire                  rsp_ready,
    output wire                  rsp_program,
    output wire                  rsp_hit,
    output wire [WORD_W-1:0]     rsp_address,
    output wire [WORD_W-1:0]     rsp_classes
);
    localparam [WORD_W-1:0] WORD_ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-1:0] WORD_ALL  = {WORD_W{1'b1}};
    localparam [WORD_W-1:0] CLASS_ZERO = {{(WORD_W-1){1'b0}}, 1'b1};

    typedef enum logic [0:0] {
        IDLE     = 1'b0,
        RESPONSE = 1'b1
    } state_t;
    state_t state;

    reg [WORD_W-1:0] watch_address;
    reg [WORD_W-1:0] watch_mask;
    reg [WORD_W-1:0] watch_control;
    reg [WORD_W-1:0] match_ones;
    reg [WORD_W-1:0] match_zeros;
    reg [WORD_W-1:0] blocked_classes;

    reg [WORD_W-1:0] shadow_address;
    reg [WORD_W-1:0] shadow_classes;
    reg reply_program;
    reg reply_hit;
    reg before_disable;

    initial begin
        state           = IDLE;
        watch_address   = WORD_ZERO;
        watch_mask      = WORD_ZERO;
        watch_control   = CLASS_ZERO;
        match_ones      = WORD_ZERO;
        match_zeros     = WORD_ALL;
        blocked_classes = ~CLASS_ZERO;
        shadow_address  = WORD_ZERO;
        shadow_classes  = WORD_ZERO;
        reply_program   = 1'b0;
        reply_hit       = 1'b0;
        before_disable  = 1'b1;
    end

    // One programmed breakpoint and one outstanding response.
    // Mask bits set to one are address wildcards.
    // A programming request supplies the allowed access-class bitmap.
    // A probe supplies its access-class bitmap in req_control; any overlap
    // with the allowed bitmap qualifies. req_mask is unused for probes.
    // Every accepted command, including a programming write, gets a response.
    assign req_ready   = (state == IDLE);
    assign rsp_valid   = (state == RESPONSE);
    assign rsp_program = reply_program;
    assign rsp_hit     = reply_hit;
    assign rsp_address = shadow_address;
    assign rsp_classes = shadow_classes;

    always @(posedge clk) begin
        case (state)
            IDLE: begin
                if (req_valid && req_ready) begin
                    shadow_address <= req_address;
                    shadow_classes <= req_control;
                    reply_program  <= req_program;
                    state          <= RESPONSE;

                    if (req_program) begin
                        watch_address   <= req_address;
                        watch_mask      <= req_mask;
                        watch_control   <= req_control;
                        match_ones      <= req_address & ~req_mask;
                        match_zeros     <= ~req_address & ~req_mask;
                        blocked_classes <= ~req_control;
                        reply_hit       <= 1'b0;

                        // The checking window ends permanently at the first
                        // accepted programming write that disables all classes.
                        if (req_control == WORD_ZERO)
                            before_disable <= 1'b0;
                    end else begin
                        reply_hit <=
                            ((req_address & match_ones) == match_ones) &&
                            ((req_address & match_zeros) == WORD_ZERO) &&
                            ((req_control & ~blocked_classes) != WORD_ZERO);
                    end
                end
            end

            RESPONSE: begin
                // No command can overwrite a response under back-pressure.
                if (rsp_valid && rsp_ready)
                    state <= IDLE;
            end
        endcase
    end

    // Precedence: a reported hit must be justified by the earlier accepted
    // probe address and classes recorded in the shadow registers.
    always @(*) begin
        if (before_disable && (state == RESPONSE) &&
            !reply_program && reply_hit)
            assert (
                (((shadow_address ^ watch_address) & ~watch_mask) == WORD_ZERO) &&
                ((shadow_classes & watch_control) != WORD_ZERO)
            );
    end

    // A reported miss must likewise follow an earlier nonqualifying probe.
    always @(*) begin
        if (before_disable && (state == RESPONSE) &&
            !reply_program && !reply_hit)
            assert (
                (((shadow_address ^ watch_address) & ~watch_mask) != WORD_ZERO) ||
                ((shadow_classes & watch_control) == WORD_ZERO)
            );
    end
endmodule
