`timescale 1ns/1ps
`default_nettype none

module tb_cash_net_settlement #(
    parameter integer ACCOUNTS=5,
    parameter integer CURRENCIES=3,
    parameter integer MAX_ROWS=7,
    localparam integer AMOUNT_W=9,
    localparam integer BALANCE_W=10,
    localparam integer EPOCH_W=6,
    localparam integer BATCH_W=5,
    localparam integer KEY_W=$clog2(ACCOUNTS+1),
    localparam integer CCY_W=$clog2(CURRENCIES+1),
    localparam integer COUNT_W=$clog2(MAX_ROWS+1),
    localparam integer NET_W=AMOUNT_W+COUNT_W+1
);
    logic clk=0;
    always #5 clk=~clk;
    logic rst=1;
    logic cfg_valid=0,cfg_m_ready=0;
    wire cfg_ready,cfg_m_valid;
    logic [KEY_W-1:0] cfg_account=0;
    logic [CCY_W-1:0] cfg_currency=0;
    logic [BALANCE_W-2:0] cfg_debit_limit=0;
    logic [EPOCH_W-1:0] cfg_epoch=0;
    wire [2:0] cfg_m_status;
    wire [EPOCH_W-1:0] cfg_m_epoch,active_epoch;

    logic begin_valid=0;
    wire begin_ready;
    logic [15:0] begin_tag=0;
    logic [CCY_W-1:0] begin_currency=0;
    logic [COUNT_W-1:0] begin_rows=0;
    logic [EPOCH_W-1:0] begin_epoch=0;
    logic [BATCH_W-1:0] begin_sequence=0;

    logic row_valid=0,row_last=0,abort_request=0;
    wire row_ready;
    logic [15:0] row_tag=0;
    logic [KEY_W-1:0] row_payer=0,row_payee=0;
    logic [AMOUNT_W-1:0] row_amount=0;

    wire plan_valid,plan_last;
    logic plan_ready=0;
    wire [15:0] plan_tag;
    wire [CCY_W-1:0] plan_currency;
    wire [KEY_W-1:0] plan_payer,plan_payee;
    wire [NET_W-1:0] plan_amount;

    logic decision_valid=0,decision_commit=0,halt_commit=0;
    wire decision_ready;
    logic [15:0] decision_tag=0;
    wire done_valid;
    logic done_ready=0;
    wire [15:0] done_tag;
    wire [CCY_W-1:0] done_currency;
    wire [3:0] done_status;
    wire [EPOCH_W-1:0] done_epoch;
    wire [BATCH_W-1:0] done_sequence,done_next_sequence;
    wire [ACCOUNTS-1:0] done_blocked;
    wire [KEY_W:0] done_payments;

    logic [KEY_W-1:0] query_account=0;
    logic [CCY_W-1:0] query_currency=0;
    wire query_valid,query_exhausted;
    wire signed [BALANCE_W-1:0] query_balance;
    wire [BALANCE_W-2:0] query_debit_limit;
    wire [BATCH_W-1:0] query_next_sequence;

    cash_net_settlement #(.ACCOUNTS(ACCOUNTS),.CURRENCIES(CURRENCIES),.MAX_ROWS(MAX_ROWS),
        .AMOUNT_W(AMOUNT_W),.BALANCE_W(BALANCE_W),.EPOCH_W(EPOCH_W),.BATCH_W(BATCH_W)) dut (.*);

    integer fd,fields,edges=0,points=0,payments=0,compared=0,reads=0;
    reg [63:0] operation,a,b,c,d,e,f,g,h,i;
    string vectors,wave;

    always @(posedge clk) begin
        edges+=1;
        if (edges>100000) $fatal(1,"timeout at vector %0d op %0d",points,operation);
    end

    task automatic apply_profile;
        begin
            cfg_valid=1;
            {cfg_account,cfg_currency,cfg_debit_limit,cfg_epoch} =
                {a[KEY_W-1:0],b[CCY_W-1:0],c[BALANCE_W-2:0],d[EPOCH_W-1:0]};
            @(posedge clk);
            while (!cfg_ready) @(posedge clk);
            @(negedge clk);
            cfg_valid=0;
            repeat (1+points%3) begin
                @(posedge clk);
                if ({cfg_m_valid,cfg_m_status,cfg_m_epoch,active_epoch}!==
                    {1'b1,e[2:0],f[EPOCH_W-1:0],f[EPOCH_W-1:0]})
                    $fatal(1,"profile receipt incorrect at vector %0d",points);
            end
            @(negedge clk);
            cfg_m_ready=1;
            @(negedge clk);
            cfg_m_ready=0;
        end
    endtask

    task automatic submit_begin;
        begin
            begin_valid=1;
            {begin_tag,begin_currency,begin_rows,begin_epoch,begin_sequence}=
                {a[15:0],b[CCY_W-1:0],c[COUNT_W-1:0],d[EPOCH_W-1:0],e[BATCH_W-1:0]};
            @(posedge clk);
            while (!begin_ready) @(posedge clk);
            @(negedge clk);
            begin_valid=0;
        end
    endtask

    task automatic submit_row;
        begin
            row_valid=1;
            {row_tag,row_payer,row_payee,row_amount,row_last}={
                a[15:0],b[KEY_W-1:0],c[KEY_W-1:0],d[AMOUNT_W-1:0],e[0]};
            @(posedge clk);
            while (!row_ready) @(posedge clk);
            @(negedge clk);
            row_valid=0;
        end
    endtask

    task automatic check_payment;
        begin
            @(posedge clk);
            while (!plan_valid) @(posedge clk);
            repeat (int'(g)+1) begin
                if ({plan_valid,plan_tag,plan_currency,plan_payer,plan_payee,plan_amount,plan_last}!==
                    {1'b1,a[15:0],b[CCY_W-1:0],c[KEY_W-1:0],d[KEY_W-1:0],e[NET_W-1:0],f[0]})
                    $fatal(1,"vector %0d payment %0d->%0d amount %0d, want %0d->%0d %0d",
                        points,plan_payer,plan_payee,plan_amount,c,d,e);
                @(posedge clk);
            end
            @(negedge clk);
            plan_ready=1;
            @(negedge clk);
            plan_ready=0;
            payments+=1;
        end
    endtask

    task automatic decide;
        begin
            decision_valid=1;
            {decision_tag,decision_commit,halt_commit}={a[15:0],b[0],c[0]};
            @(posedge clk);
            while (!decision_ready) @(posedge clk);
            @(negedge clk);
            {decision_valid,halt_commit}=0;
        end
    endtask

    task automatic check_terminal;
        begin
            @(posedge clk);
            while (!done_valid) @(posedge clk);
            repeat (int'(i)+1) begin
                if ({done_valid,done_tag,done_currency,done_status,done_epoch,
                     done_sequence,done_next_sequence,done_blocked,done_payments}!==
                    {1'b1,a[15:0],b[CCY_W-1:0],c[3:0],d[EPOCH_W-1:0],e[BATCH_W-1:0],
                     f[BATCH_W-1:0],g[ACCOUNTS-1:0],h[KEY_W:0]})
                    $fatal(1,"vector %0d terminal %0d:%0d/%0d blocked %x rows %0d, want %0d:%0d/%0d %x %0d",
                        points,done_status,done_sequence,done_next_sequence,done_blocked,done_payments,c,e,f,g,h);
                @(posedge clk);
            end
            @(negedge clk);
            done_ready=1;
            @(negedge clk);
            done_ready=0;
            compared+=1;
        end
    endtask

    task automatic check_query;
        begin
            {query_account,query_currency}={a[KEY_W-1:0],b[CCY_W-1:0]};
            #1;
            if ({query_valid,query_balance,query_debit_limit,query_next_sequence,query_exhausted}!==
                {c[0],d[BALANCE_W-1:0],e[BALANCE_W-2:0],f[BATCH_W-1:0],g[0]})
                $fatal(1,"vector %0d C%0d A%0d balance %0d limit %0d sequence %0d incorrect",
                    points,b,a,query_balance,query_debit_limit,query_next_sequence);
            @(negedge clk);
            reads+=1;
        end
    endtask

    initial begin
        if (!$value$plusargs("vectors=%s",vectors)) $fatal(1,"+vectors is required");
        if ($value$plusargs("wave=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(1,tb_cash_net_settlement);
        end
        fd=$fopen(vectors,"r");
        if (!fd) $fatal(1,"unable to open %s",vectors);
        repeat (3) @(negedge clk);
        rst=0;
        while (!$feof(fd)) begin
            fields=$fscanf(fd,"%h %h %h %h %h %h %h %h %h %h\n",operation,a,b,c,d,e,f,g,h,i);
            if (fields!=10)
                $fatal(1,"corrupt fixture near %0d",points);
            points+=1;
            case (operation)
                0: apply_profile();
                1: submit_begin();
                2: submit_row();
                3: check_payment();
                4: decide();
                5: check_terminal();
                6: check_query();
                7: begin
                    abort_request=1;
                    @(negedge clk);
                    abort_request=0;
                end
                default: $fatal(1,"unknown operation %0d",operation);
            endcase
        end
        $fclose(fd);
        if (!payments || !compared || !reads) $fatal(1,"empty clearing campaign");
        $display("PASS cash net %0d/%0d/%0d: clocks=%0d decisions=%0d payments=%0d queries=%0d",
            ACCOUNTS,CURRENCIES,MAX_ROWS,edges,compared,payments,reads);
        $finish;
    end
endmodule

`default_nettype wire
