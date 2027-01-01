module host_page_walker #(
    parameter [7:0] LEVELS = 8'd4,
parameter integer PT_ENTRIES = 16,
parameter integer REQUEST_DEPTH = 5
) (
    input  wire       clk,
    input  wire       i_ce,

    input  wire       req_valid,
    output wire       req_ready,
    input  wire [7:0] req_root,
    input  wire [7:0] req_vpage,

    input  wire       cfg_valid,
    output wire       cfg_ready,
    input  wire [7:0] cfg_addr,
    input  wire [7:0] cfg_data,
    output wire       cfg_done,

    output wire       finish_valid,
output wire [7:0] finish_page,
output wire [7:0] finish_ticket,
output wire [$clog2(REQUEST_DEPTH+3)-1:0] pending_requests
);
    // Supported parameters: 1 <= LEVELS <= 255; PT_ENTRIES is a
    // power of two between 2 and 16. All architectural words are 8 bits.
    localparam integer PT_AW = $clog2(PT_ENTRIES);
localparam integer REQ_AW = $clog2(REQUEST_DEPTH);
localparam integer REQ_CW = $clog2(REQUEST_DEPTH+1);
    localparam [7:0] ST_IDLE = 8'd0;
    localparam [7:0] ST_ARM  = 8'd1;
    localparam [7:0] ST_WALK = 8'd2;
    localparam [7:0] ST_DONE = 8'd3;

    reg [7:0] page_table [0:PT_ENTRIES-1];
    reg [7:0] walk_state;
    reg [7:0] level;
    reg [7:0] descriptor;
    reg [7:0] read_addr;
    reg [7:0] vpn_shift;

    // Modulo-256 event tickets for the single outstanding walk.
    reg [7:0] arm_count;
    reg [7:0] start_count;
    reg [7:0] finish_count;
reg [7:0] req_root_fifo [0:REQUEST_DEPTH-1];
reg [7:0] req_vpage_fifo [0:REQUEST_DEPTH-1];
reg [7:0] req_ticket_fifo [0:REQUEST_DEPTH-1];
reg [REQ_AW:0] req_rptr;
reg [REQ_AW:0] req_wptr;
reg [7:0] request_count;
reg head_valid;
reg [7:0] head_root;
reg [7:0] head_vpage;
reg [7:0] head_ticket;
reg launch_valid;
reg [7:0] launch_addr;
reg [7:0] launch_vpage;
reg [7:0] launch_ticket;

    integer entry;
    initial begin
        walk_state  = ST_IDLE;
        level       = 8'd0;
        descriptor  = 8'd0;
        read_addr   = 8'd0;
        vpn_shift   = 8'd0;
        arm_count   = 8'd0;
        start_count = 8'd0;
        finish_count = 8'd0;
req_rptr = 0;
req_wptr = 0;
request_count = 8'd0;
head_valid = 1'b0;
head_root = 8'd0;
head_vpage = 8'd0;
head_ticket = 8'd0;
launch_valid = 1'b0;
launch_addr = 8'd0;
launch_vpage = 8'd0;
launch_ticket = 8'd0;
        for (entry = 0; entry < PT_ENTRIES; entry = entry + 1)
            page_table[entry] = 8'hA0 ^ entry[7:0];
for (entry = 0; entry < REQUEST_DEPTH; entry = entry + 1) begin
    req_root_fifo[entry] = 8'd0;
    req_vpage_fifo[entry] = 8'd0;
    req_ticket_fifo[entry] = 8'd0;
end
    end

wire fifo_empty = (req_wptr == req_rptr);
wire fifo_full = (req_wptr[REQ_AW] != req_rptr[REQ_AW]) &&
                 (req_wptr[REQ_AW-1:0] == req_rptr[REQ_AW-1:0]);
wire [REQ_CW-1:0] fifo_used =
    (req_wptr[REQ_AW] == req_rptr[REQ_AW]) ?
    (req_wptr[REQ_AW-1:0] - req_rptr[REQ_AW-1:0]) :
    (REQUEST_DEPTH - req_rptr[REQ_AW-1:0] + req_wptr[REQ_AW-1:0]);
wire req_enqueue = req_valid && req_ready;
wire req_dispatch = i_ce && (walk_state == ST_IDLE) && launch_valid;
wire req_decode = i_ce && head_valid &&
                  (!launch_valid || req_dispatch);
wire req_fetch = i_ce && !fifo_empty &&
                 (!head_valid || req_decode);
assign pending_requests = fifo_used + head_valid + launch_valid;
assign req_ready = i_ce && !fifo_full;
    assign cfg_ready = i_ce;
    assign cfg_done  = cfg_valid && cfg_ready;

    // The completion sink is always accepting: this strobe reports
    // exactly the enabled edge that retires the completed translation.
    assign finish_valid = i_ce && (walk_state == ST_DONE);
    assign finish_page  = descriptor;
assign finish_ticket = arm_count;

    // Internal, always-accepting page-table read port. A read is issued
    // and its descriptor captured on each enabled ARM/WALK edge.
    wire read_issue = i_ce &&
                      ((walk_state == ST_ARM) ||
                       (walk_state == ST_WALK));
    wire [7:0] read_descriptor = page_table[read_addr[PT_AW-1:0]];

always @(posedge clk) begin
    if (i_ce) begin
        if (req_enqueue) begin
            req_root_fifo[req_wptr[REQ_AW-1:0]] <= req_root;
            req_vpage_fifo[req_wptr[REQ_AW-1:0]] <= req_vpage;
            req_ticket_fifo[req_wptr[REQ_AW-1:0]] <= request_count + 8'd1;
            request_count <= request_count + 8'd1;
            if (req_wptr[REQ_AW-1:0] == (REQUEST_DEPTH - 1))
                req_wptr <= {~req_wptr[REQ_AW], {REQ_AW{1'b0}}};
            else
                req_wptr <= req_wptr + 1'b1;
        end
        if (req_fetch) begin
            head_root <= req_root_fifo[req_rptr[REQ_AW-1:0]];
            head_vpage <= req_vpage_fifo[req_rptr[REQ_AW-1:0]];
            head_ticket <= req_ticket_fifo[req_rptr[REQ_AW-1:0]];
            head_valid <= 1'b1;
            if (req_rptr[REQ_AW-1:0] == (REQUEST_DEPTH - 1))
                req_rptr <= {~req_rptr[REQ_AW], {REQ_AW{1'b0}}};
            else
                req_rptr <= req_rptr + 1'b1;
        end else if (req_decode) begin
            head_valid <= 1'b0;
        end
        if (req_decode) begin
            launch_addr <= head_root + {6'd0, head_vpage[7:6]};
            launch_vpage <= head_vpage;
            launch_ticket <= head_ticket;
            launch_valid <= 1'b1;
        end else if (req_dispatch) begin
            launch_valid <= 1'b0;
        end
    end
end

    always @(posedge clk) begin
        if (i_ce) begin
            // Configuration has its own handshake and commits immediately.
            // A simultaneous read of this entry sees its previous value.
            if (cfg_valid && cfg_ready)
                page_table[cfg_addr[PT_AW-1:0]] <= cfg_data;

            if (read_issue) begin
                descriptor <= read_descriptor;
                level <= level + 8'd1;
                // Each descriptor supplies the next table base; consume
                // the next two-bit virtual-page index at each level.
                read_addr <= read_descriptor + {6'd0, vpn_shift[5:4]};
                vpn_shift <= {vpn_shift[5:0], vpn_shift[7:6]};
            end

            case (walk_state)
                ST_IDLE: begin
if (req_dispatch) begin
                        // ARM: accept one host translation context.
arm_count <= launch_ticket;
read_addr <= launch_addr;
vpn_shift <= launch_vpage;
                        level <= 8'd0;
                        walk_state <= ST_ARM;
                    end
                end

                ST_ARM: begin
                    // START: issue the first descriptor read.
                    start_count <= start_count + 8'd1;
                    if (LEVELS == 8'd1)
                        walk_state <= ST_DONE;
                    else
                        walk_state <= ST_WALK;
                end

                ST_WALK: begin
                    if (level == (LEVELS - 8'd1))
                        walk_state <= ST_DONE;
                end

                ST_DONE: begin
                    // FINISH: report the final descriptor exactly once.
                    finish_count <= finish_count + 8'd1;
                    level <= 8'd0;
                    walk_state <= ST_IDLE;
                end

                default: begin
                    // Invalid encodings hold; structural facts exclude them.
                end
            endcase
        end
    end

    // Global chain precedence for the current translation:
    // START requires an unmatched ARM; FINISH requires its START,
    // and that START must belong to the accepted ARM.
    always @(posedge clk)
        if ((walk_state == ST_ARM) || (walk_state == ST_DONE))
            assert (((walk_state != ST_ARM) ||
                     (arm_count == (start_count + 8'd1))) &&
                    ((walk_state != ST_DONE) ||
                     ((start_count == (finish_count + 8'd1)) &&
                      (arm_count == start_count))));
endmodule
