module meso_position_queue #(
    parameter integer WORD_W = 128,
    parameter integer ENTRIES = 4,
    parameter integer DEPTH = 6
) (
    input wire clk, input wire rst_n, input wire i_ce,
    input wire push_valid, output wire push_ready,
    input wire [ENTRIES*WORD_W-1:0] push_words,
    input wire [$clog2(ENTRIES+1)-1:0] push_count,
    input wire push_phase,
    output wire pop_valid, input wire pop_ready,
    output wire [ENTRIES*WORD_W-1:0] pop_words,
    output wire [WORD_W-1:0] pop_start, pop_end,
    output wire pop_phase,
    output reg [$clog2(DEPTH)-1:0] read_index, write_index,
    output reg [$clog2(DEPTH+1)-1:0] used,
    output reg [DEPTH*WORD_W-1:0] starts, ends
);
    localparam integer COUNT_W = $clog2(ENTRIES+1);
    localparam [COUNT_W-1:0] CAPACITY = ENTRIES;
    reg [ENTRIES*WORD_W-1:0] words [0:DEPTH-1];
    reg [WORD_W-1:0] first_position [0:DEPTH-1];
    reg [WORD_W-1:0] limit_position [0:DEPTH-1];
    reg trained_phase [0:DEPTH-1];
    reg [WORD_W-1:0] next_position;
    wire push = push_valid && push_ready;
    wire pop = i_ce && pop_valid && pop_ready;
    integer n, view;

    assign push_ready = i_ce && (used < DEPTH) && (push_count <= CAPACITY);
    assign pop_valid = (used != 0);
    assign pop_words = words[read_index];
    assign pop_start = first_position[read_index];
    assign pop_end = limit_position[read_index];
    assign pop_phase = trained_phase[read_index];

    initial begin
        read_index = 0;
        write_index = 0;
        used = 0;
        next_position = {WORD_W{1'b0}};
        for (n = 0; n < DEPTH; n = n + 1) begin
            words[n] = {ENTRIES*WORD_W{1'b0}};
            first_position[n] = {WORD_W{1'b0}};
            limit_position[n] = {WORD_W{1'b0}};
            trained_phase[n] = 1'b0;
        end
    end

    always @(*) begin
        for (view = 0; view < DEPTH; view = view + 1) begin
            starts[view*WORD_W +: WORD_W] = first_position[view];
            ends[view*WORD_W +: WORD_W] = limit_position[view];
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            read_index <= 0;
            write_index <= 0;
            used <= 0;
            next_position <= {WORD_W{1'b0}};
            for (n = 0; n < DEPTH; n = n + 1) begin
                words[n] <= {ENTRIES*WORD_W{1'b0}};
                first_position[n] <= {WORD_W{1'b0}};
                limit_position[n] <= {WORD_W{1'b0}};
                trained_phase[n] <= 1'b0;
            end
        end else if (i_ce) begin
            if (push) begin
                words[write_index] <= push_words;
                first_position[write_index] <= next_position;
                limit_position[write_index] <= next_position + push_count;
                trained_phase[write_index] <= push_phase;
                next_position <= next_position + push_count;
                if (write_index == DEPTH-1)
                    write_index <= 0;
                else
                    write_index <= write_index + 1'b1;
            end
            if (pop) begin
                if (read_index == DEPTH-1)
                    read_index <= 0;
                else
                    read_index <= read_index + 1'b1;
            end
            case ({push, pop})
                2'b10: used <= used + 1'b1;
                2'b01: used <= used - 1'b1;
                default: used <= used;
            endcase
        end
    end
endmodule

module meso_boot_frame_bridge #(
    parameter integer WORD_W = 128,
    parameter integer ENTRIES = 4
) (
    input  wire clk,
    input  wire rst_n,
    input  wire i_ce,
    input  wire in_valid,
    output wire in_ready,
    input  wire [ENTRIES*WORD_W-1:0] in_words,
    input  wire [$clog2(ENTRIES+1)-1:0] in_count,
    input  wire calibrated_phase,
    input  wire handoff_event,
    output wire out_valid,
    input  wire out_ready,
    output reg  [ENTRIES*WORD_W-1:0] out_words,
    output reg  [$clog2(ENTRIES+1)-1:0] out_count,
    output reg  [WORD_W-1:0] out_word_position,
    output reg  [WORD_W-1:0] out_end_position
);
    localparam integer COUNT_W = $clog2(ENTRIES+1);
    localparam [COUNT_W-1:0] CAPACITY = ENTRIES;
    localparam [1:0] ST_IDLE   = 2'b00;
    localparam [1:0] ST_EVEN   = 2'b01;
    localparam [1:0] ST_ODD    = 2'b10;
    localparam [1:0] ST_COMMIT = 2'b11;

    // One transaction is a bundle of ENTRIES WORD_W-bit word slots.
    // The first in_count slots are occupied. Invalid lengths are refused.
    // i_ce is the common transfer qualifier for both interfaces.
    reg [ENTRIES*WORD_W-1:0] src_words;
    reg [COUNT_W-1:0] src_count;

    // Reference-clock model of the two alternating capture edges.
    // Each tap bank contains four independent 128-bit word slots by default.
    // A held source bundle permits both mesochronous samples to settle.
    reg phase;
    reg [ENTRIES*WORD_W-1:0] sample_even_words;
    reg [ENTRIES*WORD_W-1:0] sample_odd_words;
    reg [COUNT_W-1:0] sample_even_count;
    reg [COUNT_W-1:0] sample_odd_count;

    // The externally trained safe-tap choice is latched per transaction.
    reg phase_select;
    reg [1:0] stage;
    reg present;
    reg before_handoff;
    reg pv;
    localparam integer Q_DEPTH = 6;
    wire [ENTRIES*WORD_W-1:0] queued_words;
    wire [WORD_W-1:0] queued_start, queued_end;
    wire [WORD_W-1:0] queued_span = queued_end - queued_start;
    wire queued_valid, queued_phase;
    wire queue_accept = (stage == ST_IDLE) && !present;
    wire [$clog2(Q_DEPTH)-1:0] queue_read, queue_write;
    wire [$clog2(Q_DEPTH+1)-1:0] queue_used;
    wire [Q_DEPTH*WORD_W-1:0] queue_starts, queue_ends;

    meso_position_queue #(.WORD_W(WORD_W), .ENTRIES(ENTRIES),
                          .DEPTH(Q_DEPTH)) ingress (
        .clk(clk), .rst_n(rst_n), .i_ce(i_ce),
        .push_valid(in_valid), .push_ready(in_ready),
        .push_words(in_words), .push_count(in_count),
        .push_phase(calibrated_phase), .pop_valid(queued_valid),
        .pop_ready(queue_accept), .pop_words(queued_words),
        .pop_start(queued_start), .pop_end(queued_end),
        .pop_phase(queued_phase), .read_index(queue_read),
        .write_index(queue_write), .used(queue_used),
        .starts(queue_starts), .ends(queue_ends)
    );

    wire sampling_held = (stage != ST_IDLE) || present;
    wire [ENTRIES*WORD_W-1:0] capture_words =
        sampling_held ? src_words : queued_words;
    wire [COUNT_W-1:0] capture_count =
        sampling_held ? src_count : queued_span;

    assign out_valid = i_ce && present;

    initial begin
        src_words = {ENTRIES*WORD_W{1'b0}};
        src_count = {COUNT_W{1'b0}};
        out_word_position = {WORD_W{1'b0}};
        out_end_position = {WORD_W{1'b0}};
        sample_even_words = {ENTRIES*WORD_W{1'b0}};
        sample_odd_words = {ENTRIES*WORD_W{1'b0}};
        sample_even_count = {COUNT_W{1'b0}};
        sample_odd_count = {COUNT_W{1'b0}};
        out_words = {ENTRIES*WORD_W{1'b0}};
        out_count = {COUNT_W{1'b0}};
        phase = 1'b0;
        phase_select = 1'b0;
        stage = ST_IDLE;
        present = 1'b0;
        before_handoff = 1'b1;
        pv = 1'b0;
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            src_words <= {ENTRIES*WORD_W{1'b0}};
            src_count <= {COUNT_W{1'b0}};
            out_word_position <= {WORD_W{1'b0}};
            out_end_position <= {WORD_W{1'b0}};
            sample_even_words <= {ENTRIES*WORD_W{1'b0}};
            sample_odd_words <= {ENTRIES*WORD_W{1'b0}};
            sample_even_count <= {COUNT_W{1'b0}};
            sample_odd_count <= {COUNT_W{1'b0}};
            out_words <= {ENTRIES*WORD_W{1'b0}};
            out_count <= {COUNT_W{1'b0}};
            phase <= 1'b0;
            phase_select <= 1'b0;
            stage <= ST_IDLE;
            present <= 1'b0;
            before_handoff <= 1'b1;
            pv <= 1'b0;
        end else if (i_ce) begin
            pv <= 1'b1;
            phase <= !phase;
            if (handoff_event)
                before_handoff <= 1'b0;

            // Alternate capture enables represent the two sampling phases.
            // Idle samples are not accepted requests and may have any header.
            if (!phase) begin
                sample_even_words <= capture_words;
                sample_even_count <= capture_count;
            end else begin
                sample_odd_words <= capture_words;
                sample_odd_count <= capture_count;
            end

            case (stage)
                ST_IDLE: begin
                    if (present) begin
                        if (out_ready)
                            present <= 1'b0;
                    end else begin
                        // Invalid-cycle sidebands are unconstrained by length.
                        out_words <= queued_words;
                        out_count <= queued_span;
                        if (queued_valid && queue_accept) begin
                            src_words <= queued_words;
                            src_count <= queued_span;
                            out_word_position <= queued_start;
                            out_end_position <= queued_end;
                            phase_select <= queued_phase;
                            stage <= ST_EVEN;
                        end
                    end
                end
                ST_EVEN: begin
                    if (!phase)
                        stage <= ST_ODD;
                end
                ST_ODD: begin
                    if (phase)
                        stage <= ST_COMMIT;
                end
                ST_COMMIT: begin
                    if (phase_select) begin
                        out_words <= sample_odd_words;
                        out_count <= sample_odd_count;
                    end else begin
                        out_words <= sample_even_words;
                        out_count <= sample_even_count;
                    end
                    present <= 1'b1;
                    stage <= ST_IDLE;
                end
            endcase
        end
    end

    // Before the first handoff, each newly advertised bundle has at most
    // ENTRIES occupied slots; the count field can encode larger values.
    always @(posedge clk)
        if (pv && before_handoff && $rose(out_valid))
            assert (out_count <= CAPACITY);

    always @(posedge clk)
        if (pv && present)
            assert ((out_end_position - out_word_position) == out_count);
endmodule
