module filter_work_collapse #(
    parameter integer DEPTH = 64,
    parameter integer DATA_W = 8,
    parameter integer COUNT_W = 8
) (
    input  wire                   clk,
    input  wire                   i_ce,
    input  wire                   i_in_valid,
    output wire                   o_in_ready,
    input  wire [DATA_W-1:0]      i_descriptor,
    input  wire [COUNT_W-1:0]     i_pick_hint,
    output wire                   o_out_valid,
    input  wire                   i_out_ready,
    output wire [DATA_W-1:0]      o_descriptor,
    input  wire                   i_window_open,
    input  wire                   i_window_close,
    output wire                   o_drained,
output wire [COUNT_W-1:0]     o_drained_total,
input  wire                   i_peer_valid,
input  wire [DATA_W-1:0]      i_peer_descriptor,
output wire                   o_peer_ready,
output wire                   o_out_peer,
output wire                   o_port_drained,
output wire [COUNT_W-1:0]     o_port_drained_total,
output wire [COUNT_W-1:0]     o_peer_admitted_total
);
    localparam [COUNT_W-1:0] ZERO = {COUNT_W{1'b0}};
    localparam [COUNT_W-1:0] ONE = {{(COUNT_W-1){1'b0}}, 1'b1};
    localparam [COUNT_W-1:0] CAPACITY = COUNT_W'(DEPTH);
localparam integer CHANNELS = 2;
localparam integer PEER_DEPTH = 5;
localparam integer PEER_COUNT_W = $clog2(PEER_DEPTH + 1);
localparam [PEER_COUNT_W-1:0] PEER_CAPACITY = PEER_COUNT_W'(PEER_DEPTH);

    reg [DATA_W-1:0] entries [0:DEPTH-1];
    reg entry_valid [0:DEPTH-1];
    reg [COUNT_W-1:0] queued_count;

    reg ingress_valid;
    reg [DATA_W-1:0] ingress_data;
    reg out_pending;
    reg [DATA_W-1:0] out_data;

    // These are modulo sequence totals at the three storage boundaries.
    // admit_shadow records the ordinal of the latest admission event.
    reg [COUNT_W-1:0] admit_shadow;
    reg [COUNT_W-1:0] insert_total;
    reg [COUNT_W-1:0] remove_total;
    reg [COUNT_W-1:0] delivered_total;
    reg [COUNT_W-1:0] drained_total;
    reg drained;
    reg audit_window;
    reg past_valid;

reg [DATA_W-1:0] peer_entries [0:PEER_DEPTH-1];
reg [PEER_COUNT_W-1:0] peer_count;
reg [$clog2(CHANNELS)-1:0] turn_peer;
reg [COUNT_W-1:0] peer_admit_total, port_total;
reg [COUNT_W-1:0] port_drained_total;
reg port_drained;

wire grant_peer = (peer_count != 0) &&
    (!out_pending || turn_peer);
wire transfer_port = o_out_valid && i_out_ready;
wire deliver_peer = transfer_port && grant_peer;
wire accept_peer = i_peer_valid && o_peer_ready;

    // The hint is a scheduling preference, not an item request.
    // Any occupied position may issue; survivors retain their relative order.
    wire [COUNT_W-1:0] select_index =
        (i_pick_hint < queued_count) ? i_pick_hint : ZERO;
    wire append_entry = i_ce && ingress_valid && (queued_count < CAPACITY);
    wire extract_entry = i_ce && (queued_count != ZERO) &&
entry_valid[select_index] && (!out_pending || deliver_output);

    // Enable qualifies both external handshakes. Valid never depends on ready.
    assign o_in_ready = i_ce && (!ingress_valid || append_entry);
assign o_out_valid = i_ce && (out_pending || (peer_count != 0));
assign o_descriptor = grant_peer ? peer_entries[0] : out_data;
assign o_out_peer = grant_peer;
assign o_peer_ready = i_ce &&
    ((peer_count < PEER_CAPACITY) || deliver_peer);
assign o_port_drained = port_drained;
assign o_port_drained_total = port_drained_total;
assign o_peer_admitted_total = peer_admit_total;
    wire accept_input = i_in_valid && o_in_ready;
wire deliver_output = transfer_port && !grant_peer;

    wire [COUNT_W-1:0] next_count = queued_count +
        (append_entry ? ONE : ZERO) - (extract_entry ? ONE : ZERO);
    wire finish_batch = deliver_output && !accept_input &&
        !ingress_valid && (queued_count == ZERO);
wire finish_port = transfer_port && !accept_input && !accept_peer &&
    !ingress_valid && (queued_count == ZERO) &&
    (!out_pending || deliver_output) &&
    (peer_count == PEER_COUNT_W'(deliver_peer));

    assign o_drained = drained;
    assign o_drained_total = drained_total;

    integer n;
    initial begin
        queued_count = ZERO;
        ingress_valid = 1'b0;
        ingress_data = {DATA_W{1'b0}};
        out_pending = 1'b0;
        out_data = {DATA_W{1'b0}};
        admit_shadow = ZERO;
        insert_total = ZERO;
        remove_total = ZERO;
        delivered_total = ZERO;
        drained_total = ZERO;
        drained = 1'b0;
        audit_window = 1'b0;
        past_valid = 1'b0;
peer_count = {PEER_COUNT_W{1'b0}};
turn_peer = 1'b0;
peer_admit_total = ZERO;
port_total = ZERO;
port_drained_total = ZERO;
port_drained = 1'b0;
for (n = 0; n < PEER_DEPTH; n = n + 1)
    peer_entries[n] = {DATA_W{1'b0}};
        for (n = 0; n < DEPTH; n = n + 1) begin
            entries[n] = {DATA_W{1'b0}};
            entry_valid[n] = 1'b0;
        end
    end

    integer k;
    always @(posedge clk) begin
        if (i_ce) begin
    if (o_out_valid)
        turn_peer <= i_out_ready ? !grant_peer : grant_peer;
    peer_count <= peer_count + PEER_COUNT_W'(accept_peer)
        - PEER_COUNT_W'(deliver_peer);
    if (accept_peer)
        peer_admit_total <= peer_admit_total + ONE;
    if (transfer_port)
        port_total <= port_total + ONE;
    port_drained <= finish_port;
    if (finish_port)
        port_drained_total <= port_total + ONE;
    if (deliver_peer)
        for (k = 0; k < PEER_DEPTH-1; k = k + 1)
            peer_entries[k] <= peer_entries[k+1];
    if (accept_peer)
        peer_entries[peer_count - PEER_COUNT_W'(deliver_peer)] <= i_peer_descriptor;

            past_valid <= 1'b1;
            if (i_window_close)
                audit_window <= 1'b0;
            else if (i_window_open)
                audit_window <= 1'b1;

            if (accept_input) begin
                ingress_valid <= 1'b1;
                ingress_data <= i_descriptor;
                admit_shadow <= admit_shadow + ONE;
            end else if (append_entry) begin
                ingress_valid <= 1'b0;
            end

            // An empty output stage fills without receiver assistance.
            if (extract_entry) begin
                out_pending <= 1'b1;
                out_data <= entries[select_index];
            end else if (deliver_output) begin
                out_pending <= 1'b0;
            end

            queued_count <= next_count;
            if (append_entry)
                insert_total <= insert_total + ONE;
            if (extract_entry)
                remove_total <= remove_total + ONE;
            if (deliver_output)
                delivered_total <= delivered_total + ONE;

            // Remove the selected position and close its gap.
            if (extract_entry) begin
                for (k = 0; k < DEPTH-1; k = k + 1) begin
                    if ((COUNT_W'(k) >= select_index) &&
                        (COUNT_W'(k) < (queued_count - ONE)))
                        entries[k] <= entries[k+1];
                end
                entries[queued_count - ONE] <= {DATA_W{1'b0}};
            end
            // On simultaneous extraction and append, the new item follows
            // every surviving entry; this assignment also replaces the tail clear.
            if (append_entry)
                entries[queued_count - (extract_entry ? ONE : ZERO)] <= ingress_data;

            for (k = 0; k < DEPTH; k = k + 1)
                entry_valid[k] <= (COUNT_W'(k) < next_count);

            drained <= finish_batch;
            if (finish_batch)
                drained_total <= delivered_total + ONE;
        end
    end

    // After opening the audit window, each rising drain report must match
    // the admission ordinal recorded before that batch finished.
    always @(posedge clk) begin
        if (past_valid && audit_window && $rose(drained))
            assert (drained_total == admit_shadow);
    end

always @(posedge clk) begin
    if (past_valid && audit_window && $rose(port_drained))
        assert (port_drained_total == (admit_shadow + peer_admit_total));
end
endmodule