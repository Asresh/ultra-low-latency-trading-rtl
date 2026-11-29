`timescale 1ns/1ps
`default_nettype none

// Evaluate atomic multi-instrument projections against a versioned matrix of
// absolute stress limits. A prepared projection needs an explicit commit.
module risk_scenario_gate #(
    parameter integer ACCOUNTS=3,
    parameter integer INSTRUMENTS=4,
    parameter integer SCENARIOS=5,
    parameter integer MAX_ROWS=6,
    parameter integer POS_W=24,
    parameter integer SHOCK_W=12,
    parameter integer EPOCH_W=16,
    localparam integer AC_W=$clog2(ACCOUNTS+1),
    localparam integer INS_W=$clog2(INSTRUMENTS+1),
    localparam integer CASE_W=$clog2(SCENARIOS+1),
    localparam integer CNT_W=$clog2(MAX_ROWS+1),
    localparam integer EXPO_W=POS_W+SHOCK_W+INS_W
) (
    input wire clk,
    input wire rst,

    input wire cfg_valid,
    output wire cfg_ready,
    input wire [1:0] cfg_op,
    input wire [CASE_W-1:0] cfg_scenario,
    input wire [INS_W-1:0] cfg_instrument,
    input wire signed [SHOCK_W-1:0] cfg_shock,
    input wire [EXPO_W-1:0] cfg_limit,
    input wire [EPOCH_W-1:0] cfg_epoch,
    output logic [EPOCH_W-1:0] active_epoch,
    output wire cfg_m_valid,
    input wire cfg_m_ready,
    output logic [2:0] cfg_m_status,
    output logic [EPOCH_W-1:0] cfg_m_epoch,

    input wire begin_valid,
    output wire begin_ready,
    input wire [15:0] begin_tag,
    input wire [AC_W-1:0] begin_account,
    input wire [CNT_W-1:0] begin_rows,
    input wire [EPOCH_W-1:0] begin_epoch,
    input wire row_valid,
    output wire row_ready,
    input wire [15:0] row_tag,
    input wire [INS_W-1:0] row_instrument,
    input wire signed [POS_W-1:0] row_delta,
    input wire row_last,

    output wire m_valid,
    input wire m_ready,
    output wire [15:0] m_tag,
    output wire [CASE_W-1:0] m_scenario,
    output wire signed [EXPO_W-1:0] m_stress,
    output wire [EXPO_W-1:0] m_limit,
    output wire m_pass,
    output wire m_last,

    input wire decision_valid,
    output wire decision_ready,
    input wire [15:0] decision_tag,
    input wire decision_commit,
    output wire done_valid,
    input wire done_ready,
    output wire [15:0] done_tag,
    output logic [3:0] done_status,
    output logic [EPOCH_W-1:0] done_epoch,
    output wire [SCENARIOS-1:0] done_failed,

    input wire [AC_W-1:0] query_account,
    input wire [INS_W-1:0] query_instrument,
    output wire query_valid,
    output wire signed [POS_W-1:0] query_position
);
    localparam integer AC_IDX=ACCOUNTS>1 ? $clog2(ACCOUNTS) : 1;
    localparam integer INS_IDX=INSTRUMENTS>1 ? $clog2(INSTRUMENTS) : 1;
    localparam integer CASE_IDX=SCENARIOS>1 ? $clog2(SCENARIOS) : 1;
    localparam logic [2:0] CFG_OK=0,CFG_BAD=1,CFG_STALE=2,CFG_INCOMPLETE=3,CFG_EXHAUSTED=4;
    localparam logic [3:0] COMMITTED=0,BAD_HEADER=1,NO_POLICY=2,STALE=3,BAD_ROW=4,
                           OVERFLOW=5,LIMITED=6,ABORTED=7,BAD_DECISION=8;
    typedef enum logic [2:0] {IDLE,UPLOAD,QUALIFY,EVALUATE,EMIT,DECIDE,REPORT} phase_t;
    phase_t phase;

    logic active_bank,installed,cfg_pending;
    logic [SCENARIOS*INSTRUMENTS-1:0] weights_valid [0:1];
    logic [SCENARIOS-1:0] caps_valid [0:1];
    logic signed [SHOCK_W-1:0] weights [0:1][0:SCENARIOS-1][0:INSTRUMENTS-1];
    logic [EXPO_W-1:0] caps [0:1][0:SCENARIOS-1];

    logic signed [POS_W-1:0] positions [0:ACCOUNTS-1][0:INSTRUMENTS-1];
    logic signed [POS_W-1:0] candidate [0:INSTRUMENTS-1];
    logic [AC_IDX-1:0] account;
    logic [EPOCH_W-1:0] epoch;
    logic [15:0] tag;
    logic [CNT_W-1:0] declared_rows,loaded;
    logic [CASE_IDX-1:0] scenario;
    logic [INS_IDX-1:0] instrument;
    logic signed [EXPO_W-1:0] accum;
    logic signed [EXPO_W-1:0] scored [0:SCENARIOS-1];
    logic [EXPO_W-1:0] scored_cap [0:SCENARIOS-1];
    logic [SCENARIOS-1:0] failed;

    wire cfg_case_ok=int'(cfg_scenario)<SCENARIOS;
    wire cfg_instr_ok=int'(cfg_instrument)<INSTRUMENTS;
    wire [CASE_IDX-1:0] cfg_case_index=CASE_IDX'(cfg_scenario);
    wire [INS_IDX-1:0] cfg_ins_index=INS_IDX'(cfg_instrument);
    wire cfg_shape =
        cfg_op==0 ? cfg_case_ok && cfg_instr_ok && cfg_limit==0 :
        cfg_op==1 ? cfg_case_ok && cfg_instrument==0 && cfg_shock==0 :
                    cfg_scenario==0 && cfg_instrument==0 && cfg_limit==0 && cfg_shock==0;
    wire [2:0] cfg_result = !cfg_shape ? CFG_BAD : cfg_epoch!=active_epoch ? CFG_STALE :
        cfg_op==2 && (&active_epoch) ? CFG_EXHAUSTED :
        cfg_op==2 && (!(&weights_valid[!active_bank]) || !(&caps_valid[!active_bank])) ?
        CFG_INCOMPLETE : CFG_OK;

    assign cfg_m_valid=!rst && cfg_pending;
    assign cfg_ready=!rst && phase!=EVALUATE && phase!=QUALIFY && (!cfg_pending || cfg_m_ready);
    wire cfg_take=cfg_valid && cfg_ready;
    wire commit_policy=cfg_take && cfg_result==CFG_OK && cfg_op==2;

    assign begin_ready=!rst && phase==IDLE && !cfg_take;
    assign row_ready=!rst && phase==UPLOAD;
    assign m_valid=!rst && phase==EMIT;
    assign m_tag=tag;
    assign m_scenario=CASE_W'(scenario);
    assign m_stress=scored[scenario];
    assign m_limit=scored_cap[scenario];
    assign m_pass=!failed[scenario];
    assign m_last=scenario==CASE_IDX'(SCENARIOS-1);
    assign decision_ready=!rst && phase==DECIDE;
    assign done_valid=!rst && phase==REPORT;
    assign done_tag=tag;
    assign done_failed=failed;

    assign query_valid=!rst && int'(query_account)<ACCOUNTS && int'(query_instrument)<INSTRUMENTS;
    assign query_position=query_valid ? positions[AC_IDX'(query_account)][INS_IDX'(query_instrument)] : '0;

    wire row_key_ok=int'(row_instrument)<INSTRUMENTS;
    wire [INS_IDX-1:0] affected=row_key_ok ? INS_IDX'(row_instrument) : '0;
    wire signed [POS_W:0] proposed=$signed({candidate[affected][POS_W-1],candidate[affected]})+
                                    $signed({row_delta[POS_W-1],row_delta});
    wire row_overflow=proposed[POS_W]!=proposed[POS_W-1];
    wire signed [POS_W+SHOCK_W-1:0] product=candidate[instrument]*weights[active_bank][scenario][instrument];
    wire signed [EXPO_W-1:0] combined=accum+EXPO_W'(product);
    wire [EXPO_W-1:0] absolute=combined[EXPO_W-1] ? $unsigned(-combined) : $unsigned(combined);
    wire committed=decision_valid && decision_ready && decision_tag==tag &&
                   decision_commit && epoch==active_epoch && !commit_policy;

    task automatic complete(input logic [3:0] outcome);
        begin
            phase <= REPORT;
            done_status <= outcome;
        end
    endtask

    always_ff @(posedge clk) begin
        if (rst) begin
            phase <= IDLE;
            {active_bank,installed,active_epoch,cfg_pending,cfg_m_status,cfg_m_epoch} <= '0;
            {weights_valid[0],weights_valid[1],caps_valid[0],caps_valid[1]} <= '0;
            {account,epoch,tag,declared_rows,loaded,scenario,instrument,accum,failed} <= '0;
            {done_status,done_epoch} <= '0;
            for (integer ac=0;ac<ACCOUNTS;ac=ac+1)
                for (integer ins=0;ins<INSTRUMENTS;ins=ins+1)
                    positions[ac][ins] <= '0;
        end else begin
            if (cfg_m_ready)
                cfg_pending <= 0;
            if (cfg_take) begin
                cfg_pending <= 1;
                cfg_m_status <= cfg_result;
                cfg_m_epoch <= active_epoch+EPOCH_W'(commit_policy);
                if (cfg_result==CFG_OK)
                    case (cfg_op)
                        0: begin
                            weights[!active_bank][cfg_case_index][cfg_ins_index] <= cfg_shock;
                            weights_valid[!active_bank][int'(cfg_case_index)*INSTRUMENTS+int'(cfg_ins_index)] <= 1;
                        end
                        1: begin
                            caps[!active_bank][cfg_case_index] <= cfg_limit;
                            caps_valid[!active_bank][cfg_case_index] <= 1;
                        end
                        2: begin
                            active_bank <= !active_bank;
                            installed <= 1;
                            active_epoch <= active_epoch+1'b1;
                        end
                        default: {weights_valid[!active_bank],caps_valid[!active_bank]} <= '0;
                    endcase
            end
            case (phase)
                IDLE: if (begin_valid && begin_ready) begin
                    {tag,epoch,declared_rows,account} <= {begin_tag,active_epoch,begin_rows,AC_IDX'(begin_account)};
                    {loaded,scenario,instrument,accum,failed} <= '0;
                    done_epoch <= active_epoch;
                    if (int'(begin_account)>=ACCOUNTS || begin_rows==0 || int'(begin_rows)>MAX_ROWS)
                        complete(BAD_HEADER);
                    else if (!installed)
                        complete(NO_POLICY);
                    else if (begin_epoch!=active_epoch)
                        complete(STALE);
                    else begin
                        for (integer ins=0;ins<INSTRUMENTS;ins=ins+1)
                            candidate[ins] <= positions[AC_IDX'(begin_account)][ins];
                        phase <= UPLOAD;
                    end
                end
                UPLOAD: if (row_valid) begin
                    if (row_tag!=tag || !row_key_ok || row_last!=(loaded+1'b1==declared_rows))
                        complete(BAD_ROW);
                    else if (row_overflow)
                        complete(OVERFLOW);
                    else begin
                        candidate[affected] <= POS_W'(proposed);
                        loaded <= loaded+1'b1;
                        if (row_last)
                            phase <= QUALIFY;
                    end
                end
                QUALIFY: if (epoch!=active_epoch)
                    complete(STALE);
                else
                    phase <= EVALUATE;
                EVALUATE: if (instrument==INS_IDX'(INSTRUMENTS-1)) begin
                    {scored[scenario],scored_cap[scenario]} <= {combined,caps[active_bank][scenario]};
                    failed[scenario] <= absolute>caps[active_bank][scenario];
                    {accum,instrument} <= '0;
                    if (m_last) begin
                        scenario <= '0;
                        phase <= EMIT;
                    end else
                        scenario <= scenario+1'b1;
                end else begin
                    accum <= combined;
                    instrument <= instrument+1'b1;
                end
                EMIT: if (m_ready) begin
                    if (m_last) begin
                        if (|failed)
                            complete(LIMITED);
                        else
                            phase <= DECIDE;
                    end else
                        scenario <= scenario+1'b1;
                end
                DECIDE: if (decision_valid) begin
                    if (decision_tag!=tag)
                        complete(BAD_DECISION);
                    else if (!decision_commit)
                        complete(ABORTED);
                    else if (committed) begin
                        for (integer ins=0;ins<INSTRUMENTS;ins=ins+1)
                            positions[account][ins] <= candidate[ins];
                        complete(COMMITTED);
                    end else
                        complete(STALE);
                end
                REPORT: if (done_ready)
                    phase <= IDLE;
                default: phase <= IDLE;
            endcase
        end
    end

`ifdef FORMAL_SCENARIOS
    logic initialized=0;
    always_ff @(posedge clk) begin
        initialized<=1;
        if (!initialized) assume(rst);
        if (initialized && !rst && !$past(rst)) begin
            if ($past(m_valid && !m_ready))
                assert(m_valid && $stable({m_tag,m_scenario,m_stress,m_limit,m_pass,m_last}));
            if ($past(done_valid && !done_ready))
                assert(done_valid && $stable({done_tag,done_status,done_epoch,done_failed}));
            if ($past(cfg_m_valid && !cfg_m_ready))
                assert(cfg_m_valid && $stable({cfg_m_status,cfg_m_epoch}));
            if (committed)
                assert(loaded==declared_rows && failed==0 && !commit_policy);
            for (integer ac=0;ac<ACCOUNTS;ac=ac+1)
                for (integer ins=0;ins<INSTRUMENTS;ins=ins+1)
                    if (!$past(committed && account==AC_IDX'(ac)))
                        assert($stable(positions[ac][ins]));
            if (phase==EVALUATE)
                assert(epoch==active_epoch && !cfg_ready);
            cover(done_valid && done_status==LIMITED);
            cover(done_valid && done_status==COMMITTED);
            cover(decision_valid && decision_ready && decision_commit && commit_policy);
        end
    end
`endif
endmodule

`default_nettype wire
