`timescale 1ns/1ps
`default_nettype none

// Reserve capacity against exact future rolling windows, then transfer a
// generation-scoped permit on the same clock as the real transmit handoff.
module scheduled_quota_ledger #(
    parameter integer SESSIONS=3,
    parameter integer TICKETS=6,
    parameter integer SPAN_LOG=2,
    parameter integer COST_W=12,
    parameter integer TICK_W=32,
    parameter integer GEN_W=8,
    parameter integer POLICY_W=8,
    localparam integer SPAN=1<<SPAN_LOG,
    localparam integer LEN_W=$clog2(SPAN+1),
    localparam integer KEY_W=$clog2(SESSIONS+1),
    localparam integer SLOT_W=$clog2(TICKETS+1),
    localparam integer SUM_W=COST_W+$clog2(SPAN+TICKETS+2)
) (
    input wire clk,rst,
    input wire [TICK_W-1:0] now_tick,
    output logic time_fault,
    output logic [POLICY_W-1:0] policy_epoch,

    input wire ctl_valid,
    output wire ctl_ready,
    input wire [2:0] ctl_op,
    input wire [15:0] ctl_tag,
    input wire [KEY_W-1:0] ctl_session,
    input wire [SLOT_W-1:0] ctl_slot,
    input wire [GEN_W-1:0] ctl_generation,
    input wire [POLICY_W-1:0] ctl_policy,
    input wire [TICK_W-1:0] ctl_due,
    input wire [COST_W-1:0] ctl_cost,
    input wire [LEN_W-1:0] ctl_window,

    output wire ctl_m_valid,
    input wire ctl_m_ready,
    output logic [15:0] ctl_m_tag,
    output logic [3:0] ctl_m_status,
    output logic [SLOT_W-1:0] ctl_m_slot,
    output logic [GEN_W-1:0] ctl_m_generation,
    output logic [POLICY_W-1:0] ctl_m_policy,
    output logic [KEY_W-1:0] ctl_m_session,
    output logic [TICK_W-1:0] ctl_m_due,
    output logic [COST_W-1:0] ctl_m_cost,
    output logic [LEN_W-1:0] ctl_m_window,
    output logic [2:0] ctl_m_state,
    output logic [1:0] ctl_m_blocked,
    output logic [SUM_W-1:0] ctl_m_port_peak,ctl_m_session_peak,

    input wire claim_valid,
    output wire claim_ready,
    input wire [15:0] claim_tag,
    input wire [SLOT_W-1:0] claim_slot,
    input wire [GEN_W-1:0] claim_generation,
    input wire [KEY_W-1:0] claim_session,
    output wire claim_fire,
    output wire claim_m_valid,
    input wire claim_m_ready,
    output logic [15:0] claim_m_tag,
    output logic [3:0] claim_m_status,
    output logic [SLOT_W-1:0] claim_m_slot,
    output logic [GEN_W-1:0] claim_m_generation,
    output logic [KEY_W-1:0] claim_m_session,
    output logic [TICK_W-1:0] claim_m_tick,
    output logic [COST_W-1:0] claim_m_cost
);
    localparam integer ROWS=SESSIONS+1;
    localparam integer ROW_W=$clog2(ROWS);
    localparam integer IDX_W=TICKETS>1 ? $clog2(TICKETS) : 1;
    localparam integer ADDR_W=SPAN_LOG>0 ? SPAN_LOG : 1;
    localparam integer ENTRIES=SPAN+TICKETS;
    localparam logic [2:0] SET_PORT=0,SET_SESSION=1,RESERVE=2,CANCEL=3,
                           VIEW_TICKET=4,VIEW_PORT=5,VIEW_SESSION=6;
    localparam logic [2:0] EMPTY=0,RESERVED=1,SPENT=2,RELEASED=3,EXPIRED=4;
    localparam logic [3:0] OK=0,BAD_KEY=1,BAD_FIELDS=2,STALE=3,TIME_FAULT=4,
                           BUSY=5,EXHAUSTED=6,NO_PROFILE=7,LIMIT=8,
                           TOO_EARLY=9,TOO_LATE=10,NOT_RESERVED=11;
    localparam logic [TICK_W-1:0] SPAN_TICKS=TICK_W'(SPAN);

    logic control_pending,claim_pending,time_seen;
    logic [TICK_W-1:0] last_time;
    logic [LEN_W-1:0] windows [0:ROWS-1];
    logic [COST_W-1:0] ceilings [0:ROWS-1];

    logic [2:0] states [0:TICKETS-1];
    logic [GEN_W-1:0] generations [0:TICKETS-1];
    logic [KEY_W-1:0] owner [0:TICKETS-1];
    logic [TICK_W-1:0] due [0:TICKETS-1];
    logic [COST_W-1:0] cost [0:TICKETS-1];

    logic [SPAN-1:0] stamped;
    logic [TICK_W-1:0] stamp [0:SPAN-1];
    logic [COST_W-1:0] spent [0:SPAN-1][0:ROWS-1];

    wire invalid_time=time_fault || (time_seen && now_tick<last_time);
    wire control_room=!control_pending || ctl_m_ready;
    wire claim_room=!claim_pending || claim_m_ready;
    assign claim_ready=!rst && claim_room;
    wire claim_take=claim_ready && claim_valid;
    assign ctl_ready=!rst && control_room && !claim_take;
    wire ctl_take=ctl_ready && ctl_valid;
    assign ctl_m_valid=!rst && control_pending;
    assign claim_m_valid=!rst && claim_pending;

    wire ctl_slot_ok=int'(ctl_slot)<TICKETS;
    wire ctl_session_ok=int'(ctl_session)<SESSIONS;
    wire claim_slot_ok=int'(claim_slot)<TICKETS;
    wire claim_session_ok=int'(claim_session)<SESSIONS;
    wire [IDX_W-1:0] control_index=ctl_slot_ok ? IDX_W'(ctl_slot) : '0;
    wire [IDX_W-1:0] claim_index=claim_slot_ok ? IDX_W'(claim_slot) : '0;
    wire private_ctl=ctl_op==SET_SESSION || ctl_op==VIEW_SESSION || ctl_op==RESERVE;
    wire [ROW_W-1:0] control_row=private_ctl && ctl_session_ok ? ROW_W'(ctl_session)+1'b1 : '0;
    wire [ROW_W-1:0] claim_row=claim_session_ok ? ROW_W'(claim_session)+1'b1 : '0;
    wire [ADDR_W-1:0] history_index=SPAN>1 ? ADDR_W'(now_tick) : '0;
    wire same_tick=stamped[history_index] && stamp[history_index]==now_tick;

    wire [ENTRIES-1:0] active;
    wire [ENTRIES*TICK_W-1:0] when;
    wire [ENTRIES*COST_W-1:0] port,session_cost;
    for (genvar h=0;h<SPAN;h=h+1) begin : g_history
        assign active[h]=stamped[h] && now_tick>=stamp[h] && now_tick-stamp[h]<SPAN_TICKS;
        assign when[h*TICK_W+:TICK_W]=stamp[h];
        assign port[h*COST_W+:COST_W]=spent[h][0];
        assign session_cost[h*COST_W+:COST_W]=spent[h][control_row];
    end
    for (genvar t=0;t<TICKETS;t=t+1) begin : g_tickets
        assign active[SPAN+t]=states[t]==RESERVED && due[t]>=now_tick;
        assign when[(SPAN+t)*TICK_W+:TICK_W]=due[t];
        assign port[(SPAN+t)*COST_W+:COST_W]=cost[t];
        assign session_cost[(SPAN+t)*COST_W+:COST_W]=owner[t]==ctl_session ? cost[t] : '0;
    end

    wire [SUM_W-1:0] port_peak,session_peak;
    quota_calendar_peak #(.SPAN(SPAN),.ENTRIES(ENTRIES),.COST_W(COST_W),.TICK_W(TICK_W))
    pressure (.due(ctl_due),.new_cost(ctl_cost),.port_window(windows[0]),
              .session_window(windows[control_row]),.entry_live(active),
              .entry_tick(when),.entry_port(port),.entry_session(session_cost),.port_peak,.session_peak);

    wire [1:0] blocked={session_peak>SUM_W'(ceilings[control_row]),port_peak>SUM_W'(ceilings[0])};
    wire [2:0] control_state=states[control_index]==RESERVED && due[control_index]<now_tick ?
                             EXPIRED : states[control_index];
    wire control_owned=ctl_generation==generations[control_index];
    wire claim_owned=claim_generation==generations[claim_index] && claim_session==owner[claim_index];
    wire common_ticket_values=ctl_window==0 && ctl_cost==0 && ctl_due==0 && ctl_policy==0;
    wire set_profile=ctl_op==SET_PORT || ctl_op==SET_SESSION;
    wire profile_command=set_profile || ctl_op==VIEW_PORT || ctl_op==VIEW_SESSION;
    wire profile_shape=ctl_slot==0 && ctl_generation==0 && ctl_due==0 && (private_ctl || ctl_session==0);
    wire window_out_of_range;
    if (SPAN>1) begin : g_window_width
        assign window_out_of_range=ctl_window>LEN_W'(SPAN);
    end else begin : g_window_single
        assign window_out_of_range=1'b0;
    end
    logic [3:0] control_status,claim_status;

    always_comb begin
        control_status=OK;
        if (invalid_time)
            control_status=TIME_FAULT;
        else if ((private_ctl && !ctl_session_ok) || (!profile_command && !ctl_slot_ok))
            control_status=BAD_KEY;
        else if (profile_command) begin
            if (!profile_shape)
                control_status=BAD_FIELDS;
            else if (set_profile) begin
                if ((ctl_window==0)!=(ctl_cost==0) || window_out_of_range)
                    control_status=BAD_FIELDS;
                else if (ctl_policy!=policy_epoch)
                    control_status=STALE;
                else if (&policy_epoch)
                    control_status=EXHAUSTED;
                else if (|active)
                    control_status=BUSY;
            end else if (!common_ticket_values)
                control_status=BAD_FIELDS;
        end else begin
            case (ctl_op)
                RESERVE:
                    if (ctl_window!=0 || ctl_cost==0 || ctl_due<now_tick || ctl_due-now_tick>=SPAN_TICKS)
                        control_status=BAD_FIELDS;
                    else if (!control_owned || ctl_policy!=policy_epoch)
                        control_status=STALE;
                    else if (control_state==RESERVED)
                        control_status=BUSY;
                    else if (&generations[control_index])
                        control_status=EXHAUSTED;
                    else if (ceilings[0]==0 || ceilings[control_row]==0)
                        control_status=NO_PROFILE;
                    else if (blocked!=0)
                        control_status=LIMIT;
                CANCEL,VIEW_TICKET:
                    if (!common_ticket_values || ctl_session!=0)
                        control_status=BAD_FIELDS;
                    else if (!control_owned)
                        control_status=STALE;
                    else if (ctl_op==CANCEL && control_state==EXPIRED)
                        control_status=TOO_LATE;
                    else if (ctl_op==CANCEL && control_state!=RESERVED)
                        control_status=NOT_RESERVED;
                default: control_status=BAD_FIELDS;
            endcase
        end
    end

    always_comb begin
        claim_status=OK;
        if (invalid_time)
            claim_status=TIME_FAULT;
        else if (!claim_slot_ok || !claim_session_ok)
            claim_status=BAD_KEY;
        else if (!claim_owned)
            claim_status=STALE;
        else if (states[claim_index]!=RESERVED)
            claim_status=NOT_RESERVED;
        else if (now_tick<due[claim_index])
            claim_status=TOO_EARLY;
        else if (now_tick!=due[claim_index])
            claim_status=TOO_LATE;
    end

    wire configure=ctl_take && control_status==OK && set_profile;
    wire reserve=ctl_take && control_status==OK && ctl_op==RESERVE;
    wire cancel=ctl_take && control_status==OK && ctl_op==CANCEL;
    wire report_peak=ctl_op==RESERVE && (control_status==OK || control_status==LIMIT);
    assign claim_fire=claim_take && claim_status==OK;

    always_ff @(posedge clk) begin
        if (rst) begin
            {control_pending,claim_pending,time_seen,last_time,time_fault,policy_epoch,stamped}<='0;
            {ctl_m_tag,ctl_m_status,ctl_m_slot,ctl_m_generation,ctl_m_policy,ctl_m_session,
             ctl_m_due,ctl_m_cost,ctl_m_window,ctl_m_state,ctl_m_blocked,
             ctl_m_port_peak,ctl_m_session_peak}<='0;
            {claim_m_tag,claim_m_status,claim_m_slot,claim_m_generation,claim_m_session,
             claim_m_tick,claim_m_cost}<='0;
            for (integer row=0;row<ROWS;row=row+1)
                {windows[row],ceilings[row]}<='0;
            for (integer slot=0;slot<TICKETS;slot=slot+1)
                {states[slot],generations[slot],owner[slot],due[slot],cost[slot]}<='0;
        end else begin
            if (invalid_time)
                time_fault<=1;
            else
                {time_seen,last_time}<={1'b1,now_tick};
            if (ctl_m_ready) control_pending<=0;
            if (claim_m_ready) claim_pending<=0;
            if (ctl_take) begin
                {control_pending,ctl_m_tag,ctl_m_status,ctl_m_slot} <=
                    {1'b1,ctl_tag,control_status,ctl_slot};
                ctl_m_policy<=policy_epoch+POLICY_W'(configure);
                ctl_m_generation<=profile_command || !ctl_slot_ok ? '0 :
                                  generations[control_index]+GEN_W'(reserve);
                ctl_m_session<=profile_command || reserve ? ctl_session :
                               ctl_slot_ok ? owner[control_index] : '0;
                ctl_m_due<=profile_command || !ctl_slot_ok ? '0 :
                           reserve ? ctl_due : due[control_index];
                ctl_m_cost<=profile_command ? (configure ? ctl_cost : ceilings[control_row]) :
                            !ctl_slot_ok ? '0 : reserve ? ctl_cost : cost[control_index];
                ctl_m_window<=profile_command ? (configure ? ctl_window : windows[control_row]) : '0;
                ctl_m_state<=profile_command || !ctl_slot_ok ? EMPTY :
                             reserve ? RESERVED : cancel ? RELEASED : control_state;
                ctl_m_blocked<=report_peak ? blocked : '0;
                ctl_m_port_peak<=report_peak ? port_peak : '0;
                ctl_m_session_peak<=report_peak ? session_peak : '0;
                if (configure) begin
                    {windows[control_row],ceilings[control_row]}<={ctl_window,ctl_cost};
                    policy_epoch<=policy_epoch+1'b1;
                end
                if (reserve) begin
                    {states[control_index],owner[control_index],due[control_index],cost[control_index]} <=
                        {RESERVED,ctl_session,ctl_due,ctl_cost};
                    generations[control_index]<=generations[control_index]+1'b1;
                end
                if (cancel)
                    states[control_index]<=RELEASED;
            end
            if (claim_take) begin
                {claim_pending,claim_m_tag,claim_m_status,claim_m_slot,claim_m_generation,
                 claim_m_session,claim_m_tick,claim_m_cost} <=
                    {1'b1,claim_tag,claim_status,claim_slot,claim_generation,claim_session,
                     now_tick,(claim_fire ? cost[claim_index] : COST_W'(0))};
            end
            if (claim_fire) begin
                states[claim_index]<=SPENT;
                {stamped[history_index],stamp[history_index]}<={1'b1,now_tick};
                if (!same_tick)
                    for (integer row=0;row<ROWS;row=row+1)
                        spent[history_index][row]<='0;
                spent[history_index][0]<=(same_tick ? spent[history_index][0] : COST_W'(0))+cost[claim_index];
                spent[history_index][claim_row]<=
                    (same_tick ? spent[history_index][claim_row] : COST_W'(0))+cost[claim_index];
            end
        end
    end

`ifdef FORMAL_CALENDAR
    logic initialized=0;
    always_ff @(posedge clk) begin
        initialized<=1;
        if (!initialized) assume(rst);
        if (initialized && !rst && !$past(rst)) begin
            assert(!(ctl_take && claim_take));
            if ($past(ctl_m_valid && !ctl_m_ready))
                assert(ctl_m_valid && $stable({ctl_m_tag,ctl_m_status,ctl_m_slot,ctl_m_generation,
                    ctl_m_policy,ctl_m_session,ctl_m_due,ctl_m_cost,ctl_m_window,ctl_m_state,
                    ctl_m_blocked,ctl_m_port_peak,ctl_m_session_peak}));
            if ($past(claim_m_valid && !claim_m_ready))
                assert(claim_m_valid && $stable({claim_m_tag,claim_m_status,claim_m_slot,
                    claim_m_generation,claim_m_session,claim_m_tick,claim_m_cost}));
            if (claim_fire) begin
                assert(!invalid_time && claim_owned && due[claim_index]==now_tick &&
                       states[claim_index]==RESERVED);
                assert((COST_W+1)'(same_tick ? spent[history_index][0] : 0)+
                       (COST_W+1)'(cost[claim_index]) <= (COST_W+1)'(ceilings[0]));
                assert((COST_W+1)'(same_tick ? spent[history_index][claim_row] : 0)+
                       (COST_W+1)'(cost[claim_index]) <= (COST_W+1)'(ceilings[claim_row]));
            end
            if ($past(time_fault))
                assert(time_fault);
            if (!$past(configure))
                assert($stable(policy_epoch));
            cover(claim_fire);
            cover(ctl_take && control_status==LIMIT);
            cover(cancel);
        end
    end
`endif
endmodule

`default_nettype wire
