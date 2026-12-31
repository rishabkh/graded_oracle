module report_command_ingress #(
    parameter integer ENTRIES = 4,
    parameter integer LIMIT = 32,
    parameter integer DATA_WIDTH = 32
) (
    input  wire                  clk,
    input  wire                  in_valid,
    output wire                  in_ready,
    input  wire [31:0]           base_in,
    input  wire [31:0]           offset_in,
    input  wire [31:0]           id_in,
    input  wire [DATA_WIDTH-1:0] data_in,
    input  wire                  retire,
    output wire                  out_valid,
    input  wire                  out_ready,
    output wire [31:0]           out_addr,
    output wire [31:0]           out_id,
    output wire [DATA_WIDTH-1:0] out_data,
    output reg [$clog2(ENTRIES+1)-1:0] level,
    output reg [$clog2(LIMIT+1)-1:0] reserved,
    output reg                   formatted
);
    localparam integer PTR_WIDTH = $clog2(ENTRIES);
    localparam integer COUNT_WIDTH = $clog2(ENTRIES+1);
    localparam integer RESERVE_WIDTH = $clog2(LIMIT+1);
    reg [PTR_WIDTH-1:0] read_pos;
    reg [PTR_WIDTH-1:0] write_pos;
    reg [31:0] base_mem [0:ENTRIES-1];
    reg [31:0] offset_mem [0:ENTRIES-1];
    reg [31:0] id_mem [0:ENTRIES-1];
    reg [DATA_WIDTH-1:0] data_mem [0:ENTRIES-1];
    reg [31:0] formatted_addr;
    wire push;
    wire pop;
    wire [PTR_WIDTH-1:0] next_read_pos;
    wire [PTR_WIDTH-1:0] format_pos;
    wire head_from_input;
    wire head_from_next;
    wire prepare_head;
    wire [31:0] format_base;
    wire [31:0] format_offset;

    assign in_ready = (level < ENTRIES) && (reserved < LIMIT);
    assign out_valid = formatted;
    assign out_addr = formatted_addr;
    assign out_id = id_mem[read_pos];
    assign out_data = data_mem[read_pos];
    assign push = in_valid && in_ready;
    assign pop = out_valid && out_ready;
    assign next_read_pos = (read_pos == ENTRIES-1)
                         ? {PTR_WIDTH{1'b0}} : read_pos + 1'b1;
    assign head_from_next = pop && (level > 1);
    assign head_from_input = push && ((level == 0)
                                 || (pop && (level == 1)));
    assign prepare_head = head_from_input || head_from_next
                        || (!formatted && (level != 0));
    assign format_pos = head_from_next ? next_read_pos : read_pos;
    assign format_base = head_from_input ? base_in : base_mem[format_pos];
    assign format_offset = head_from_input ? offset_in : offset_mem[format_pos];

    initial begin
        read_pos = {PTR_WIDTH{1'b0}};
        write_pos = {PTR_WIDTH{1'b0}};
        level = {COUNT_WIDTH{1'b0}};
        reserved = {RESERVE_WIDTH{1'b0}};
        formatted = 1'b0;
        formatted_addr = 32'd0;
    end

    genvar entry;
    generate
        for (entry = 0; entry < ENTRIES; entry = entry + 1) begin : init_entries
            initial begin
                base_mem[entry] = 32'd0;
                offset_mem[entry] = 32'd0;
                id_mem[entry] = 32'd0;
                data_mem[entry] = {DATA_WIDTH{1'b0}};
            end
        end
    endgenerate

    always @(posedge clk) begin
        if (push) begin
            base_mem[write_pos] <= base_in;
            offset_mem[write_pos] <= offset_in;
            id_mem[write_pos] <= id_in;
            data_mem[write_pos] <= data_in;
            if (write_pos == ENTRIES-1)
                write_pos <= {PTR_WIDTH{1'b0}};
            else
                write_pos <= write_pos + 1'b1;
        end

        if (pop) begin
            read_pos <= next_read_pos;
            formatted <= 1'b0;
        end
        if (prepare_head) begin
            formatted_addr <= format_base + format_offset;
            formatted <= 1'b1;
        end

        case ({push, pop})
            2'b10: level <= level + 1'b1;
            2'b01: level <= level - 1'b1;
            default: begin end
        endcase
        case ({push, retire})
            2'b10: reserved <= reserved + 1'b1;
            2'b01: reserved <= reserved - 1'b1;
            default: begin end
        endcase
    end
endmodule

module report_write_master #(
    parameter integer DEPTH = 32,
parameter integer DATA_WIDTH = 32,
parameter integer INGRESS_DEPTH = 4
) (
    input  wire                  clk,

    input  wire                  cfg_load,
    input  wire [31:0]           cfg_base_in,
    input  wire                  scope_load,
    input  wire                  scope_value,

    input  wire                  cmd_valid,
    output wire                  cmd_ready,
    input  wire [31:0]           cmd_offset,
    input  wire [31:0]           cmd_id,
    input  wire [DATA_WIDTH-1:0] cmd_data,

    output wire                  m_awvalid,
    input  wire                  m_awready,
    output wire [31:0]           m_awaddr,
    output wire [31:0]           m_awid,

    output wire                  m_wvalid,
    input  wire                  m_wready,
    output wire [DATA_WIDTH-1:0] m_wdata,
    output wire [DATA_WIDTH/8-1:0] m_wstrb,
    output wire                  m_wlast,

    input  wire                  m_bvalid,
    output wire                  m_bready,
    input  wire [31:0]           m_bid,
    input  wire [1:0]            m_bresp,

    output reg                   done_valid,
    input  wire                  done_ready,
    output reg  [31:0]           done_id,
    output reg  [1:0]            done_resp,
    output reg                   done_id_error,
output wire [31:0]           outstanding,
output wire [$clog2(INGRESS_DEPTH+1)-1:0] ingress_level,
output wire [$clog2(DEPTH+1)-1:0] ingress_reserved,
output wire                  ingress_formatted,
output reg  [31:0]           dispatch_count
);
    // Single-beat AXI write master with a buffered report-command queue.
    // DEPTH is a power of two, at least two; DATA_WIDTH is byte-aligned.
    // Fixed AXI address attributes are supplied by the integrating wrapper.
    // Only one AXI write is active, but AW and W handshake independently.
    localparam [31:0] CAPACITY = DEPTH;

    reg [31:0] cfg_base;
    reg [31:0] addr_mem [0:DEPTH-1];
    reg [31:0] id_mem [0:DEPTH-1];
    reg [DATA_WIDTH-1:0] data_mem [0:DEPTH-1];

    // Wrapping sequence counters also address the circular command storage.
    reg [31:0] accept_count;
    reg [31:0] aw_count;
    reg [31:0] paired_count;
    reg [31:0] response_count;

    reg [31:0] queued_aw;
    reg [31:0] aw_to_join;
    reg [31:0] pending_b;
    reg        aw_sent;
    reg        w_sent;
    reg [31:0] active_id;

    reg window;
    reg admit_epoch;
    reg past_valid;

    wire [33:0] occupied_slots;
    wire cmd_fire;
    wire aw_fire;
    wire w_fire;
    wire join_fire;
    wire b_fire;
    wire done_fire;
    wire activity;
    wire dispatch_valid;
    wire dispatch_ready;
    wire dispatch_fire;
    wire [31:0] dispatch_addr;
    wire [31:0] dispatch_id;
    wire [DATA_WIDTH-1:0] dispatch_data;

    assign occupied_slots = {2'b00, queued_aw}
                          + {2'b00, aw_to_join}
                          + {2'b00, pending_b};
    assign outstanding = accept_count - response_count;
    assign cmd_fire = cmd_valid && cmd_ready;
    assign dispatch_ready = occupied_slots < {2'b00, CAPACITY};
    assign dispatch_fire = dispatch_valid && dispatch_ready;

    assign m_awvalid = (queued_aw != 32'd0)
                    && !aw_sent && (pending_b == 32'd0);
    assign m_awaddr = addr_mem[aw_count % CAPACITY];
    assign m_awid = id_mem[aw_count % CAPACITY];
    assign aw_fire = m_awvalid && m_awready;

    assign m_wvalid = (occupied_slots != 34'd0)
                   && !w_sent && (pending_b == 32'd0);
    assign m_wdata = data_mem[paired_count % CAPACITY];
    assign m_wstrb = {(DATA_WIDTH/8){m_wvalid}};
    assign m_wlast = m_wvalid;
    assign w_fire = m_wvalid && m_wready;

    // The second independent channel handshake completes this write pair.
    assign join_fire = (aw_fire || w_fire)
                    && (aw_sent || aw_fire)
                    && (w_sent || w_fire);

    assign m_bready = (pending_b != 32'd0)
                   && (!done_valid || done_ready);
    assign b_fire = m_bvalid && m_bready;
    assign done_fire = done_valid && done_ready;
    assign activity = cmd_fire || dispatch_fire || aw_fire || w_fire || b_fire
                   || done_fire || cfg_load || scope_load;

    report_command_ingress #(
        .ENTRIES(INGRESS_DEPTH),
        .LIMIT(DEPTH),
        .DATA_WIDTH(DATA_WIDTH)
    ) ingress (
        .clk(clk),
        .in_valid(cmd_valid),
        .in_ready(cmd_ready),
        .base_in(cfg_base),
        .offset_in(cmd_offset),
        .id_in(cmd_id),
        .data_in(cmd_data),
        .retire(b_fire),
        .out_valid(dispatch_valid),
        .out_ready(dispatch_ready),
        .out_addr(dispatch_addr),
        .out_id(dispatch_id),
        .out_data(dispatch_data),
        .level(ingress_level),
        .reserved(ingress_reserved),
        .formatted(ingress_formatted)
    );

    initial begin
        cfg_base = 32'd0;
        accept_count = 32'd0;
        dispatch_count = 32'd0;
        aw_count = 32'd0;
        paired_count = 32'd0;
        response_count = 32'd0;
        queued_aw = 32'd0;
        aw_to_join = 32'd0;
        pending_b = 32'd0;
        aw_sent = 1'b0;
        w_sent = 1'b0;
        active_id = 32'd0;
        done_valid = 1'b0;
        done_id = 32'd0;
        done_resp = 2'b00;
        done_id_error = 1'b0;
        window = 1'b0;
        admit_epoch = 1'b0;
        past_valid = 1'b0;
    end

    genvar slot;
    generate
        for (slot = 0; slot < DEPTH; slot = slot + 1) begin : init_storage
            initial begin
                addr_mem[slot] = 32'd0;
                id_mem[slot] = 32'd0;
                data_mem[slot] = {DATA_WIDTH{1'b0}};
            end
        end
    endgenerate

    always @(posedge clk) begin
        // Configuration writes are always accepted. A simultaneous command
        // uses the previous base, which is captured into its storage slot.
        if (cfg_load)
            cfg_base <= cfg_base_in;

        // Q: scope_load && scope_value. R: scope_load && !scope_value.
        if (scope_load)
            window <= scope_value;

        if (activity)
            past_valid <= 1'b1;

        if (cmd_fire) begin
            accept_count <= accept_count + 32'd1;
            admit_epoch <= !admit_epoch;
        end

        if (dispatch_fire) begin
            addr_mem[dispatch_count % CAPACITY] <= dispatch_addr;
            id_mem[dispatch_count % CAPACITY] <= dispatch_id;
            data_mem[dispatch_count % CAPACITY] <= dispatch_data;
            dispatch_count <= dispatch_count + 32'd1;
        end

        if (aw_fire) begin
            aw_count <= aw_count + 32'd1;
            active_id <= m_awid;
        end
        if (join_fire)
            paired_count <= paired_count + 32'd1;
        if (b_fire)
            response_count <= response_count + 32'd1;

        case ({dispatch_fire, aw_fire})
            2'b10: queued_aw <= queued_aw + 32'd1;
            2'b01: queued_aw <= queued_aw - 32'd1;
            default: begin end
        endcase
        case ({aw_fire, join_fire})
            2'b10: aw_to_join <= aw_to_join + 32'd1;
            2'b01: aw_to_join <= aw_to_join - 32'd1;
            default: begin end
        endcase
        case ({join_fire, b_fire})
            2'b10: pending_b <= pending_b + 32'd1;
            2'b01: pending_b <= pending_b - 32'd1;
            default: begin end
        endcase

        if (b_fire) begin
            aw_sent <= 1'b0;
            w_sent <= 1'b0;
        end else begin
            if (aw_fire)
                aw_sent <= 1'b1;
            if (w_fire)
                w_sent <= 1'b1;
        end

        if (done_fire)
            done_valid <= 1'b0;
        if (b_fire) begin
            done_valid <= 1'b1;
            done_id <= active_id;
            done_resp <= m_bresp;
            done_id_error <= (m_bid != active_id);
        end
    end

    // Command admission reserves capacity through the response handshake.
    // Configuration remains live while the ingress or AXI paths are stalled.
    always @(posedge clk)
        if (past_valid && window && $rose(admit_epoch))
            assert (outstanding <= CAPACITY);
endmodule
