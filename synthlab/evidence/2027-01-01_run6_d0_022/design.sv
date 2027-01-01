module trace_phase_snapshot #(
    parameter integer DATA_W = 128,
    parameter integer PHASES = 16
) (
    input  wire                  clk,
    input  wire                  i_ce,
    input  wire                  i_src_step,
    input  wire                  in_valid,
    output wire                  in_ready,
    input  wire [DATA_W-1:0]     in_data,
    output wire                  out_valid,
    input  wire                  out_ready,
    output wire [DATA_W-1:0]     out_data,
    output wire [DATA_W-1:0]     out_source_view,
    output wire [DATA_W-1:0]     out_meta_view,
    output wire [DATA_W-1:0]     out_sync_view
);
    // Supported parameters: PHASES is a power of two, at least four;
    // DATA_W is a positive multiple of PHASES.
    localparam integer PHASE_W = $clog2(PHASES);
    localparam integer JOHNSON_W = PHASES / 2;
    localparam integer LANE_W = DATA_W / PHASES;
    localparam logic [PHASE_W-1:0] LAST_PHASE = PHASE_W'(PHASES - 1);

    typedef enum logic [1:0] {
        IDLE  = 2'b00,
        ALIGN = 2'b01,
        OFFER = 2'b10
    } state_t;
    state_t state;

    // Clock-enable abstraction of a producer/observer crossing:
    // i_src_step marks producer edges; the observer runs on each i_ce edge.
    // The functional alignment paths decode the Johnson registers.
    logic [JOHNSON_W-1:0] source_j, meta_j, sync_j;
    logic [PHASE_W-1:0] source_phase, meta_phase, sync_phase;

    // One transaction slot: one unchanged input word and three derived
    // lane-aligned views. All four fields transfer together on out_valid.
    logic [DATA_W-1:0] payload;
    logic [DATA_W-1:0] source_view, meta_view, sync_view;
    logic before_wrap;
    logic pv;

    function automatic [JOHNSON_W-1:0] encode_phase(
        input logic [PHASE_W-1:0] phase
    );
        begin
            if (phase < PHASE_W'(JOHNSON_W))
                encode_phase = {JOHNSON_W{1'b1}} >> (JOHNSON_W - phase);
            else
                encode_phase = {JOHNSON_W{1'b1}} << (phase - JOHNSON_W);
        end
    endfunction

    function automatic [PHASE_W-1:0] decode_phase(
        input logic [JOHNSON_W-1:0] code
    );
        logic [PHASE_W-1:0] ones;
        integer k;
        begin
            ones = {PHASE_W{1'b0}};
            for (k = 0; k < JOHNSON_W; k = k + 1)
                ones = ones + {{(PHASE_W-1){1'b0}}, code[k]};
            if (code[JOHNSON_W-1])
                decode_phase = {PHASE_W{1'b0}} - ones;
            else
                decode_phase = ones;
        end
    endfunction

    function automatic [DATA_W-1:0] align_word(
        input logic [DATA_W-1:0] word,
        input logic [PHASE_W-1:0] phase
    );
        integer unsigned shift_bits;
        begin
            shift_bits = phase * LANE_W;
            align_word = (word << shift_bits)
                       | (word >> (DATA_W - shift_bits));
        end
    endfunction

    // The binary phase shadows provide the independent diagnostic view
    // of each synchronizer position. This is the expected next report;
    // outside ALIGN, the report registers simply retain their values.
    wire [(3*DATA_W)-1:0] expected_views =
        (state == ALIGN)
        ? {align_word(payload, source_phase),
           align_word(payload, meta_phase),
           align_word(payload, sync_phase)}
        : {source_view, meta_view, sync_view};

    assign in_ready = i_ce && (state == IDLE);
    assign out_valid = i_ce && (state == OFFER);
    assign out_data = payload;
    assign out_source_view = source_view;
    assign out_meta_view = meta_view;
    assign out_sync_view = sync_view;

    initial begin
        state = IDLE;
        source_j = {JOHNSON_W{1'b0}};
        meta_j = {JOHNSON_W{1'b0}};
        sync_j = {JOHNSON_W{1'b0}};
        source_phase = {PHASE_W{1'b0}};
        meta_phase = {PHASE_W{1'b0}};
        sync_phase = {PHASE_W{1'b0}};
        payload = {DATA_W{1'b0}};
        source_view = {DATA_W{1'b0}};
        meta_view = {DATA_W{1'b0}};
        sync_view = {DATA_W{1'b0}};
        before_wrap = 1'b1;
        pv = 1'b0;
    end

    always @(posedge clk) begin
        if (i_ce) begin
            pv <= 1'b1;

            // Twisted-ring producer pointer, with exactly PHASES codes.
            if (i_src_step) begin
                source_j <= {source_j[JOHNSON_W-2:0],
                             ~source_j[JOHNSON_W-1]};
                source_phase <= source_phase + PHASE_W'(1);
                if (source_phase == LAST_PHASE)
                    before_wrap <= 1'b0;
            end

            // Two observer-domain synchronizer flops and their phase shadows.
            meta_j <= source_j;
            sync_j <= meta_j;
            meta_phase <= source_phase;
            sync_phase <= meta_phase;

            case (state)
                IDLE: begin
                    if (in_valid) begin
                        payload <= in_data;
                        state <= ALIGN;
                    end
                end
                ALIGN: begin
                    source_view <= align_word(payload, decode_phase(source_j));
                    meta_view <= align_word(payload, decode_phase(meta_j));
                    sync_view <= align_word(payload, decode_phase(sync_j));
                    state <= OFFER;
                end
                OFFER: begin
                    if (out_ready)
                        state <= IDLE;
                end
                default: state <= IDLE;
            endcase
        end
    end

    // Before the first producer-pointer wrap, every enabled update must
    // agree with the preceding cycle's binary-phase interpretation.
    always @(posedge clk) begin
        if (pv && before_wrap && $past(i_ce))
            assert ({source_view, meta_view, sync_view}
                    == $past(expected_views));
    end
endmodule
