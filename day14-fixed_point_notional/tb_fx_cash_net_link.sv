`timescale 1ns/1ps
`default_nettype none

module tb_fx_cash_net_link;
    logic clk=0,rst=1;
    always #5 clk=~clk;
    logic fx_cfg=0,fx_commit=0,fx_request=0;
    wire fx_cfg_ready,fx_commit_ready,fx_ready,fx_reply;
    logic [1:0] source=0,party_a=0,party_b=0;
    logic signed [64:0] input_cash=0;
    wire signed [64:0] translated;
    wire [2:0] fx_status;
    wire row_ready;
    logic row_last=0;
    wire [64:0] absolute=translated[64] ? $unsigned(-translated) : $unsigned(translated);
    wire accepted=fx_status==0 && absolute>0 && absolute<=31;
    wire [1:0] payer=translated[64] ? party_b : party_a;
    wire [1:0] payee=translated[64] ? party_a : party_b;
    wire take_fx=fx_reply && (!accepted || row_ready);

    fx_cash_converter #(.CURRENCIES(3),.ROWS(2),.RATE_W(8),.RATE_FRAC(4),.TIME_W(8)) fx (
        .clk,.rst,.tick(8'd11),.cfg_valid(fx_cfg),.cfg_ready(fx_cfg_ready),
        .cfg_row(2'd0),.cfg_enable(1'b1),.cfg_from(2'd0),.cfg_to(2'd1),
        .cfg_bid(8'd32),.cfg_ask(8'd32),.cfg_observed_tick(8'd10),
        .commit_valid(fx_commit),.commit_ready(fx_commit_ready),
        .s_valid(fx_request),.s_ready(fx_ready),.s_tag(16'hc420),.s_from(source),.s_to(2'd1),
        .s_allow_pivot(1'b0),.s_pivot(2'd0),.s_max_age(8'd2),.s_amount(input_cash),.s_round(2'd2),
        .m_valid(fx_reply),.m_ready(!accepted || row_ready),.m_status(fx_status),.m_amount(translated)
    );

    logic cfg_valid=0,begin_valid=0;
    wire cfg_ready,begin_ready;
    logic [1:0] cfg_account=0,query_account=0;
    wire [3:0] active_epoch;
    wire plan_valid,plan_last,decision_ready,done_valid;
    logic plan_ready=0,decision_valid=0,done_ready=0;
    wire [1:0] plan_payer,plan_payee;
    wire [8:0] plan_amount;
    wire [3:0] done_status;
    wire [3:0] done_next_sequence;
    wire signed [6:0] query_balance;
    wire [3:0] query_next_sequence;
    cash_net_settlement #(.ACCOUNTS(3),.CURRENCIES(2),.MAX_ROWS(3),.AMOUNT_W(6),.BALANCE_W(7),
        .EPOCH_W(4),.BATCH_W(4)) net (
        .clk,.rst,.cfg_valid,.cfg_ready,.cfg_account,.cfg_currency(2'd1),
        .cfg_debit_limit(6'd63),.cfg_epoch(active_epoch),.cfg_m_ready(1'b1),.active_epoch,
        .begin_valid,.begin_ready,.begin_tag(16'hc420),.begin_currency(2'd1),
        .begin_rows(2'd3),.begin_epoch(active_epoch),.begin_sequence(4'd0),
        .row_valid(fx_reply && accepted),.row_ready,.row_tag(16'hc420),
        .row_payer(payer),.row_payee(payee),.row_amount(absolute[5:0]),.row_last,.abort_request(1'b0),
        .plan_valid,.plan_ready,.plan_payer,.plan_payee,.plan_amount,.plan_last,
        .decision_valid,.decision_ready,.decision_tag(16'hc420),.decision_commit(1'b1),.halt_commit(1'b0),
        .done_valid,.done_ready,.done_status,.done_next_sequence,
        .query_account,.query_currency(2'd1),.query_balance,.query_next_sequence
    );

    int clocks=0,misses=0,rows=0;
    always @(posedge clk) begin
        clocks+=1;
        if (clocks>300) $fatal(1,"cash net settlement link timeout");
        if (!rst && take_fx) begin
            if (accepted) rows+=1;
            else if (fx_status==2) misses+=1;
            else $fatal(1,"unexpected FX result at adapter boundary");
        end
    end

    task automatic offer_fx(input [1:0] ccy,a,b,input signed [64:0] cash,input bit last);
        begin
            {source,party_a,party_b,input_cash,row_last,fx_request}={ccy,a,b,cash,last,1'b1};
            @(posedge clk);
            while (!fx_ready) @(posedge clk);
            @(negedge clk);
            fx_request=0;
            @(posedge clk);
            while (!take_fx) @(posedge clk);
            @(negedge clk);
        end
    endtask

    task automatic expect_payment(input [1:0] target,input [8:0] amount,input bit last);
        begin
            while (!plan_valid) @(negedge clk);
            repeat (3) begin
                if ({plan_valid,plan_payer,plan_payee,plan_amount,plan_last}!==
                    {1'b1,2'd0,target,amount,last} || query_balance!=0 || query_next_sequence!=0)
                    $fatal(1,"wrong plan or provisional balances exposed");
                @(negedge clk);
            end
            plan_ready=1;
            @(negedge clk);
            plan_ready=0;
        end
    endtask

    string wave;
    initial begin
        if ($value$plusargs("wave=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(1,tb_fx_cash_net_link);
        end
        repeat (3) @(negedge clk);
        rst=0;
        fx_cfg=1;
        @(posedge clk);
        if (!fx_cfg_ready) $fatal(1,"FX shadow bank is not ready");
        @(negedge clk);
        fx_cfg=0;
        fx_commit=1;
        @(posedge clk);
        if (!fx_commit_ready) $fatal(1,"FX profile install is not ready");
        @(negedge clk);
        fx_commit=0;
        for (integer account=0;account<3;account=account+1) begin
            cfg_valid=1;
            cfg_account=2'(account);
            @(posedge clk);
            while (!cfg_ready) @(posedge clk);
            @(negedge clk);
        end
        cfg_valid=0;
        begin_valid=1;
        @(posedge clk);
        if (!begin_ready) $fatal(1,"clearing engine did not open at current epoch");
        @(negedge clk);
        begin_valid=0;
        offer_fx(2,0,1,65'sd10,0);
        offer_fx(0,0,1,65'sd10,0);
        offer_fx(0,2,1,-65'sd6,0);
        offer_fx(1,2,0,65'sd5,1);
        expect_payment(1,8,0);
        expect_payment(2,7,1);
        decision_valid=1;
        @(posedge clk);
        if (!decision_ready) $fatal(1,"plan must await a matching explicit commit");
        @(negedge clk);
        decision_valid=0;
        if ({done_valid,done_status,done_next_sequence,query_balance}!==
            {1'b1,4'd0,4'd1,7'sd15} || rows!=3 || misses!=1)
            $fatal(1,"committed native FX-linked settlement does not conserve exact signed balances");
        query_account=1;
        #1;
        if (query_balance!==-7'sd8) $fatal(1,"beneficiary 1 is incorrect");
        query_account=2;
        #1;
        if (query_balance!==-7'sd7) $fatal(1,"beneficiary 2 is incorrect");
        done_ready=1;
        @(negedge clk);
        $display("PASS native FX net link: +20/-12/+5, two planned payments and one fenced miss");
        $finish;
    end
endmodule

`default_nettype wire
