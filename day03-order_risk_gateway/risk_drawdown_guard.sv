`timescale 1ns/1ps
`default_nettype none

// Monitor a trusted absolute mark stream. Registered faults persist for
// audit; a newly qualified fault is also visible to the native commit edge.
module risk_drawdown_guard #(
    parameter integer ACCOUNTS=3,
    parameter integer MARK_W=36,
    parameter integer TICK_W=40,
    parameter integer SEQ_W=24,
    parameter integer GEN_W=12,
    localparam integer KEY_W=$clog2(ACCOUNTS+1)
) (
    input wire clk,rst,
    input wire [TICK_W-1:0] now_tick,
    output wire halt_request,
    output wire [ACCOUNTS-1:0] active_accounts,trip_accounts,
    output logic clock_fault,

    input wire cfg_valid,
    output wire cfg_ready,
    input wire [1:0] cfg_op,
    input wire [KEY_W-1:0] cfg_account,
    input wire [15:0] cfg_tag,
    input wire [GEN_W-1:0] cfg_generation,
    input wire [MARK_W-1:0] cfg_loss_limit,
    input wire [TICK_W-1:0] cfg_age_limit,cfg_initial_tick,
    input wire [SEQ_W-1:0] cfg_initial_sequence,
    input wire signed [MARK_W-1:0] cfg_initial_mark,

    output wire cfg_m_valid,
    input wire cfg_m_ready,
    output logic [15:0] cfg_m_tag,
    output logic [3:0] cfg_m_status,cfg_m_trip_reason,
    output logic [KEY_W-1:0] cfg_m_account,
    output logic [GEN_W-1:0] cfg_m_generation,
    output logic cfg_m_active,
    output logic [MARK_W-1:0] cfg_m_loss_limit,
    output logic [TICK_W-1:0] cfg_m_age_limit,cfg_m_tick,
    output logic [SEQ_W-1:0] cfg_m_sequence,
    output logic signed [MARK_W-1:0] cfg_m_peak,cfg_m_mark,

    input wire mark_valid,
    output wire mark_ready,
    input wire [KEY_W-1:0] mark_account,
    input wire [15:0] mark_tag,
    input wire [GEN_W-1:0] mark_generation,
    input wire [TICK_W-1:0] mark_tick,
    input wire [SEQ_W-1:0] mark_sequence,
    input wire signed [MARK_W-1:0] mark_value,

    output wire mark_m_valid,
    input wire mark_m_ready,
    output logic [15:0] mark_m_tag,
    output logic [3:0] mark_m_status,
    output logic [KEY_W-1:0] mark_m_account,
    output logic [GEN_W-1:0] mark_m_generation,
    output logic [TICK_W-1:0] mark_m_tick,
    output logic [SEQ_W-1:0] mark_m_sequence,
    output logic signed [MARK_W-1:0] mark_m_peak,mark_m_mark,
    output logic [MARK_W-1:0] mark_m_drawdown
);
    localparam integer IDX_W=ACCOUNTS>1 ? $clog2(ACCOUNTS) : 1;
    localparam logic [1:0] ARM=0,SET_LIMITS=1,DISARM=2,INSPECT=3;
    localparam logic [3:0] OK=0,BAD_KEY=1,BAD_FIELDS=2,STALE=3,ACTIVE=4,
                          HALTED=5,DUPLICATE=6,SEQUENCE=7,TIME=8,DRAWDOWN=9,
                          EXHAUSTED=10,DISABLED=11,CONFLICT=12,WATCHDOG=13;
    logic [ACCOUNTS-1:0] enabled,latched;
    logic [3:0] reason [0:ACCOUNTS-1];
    logic [GEN_W-1:0] generation [0:ACCOUNTS-1];
    logic [MARK_W-1:0] loss_limit [0:ACCOUNTS-1];
    logic [TICK_W-1:0] age_limit [0:ACCOUNTS-1];
    logic [TICK_W-1:0] stamp [0:ACCOUNTS-1];
    logic [SEQ_W-1:0] cursor [0:ACCOUNTS-1];
    logic signed [MARK_W-1:0] peak [0:ACCOUNTS-1],last_mark [0:ACCOUNTS-1];

    logic cfg_pending,mark_pending,seen_clock;
    logic [TICK_W-1:0] previous_tick;
    wire time_bad=clock_fault || (seen_clock && now_tick<previous_tick);
    assign cfg_m_valid=!rst && cfg_pending;
    assign mark_m_valid=!rst && mark_pending;
    assign cfg_ready=!rst && (!cfg_pending || cfg_m_ready);
    wire take_cfg=cfg_valid && cfg_ready;
    assign mark_ready=!rst && !take_cfg && (!mark_pending || mark_m_ready);
    wire take_mark=mark_valid && mark_ready;

    wire cfg_key=int'(cfg_account)<ACCOUNTS;
    wire data_key=int'(mark_account)<ACCOUNTS;
    wire [IDX_W-1:0] config_index=cfg_key ? IDX_W'(cfg_account) : '0;
    wire [IDX_W-1:0] data_index=data_key ? IDX_W'(mark_account) : '0;
    wire [ACCOUNTS-1:0] local_timeout;
    for (genvar account=0;account<ACCOUNTS;account=account+1) begin : g_watch
        assign local_timeout[account]=enabled[account] && now_tick>=stamp[account] &&
                                      now_tick-stamp[account]>age_limit[account];
    end

    // The difference of two signed MARK_W-bit inputs fits exactly in
    // MARK_W unsigned bits when the first input is at least the second.
    function automatic logic [MARK_W-1:0] distance(
        input logic signed [MARK_W-1:0] high_value,
        input logic signed [MARK_W-1:0] mark
    );
        distance=$unsigned(high_value-mark);
    endfunction

    wire [MARK_W-1:0] existing_loss=distance(peak[config_index],last_mark[config_index]);
    wire baseline_empty={cfg_initial_tick,cfg_initial_sequence,cfg_initial_mark}==0;
    wire limits_empty={cfg_age_limit,cfg_loss_limit}==0;
    wire profile_eligible=cfg_age_limit!=0 && cfg_loss_limit!=0;
    wire fresh_baseline=cfg_initial_tick<=now_tick && now_tick-cfg_initial_tick<=cfg_age_limit;

    logic [3:0] config_status,data_status;
    always_comb begin
        config_status=OK;
        if (!cfg_key)
            config_status=BAD_KEY;
        else if (cfg_generation!=generation[config_index])
            config_status=STALE;
        else if (cfg_op==INSPECT) begin
            if (!baseline_empty || !limits_empty) config_status=BAD_FIELDS;
        end else if (time_bad)
            config_status=TIME;
        else if (latched[config_index] || local_timeout[config_index])
            config_status=HALTED;
        else if (&generation[config_index])
            config_status=EXHAUSTED;
        else if (cfg_op==ARM) begin
            if (enabled[config_index])
                config_status=ACTIVE;
            else if (!profile_eligible || (&cfg_initial_sequence))
                config_status=BAD_FIELDS;
            else if (!fresh_baseline)
                config_status=TIME;
        end else if (!enabled[config_index])
            config_status=DISABLED;
        else if (!baseline_empty || (cfg_op==SET_LIMITS ? !profile_eligible : !limits_empty))
            config_status=BAD_FIELDS;
    end

    wire cfg_write=take_cfg && config_status==OK && cfg_op!=INSPECT;
    wire cfg_arm=cfg_write && cfg_op==ARM;
    wire cfg_update=cfg_write && cfg_op==SET_LIMITS;
    wire cfg_disarm=cfg_write && cfg_op==DISARM;
    wire [3:0] tightened_reason=(existing_loss>=cfg_loss_limit) ? DRAWDOWN : WATCHDOG;
    wire tightened=cfg_update && (existing_loss>=cfg_loss_limit ||
                                     now_tick-stamp[config_index]>cfg_age_limit);

    wire signed [MARK_W-1:0] next_peak=mark_value>peak[data_index] ? mark_value : peak[data_index];
    wire [MARK_W-1:0] next_loss=distance(next_peak,mark_value);
    wire prior_mark=mark_sequence==cursor[data_index];
    wire sample_time_ok=mark_tick>=stamp[data_index] && mark_tick<=now_tick &&
                        now_tick-mark_tick<=age_limit[data_index];

    always_comb begin
        data_status=OK;
        if (!data_key)
            data_status=BAD_KEY;
        else if (mark_generation!=generation[data_index])
            data_status=STALE;
        else if (!enabled[data_index])
            data_status=DISABLED;
        else if (latched[data_index] || local_timeout[data_index])
            data_status=HALTED;
        else if (time_bad || !sample_time_ok)
            data_status=TIME;
        else if (prior_mark)
            data_status=(mark_tick==stamp[data_index] && mark_value==last_mark[data_index]) ?
                         DUPLICATE : CONFLICT;
        else if ((&cursor[data_index]) || mark_sequence!=cursor[data_index]+1'b1)
            data_status=SEQUENCE;
        else if (next_loss>=loss_limit[data_index])
            data_status=DRAWDOWN;
    end

    wire record_mark=take_mark && (data_status==OK || data_status==DRAWDOWN);
    wire bad_mark=take_mark && (data_status==SEQUENCE || data_status==DRAWDOWN ||
                              data_status==TIME || data_status==CONFLICT);
    wire [ACCOUNTS-1:0] fresh_trip;
    wire [3:0] fresh_reason [0:ACCOUNTS-1];
    for (genvar account=0;account<ACCOUNTS;account=account+1) begin : g_cause
        assign fresh_reason[account]=time_bad && enabled[account] ? TIME :
                                      local_timeout[account] ? WATCHDOG :
            tightened && config_index==IDX_W'(account) ? tightened_reason :
            bad_mark && data_index==IDX_W'(account) ? data_status : OK;
        assign fresh_trip[account]=fresh_reason[account]!=OK;
    end

    assign halt_request=!rst && (|(latched | fresh_trip));
    assign active_accounts=enabled;
    assign trip_accounts=latched;

    always_ff @(posedge clk) begin
        if (rst) begin
            {enabled,latched,cfg_pending,mark_pending,seen_clock,previous_tick,clock_fault}<='0;
            {cfg_m_tag,cfg_m_status,cfg_m_trip_reason,cfg_m_account,cfg_m_generation,cfg_m_active,
             cfg_m_loss_limit,cfg_m_age_limit,cfg_m_tick,cfg_m_sequence,cfg_m_peak,cfg_m_mark}<='0;
            {mark_m_tag,mark_m_status,mark_m_account,mark_m_generation,mark_m_tick,
             mark_m_sequence,mark_m_peak,mark_m_mark,mark_m_drawdown}<='0;
            for (integer account=0;account<ACCOUNTS;account=account+1)
                {reason[account],generation[account],loss_limit[account],age_limit[account],
                 stamp[account],cursor[account],peak[account],last_mark[account]}<='0;
        end else begin
            if (time_bad)
                clock_fault<=1;
            else
                {seen_clock,previous_tick} <= {1'b1,now_tick};
            latched<=latched | fresh_trip;
            for (integer account=0;account<ACCOUNTS;account=account+1)
                if (fresh_trip[account] && !latched[account])
                    reason[account]<=fresh_reason[account];

            if (cfg_m_ready) cfg_pending<=0;
            if (mark_m_ready) mark_pending<=0;
            if (take_cfg) begin
                {cfg_pending,cfg_m_tag,cfg_m_status,cfg_m_account} <= {1'b1,cfg_tag,config_status,cfg_account};
                cfg_m_generation<=cfg_key ? generation[config_index]+GEN_W'(cfg_write) : '0;
                cfg_m_active<=cfg_key && (cfg_arm || (enabled[config_index] && !cfg_disarm));
                cfg_m_trip_reason<=!cfg_key ? OK : latched[config_index] ?
                                   reason[config_index] : fresh_reason[config_index];
                cfg_m_loss_limit<=!cfg_key ? '0 : cfg_arm || cfg_update ? cfg_loss_limit : loss_limit[config_index];
                cfg_m_age_limit<=!cfg_key ? '0 : cfg_arm || cfg_update ? cfg_age_limit : age_limit[config_index];
                cfg_m_tick<=!cfg_key ? '0 : cfg_arm ? cfg_initial_tick : stamp[config_index];
                cfg_m_sequence<=!cfg_key ? '0 : cfg_arm ? cfg_initial_sequence : cursor[config_index];
                cfg_m_peak<=!cfg_key ? '0 : cfg_arm ? cfg_initial_mark : peak[config_index];
                cfg_m_mark<=!cfg_key ? '0 : cfg_arm ? cfg_initial_mark : last_mark[config_index];
                if (cfg_write)
                    generation[config_index]<=generation[config_index]+1'b1;
                if (cfg_arm || cfg_update)
                    {loss_limit[config_index],age_limit[config_index]}<={cfg_loss_limit,cfg_age_limit};
                if (cfg_arm) begin
                    enabled[config_index]<=1;
                    {stamp[config_index],cursor[config_index],peak[config_index],last_mark[config_index]} <=
                        {cfg_initial_tick,cfg_initial_sequence,cfg_initial_mark,cfg_initial_mark};
                end
                if (cfg_disarm)
                    enabled[config_index]<=0;
            end
            if (take_mark) begin
                {mark_pending,mark_m_tag,mark_m_status,mark_m_account} <= {1'b1,mark_tag,data_status,mark_account};
                mark_m_generation<=data_key ? generation[data_index] : '0;
                mark_m_tick<=!data_key ? '0 : record_mark ? mark_tick : stamp[data_index];
                mark_m_sequence<=!data_key ? '0 : record_mark ? mark_sequence : cursor[data_index];
                mark_m_peak<=!data_key ? '0 : record_mark ? next_peak : peak[data_index];
                mark_m_mark<=!data_key ? '0 : record_mark ? mark_value : last_mark[data_index];
                mark_m_drawdown<=!data_key ? '0 : record_mark ? next_loss : distance(peak[data_index],last_mark[data_index]);
                if (record_mark)
                    {stamp[data_index],cursor[data_index],peak[data_index],last_mark[data_index]} <=
                        {mark_tick,mark_sequence,next_peak,mark_value};
            end
        end
    end

`ifdef FORMAL_DRAWDOWN
    logic started=0;
    always_ff @(posedge clk) begin
        started<=1;
        if (!started) assume(rst);
        if (started && !rst && !$past(rst)) begin
            if ($past(cfg_m_valid && !cfg_m_ready))
                assert(cfg_m_valid && $stable({cfg_m_tag,cfg_m_status,cfg_m_trip_reason,cfg_m_account,
                    cfg_m_generation,cfg_m_active,cfg_m_loss_limit,cfg_m_age_limit,cfg_m_tick,
                    cfg_m_sequence,cfg_m_peak,cfg_m_mark}));
            if ($past(mark_m_valid && !mark_m_ready))
                assert(mark_m_valid && $stable({mark_m_tag,mark_m_status,mark_m_account,mark_m_generation,
                    mark_m_tick,mark_m_sequence,mark_m_peak,mark_m_mark,mark_m_drawdown}));
            assert(($past(latched) & ~latched)==0);
            if (record_mark)
                assert(mark_sequence==cursor[data_index]+1'b1 && next_peak>=mark_value &&
                       next_peak>=peak[data_index]);
            for (integer account=0;account<ACCOUNTS;account=account+1)
                if (!$past((record_mark && data_index==IDX_W'(account)) ||
                           (cfg_arm && config_index==IDX_W'(account))))
                    assert($stable({stamp[account],cursor[account],peak[account],last_mark[account]}));
            cover(bad_mark && data_status==DRAWDOWN && halt_request);
            cover(bad_mark && data_status==CONFLICT);
            cover((|local_timeout) && halt_request);
            cover(tightened && halt_request);
        end
    end
`endif
endmodule

`default_nettype wire
