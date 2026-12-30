module metered_elevator_calls #(
    parameter integer FLOORS = 32'd4
) (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        i_ce,
    input  wire        i_call_valid,
    input  wire [31:0] i_call_floor,
    input  wire [31:0] i_call_word,
    output wire        o_call_ready,
    input  wire        i_door_ready,
    output wire        o_door_valid,
    output wire [31:0] o_floor,
    output wire [31:0] o_word,
    output wire        o_direction,
    input  wire        i_end_window
);
    localparam [31:0] LAST_FLOOR = FLOORS - 32'd1;

    reg [31:0] current_floor;
    reg [31:0] target_floor;
    reg [31:0] scan_floor;
    reg [31:0] up_steps;
    reg [31:0] down_steps;
    reg [31:0] stop_meter;
    reg [31:0] trip_word;
    reg [31:0] door_word;
    reg [31:0] call_word [0:FLOORS-1];
    reg [FLOORS-1:0] pending;
    reg direction;
    reg active;
    reg door_open;
    reg window;

    initial begin
        current_floor = 32'd0;
        target_floor = 32'd0;
        scan_floor = 32'd0;
        up_steps = 32'd0;
        down_steps = 32'd0;
        stop_meter = 32'd0;
        trip_word = 32'd0;
        door_word = 32'd0;
        pending = {FLOORS{1'b0}};
        direction = 1'b1;
        active = 1'b0;
        door_open = 1'b0;
        window = 1'b0;
    end

    // Each floor has one outstanding-call slot. Both interfaces pause
    // when i_ce is low; output validity never depends on receiver ready.
    assign o_call_ready = i_ce && (i_call_floor < FLOORS)
                              && !pending[i_call_floor];
    wire take_call = i_call_valid && o_call_ready;
    assign o_door_valid = i_ce && door_open;
    assign o_floor = current_floor;
    assign o_word = door_word;
    assign o_direction = direction;

    genvar g;
    generate
        for (g = 32'd0; g < FLOORS; g = g + 32'd1) begin : call_slots
            initial call_word[g] = 32'd0;
            always @(posedge clk or negedge rst_n) begin
                if (!rst_n)
                    call_word[g] <= 32'd0;
                else if (i_ce) begin
                    if (take_call && (i_call_floor == g))
                        call_word[g] <= i_call_word;
                end
            end
        end
    endgenerate

    // Round-robin selection prevents a continuously reused low floor
    // from starving another pending floor.
    reg pick_valid;
    reg [31:0] pick_floor;
    reg [31:0] candidate;
    integer offset;
    always @* begin
        pick_valid = 1'b0;
        pick_floor = 32'd0;
        candidate = 32'd0;
        for (offset = 32'd0; offset < FLOORS; offset = offset + 32'd1) begin
            candidate = scan_floor + offset;
            if (candidate >= FLOORS)
                candidate = candidate - FLOORS;
            if (!pick_valid && pending[candidate]) begin
                pick_valid = 1'b1;
                pick_floor = candidate;
            end
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            current_floor <= 32'd0;
            target_floor <= 32'd0;
            scan_floor <= 32'd0;
            up_steps <= 32'd0;
            down_steps <= 32'd0;
            stop_meter <= 32'd0;
            trip_word <= 32'd0;
            door_word <= 32'd0;
            pending <= {FLOORS{1'b0}};
            direction <= 1'b1;
            active <= 1'b0;
            door_open <= 1'b0;
            window <= 1'b0;
        end else if (i_ce) begin
            if (take_call)
                pending[i_call_floor] <= 1'b1;

            // Q is an accepted call; R is i_end_window. R wins if
            // both occur together. Otherwise the scope remains armed.
            if (i_end_window)
                window <= 1'b0;
            else if (take_call)
                window <= 1'b1;

            if (door_open) begin
                // Hold the service response until it is accepted.
                if (i_door_ready) begin
                    pending[target_floor] <= 1'b0;
                    active <= 1'b0;
                    door_open <= 1'b0;
                    if (target_floor == LAST_FLOOR)
                        scan_floor <= 32'd0;
                    else
                        scan_floor <= target_floor + 32'd1;
                end
            end else if (active) begin
                // The directional odometer, not a floor comparison,
                // determines when the car has reached its stop.
                if (direction ? (up_steps == stop_meter)
                              : (down_steps == stop_meter)) begin
                    door_open <= 1'b1;
                    door_word <= trip_word;
                end else if (direction) begin
                    current_floor <= current_floor + 32'd1;
                    up_steps <= up_steps + 32'd1;
                end else begin
                    current_floor <= current_floor - 32'd1;
                    down_steps <= down_steps + 32'd1;
                end
            end else if (pick_valid) begin
                active <= 1'b1;
                target_floor <= pick_floor;
                trip_word <= call_word[pick_floor];
                if (pick_floor >= current_floor) begin
                    direction <= 1'b1;
                    stop_meter <= up_steps + (pick_floor - current_floor);
                end else begin
                    direction <= 1'b0;
                    stop_meter <= down_steps + (current_floor - pick_floor);
                end
            end
        end
    end

    // Throughout the armed scope, an open door serves the saved call
    // belonging to the car's actual floor.
    assert property (!window || !door_open ||
                     (pending[current_floor] &&
                      (door_word == call_word[current_floor])));
endmodule