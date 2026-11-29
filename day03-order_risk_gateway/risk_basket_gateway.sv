`timescale 1ns/1ps
`default_nettype none

module risk_basket_gateway #(
    parameter integer NUM_ACCOUNTS=3, NUM_INSTRUMENTS=3, ORDER_SLOTS=8,
    parameter integer TAG_W=16, PRICE_W=24, QTY_W=16, GEN_W=8, EVENT_W=12,
    parameter integer ID_W=16, MAX_LEGS=4,
    localparam integer A=NUM_ACCOUNTS>1 ? $clog2(NUM_ACCOUNTS) : 1,
    localparam integer I=NUM_INSTRUMENTS>1 ? $clog2(NUM_INSTRUMENTS) : 1,
    localparam integer S=ORDER_SLOTS>1 ? $clog2(ORDER_SLOTS) : 1,
    localparam integer C=$clog2(ORDER_SLOTS+1),
    localparam integer N=PRICE_W+QTY_W,
    localparam integer T=N+$clog2(ORDER_SLOTS+2*NUM_ACCOUNTS*NUM_INSTRUMENTS+1),
    localparam integer LEGS_W=$clog2(MAX_LEGS+1),
    localparam integer LEG_W=TAG_W+A+I+1+S+N,
    localparam integer REQUEST_W=LEG_W+3+GEN_W+EVENT_W,
    localparam integer NATIVE_W=REQUEST_W+6+3*N+C,
    localparam integer RECEIPT_W=NATIVE_W+3+4*T+2*C+32,
    localparam integer POLICY_W=A+I+2+2*PRICE_W+QTY_W+N+C,
    localparam integer CONTROL_W=6+A+2*T+C+32,
    localparam integer CONTROL_REPLY_W=6+4*T+2*C+32
) (
    input wire clk, rst, halt_req,
    output wire halted,
    output logic frozen,

    input wire cfg_valid,
    output wire cfg_ready,
    input wire [POLICY_W-1:0] cfg_word,
    input wire s_valid,
    output wire s_ready,
    input wire [REQUEST_W-1:0] s_order,
    output wire m_valid,
    input wire m_ready,
    output wire [RECEIPT_W-1:0] m_receipt,
    input wire ctl_valid,
    output wire ctl_ready,
    input wire [CONTROL_W-1:0] ctl_word,
    output wire ctl_m_valid,
    input wire ctl_m_ready,
    output wire [CONTROL_REPLY_W-1:0] ctl_receipt,

    input wire start_valid,
    output wire start_ready,
    input wire [ID_W-1:0] start_id,
    input wire [31:0] start_epoch,
    input wire [LEGS_W-1:0] start_count,
    input wire row_valid,
    output wire row_ready,
    input wire [ID_W-1:0] row_id,
    input wire [LEGS_W-1:0] row_index,
    input wire row_last,
    input wire [LEG_W-1:0] row_order,

    output wire prepared_valid,
    input wire prepared_ready,
    output wire [ID_W-1:0] prepared_id,
    output wire [LEGS_W-1:0] prepared_count,
    output wire [31:0] prepared_epoch,
    output logic [T-1:0] prepared_gross, prepared_turnover,
    output logic [C-1:0] prepared_orders,
    input wire decision_valid,
    output wire decision_ready,
    input wire [ID_W-1:0] decision_id,
    input wire decision_commit,

    output wire done_valid,
    input wire done_ready,
    output wire [ID_W-1:0] done_id,
    output logic [3:0] done_status,
    output logic [31:0] done_epoch,
    output logic [LEGS_W-1:0] done_checked,
    output logic [4:0] done_native_code,
    output logic [2:0] done_portfolio_reason,

    output wire member_valid,
    input wire member_ready,
    output wire [ID_W-1:0] member_id,
    output wire [LEGS_W-1:0] member_index,
    output wire member_last,
    output wire [RECEIPT_W-1:0] member_receipt,
    output logic [3:0] phase,
    output logic [31:0] foreign_rows, foreign_decisions
);
    localparam integer KEYS=1 << (A+I+1);
    localparam integer CONTEXT_ROWS=2*KEYS+2*ORDER_SLOTS+NUM_ACCOUNTS+3;
    localparam integer CONTEXT_ADDR_W=$clog2(CONTEXT_ROWS);
    localparam integer SLOT_CONTEXT_W=3+A+I+GEN_W+EVENT_W+2*N;
    localparam integer SCOPE_CONTEXT_W=4*T+2*C+3;
    localparam integer CONTEXT_W=SLOT_CONTEXT_W>SCOPE_CONTEXT_W ? SLOT_CONTEXT_W : SCOPE_CONTEXT_W;
    localparam integer LEG_ADDR_W=MAX_LEGS>1 ? $clog2(MAX_LEGS) : 1;
    localparam logic [3:0] IDLE=0, UPLOAD=1, DRAIN=2, CLONE=3, ISSUE=4, CHECK=5,
                           PREPARED=6, DECIDE=7, REPORT=8, MEMBERS=9;
    localparam logic [3:0] OK=0, BAD_ID=1, BAD_COUNT=2, BAD_ROW=3, STALE_EPOCH=4,
                           NATIVE_DENIED=5, HALTED=6, ABORTED=7, BAD_RECEIPT=8;
    localparam integer IDENTITY_W=LEG_W-N+3;
    localparam integer RECEIPT_SUFFIX_W=4*T+2*C+32;

    logic active_bank;
    logic [ID_W-1:0] identity, highest_id;
    logic [31:0] epoch;
    logic [LEGS_W-1:0] count, uploaded, cursor;
    logic [CONTEXT_ADDR_W-1:0] context_cursor;
    logic [LEG_W-1:0] orders [0:MAX_LEGS-1];
    logic [RECEIPT_W-1:0] receipts [0:MAX_LEGS-1];

    wire cfg_queued, s_queued, ctl_queued, cfg_empty, s_empty, ctl_empty;
    wire [POLICY_W-1:0] cfg_data;
    wire [REQUEST_W-1:0] normal_order;
    wire [CONTROL_W-1:0] ctl_data;
    wire [1:0] native_cfg_ready,native_s_ready,native_m_valid,native_ctl_ready,native_ctl_valid;
    wire [1:0] native_idle,native_halted;
    wire [31:0] native_epoch [0:1];
    wire [CONTEXT_W-1:0] native_context [0:1];
    wire [RECEIPT_W-1:0] native_receipt [0:1];
    wire [CONTROL_REPLY_W-1:0] native_control [0:1];

    wire scratch = !active_bank;
    wire stop = halt_req || native_halted[active_bank];
    wire [LEG_W-1:0] selected_leg=orders[LEG_ADDR_W'(cursor)];
    wire [REQUEST_W-1:0] order_to_test={3'd0,selected_leg[LEG_W-1:N],(GEN_W+EVENT_W)'(0),selected_leg[N-1:0]};
    wire [RECEIPT_W-1:0] tested_receipt=native_receipt[scratch];
    localparam integer LIFECYCLE_MSB=RECEIPT_W-1-IDENTITY_W;
    wire [GEN_W-1:0] reserved_generation=tested_receipt[LIFECYCLE_MSB-:GEN_W];
    wire [EVENT_W-1:0] reserved_event=tested_receipt[LIFECYCLE_MSB-GEN_W-:EVENT_W];
    wire [4:0] native_code=tested_receipt[LIFECYCLE_MSB-GEN_W-EVENT_W-:5];
    localparam integer RELEASE_BODY_MSB=LIFECYCLE_MSB-GEN_W-EVENT_W-6;
    wire reserved_live=tested_receipt[RELEASE_BODY_MSB+1];
    wire [QTY_W-1:0] reserved_leaves=tested_receipt[RELEASE_BODY_MSB-:QTY_W];
    wire [PRICE_W-1:0] reserved_limit=tested_receipt[RELEASE_BODY_MSB-QTY_W-:PRICE_W];
    wire [2:0] portfolio_reason=tested_receipt[RECEIPT_SUFFIX_W+:3];
    wire [T-1:0] tested_gross=tested_receipt[32+C+T+:T];
    wire [T-1:0] tested_turnover=tested_receipt[32+C+:T];
    wire [C-1:0] tested_count=tested_receipt[32+:C];
    wire receipt_identity=tested_receipt[RECEIPT_W-1-:IDENTITY_W]==order_to_test[REQUEST_W-1-:IDENTITY_W] &&
                          tested_receipt[31:0]==epoch;
    wire admitted_body=reserved_live && reserved_generation!=0 && reserved_event==0 &&
                       reserved_limit==selected_leg[N-1-:PRICE_W] &&
                       reserved_leaves==selected_leg[QTY_W-1:0] && portfolio_reason==0;
    wire receipt_good=receipt_identity && (native_code!=0 || admitted_body);
    wire row_fire=row_valid && row_ready;
    wire correct_row=row_fire && row_id==identity;
    wire last_expected=uploaded+1'b1==count;
    wire valid_row=correct_row && row_index==uploaded && row_last==last_expected;
    wire own_decision=decision_valid && decision_ready && decision_id==identity;
    wire publish=own_decision && decision_commit && !stop;
    wire validated=phase==CHECK && native_m_valid[scratch] && receipt_good &&
                   native_code==0 && !stop;

    assign halted=stop;
    assign m_valid=native_m_valid[active_bank];
    assign m_receipt=native_receipt[active_bank];
    assign ctl_m_valid=native_ctl_valid[active_bank];
    assign ctl_receipt=native_control[active_bank];
    assign start_ready=!rst && phase==IDLE;
    assign row_ready=!rst && phase==UPLOAD;
    assign prepared_valid=!rst && phase==PREPARED;
    assign {prepared_id,prepared_count,prepared_epoch}={identity,count,epoch};
    assign decision_ready=!rst && phase==DECIDE;
    assign done_valid=!rst && phase==REPORT;
    assign done_id=identity;
    assign member_valid=!rst && phase==MEMBERS;
    assign member_id=identity;
    assign member_index=cursor;
    assign member_last=cursor+1'b1==count;
    assign member_receipt=member_valid ? receipts[LEG_ADDR_W'(cursor)] : '0;

    risk_checkpoint_gate #(.WIDTH(POLICY_W)) policy_ingress (
        .clk,.rst,.admit(!frozen),.s_valid(cfg_valid),.s_ready(cfg_ready),.s_data(cfg_word),
        .m_valid(cfg_queued),.m_ready(native_cfg_ready[active_bank]),.m_data(cfg_data),.empty(cfg_empty)
    );
    risk_checkpoint_gate #(.WIDTH(REQUEST_W)) order_ingress (
        .clk,.rst,.admit(!frozen),.s_valid,.s_ready,.s_data(s_order),
        .m_valid(s_queued),.m_ready(native_s_ready[active_bank]),.m_data(normal_order),.empty(s_empty)
    );
    risk_checkpoint_gate #(.WIDTH(CONTROL_W)) control_ingress (
        .clk,.rst,.admit(!frozen),.s_valid(ctl_valid),.s_ready(ctl_ready),.s_data(ctl_word),
        .m_valid(ctl_queued),.m_ready(native_ctl_ready[active_bank]),.m_data(ctl_data),.empty(ctl_empty)
    );

    for (genvar index=0; index<2; index++) begin : serialized_context
        localparam logic BANK=1'(index);
        wire live_context=active_bank==BANK;
        risk_basket_lane #(
            .NUM_ACCOUNTS(NUM_ACCOUNTS),.NUM_INSTRUMENTS(NUM_INSTRUMENTS),.ORDER_SLOTS(ORDER_SLOTS),
            .TAG_W(TAG_W),.PRICE_W(PRICE_W),.QTY_W(QTY_W),.GEN_W(GEN_W),.EVENT_W(EVENT_W),
            .CONTEXT_W(CONTEXT_W)
        ) lane (
            .clk,.rst,.halt_req,.halted(native_halted[index]),
            .cfg_valid(live_context && cfg_queued),.cfg_ready(native_cfg_ready[index]),.cfg_word(cfg_data),
            .s_valid(live_context ? s_queued : phase==ISSUE),.s_ready(native_s_ready[index]),
            .s_order(live_context ? normal_order : order_to_test),
            .m_valid(native_m_valid[index]),.m_ready(live_context ? m_ready : phase==CHECK),
            .m_receipt(native_receipt[index]),
            .ctl_valid(live_context && ctl_queued),.ctl_ready(native_ctl_ready[index]),.ctl_word(ctl_data),
            .ctl_m_valid(native_ctl_valid[index]),.ctl_m_ready(live_context && ctl_m_ready),
            .ctl_receipt(native_control[index]),
            .context_write(!live_context && phase==CLONE && !stop),.context_index(32'(context_cursor)),
            .context_in(native_context[active_bank]),.context_out(native_context[index]),
            .context_idle(native_idle[index]),.context_epoch(native_epoch[index])
        );
    end

    function automatic logic [31:0] bump(input logic [31:0] value);
        bump=(&value) ? value : value+1'b1;
    endfunction

    task automatic finish(input logic [3:0] status);
        begin
            done_status <= status;
            done_epoch <= native_epoch[active_bank];
            phase <= REPORT;
        end
    endtask

    always_ff @(posedge clk) begin
        if (!rst && valid_row)
            orders[LEG_ADDR_W'(uploaded)] <= row_order;
        if (!rst && validated)
            receipts[LEG_ADDR_W'(cursor)] <= tested_receipt;
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            {active_bank,frozen,identity,highest_id,epoch,count,uploaded,cursor,context_cursor} <= '0;
            {prepared_gross,prepared_turnover,prepared_orders} <= '0;
            {done_status,done_epoch,done_checked,done_native_code,done_portfolio_reason} <= '0;
            {foreign_rows,foreign_decisions} <= '0;
            phase <= IDLE;
        end else begin
            if (row_fire && !correct_row)
                foreign_rows <= bump(foreign_rows);
            if (decision_valid && decision_ready && !own_decision)
                foreign_decisions <= bump(foreign_decisions);
            case (phase)
                IDLE: if (start_valid) begin
                    {identity,epoch,count} <= {start_id,start_epoch,start_count};
                    {uploaded,cursor,context_cursor,done_checked,done_native_code,done_portfolio_reason} <= '0;
                    {prepared_gross,prepared_turnover,prepared_orders} <= '0;
                    if (start_id <= highest_id)
                        finish(BAD_ID);
                    else begin
                        highest_id <= start_id;
                        if (start_count==0 || start_count>LEGS_W'(MAX_LEGS))
                            finish(BAD_COUNT);
                        else
                            phase <= UPLOAD;
                    end
                end
                UPLOAD: if (correct_row) begin
                    if (!valid_row)
                        finish(BAD_ROW);
                    else if (last_expected) begin
                        frozen <= 1;
                        phase <= DRAIN;
                    end else
                        uploaded <= uploaded+1'b1;
                end
                DRAIN: if (cfg_empty && s_empty && ctl_empty && (&native_idle)) begin
                    if (native_epoch[active_bank]!=epoch)
                        finish(STALE_EPOCH);
                    else if (stop)
                        finish(HALTED);
                    else
                        phase <= CLONE;
                end
                CLONE: begin
                    if (stop)
                        finish(HALTED);
                    else if (context_cursor==CONTEXT_ADDR_W'(CONTEXT_ROWS-1))
                        phase <= ISSUE;
                    else
                        context_cursor <= context_cursor+1'b1;
                end
                ISSUE: if (native_s_ready[scratch])
                    phase <= CHECK;
                CHECK: if (native_m_valid[scratch]) begin
                    done_checked <= cursor+1'b1;
                    if (stop || native_code==5'd19)
                        finish(HALTED);
                    else if (!receipt_good)
                        finish(BAD_RECEIPT);
                    else if (native_code!=0) begin
                        done_native_code <= native_code;
                        done_portfolio_reason <= portfolio_reason;
                        finish(NATIVE_DENIED);
                    end else if (cursor+1'b1==count) begin
                        {prepared_gross,prepared_turnover,prepared_orders} <=
                            {tested_gross,tested_turnover,tested_count};
                        phase <= PREPARED;
                    end else begin
                        cursor <= cursor+1'b1;
                        phase <= ISSUE;
                    end
                end
                PREPARED: if (prepared_ready)
                    phase <= DECIDE;
                DECIDE: begin
                    if (stop)
                        finish(HALTED);
                    else if (own_decision) begin
                        if (publish) begin
                            active_bank <= scratch;
                            finish(OK);
                        end else
                            finish(ABORTED);
                    end
                end
                REPORT: if (done_ready) begin
                    if (done_status==OK) begin
                        cursor <= 0;
                        phase <= MEMBERS;
                    end else begin
                        frozen <= 0;
                        phase <= IDLE;
                    end
                end
                MEMBERS: if (member_ready) begin
                    if (member_last) begin
                        frozen <= 0;
                        phase <= IDLE;
                    end else
                        cursor <= cursor+1'b1;
                end
                default: phase <= IDLE;
            endcase
        end
    end

`ifdef FORMAL_BASKET
    logic initialized=0;
    logic published_transaction;
    always_ff @(posedge clk) begin
        initialized <= 1;
        if (!initialized)
            assume(rst);
        if (rst || (start_valid && start_ready))
            published_transaction <= 0;
        else if (publish)
            published_transaction <= 1;

        if (initialized && !rst && !$past(rst)) begin
            if ($past(prepared_valid && !prepared_ready)) begin
                assert(prepared_valid);
                assert($stable({prepared_id,prepared_count,prepared_epoch,
                                prepared_gross,prepared_turnover,prepared_orders}));
            end
            if ($past(done_valid && !done_ready)) begin
                assert(done_valid);
                assert($stable({done_id,done_status,done_epoch,done_checked,
                                done_native_code,done_portfolio_reason}));
            end
            if ($past(member_valid && !member_ready)) begin
                assert(member_valid);
                assert($stable({member_id,member_index,member_last,member_receipt}));
            end
            if (frozen)
                assert(!s_ready && !cfg_ready && !ctl_ready);
            if (phase==CLONE)
                assert(frozen && cfg_empty && s_empty && ctl_empty && (&native_idle));
            if (prepared_valid || decision_ready)
                assert(frozen && done_checked==count && count!=0 && (&native_idle));
            if (member_valid)
                assert(frozen && published_transaction && cursor<count);
            if (done_valid)
                assert(published_transaction==(done_status==OK));
            assert((active_bank!=$past(active_bank)) == $past(publish));
            cover(m_valid && !m_ready && phase==DRAIN);
            cover(done_valid && done_status==NATIVE_DENIED && done_checked==2);
            cover(done_valid && done_status==HALTED && done_checked!=0);
            cover(member_valid && member_last && published_transaction);
        end
    end
`endif
endmodule

`default_nettype wire
