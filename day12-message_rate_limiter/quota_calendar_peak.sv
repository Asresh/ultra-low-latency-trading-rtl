`timescale 1ns/1ps
`default_nettype none

// Return the largest load in either scope among every window that would
// contain the prospective reservation. Entries aggregate one exact tick.
module quota_calendar_peak #(
    parameter integer SPAN=4,
    parameter integer ENTRIES=10,
    parameter integer COST_W=12,
    parameter integer TICK_W=32,
    localparam integer LEN_W=$clog2(SPAN+1),
    localparam integer SUM_W=COST_W+$clog2(ENTRIES+2)
) (
    input wire [TICK_W-1:0] due,
    input wire [COST_W-1:0] new_cost,
    input wire [LEN_W-1:0] port_window,session_window,
    input wire [ENTRIES-1:0] entry_live,
    input wire [ENTRIES*TICK_W-1:0] entry_tick,
    input wire [ENTRIES*COST_W-1:0] entry_port,entry_session,
    output logic [SUM_W-1:0] port_peak,session_peak
);
    localparam integer DELTA_W=(TICK_W>LEN_W ? TICK_W : LEN_W)+1;
    localparam logic signed [DELTA_W-1:0] EDGE=DELTA_W'(SPAN);
    logic signed [LEN_W:0] offset_tick,port_floor,session_floor;
    logic [SUM_W-1:0] port_sum,session_sum;
    wire signed [LEN_W:0] distance [0:ENTRIES-1];

    for (genvar entry=0;entry<ENTRIES;entry=entry+1) begin : g_distance
        wire signed [DELTA_W-1:0] raw_distance=
            $signed(DELTA_W'(entry_tick[entry*TICK_W+:TICK_W]))-$signed(DELTA_W'(due));
        // Distances at either endpoint are outside every overlapping window.
        assign distance[entry]=raw_distance>=EDGE ? (LEN_W+1)'(SPAN) :
                               raw_distance<=-EDGE ? (LEN_W+1)'(-SPAN) :
                               (LEN_W+1)'(raw_distance);
    end

    always_comb begin
        port_peak=0;
        session_peak=0;
        for (integer offset=0;offset<SPAN;offset=offset+1) begin
            offset_tick=(LEN_W+1)'(offset);
            port_floor=offset_tick-$signed({1'b0,port_window});
            session_floor=offset_tick-$signed({1'b0,session_window});
            port_sum=SUM_W'(new_cost);
            session_sum=SUM_W'(new_cost);
            for (integer entry=0;entry<ENTRIES;entry=entry+1) begin
                if (entry_live[entry] && distance[entry]<=offset_tick) begin
                    if (distance[entry]>port_floor)
                        port_sum=port_sum+SUM_W'(entry_port[entry*COST_W+:COST_W]);
                    if (distance[entry]>session_floor)
                        session_sum=session_sum+SUM_W'(entry_session[entry*COST_W+:COST_W]);
                end
            end
            if (offset<int'(port_window) && port_sum>port_peak)
                port_peak=port_sum;
            if (offset<int'(session_window) && session_sum>session_peak)
                session_peak=session_sum;
        end
    end
endmodule

`default_nettype wire
