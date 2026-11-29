`timescale 1ns/1ps
`default_nettype none

module tb_risk_basket_gateway #(
    parameter integer NUM_ACCOUNTS=3,NUM_INSTRUMENTS=3,ORDER_SLOTS=5,
    parameter integer TAG_W=16,PRICE_W=8,QTY_W=8,GEN_W=4,EVENT_W=5,
    parameter integer MAX_LEGS=4
);
    localparam integer ID_W=16;
    localparam integer A=NUM_ACCOUNTS>1 ? $clog2(NUM_ACCOUNTS) : 1;
    localparam integer I=NUM_INSTRUMENTS>1 ? $clog2(NUM_INSTRUMENTS) : 1;
    localparam integer S=ORDER_SLOTS>1 ? $clog2(ORDER_SLOTS) : 1;
    localparam integer C=$clog2(ORDER_SLOTS+1);
    localparam integer N=PRICE_W+QTY_W;
    localparam integer T=N+$clog2(ORDER_SLOTS+2*NUM_ACCOUNTS*NUM_INSTRUMENTS+1);
    localparam integer L=$clog2(MAX_LEGS+1);
    localparam integer LEGS_W=TAG_W+A+I+1+S+N;
    localparam integer REQ_W=LEGS_W+3+GEN_W+EVENT_W;
    localparam integer NATIVE_W=REQ_W+6+3*N+C;
    localparam integer REPLY_W=NATIVE_W+3+4*T+2*C+32;
    localparam integer POLICY_W=A+I+2+2*PRICE_W+QTY_W+N+C;
    localparam integer CTRL_W=6+A+2*T+C+32;
    localparam integer CTRL_REPLY_W=6+4*T+2*C+32;
    localparam integer PREPARED_W=ID_W+L+32+2*T+C;
    localparam integer DONE_W=ID_W+4+32+L+5+3;
    localparam integer MEMBER_W=ID_W+L+1+REPLY_W;

    logic clk=0, rst=1, halt_req=0;
    always #5 clk=~clk;
    wire halted,frozen;
    logic cfg_valid=0,s_valid=0,ctl_valid=0,m_ready=0,ctl_m_ready=0;
    wire cfg_ready,s_ready,ctl_ready,m_valid,ctl_m_valid;
    logic [POLICY_W-1:0] cfg_word;
    logic [REQ_W-1:0] s_order;
    logic [CTRL_W-1:0] ctl_word;
    wire [REPLY_W-1:0] m_receipt;
    wire [CTRL_REPLY_W-1:0] ctl_receipt;

    logic start_valid=0,row_valid=0,decision_valid=0,prepared_ready=0,done_ready=0,member_ready=0;
    wire start_ready,row_ready,decision_ready,prepared_valid,done_valid,member_valid;
    logic [ID_W-1:0] start_id,row_id,decision_id;
    logic [31:0] start_epoch;
    logic [L-1:0] start_count,row_index;
    logic row_last,decision_commit;
    logic [LEGS_W-1:0] row_order;
    wire [ID_W-1:0] prepared_id,done_id,member_id;
    wire [L-1:0] prepared_count,done_checked,member_index;
    wire [31:0] prepared_epoch,done_epoch,foreign_rows,foreign_decisions;
    wire [T-1:0] prepared_gross,prepared_turnover;
    wire [C-1:0] prepared_orders;
    wire [3:0] done_status,phase;
    wire [4:0] done_native_code;
    wire [2:0] done_portfolio_reason;
    wire member_last;
    wire [REPLY_W-1:0] member_receipt;

    risk_basket_gateway #(
        .NUM_ACCOUNTS(NUM_ACCOUNTS),.NUM_INSTRUMENTS(NUM_INSTRUMENTS),.ORDER_SLOTS(ORDER_SLOTS),
        .TAG_W(TAG_W),.PRICE_W(PRICE_W),.QTY_W(QTY_W),.GEN_W(GEN_W),.EVENT_W(EVENT_W),
        .ID_W(ID_W),.MAX_LEGS(MAX_LEGS)
    ) dut (.*);
    wire active_context=dut.active_bank;
    wire [PREPARED_W-1:0] prepared_bus={
        prepared_id,prepared_count,prepared_epoch,prepared_gross,prepared_turnover,prepared_orders
    };
    wire [DONE_W-1:0] done_bus={
        done_id,done_status,done_epoch,done_checked,done_native_code,done_portfolio_reason
    };
    wire [MEMBER_W-1:0] member_bus={member_id,member_index,member_last,member_receipt};
    wire [T-1:0] visible_firm_gross=m_receipt[32+C+T+:T];

    int cycles=0, rows=0, controls=0, regular=0, preparations=0, completions=0, members=0, held=0;
    logic [8:0] verdict_mask='0;
    logic committed_group=0, legitimate_flip=0, last_bank=0;
    always @(posedge clk) begin
        cycles <= cycles+1;
        if (cycles>650000)
            $fatal(1,"scenario timeout after input row %0d at phase %0d",rows,phase);
        if (rst) begin
            committed_group <= 0;
            legitimate_flip <= 0;
            last_bank <= 0;
        end else begin
            if (frozen && (s_ready || cfg_ready || ctl_ready))
                $fatal(1,"ordinary ingress crossed the transaction fence");
            if (phase>=3 && frozen && (m_valid || ctl_m_valid))
                $fatal(1,"ordinary output changed ownership during a basket");
            if (member_valid && !committed_group)
                $fatal(1,"speculative member authorization leaked");
            if (active_context!=last_bank && !legitimate_flip)
                $fatal(1,"active context changed without a matched commit");
            last_bank <= active_context;
            legitimate_flip <= decision_valid && decision_ready && decision_id==prepared_id && decision_commit && !halted;
            if (done_valid && done_ready && done_status==0)
                committed_group <= 1;
            if (member_valid && member_ready && member_last)
                committed_group <= 0;
        end
    end

    string vectors_name, wave;
    integer tape, found, opcode, wait_cycles;
    logic [511:0] x[0:5];
    logic [REPLY_W-1:0] bad_response;

    initial begin
        if (!$value$plusargs("vectors=%s",vectors_name)) $fatal(1,"missing +vectors=path");
        if ($value$plusargs("wave=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(0,tb_risk_basket_gateway);
        end
        tape=$fopen(vectors_name,"r");
        if (tape==0) $fatal(1,"cannot open input vectors");
        @(negedge clk);
        while (!$feof(tape)) begin
            found=$fscanf(tape,"%d %h %h %h %h %h %h\n",opcode,x[0],x[1],x[2],x[3],x[4],x[5]);
            if (found!=7) $fatal(1,"malformed test vector %0d",rows);
            rows++;
            case (opcode)
                0: begin
                    rst=1;
                    halt_req=0;
                    repeat (3) @(negedge clk);
                    rst=0;
                end
                1: begin
                    cfg_word=POLICY_W'(x[0]);
                    cfg_valid=1;
                    do @(posedge clk); while (!cfg_ready);
                    @(negedge clk);
                    cfg_valid=0;
                end
                2: begin
                    ctl_word=CTRL_W'(x[0]);
                    ctl_valid=1;
                    do @(posedge clk); while (!ctl_ready);
                    @(negedge clk);
                    ctl_valid=0;
                end
                3: begin
                    while (!ctl_m_valid) @(negedge clk);
                    wait_cycles=int'(x[1]);
                    repeat (wait_cycles+1) begin
                        if (!ctl_m_valid || ctl_receipt !== CTRL_REPLY_W'(x[0]))
                            $fatal(1,"ordinary control receipt %h differs from %h at vector %0d",
                                   ctl_receipt,x[0],rows);
                        if (wait_cycles>0) begin
                            held++;
                            wait_cycles--;
                            @(negedge clk);
                        end
                    end
                    ctl_m_ready=1;
                    controls++;
                    @(negedge clk);
                    ctl_m_ready=0;
                end
                4: begin
                    s_order=REQ_W'(x[0]);
                    s_valid=1;
                    do @(posedge clk); while (!s_ready);
                    @(negedge clk);
                    s_valid=0;
                end
                5: begin
                    while (!m_valid) @(negedge clk);
                    wait_cycles=int'(x[1]);
                    repeat (wait_cycles+1) begin
                        if (!m_valid || m_receipt !== REPLY_W'(x[0]))
                            $fatal(1,"ordinary order receipt %h differs from %h at vector %0d",
                                   m_receipt,x[0],rows);
                        if (wait_cycles>0) begin
                            held++;
                            wait_cycles--;
                            @(negedge clk);
                        end
                    end
                    m_ready=1;
                    regular++;
                    @(negedge clk);
                    m_ready=0;
                end
                6: begin
                    {start_id,start_epoch,start_count}={ID_W'(x[0]),32'(x[1]),L'(x[2])};
                    start_valid=1;
                    do @(posedge clk); while (!start_ready);
                    @(negedge clk);
                    start_valid=0;
                end
                7: begin
                    {row_id,row_index,row_last,row_order}={ID_W'(x[0]),L'(x[1]),x[2][0],LEGS_W'(x[3])};
                    row_valid=1;
                    do @(posedge clk); while (!row_ready);
                    @(negedge clk);
                    row_valid=0;
                end
                8: begin
                    while (!prepared_valid) @(negedge clk);
                    wait_cycles=int'(x[1]);
                    repeat (wait_cycles+1) begin
                        if (!prepared_valid || prepared_bus !== PREPARED_W'(x[0]) || !frozen)
                            $fatal(1,"prepared payload %h differs from %h at row %0d",
                                   prepared_bus,x[0],rows);
                        if (wait_cycles>0) begin
                            held++;
                            wait_cycles--;
                            @(negedge clk);
                        end
                    end
                    prepared_ready=1;
                    preparations++;
                    @(negedge clk);
                    prepared_ready=0;
                end
                9: begin
                    {decision_id,decision_commit}={ID_W'(x[0]),x[1][0]};
                    decision_valid=1;
                    halt_req=x[2][0];
                    do @(posedge clk); while (!decision_ready);
                    @(negedge clk);
                    decision_valid=0;
                    halt_req=0;
                end
                10: begin
                    while (!done_valid) @(negedge clk);
                    wait_cycles=int'(x[1]);
                    repeat (wait_cycles+1) begin
                        if (!done_valid || done_bus !== DONE_W'(x[0]) || frozen !== x[2][0] ||
                            foreign_rows !== 32'(x[3]) || foreign_decisions !== 32'(x[4]))
                            $fatal(1,"done %h differs from %h at row %0d, state %0d status %0d code %0d",
                                   done_bus,x[0],rows,phase,done_status,done_native_code);
                        if (wait_cycles>0) begin
                            held++;
                            wait_cycles--;
                            @(negedge clk);
                        end
                    end
                    done_ready=1;
                    verdict_mask[done_status]=1;
                    completions++;
                    @(negedge clk);
                    done_ready=0;
                end
                11: begin
                    while (!member_valid) @(negedge clk);
                    wait_cycles=int'(x[1]);
                    repeat (wait_cycles+1) begin
                        if (!member_valid || member_bus !== MEMBER_W'(x[0]) || !frozen)
                            $fatal(1,"member receipt %h differs from %h at row %0d",member_bus,x[0],rows);
                        if (wait_cycles>0) begin
                            held++;
                            wait_cycles--;
                            @(negedge clk);
                        end
                    end
                    member_ready=1;
                    members++;
                    @(negedge clk);
                    member_ready=0;
                end
                12: begin
                    while (phase!=4'(x[0])) @(negedge clk);
                    repeat (int'(x[1])) begin
                        @(negedge clk);
                        if (!frozen || phase!=4'(x[0]) || member_valid)
                            $fatal(1,"basket phase %0d failed to wait at row %0d",phase,rows);
                    end
                end
                13: begin
                    halt_req=1;
                    @(negedge clk);
                    halt_req=0;
                end
                14: begin
                    while (!(phase==5 && dut.native_m_valid[dut.scratch])) @(negedge clk);
                    bad_response=dut.tested_receipt ^ (REPLY_W'(1) << (REPLY_W-4));
                    force dut.tested_receipt=bad_response;
                    @(negedge clk);
                    release dut.tested_receipt;
                end
                15: if (verdict_mask!=9'h1ff)
                    $fatal(1,"missing completion coverage %h",verdict_mask);
                default: $fatal(1,"unknown operation %0d at vector %0d",opcode,rows);
            endcase
        end
        $fclose(tape);
        $display("PASS atomic basket: %0d cycles, %0d controls, %0d ordinary receipts, %0d prepares, %0d verdicts, %0d members and %0d held cycles",
                 cycles,controls,regular,preparations,completions,members,held);
        $finish;
    end
endmodule

`default_nettype wire
