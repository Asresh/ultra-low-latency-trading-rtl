`timescale 1ns/1ps
`default_nettype none

// One admission costs the same amount in a shared and a session budget.
// Profile changes retain the recorded history up to SPAN absolute ticks.
module sliding_quota_guard #(
    parameter integer SESSIONS = 5,
    parameter integer COST_W = 12,
    parameter integer TICK_W = 40,
    parameter integer HISTORY_LOG = 3,
    parameter integer EPOCH_W = 12,
    localparam integer KEY_W = $clog2(SESSIONS+1),
    localparam integer LEN_W = HISTORY_LOG + 1,
    localparam integer SUM_W = COST_W + LEN_W
) (
    input wire clk,
    input wire rst,
    input wire cfg_valid,
    output wire cfg_ready,
    input wire cfg_private,
    input wire [KEY_W-1:0] cfg_session,
    input wire cfg_enable,
    input wire [LEN_W-1:0] cfg_window,
    input wire [COST_W-1:0] cfg_limit,
    input wire [EPOCH_W-1:0] cfg_expected_epoch,
    output logic [EPOCH_W-1:0] active_epoch,
    output wire cfg_m_valid,
    input wire cfg_m_ready,
    output logic [1:0] cfg_m_status,
    output logic [EPOCH_W-1:0] cfg_m_epoch,

    input wire s_valid,
    output wire s_ready,
    input wire [KEY_W-1:0] s_session,
    input wire [TICK_W-1:0] s_tick,
    input wire [COST_W-1:0] s_cost,
    input wire [15:0] s_tag,
    output wire m_valid,
    input wire m_ready,
    output logic [2:0] m_status,
    output logic [KEY_W-1:0] m_session,
    output logic [15:0] m_tag,
    output logic [TICK_W-1:0] m_tick,
    output logic [EPOCH_W-1:0] m_epoch,
    output logic [SUM_W-1:0] m_port_usage,
    output logic [SUM_W-1:0] m_session_usage,
    output logic [1:0] m_blocked,
    output logic m_retry_valid,
    output logic [TICK_W-1:0] m_retry_tick
);
    localparam integer SPAN = 1 << HISTORY_LOG;
    localparam integer ROWS = SESSIONS + 1;
    localparam logic [1:0] CONFIG_OK = 0, CONFIG_BAD = 1, CONFIG_STALE = 2, CONFIG_EXHAUSTED = 3;
    localparam logic [2:0] PASS = 0, LIMITED = 1, BAD_KEY = 2, BAD_COST = 3,
                           BAD_TICK = 4, DISABLED = 5, IMPOSSIBLE = 6;

    logic [ROWS-1:0] enabled;
    logic [LEN_W-1:0] length [0:ROWS-1];
    logic [COST_W-1:0] limit [0:ROWS-1];
    logic [SPAN-1:0] present [0:ROWS-1];
    logic [TICK_W-1:0] tick_mem [0:ROWS-1][0:SPAN-1];
    logic [COST_W-1:0] cost_mem [0:ROWS-1][0:SPAN-1];

    logic evaluating, input_reply, control_reply, have_tick;
    logic [KEY_W-1:0] session_q;
    logic [TICK_W-1:0] tick_q, last_tick;
    logic [COST_W-1:0] cost_q;
    logic [15:0] tag_q;

    wire legal_key = int'(session_q) < SESSIONS;
    wire [KEY_W-1:0] request_row = legal_key ? session_q+1'b1 : KEY_W'(1);
    wire legal_cfg_key = cfg_private ? int'(cfg_session)<SESSIONS : cfg_session=='0;
    wire [KEY_W-1:0] config_row = cfg_private ? cfg_session+1'b1 : '0;
    wire legal_cfg_fields = cfg_enable ?
        cfg_window!=0 && cfg_window<=LEN_W'(SPAN) && cfg_limit!=0 :
        cfg_window==0 && cfg_limit==0;
    wire [1:0] cfg_status = !legal_cfg_key || !legal_cfg_fields ? CONFIG_BAD :
                            cfg_expected_epoch!=active_epoch ? CONFIG_STALE :
                            (&active_epoch) ? CONFIG_EXHAUSTED : CONFIG_OK;
    wire legal_tick = !have_tick || tick_q>=last_tick;

    assign cfg_ready = !rst && !evaluating && (!control_reply || cfg_m_ready);
    assign cfg_m_valid = !rst && control_reply;
    wire cfg_take = cfg_valid && cfg_ready;
    assign s_ready = !rst && !evaluating && !cfg_take && (!input_reply || m_ready);
    assign m_valid = !rst && input_reply;

    wire [SPAN*COST_W-1:0] port_costs, session_costs;
    wire [HISTORY_LOG-1:0] current_slot = tick_q[HISTORY_LOG-1:0];
    for (genvar age = 0; age < SPAN; age = age + 1) begin : g_history
        wire [TICK_W-1:0] target = tick_q - TICK_W'(age);
        wire [HISTORY_LOG-1:0] slot = target[HISTORY_LOG-1:0];
        wire feasible;
        if (age == 0) begin : g_current
            assign feasible = 1'b1;
        end else begin : g_older
            assign feasible = tick_q >= TICK_W'(age);
        end
        assign port_costs[age*COST_W+:COST_W] =
            feasible && present[0][slot] && tick_mem[0][slot]==target ? cost_mem[0][slot] : '0;
        assign session_costs[age*COST_W+:COST_W] =
            feasible && present[request_row][slot] && tick_mem[request_row][slot]==target ?
            cost_mem[request_row][slot] : '0;
    end

    wire [SUM_W-1:0] port_usage, session_usage;
    wire port_fits, session_fits;
    wire [LEN_W-1:0] port_wait, session_wait;
    quota_window_projection #(.COST_W(COST_W),.HISTORY_LOG(HISTORY_LOG)) port_projection (
        .age_costs(port_costs),.window(length[0]),.limit(limit[0]),.cost(cost_q),
        .usage(port_usage),.fits(port_fits),.wait_ticks(port_wait)
    );
    quota_window_projection #(.COST_W(COST_W),.HISTORY_LOG(HISTORY_LOG)) session_projection (
        .age_costs(session_costs),.window(length[request_row]),.limit(limit[request_row]),.cost(cost_q),
        .usage(session_usage),.fits(session_fits),.wait_ticks(session_wait)
    );

    wire profile_enabled = enabled[0] && enabled[request_row];
    wire too_large = cost_q>limit[0] || cost_q>limit[request_row];
    wire timed_request = legal_key && cost_q!=0 && legal_tick;
    wire quota_result = timed_request && profile_enabled;
    wire [2:0] status = !legal_key ? BAD_KEY : cost_q==0 ? BAD_COST : !legal_tick ? BAD_TICK :
                         !profile_enabled ? DISABLED : too_large ? IMPOSSIBLE :
                         port_fits && session_fits ? PASS : LIMITED;
    wire [LEN_W-1:0] wait_ticks = port_wait > session_wait ? port_wait : session_wait;
    wire [TICK_W:0] retry_sum = {1'b0,tick_q} + (TICK_W+1)'(wait_ticks);
    wire retry_valid = status==PASS || (status==LIMITED && !retry_sum[TICK_W]);

    always_ff @(posedge clk) begin
        if (rst) begin
            {enabled,active_epoch,control_reply,cfg_m_status,cfg_m_epoch} <= '0;
            {evaluating,input_reply,have_tick,last_tick,session_q,tick_q,cost_q,tag_q} <= '0;
            {m_status,m_session,m_tag,m_tick,m_epoch,m_port_usage,m_session_usage,
             m_blocked,m_retry_valid,m_retry_tick} <= '0;
            for (integer row = 0; row < ROWS; row = row + 1) begin
                {length[row],limit[row],present[row]} <= '0;
            end
        end else begin
            if (cfg_m_ready)
                control_reply <= 0;
            if (cfg_take) begin
                control_reply <= 1;
                cfg_m_status <= cfg_status;
                cfg_m_epoch <= active_epoch + EPOCH_W'(cfg_status==CONFIG_OK);
                if (cfg_status==CONFIG_OK) begin
                    active_epoch <= active_epoch+1'b1;
                    {enabled[config_row],length[config_row],limit[config_row]} <=
                        {cfg_enable,cfg_window,cfg_limit};
                end
            end
            evaluating <= s_valid && s_ready;
            if (s_valid && s_ready)
                {session_q,tick_q,cost_q,tag_q} <= {s_session,s_tick,s_cost,s_tag};
            if (m_ready)
                input_reply <= 0;
            if (evaluating) begin
                input_reply <= 1;
                {m_status,m_session,m_tag,m_tick,m_epoch} <= {status,session_q,tag_q,tick_q,active_epoch};
                {m_port_usage,m_session_usage,m_blocked} <= quota_result ?
                    {port_usage,session_usage,!session_fits,!port_fits} : '0;
                m_retry_valid <= retry_valid;
                m_retry_tick <= retry_valid ? retry_sum[TICK_W-1:0] : '0;
                if (timed_request) begin
                    have_tick <= 1;
                    last_tick <= tick_q;
                end
                if (status==PASS) begin
                    present[0][current_slot] <= 1;
                    present[request_row][current_slot] <= 1;
                    tick_mem[0][current_slot] <= tick_q;
                    tick_mem[request_row][current_slot] <= tick_q;
                    cost_mem[0][current_slot] <= port_costs[COST_W-1:0]+cost_q;
                    cost_mem[request_row][current_slot] <= session_costs[COST_W-1:0]+cost_q;
                end
            end
        end
    end

`ifdef FORMAL_QUOTA
    logic initialized = 0;
    always_ff @(posedge clk) begin
        initialized <= 1;
        if (!initialized)
            assume(rst);
        if (initialized && !rst && !$past(rst)) begin
            if ($past(m_valid && !m_ready))
                assert(m_valid && $stable({m_status,m_session,m_tag,m_tick,m_epoch,
                    m_port_usage,m_session_usage,m_blocked,m_retry_valid,m_retry_tick}));
            if ($past(cfg_m_valid && !cfg_m_ready))
                assert(cfg_m_valid && $stable({cfg_m_status,cfg_m_epoch}));
            assert(!(evaluating && cfg_ready));
            assert(!(cfg_take && s_ready));
            if (evaluating && status==PASS) begin
                assert(port_fits && session_fits && legal_tick && legal_key);
                assert(retry_sum=={1'b0,tick_q});
            end
            if (evaluating && status==LIMITED && retry_valid)
                assert(retry_sum>{1'b0,tick_q} && wait_ticks!=0);
            if (have_tick && $past(have_tick))
                assert(last_tick >= $past(last_tick));
            cover(m_valid && m_status==LIMITED && m_retry_valid && m_blocked==2'b11);
            cover(m_valid && m_status==BAD_TICK);
            cover(m_valid && m_status==LIMITED && !m_retry_valid);
        end
    end
`endif
endmodule

`default_nettype wire
