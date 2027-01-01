module fault_commit_gather #(
    parameter integer WORD_W = 32, SLOT_COUNT = 8, ENTRIES = 4,
    parameter integer TAG_W = $clog2(SLOT_COUNT),
    parameter integer PTR_W = $clog2(ENTRIES),
    parameter integer COUNT_W = $clog2(ENTRIES + 1)
) (
    input wire clk, rst_n, i_ce,
    input wire in_valid,
    output wire in_ready,
    input wire [WORD_W-1:0] in_result,
    input wire in_exception,
    output wire out_valid,
    input wire out_ready,
    output wire [WORD_W-1:0] out_result,
    output wire out_exception,
    output wire [TAG_W-1:0] out_tag,
    output reg [TAG_W-1:0] scan,
    output reg [PTR_W-1:0] rd, wr,
    output reg [COUNT_W-1:0] used,
    output wire [ENTRIES*WORD_W-1:0] saved_results,
    output wire [ENTRIES*TAG_W-1:0] saved_tags,
    output reg [ENTRIES-1:0] saved_exceptions
);
    reg [WORD_W-1:0] values [0:ENTRIES-1];
    reg [TAG_W-1:0] tags [0:ENTRIES-1];
    wire push = in_valid && in_ready;
    wire pop = out_valid && out_ready;
    assign in_ready = i_ce && (used < ENTRIES);
    assign out_valid = i_ce && (used != 0);
    assign out_result = values[rd];
    assign out_exception = saved_exceptions[rd];
    assign out_tag = tags[rd];
    genvar port_slot;
    generate for (port_slot = 0; port_slot < ENTRIES; port_slot = port_slot + 1) begin : state_ports
        assign saved_results[port_slot*WORD_W +: WORD_W] = values[port_slot];
        assign saved_tags[port_slot*TAG_W +: TAG_W] = tags[port_slot];
    end endgenerate
    integer slot;
    initial begin
        scan = 0;
        rd = 0;
        wr = 0;
        used = 0;
        saved_exceptions = {ENTRIES{1'b0}};
        for (slot = 0; slot < ENTRIES; slot = slot + 1) begin
            values[slot] = {WORD_W{1'b0}};
            tags[slot] = {TAG_W{1'b0}};
        end
    end
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            scan <= 0;
            rd <= 0;
            wr <= 0;
            used <= 0;
            saved_exceptions <= {ENTRIES{1'b0}};
            for (slot = 0; slot < ENTRIES; slot = slot + 1) begin
                values[slot] <= {WORD_W{1'b0}};
                tags[slot] <= {TAG_W{1'b0}};
            end
        end else if (i_ce) begin
            if (push) begin
                values[wr] <= in_result;
                tags[wr] <= scan;
                saved_exceptions[wr] <= in_exception;
                wr <= (wr == ENTRIES-1) ? 0 : wr + 1'b1;
                scan <= (scan == SLOT_COUNT-1) ? 0 : scan + 1'b1;
            end
            if (pop)
                rd <= (rd == ENTRIES-1) ? 0 : rd + 1'b1;
            case ({push, pop})
                2'b10: used <= used + 1'b1;
                2'b01: used <= used - 1'b1;
                default: used <= used;
            endcase
        end
    end
endmodule

module fault_test_reorder_buffer #(
    parameter integer WORD_W = 32'd32,
    parameter integer DEPTH  = 32'd8
) (
    input  wire                            clk,
    input  wire                            rst_n,
    input  wire                            i_ce,
    input  wire                            i_issue_valid,
    output wire                            o_issue_ready,
    input  wire [WORD_W-32'd1:32'd0]       i_operand,
    input  wire                            i_slow,
    output wire                            o_commit_valid,
    input  wire                            i_commit_ready,
    output wire [WORD_W-32'd1:32'd0]       o_commit_result,
    output wire                            o_commit_exception
);
    // Self-test micro-operations increment an operand and report overflow.
    // Slow operations have three enabled execution cycles; fast ones have one.
    // Completion may therefore be out of order, but retirement is ordered.
    // i_ce freezes all state and suppresses both interface handshakes.
    localparam [WORD_W-32'd1:32'd0] ZERO = {WORD_W{1'b0}};
    localparam [WORD_W-32'd1:32'd0] ONE =
        {{(WORD_W-32'd1){1'b0}}, 1'b1};
    localparam [WORD_W-32'd1:32'd0] DEPTH_COUNT = DEPTH;
    localparam [WORD_W-32'd1:32'd0] LAST_ENTRY = DEPTH_COUNT - ONE;

    reg [WORD_W-32'd1:32'd0] head;
    reg [WORD_W-32'd1:32'd0] tail;
    reg [WORD_W-32'd1:32'd0] occupancy;
    reg [DEPTH-32'd1:32'd0] live;
    reg [DEPTH-32'd1:32'd0] done;
    reg [DEPTH-32'd1:32'd0] exc;
    reg [DEPTH-32'd1:32'd0] delay_first;
    reg [DEPTH-32'd1:32'd0] delay_second;
    reg [WORD_W-32'd1:32'd0] result [32'd0:DEPTH-32'd1];
    reg armed;
    reg pv;

    wire issue_fire;
    wire commit_fire;
    wire [WORD_W-32'd1:32'd0] live_sum [32'd0:DEPTH];
    wire [WORD_W-32'd1:32'd0] live_count;
    localparam integer GATHER_DEPTH = 4;
    localparam integer ROB_TAG_W = $clog2(DEPTH);
    localparam integer GATHER_PTR_W = $clog2(GATHER_DEPTH);
    localparam integer GATHER_COUNT_W = $clog2(GATHER_DEPTH + 1);
    wire gather_offer, gather_ready;
    wire [ROB_TAG_W-1:0] gather_scan, gather_tag;
    wire [GATHER_PTR_W-1:0] gather_rd, gather_wr;
    wire [GATHER_COUNT_W-1:0] gather_used;
    wire [GATHER_DEPTH*WORD_W-1:0] gather_results;
    wire [GATHER_DEPTH*ROB_TAG_W-1:0] gather_tags;
    wire [GATHER_DEPTH-1:0] gather_exceptions;

    assign gather_offer = live[gather_scan] && done[gather_scan] &&
        ((gather_scan != head) || (gather_used == 0));
    fault_commit_gather #(
        .WORD_W(WORD_W), .SLOT_COUNT(DEPTH), .ENTRIES(GATHER_DEPTH)
    ) commit_gather (
        .clk(clk), .rst_n(rst_n), .i_ce(i_ce),
        .in_valid(gather_offer), .in_ready(gather_ready),
        .in_result(result[gather_scan]), .in_exception(exc[gather_scan]),
        .out_valid(o_commit_valid), .out_ready(i_commit_ready),
        .out_result(o_commit_result), .out_exception(o_commit_exception),
        .out_tag(gather_tag), .scan(gather_scan),
        .rd(gather_rd), .wr(gather_wr), .used(gather_used),
        .saved_results(gather_results), .saved_tags(gather_tags),
        .saved_exceptions(gather_exceptions)
    );

    // Admission uses the actual tail slot, not the accounting counter.
    assign o_issue_ready = i_ce && !live[tail];
    assign issue_fire = i_issue_valid && o_issue_ready;
    assign commit_fire = o_commit_valid && i_commit_ready;
    assign live_sum[32'd0] = ZERO;
    assign live_count = live_sum[DEPTH];

    initial begin
        head = ZERO;
        tail = ZERO;
        occupancy = ZERO;
        armed = 1'b0;
        pv = 1'b0;
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            head <= ZERO;
            tail <= ZERO;
            occupancy <= ZERO;
            armed <= 1'b0;
            pv <= 1'b0;
        end else if (i_ce) begin
            pv <= 1'b1;

            // Q is the first retirement carrying an exception report.
            if (commit_fire && exc[head])
                armed <= 1'b1;

            if (issue_fire)
                tail <= (tail == LAST_ENTRY) ? ZERO : tail + ONE;
            if (commit_fire)
                head <= (head == LAST_ENTRY) ? ZERO : head + ONE;

            case ({issue_fire, commit_fire})
                2'b10: occupancy <= occupancy + ONE;
                2'b01: occupancy <= occupancy - ONE;
                default: occupancy <= occupancy;
            endcase
        end
    end

    genvar entry;
    generate
        for (entry = 32'd0; entry < DEPTH; entry = entry + 32'd1) begin : g_entry
            localparam [WORD_W-32'd1:32'd0] ENTRY_INDEX = entry;

            assign live_sum[entry+32'd1] = live_sum[entry] +
                {{(WORD_W-32'd1){1'b0}}, live[entry]};

            initial begin
                live[entry] = 1'b0;
                done[entry] = 1'b0;
                exc[entry] = 1'b0;
                delay_first[entry] = 1'b0;
                delay_second[entry] = 1'b0;
                result[entry] = ZERO;
            end

            always @(posedge clk or negedge rst_n) begin
                if (!rst_n) begin
                    live[entry] <= 1'b0;
                    done[entry] <= 1'b0;
                    exc[entry] <= 1'b0;
                    delay_first[entry] <= 1'b0;
                    delay_second[entry] <= 1'b0;
                    result[entry] <= ZERO;
                end else if (i_ce) begin
                    if (issue_fire && (tail == ENTRY_INDEX)) begin
                        live[entry] <= 1'b1;
                        done[entry] <= 1'b0;
                        exc[entry] <= 1'b0;
                        delay_first[entry] <= i_slow;
                        delay_second[entry] <= i_slow;
                        result[entry] <= i_operand;
                    end else if (commit_fire && (gather_tag == ENTRY_INDEX)) begin
                        live[entry] <= 1'b0;
                        done[entry] <= 1'b0;
                        exc[entry] <= 1'b0;
                        delay_first[entry] <= 1'b0;
                        delay_second[entry] <= 1'b0;
                    end else if (live[entry] && !done[entry]) begin
                        // Accepted work advances without further requests and
                        // independently of the retirement receiver's ready.
                        if (delay_first[entry]) begin
                            delay_first[entry] <= 1'b0;
                        end else if (delay_second[entry]) begin
                            delay_second[entry] <= 1'b0;
                        end else begin
                            result[entry] <= result[entry] + ONE;
                            exc[entry] <= &result[entry];
                            done[entry] <= 1'b1;
                        end
                    end
                end
            end
        end
    endgenerate

    // A retirement packet must still describe its reserved ROB slot.
    always @(posedge clk) begin
        if (pv && o_commit_valid)
            assert ((gather_tag == head) && live[head] && done[head] &&
                    (o_commit_result == result[head]) &&
                    (o_commit_exception == exc[head]));
    end

    // After the first exceptional retirement, the preceding cycle's number
    // of in-flight operations must never exceed the physical slot count.
    always @(posedge clk) begin
        if (pv && armed)
            assert ($past(occupancy) <= DEPTH_COUNT);
    end
endmodule
