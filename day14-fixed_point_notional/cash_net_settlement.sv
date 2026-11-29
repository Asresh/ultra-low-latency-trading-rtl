`timescale 1ns/1ps
`default_nettype none

// Net one currency's bilateral transfer batch. The emitted payment plan is
// provisional until a matching decision publishes the cumulative book.
module cash_net_settlement #(
    parameter integer ACCOUNTS=5,
    parameter integer CURRENCIES=3,
    parameter integer MAX_ROWS=7,
    parameter integer AMOUNT_W=24,
    parameter integer BALANCE_W=32,
    parameter integer EPOCH_W=12,
    parameter integer BATCH_W=16,
    localparam integer KEY_W=$clog2(ACCOUNTS+1),
    localparam integer CCY_W=$clog2(CURRENCIES+1),
    localparam integer COUNT_W=$clog2(MAX_ROWS+1),
    localparam integer NET_W=AMOUNT_W+COUNT_W+1
) (
    input wire clk,rst,

    input wire cfg_valid,
    output wire cfg_ready,
    input wire [KEY_W-1:0] cfg_account,
    input wire [CCY_W-1:0] cfg_currency,
    input wire [BALANCE_W-2:0] cfg_debit_limit,
    input wire [EPOCH_W-1:0] cfg_epoch,
    output wire cfg_m_valid,
    input wire cfg_m_ready,
    output logic [2:0] cfg_m_status,
    output logic [EPOCH_W-1:0] cfg_m_epoch,
    output logic [EPOCH_W-1:0] active_epoch,

    input wire begin_valid,
    output wire begin_ready,
    input wire [15:0] begin_tag,
    input wire [CCY_W-1:0] begin_currency,
    input wire [COUNT_W-1:0] begin_rows,
    input wire [EPOCH_W-1:0] begin_epoch,
    input wire [BATCH_W-1:0] begin_sequence,

    input wire row_valid,
    output wire row_ready,
    input wire [15:0] row_tag,
    input wire [KEY_W-1:0] row_payer,row_payee,
    input wire [AMOUNT_W-1:0] row_amount,
    input wire row_last,
    input wire abort_request,

    output wire plan_valid,
    input wire plan_ready,
    output wire [15:0] plan_tag,
    output wire [CCY_W-1:0] plan_currency,
    output wire [KEY_W-1:0] plan_payer,plan_payee,
    output wire [NET_W-1:0] plan_amount,
    output wire plan_last,

    input wire decision_valid,
    output wire decision_ready,
    input wire [15:0] decision_tag,
    input wire decision_commit,
    input wire halt_commit,

    output wire done_valid,
    input wire done_ready,
    output wire [15:0] done_tag,
    output wire [CCY_W-1:0] done_currency,
    output logic [3:0] done_status,
    output wire [EPOCH_W-1:0] done_epoch,
    output wire [BATCH_W-1:0] done_sequence,done_next_sequence,
    output wire [ACCOUNTS-1:0] done_blocked,
    output wire [KEY_W:0] done_payments,

    input wire [KEY_W-1:0] query_account,
    input wire [CCY_W-1:0] query_currency,
    output wire query_valid,
    output wire signed [BALANCE_W-1:0] query_balance,
    output wire [BALANCE_W-2:0] query_debit_limit,
    output wire [BATCH_W-1:0] query_next_sequence,
    output wire query_exhausted
);
    localparam integer AIDX=ACCOUNTS>1 ? $clog2(ACCOUNTS) : 1;
    localparam integer CIDX=CURRENCIES>1 ? $clog2(CURRENCIES) : 1;
    localparam integer FULL_W=(NET_W>BALANCE_W ? NET_W : BALANCE_W)+1;
    localparam logic [2:0] CFG_OK=0,CFG_BAD_KEY=1,CFG_STALE=2,CFG_EXHAUSTED=3;
    localparam logic [3:0] COMMITTED=0,BAD_HEADER=1,STALE=2,BAD_ROW=3,ABORTED=4,
                           OVERFLOW=5,LIMIT=6,BAD_DECISION=7,HALTED=8,
                           BAD_SEQUENCE=9,SEQUENCE_EXHAUSTED=10;
    typedef enum logic [2:0] {IDLE,ROWS,CHECK,PLAN,DECIDE,DONE} phase_t;
    phase_t phase;

    logic cfg_pending;
    logic [CURRENCIES-1:0] exhausted;
    logic [BATCH_W-1:0] next_sequence [0:CURRENCIES-1];
    logic [BATCH_W-1:0] sequence_id;
    logic signed [BALANCE_W-1:0] balances [0:CURRENCIES-1][0:ACCOUNTS-1];
    logic [BALANCE_W-2:0] limits [0:CURRENCIES-1][0:ACCOUNTS-1];

    logic [15:0] tag;
    logic [CCY_W-1:0] currency;
    logic [CIDX-1:0] ccy_index;
    logic [EPOCH_W-1:0] epoch;
    logic [COUNT_W-1:0] expected,seen;
    logic [AIDX-1:0] checked_account;
    logic signed [NET_W-1:0] batch_net [0:ACCOUNTS-1];
    logic signed [NET_W-1:0] unsettled [0:ACCOUNTS-1];
    logic signed [BALANCE_W-1:0] proposed [0:ACCOUNTS-1];
    logic [ACCOUNTS-1:0] blocked;
    logic overflowed;
    logic [KEY_W:0] planned;

    wire cfg_key=int'(cfg_account)<ACCOUNTS && int'(cfg_currency)<CURRENCIES;
    wire [2:0] cfg_status=!cfg_key ? CFG_BAD_KEY : cfg_epoch!=active_epoch ? CFG_STALE :
                          (&active_epoch) ? CFG_EXHAUSTED : CFG_OK;
    assign cfg_ready=!rst && phase==IDLE && (!cfg_pending || cfg_m_ready);
    assign cfg_m_valid=!rst && cfg_pending;
    wire take_cfg=cfg_valid && cfg_ready;
    wire write_cfg=take_cfg && cfg_status==CFG_OK;

    assign begin_ready=!rst && phase==IDLE && !take_cfg;
    assign row_ready=!rst && phase==ROWS && !abort_request;
    assign decision_ready=!rst && phase==DECIDE;
    assign done_valid=!rst && phase==DONE;
    assign done_tag=tag;
    assign done_currency=currency;
    assign done_epoch=epoch;
    assign done_sequence=sequence_id;
    assign done_next_sequence=int'(currency)<CURRENCIES ? next_sequence[ccy_index] : '0;
    assign done_blocked=blocked;
    assign done_payments=planned;
    assign query_valid=!rst && int'(query_account)<ACCOUNTS && int'(query_currency)<CURRENCIES;
    assign query_balance=query_valid ? balances[CIDX'(query_currency)][AIDX'(query_account)] : '0;
    assign query_debit_limit=query_valid ? limits[CIDX'(query_currency)][AIDX'(query_account)] : '0;
    assign query_next_sequence=query_valid ? next_sequence[CIDX'(query_currency)] : '0;
    assign query_exhausted=query_valid && exhausted[CIDX'(query_currency)];

    wire row_shape=row_tag==tag && int'(row_payer)<ACCOUNTS && int'(row_payee)<ACCOUNTS &&
                   row_payer!=row_payee && row_amount!=0 && row_last==(seen+COUNT_W'(1)==expected);
    wire [AIDX-1:0] payer=AIDX'(row_payer);
    wire [AIDX-1:0] payee=AIDX'(row_payee);

    wire signed [FULL_W-1:0] resulting=
        FULL_W'(balances[ccy_index][checked_account])+FULL_W'(batch_net[checked_account]);
    wire signed [BALANCE_W-1:0] narrow=BALANCE_W'(resulting);
    wire invalid_balance=resulting!=FULL_W'(narrow);
    wire exceeds_limit=batch_net[checked_account]>0 &&
                       resulting>$signed(FULL_W'(limits[ccy_index][checked_account]));
    wire eligible_checkpoint=!(overflowed || invalid_balance) && blocked==0 && !exceeds_limit;

    logic have_payer,have_payee;
    logic [AIDX-1:0] creditor,debtor;
    logic [KEY_W-1:0] creditors,debtors;
    always_comb begin
        {have_payer,have_payee,creditor,debtor,creditors,debtors}='0;
        for (integer account=0;account<ACCOUNTS;account=account+1) begin
            if (unsettled[account]>0) begin
                debtors=debtors+1'b1;
                if (!have_payer) begin
                    have_payer=1;
                    debtor=AIDX'(account);
                end
            end else if (unsettled[account]<0) begin
                creditors=creditors+1'b1;
                if (!have_payee) begin
                    have_payee=1;
                    creditor=AIDX'(account);
                end
            end
        end
    end
    wire [NET_W-1:0] debit=$unsigned(unsettled[debtor]);
    wire [NET_W-1:0] credit=$unsigned(-unsettled[creditor]);
    assign plan_valid=!rst && phase==PLAN && have_payer && have_payee;
    assign plan_tag=tag;
    assign plan_currency=currency;
    assign plan_payer=KEY_W'(debtor);
    assign plan_payee=KEY_W'(creditor);
    assign plan_amount=debit<credit ? debit : credit;
    assign plan_last=debtors==1 && creditors==1 && debit==credit;
    wire take_plan=plan_valid && plan_ready;
    wire committed=decision_valid && decision_ready && decision_tag==tag &&
                   decision_commit && !halt_commit;

    always_ff @(posedge clk) begin
        if (rst) begin
            phase<=IDLE;
            {cfg_pending,cfg_m_status,cfg_m_epoch,active_epoch,tag,currency,
             ccy_index,epoch,expected,seen,checked_account,blocked,overflowed,planned,done_status,
             sequence_id,exhausted}<='0;
            for (integer c=0;c<CURRENCIES;c=c+1) begin
                next_sequence[c]<='0;
                for (integer account=0;account<ACCOUNTS;account=account+1)
                    {balances[c][account],limits[c][account]}<='0;
            end
            for (integer account=0;account<ACCOUNTS;account=account+1)
                {batch_net[account],unsettled[account],proposed[account]}<='0;
        end else begin
            if (cfg_m_ready) cfg_pending<=0;
            if (take_cfg) begin
                {cfg_pending,cfg_m_status,cfg_m_epoch}<={1'b1,cfg_status,active_epoch+EPOCH_W'(write_cfg)};
                if (write_cfg) begin
                    active_epoch<=active_epoch+1'b1;
                    limits[CIDX'(cfg_currency)][AIDX'(cfg_account)]<=cfg_debit_limit;
                end
            end
            case (phase)
                IDLE: if (begin_valid && begin_ready) begin
                    {tag,currency,ccy_index,epoch,expected,sequence_id} <=
                        {begin_tag,begin_currency,CIDX'(begin_currency),active_epoch,begin_rows,begin_sequence};
                    {seen,checked_account,blocked,overflowed,planned}<='0;
                    for (integer account=0;account<ACCOUNTS;account=account+1)
                        {batch_net[account],unsettled[account]}<='0;
                    if (int'(begin_currency)>=CURRENCIES || begin_rows==0 || int'(begin_rows)>MAX_ROWS) begin
                        done_status<=BAD_HEADER;
                        phase<=DONE;
                    end else if (begin_epoch!=active_epoch) begin
                        done_status<=STALE;
                        phase<=DONE;
                    end else if (exhausted[CIDX'(begin_currency)]) begin
                        done_status<=SEQUENCE_EXHAUSTED;
                        phase<=DONE;
                    end else if (begin_sequence!=next_sequence[CIDX'(begin_currency)]) begin
                        done_status<=BAD_SEQUENCE;
                        phase<=DONE;
                    end else
                        phase<=ROWS;
                end
                ROWS: if (abort_request) begin
                    done_status<=ABORTED;
                    phase<=DONE;
                end else if (row_valid && row_ready) begin
                    if (!row_shape) begin
                        done_status<=BAD_ROW;
                        phase<=DONE;
                    end else begin
                        batch_net[payer]<=batch_net[payer]+$signed(NET_W'(row_amount));
                        batch_net[payee]<=batch_net[payee]-$signed(NET_W'(row_amount));
                        seen<=seen+1'b1;
                        if (row_last) phase<=CHECK;
                    end
                end
                CHECK: begin
                    proposed[checked_account]<=narrow;
                    unsettled[checked_account]<=batch_net[checked_account];
                    blocked[checked_account]<=exceeds_limit;
                    overflowed<=overflowed || invalid_balance;
                    if (checked_account==AIDX'(ACCOUNTS-1)) begin
                        if (eligible_checkpoint)
                            phase<=PLAN;
                        else begin
                            done_status<=overflowed || invalid_balance ? OVERFLOW : LIMIT;
                            phase<=DONE;
                        end
                    end else
                        checked_account<=checked_account+1'b1;
                end
                PLAN: if (!have_payer && !have_payee)
                    phase<=DECIDE;
                else if (take_plan) begin
                    unsettled[debtor]<=unsettled[debtor]-$signed(plan_amount);
                    unsettled[creditor]<=unsettled[creditor]+$signed(plan_amount);
                    planned<=planned+1'b1;
                    if (plan_last) phase<=DECIDE;
                end
                DECIDE: if (decision_valid && decision_ready) begin
                    done_status<=decision_tag!=tag ? BAD_DECISION : !decision_commit ? ABORTED :
                                 halt_commit ? HALTED : COMMITTED;
                    phase<=DONE;
                    if (committed) begin
                        if (&sequence_id) exhausted[ccy_index]<=1;
                        else next_sequence[ccy_index]<=sequence_id+1'b1;
                        for (integer account=0;account<ACCOUNTS;account=account+1)
                            balances[ccy_index][account]<=proposed[account];
                    end
                end
                DONE: if (done_ready) phase<=IDLE;
                default: phase<=IDLE;
            endcase
        end
    end

`ifdef FORMAL_CASH_NET
    localparam integer CONSERVE_W=BALANCE_W+KEY_W;
    logic signed [CONSERVE_W-1:0] conservation [0:CURRENCIES-1];
    always_comb begin
        for (integer c=0;c<CURRENCIES;c=c+1) begin
            conservation[c]=0;
            for (integer a=0;a<ACCOUNTS;a=a+1)
                conservation[c]=conservation[c]+CONSERVE_W'(balances[c][a]);
        end
    end
    logic started=0;
    always_ff @(posedge clk) begin
        started<=1;
        if (!started) assume(rst);
        if (started && !rst && !$past(rst)) begin
            if ($past(plan_valid && !plan_ready))
                assert(plan_valid && $stable({plan_tag,plan_currency,plan_payer,plan_payee,plan_amount,plan_last}));
            if ($past(done_valid && !done_ready))
                assert(done_valid && $stable(
                    {done_tag,done_currency,done_status,done_epoch,done_sequence,done_next_sequence,done_blocked,done_payments}));
            if ($past(cfg_m_valid && !cfg_m_ready))
                assert(cfg_m_valid && $stable({cfg_m_status,cfg_m_epoch}));
            if (phase==PLAN)
                assert(have_payer==have_payee);
            if (plan_valid)
                assert(plan_payer!=plan_payee && plan_amount!=0 && blocked==0);
            for (integer c=0;c<CURRENCIES;c=c+1) begin
                assert(conservation[c]==0);
                if (!$past(committed && ccy_index==CIDX'(c))) begin
                    assert($stable({exhausted[c],next_sequence[c]}));
                    for (integer account=0;account<ACCOUNTS;account=account+1)
                        assert($stable(balances[c][account]));
                end
            end
            cover(plan_valid && plan_last);
            cover(done_valid && done_status==COMMITTED && done_payments!=0);
            cover(done_valid && done_status==HALTED);
        end
    end
`endif
endmodule

`default_nettype wire
