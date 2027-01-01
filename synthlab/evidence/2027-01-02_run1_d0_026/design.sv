module vector_dma_page_splitter #(
    parameter integer W = 16,
    parameter integer PAGE_LG2 = 12,
    parameter [W-1:0] MAX_SUB_BEATS = 16'd16
) (
    input  wire         clk,
    input  wire         i_cmd_valid,
    output wire         o_cmd_ready,
    input  wire [W-1:0] i_cmd_addr,
    input  wire [W-1:0] i_cmd_bytes,

    output wire         o_sub_valid,
    input  wire         i_sub_ready,
    output wire [W-1:0] o_sub_addr,
    output wire [W-1:0] o_sub_beats,

    input  wire         i_rsp_valid,
    output wire         o_rsp_ready,

    output reg          o_done_valid,
    input  wire         i_done_ready,
    output wire [W-1:0] o_done_bytes,
    output wire [W-1:0] o_done_bursts
);
    // Byte-wide INCR descriptor splitter with merged response completion.
    // Configuration: W >= 16, 1 <= PAGE_LG2 < W,
    // and 1 <= MAX_SUB_BEATS <= 256.
    // Addresses advance modulo 2**W. Descriptors never cross a page.
    // A response acknowledges one previously accepted sub-descriptor.
    // Every command, including a zero-byte command, is accepted when ready.
    // Zero-byte commands need neither a descriptor nor a response.
    localparam [W-1:0] C_ZERO = {W{1'b0}};
    localparam [W-1:0] C_ONE = {{(W-1){1'b0}}, 1'b1};
    localparam [W-1:0] PAGE_BYTES = C_ONE << PAGE_LG2;
    localparam [1:0] PH_IDLE = 2'd0;
    localparam [1:0] PH_ARMED = 2'd1;
    localparam [1:0] PH_STARTED = 2'd2;
    localparam [1:0] PH_FINISHED = 2'd3;

    reg active;
    reg [W-1:0] total_bytes;
    reg [W-1:0] remaining;
    reg [W-1:0] sent_bytes;
    reg [W-1:0] next_addr;
    reg [W-1:0] armed_end;
    reg [W-1:0] started_end;
    reg [W-1:0] issued_bursts;
    reg [W-1:0] pending_responses;
    reg [W-1:0] merged_responses;
    reg [1:0] phase;

    wire [W-1:0] page_offset = next_addr & (PAGE_BYTES - C_ONE);
    wire [W-1:0] page_room = PAGE_BYTES - page_offset;
    wire [W-1:0] page_chunk =
        (remaining < page_room) ? remaining : page_room;
    wire [W-1:0] chunk =
        (page_chunk < MAX_SUB_BEATS) ? page_chunk : MAX_SUB_BEATS;
    wire [W-1:0] cursor_end = next_addr + remaining;

    // No dependency on command payload or downstream ready.
    assign o_cmd_ready = !active && !o_done_valid;
    assign o_sub_valid = active && !o_done_valid && (remaining != C_ZERO);
    assign o_sub_addr = next_addr;
    assign o_sub_beats = chunk;
    assign o_rsp_ready = active && !o_done_valid &&
                         (pending_responses != C_ZERO);
    assign o_done_bytes = sent_bytes;
    assign o_done_bursts = merged_responses;

    wire cmd_fire = i_cmd_valid && o_cmd_ready;
    wire sub_fire = o_sub_valid && i_sub_ready;
    wire rsp_fire = i_rsp_valid && o_rsp_ready;
    wire done_fire = o_done_valid && i_done_ready;

    initial begin
        active = 1'b0;
        total_bytes = C_ZERO;
        remaining = C_ZERO;
        sent_bytes = C_ZERO;
        next_addr = C_ZERO;
        armed_end = C_ZERO;
        started_end = C_ZERO;
        issued_bursts = C_ZERO;
        pending_responses = C_ZERO;
        merged_responses = C_ZERO;
        phase = PH_IDLE;
        o_done_valid = 1'b0;
    end

    always @(posedge clk) begin
        // With input valid controls and receiver ready controls low,
        // every state register holds indefinitely.
        if (cmd_fire) begin
            active <= 1'b1;
            total_bytes <= i_cmd_bytes;
            remaining <= i_cmd_bytes;
            sent_bytes <= C_ZERO;
            next_addr <= i_cmd_addr;
            armed_end <= i_cmd_addr + i_cmd_bytes;
            started_end <= C_ZERO;
            issued_bursts <= C_ZERO;
            pending_responses <= C_ZERO;
            merged_responses <= C_ZERO;

            if (i_cmd_bytes == C_ZERO) begin
                // An empty command completes without another input event.
                phase <= PH_FINISHED;
                o_done_valid <= 1'b1;
            end else begin
                phase <= PH_ARMED;
                o_done_valid <= 1'b0;
            end
        end else if (active) begin
            if (sub_fire) begin
                next_addr <= next_addr + chunk;
                remaining <= remaining - chunk;
                sent_bytes <= sent_bytes + chunk;
                issued_bursts <= issued_bursts + C_ONE;

                if (issued_bursts == C_ZERO) begin
                    started_end <= cursor_end;
                    if ((phase == PH_ARMED) &&
                        (cursor_end == armed_end))
                        phase <= PH_STARTED;
                end
            end

            case ({sub_fire, rsp_fire})
                2'b10: pending_responses <= pending_responses + C_ONE;
                2'b01: pending_responses <= pending_responses - C_ONE;
                default: begin end
            endcase

            if (rsp_fire) begin
                merged_responses <= merged_responses + C_ONE;

                // Publish completion on the final response, independently
                // of the completion receiver's ready signal.
                if ((remaining == C_ZERO) &&
                    (pending_responses == C_ONE)) begin
                    o_done_valid <= 1'b1;

                    // Validate byte accounting and the endpoint captured
                    // when the command was armed and first started.
                    if ((phase == PH_STARTED) &&
                        (sent_bytes == total_bytes) &&
                        (next_addr == started_end))
                        phase <= PH_FINISHED;
                end
            end

            if (done_fire) begin
                active <= 1'b0;
                o_done_valid <= 1'b0;
                phase <= PH_IDLE;
            end
        end
    end

    always @(posedge clk)
        if (o_done_valid)
            assert ((phase == PH_FINISHED) &&
                    (o_done_bytes == total_bytes) &&
                    (o_done_bursts == issued_bursts));
endmodule
