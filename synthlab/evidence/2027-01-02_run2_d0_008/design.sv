module activation_register_cache #(
    parameter integer DATA_W = 32'd32,
    parameter integer RF_ENTRIES = 32'd32,
    parameter [31:0] CACHE_LIFETIME = 32'd8,
    parameter integer ADDR_W = (RF_ENTRIES > 32'd1) ? $clog2(RF_ENTRIES) : 32'd1
) (
    input wire clk,
    input wire i_ce,
    input wire [1:0] command,
    input wire watch_write,
    input wire [ADDR_W-1:0] write_addr,
    input wire [DATA_W-1:0] write_value,
    input wire [DATA_W-1:0] write_offset,
    input wire [ADDR_W-1:0] read_addr0,
    input wire [ADDR_W-1:0] read_addr1,
    output reg [DATA_W-1:0] read_data0,
    output reg [DATA_W-1:0] read_data1,
    output wire [DATA_W-1:0] recent_value
);
    localparam [1:0] CMD_IDLE  = 2'd0;
    localparam [1:0] CMD_WRITE = 2'd1;
    localparam [1:0] CMD_READ  = 2'd2;
    localparam [1:0] CMD_CLOSE = 2'd3;

    // Offset-coded activation register file: decoded value = word - offset.
    reg [DATA_W-1:0] main_word [0:RF_ENTRIES-1];
    reg [DATA_W-1:0] main_offset [0:RF_ENTRIES-1];

    // A single hot-line cache supplies two independent read probes.
    // Tag, validity, and residency age constitute its replacement state.
    reg cache_valid;
    reg [ADDR_W-1:0] cache_tag;
    reg [DATA_W-1:0] cache_word;
    reg [DATA_W-1:0] cache_offset;
    reg [31:0] cache_age;

    // A watched write opens an interval. Replacement, explicit eviction,
    // or residency expiry ends it. Another watched write can open it again.
    reg window;
    reg [ADDR_W-1:0] watch_tag;
    reg [DATA_W-1:0] write_shadow;
    reg read_observed;

    wire [ADDR_W-1:0] wr_index = write_addr % RF_ENTRIES;
    wire [ADDR_W-1:0] rd_index0 = read_addr0 % RF_ENTRIES;
    wire [ADDR_W-1:0] rd_index1 = read_addr1 % RF_ENTRIES;

    wire hit0 = cache_valid && (cache_tag == rd_index0);
    wire hit1 = cache_valid && (cache_tag == rd_index1);

    wire [DATA_W-1:0] selected_word0 =
        hit0 ? cache_word : main_word[rd_index0];
    wire [DATA_W-1:0] selected_offset0 =
        hit0 ? cache_offset : main_offset[rd_index0];
    wire [DATA_W-1:0] selected_word1 =
        hit1 ? cache_word : main_word[rd_index1];
    wire [DATA_W-1:0] selected_offset1 =
        hit1 ? cache_offset : main_offset[rd_index1];

    // Write-through bypass exposes each accepted write immediately after
    // its accepting edge, without requiring a subsequent read command.
    assign recent_value = cache_word - cache_offset;

    integer n;
    initial begin
        for (n = 32'd0; n < RF_ENTRIES; n = n + 32'd1) begin
            main_word[n] = {DATA_W{1'b0}};
            main_offset[n] = {DATA_W{1'b0}};
        end
        cache_valid = 1'b0;
        cache_tag = {ADDR_W{1'b0}};
        cache_word = {DATA_W{1'b0}};
        cache_offset = {DATA_W{1'b0}};
        cache_age = 32'd0;
        window = 1'b0;
        watch_tag = {ADDR_W{1'b0}};
        write_shadow = {DATA_W{1'b0}};
        read_observed = 1'b0;
        read_data0 = {DATA_W{1'b0}};
        read_data1 = {DATA_W{1'b0}};
    end

    // There is no handshake or busy state. Every command presented on an
    // enabled edge is accepted. CMD_READ updates both synchronous read-hold
    // outputs at that edge; its completion needs no subsequent command.
    always @(posedge clk) begin
        if (i_ce) begin
            read_observed <= 1'b0;

            if (command == CMD_WRITE) begin
                main_word[wr_index] <= write_value + write_offset;
                main_offset[wr_index] <= write_offset;
                cache_word <= write_value + write_offset;
                cache_offset <= write_offset;
                cache_tag <= wr_index;
                cache_valid <= 1'b1;
                cache_age <= 32'd0;

                window <= watch_write;
                watch_tag <= wr_index;
                write_shadow <= write_value;
            end else begin
                if (cache_valid) begin
                    if (cache_age == CACHE_LIFETIME - 32'd1) begin
                        cache_valid <= 1'b0;
                        cache_age <= 32'd0;
                        window <= 1'b0;
                    end else begin
                        cache_age <= cache_age + 32'd1;
                    end
                end

                if (command == CMD_CLOSE) begin
                    cache_valid <= 1'b0;
                    cache_age <= 32'd0;
                    window <= 1'b0;
                end

                if (command == CMD_READ) begin
                    read_data0 <= selected_word0 - selected_offset0;
                    read_data1 <= selected_word1 - selected_offset1;
                    read_observed <= (rd_index0 == watch_tag);
                end
            end
        end
    end

    // Inside the latched interval, an observed read of the watched register
    // must reproduce the value supplied by the earlier watched write.
    assert property (!(window && read_observed) ||
                     (read_data0 == write_shadow));
endmodule