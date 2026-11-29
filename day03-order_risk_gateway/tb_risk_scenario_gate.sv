`timescale 1ns/1ps
`default_nettype none

module tb_risk_scenario_gate #(
    parameter integer ACCOUNTS=3,
    parameter integer INSTRUMENTS=4,
    parameter integer SCENARIOS=5,
    parameter integer MAX_ROWS=6,
    localparam integer POS_W=10,
    localparam integer SHOCK_W=7,
    localparam integer EPOCH_W=5,
    localparam integer AC_W=$clog2(ACCOUNTS+1),
    localparam integer INS_W=$clog2(INSTRUMENTS+1),
    localparam integer CASE_W=$clog2(SCENARIOS+1),
    localparam integer CNT_W=$clog2(MAX_ROWS+1),
    localparam integer EXPO_W=POS_W+SHOCK_W+INS_W
);
    reg clk=0;
    always #5 clk=~clk;
    reg rst=1;

    reg cfg_valid=0;
    wire cfg_ready;
    reg [1:0] cfg_op=0;
    reg [CASE_W-1:0] cfg_scenario=0;
    reg [INS_W-1:0] cfg_instrument=0;
    reg signed [SHOCK_W-1:0] cfg_shock=0;
    reg [EXPO_W-1:0] cfg_limit=0;
    reg [EPOCH_W-1:0] cfg_epoch=0;
    wire [EPOCH_W-1:0] active_epoch;
    wire cfg_m_valid;
    reg cfg_m_ready=0;
    wire [2:0] cfg_m_status;
    wire [EPOCH_W-1:0] cfg_m_epoch;

    reg begin_valid=0;
    wire begin_ready;
    reg [15:0] begin_tag=0;
    reg [AC_W-1:0] begin_account=0;
    reg [CNT_W-1:0] begin_rows=0;
    reg [EPOCH_W-1:0] begin_epoch=0;
    reg row_valid=0;
    wire row_ready;
    reg [15:0] row_tag=0;
    reg [INS_W-1:0] row_instrument=0;
    reg signed [POS_W-1:0] row_delta=0;
    reg row_last=0;

    wire m_valid;
    reg m_ready=0;
    wire [15:0] m_tag;
    wire [CASE_W-1:0] m_scenario;
    wire signed [EXPO_W-1:0] m_stress;
    wire [EXPO_W-1:0] m_limit;
    wire m_pass,m_last;
    reg decision_valid=0;
    wire decision_ready;
    reg [15:0] decision_tag=0;
    reg decision_commit=0;
    wire done_valid;
    reg done_ready=0;
    wire [15:0] done_tag;
    wire [3:0] done_status;
    wire [EPOCH_W-1:0] done_epoch;
    wire [SCENARIOS-1:0] done_failed;

    reg [AC_W-1:0] query_account=0;
    reg [INS_W-1:0] query_instrument=0;
    wire query_valid;
    wire signed [POS_W-1:0] query_position;

    risk_scenario_gate #(.ACCOUNTS(ACCOUNTS),.INSTRUMENTS(INSTRUMENTS),
        .SCENARIOS(SCENARIOS),.MAX_ROWS(MAX_ROWS),.POS_W(POS_W),
        .SHOCK_W(SHOCK_W),.EPOCH_W(EPOCH_W)) dut (.*);

    integer cycles=0,events=0,receipts=0,scores=0,queries=0;
    integer descriptor, fields;
    reg [63:0] op,a,b,c,d,e,f,g,h;
    string vectors,wave;

    always @(posedge clk) begin
        cycles <= cycles+1;
        if (cycles==100000)
            $fatal(1,"risk scenario timeout at event %0d",events);
        if (!rst && ((m_valid && done_valid) || (decision_ready && (m_valid || done_valid))))
            $fatal(1,"conflicting proposal phases at cycle %0d",cycles);
    end

    task automatic config_reply(input [2:0] status,input [EPOCH_W-1:0] epoch);
        begin
            repeat (1+(events%3)) begin
                @(posedge clk);
                if ({cfg_m_valid,cfg_m_status,cfg_m_epoch,active_epoch} !== {1'b1,status,epoch,epoch})
                    $fatal(1,"config event %0d: got %0d:%0d/%0d, expected %0d:%0d",
                        events,cfg_m_status,cfg_m_epoch,active_epoch,status,epoch);
            end
            @(negedge clk);
            cfg_m_ready=1;
            @(posedge clk);
            if (!cfg_m_valid)
                $fatal(1,"configuration receipt disappeared");
            @(negedge clk);
            cfg_m_ready=0;
        end
    endtask

    task automatic put_config;
        begin
            cfg_valid=1;
            {cfg_op,cfg_scenario,cfg_instrument,cfg_shock,cfg_limit,cfg_epoch} =
                {a[1:0],b[CASE_W-1:0],c[INS_W-1:0],d[SHOCK_W-1:0],e[EXPO_W-1:0],f[EPOCH_W-1:0]};
            @(posedge clk);
            while (!cfg_ready) @(posedge clk);
            @(negedge clk);
            cfg_valid=0;
            config_reply(g[2:0],h[EPOCH_W-1:0]);
        end
    endtask

    task automatic put_header;
        begin
            begin_valid=1;
            {begin_tag,begin_account,begin_rows,begin_epoch}={a[15:0],b[AC_W-1:0],c[CNT_W-1:0],d[EPOCH_W-1:0]};
            @(posedge clk);
            while (!begin_ready) @(posedge clk);
            @(negedge clk);
            begin_valid=0;
        end
    endtask

    task automatic put_row;
        begin
            row_valid=1;
            {row_tag,row_instrument,row_delta,row_last}={a[15:0],b[INS_W-1:0],c[POS_W-1:0],d[0]};
            @(posedge clk);
            while (!row_ready) @(posedge clk);
            @(negedge clk);
            row_valid=0;
        end
    endtask

    task automatic score_word;
        begin
            @(posedge clk);
            while (!m_valid) @(posedge clk);
            repeat (int'(g)+1) begin
                if ({m_valid,m_tag,m_scenario,m_stress,m_limit,m_pass,m_last} !==
                    {1'b1,a[15:0],b[CASE_W-1:0],c[EXPO_W-1:0],d[EXPO_W-1:0],e[0],f[0]})
                    $fatal(1,"score event %0d tag %0d scenario %0d got %0d/%0d pass=%0d last=%0d expected %0d/%0d pass=%0d last=%0d",
                        events,m_tag,m_scenario,m_stress,m_limit,m_pass,m_last,$signed(c[EXPO_W-1:0]),d,e[0],f[0]);
                @(posedge clk);
            end
            @(negedge clk);
            m_ready=1;
            @(posedge clk);
            if (!m_valid)
                $fatal(1,"score disappeared before handshake");
            @(negedge clk);
            m_ready=0;
            scores=scores+1;
        end
    endtask

    task automatic send_decision;
        begin
            decision_valid=1;
            {decision_tag,decision_commit}={a[15:0],b[0]};
            @(posedge clk);
            while (!decision_ready) @(posedge clk);
            @(negedge clk);
            decision_valid=0;
        end
    endtask

    task automatic expect_done;
        begin
            @(posedge clk);
            while (!done_valid) @(posedge clk);
            repeat (int'(e)+1) begin
                if ({done_valid,done_tag,done_status,done_epoch,done_failed} !==
                    {1'b1,a[15:0],b[3:0],c[EPOCH_W-1:0],d[SCENARIOS-1:0]})
                    $fatal(1,"receipt event %0d got %0d:%0d:%0d:%x expected %0d:%0d:%0d:%x",
                        events,done_tag,done_status,done_epoch,done_failed,a,b,c,d);
                @(posedge clk);
            end
            @(negedge clk);
            done_ready=1;
            @(posedge clk);
            if (!done_valid)
                $fatal(1,"terminal receipt disappeared before handshake");
            @(negedge clk);
            done_ready=0;
            receipts=receipts+1;
        end
    endtask

    task automatic check_position;
        begin
            {query_account,query_instrument}={a[AC_W-1:0],b[INS_W-1:0]};
            #1;
            if ({query_valid,query_position} !== {1'b1,c[POS_W-1:0]})
                $fatal(1,"position event %0d account %0d symbol %0d got %0d expected %0d",
                    events,a,b,query_position,$signed(c[POS_W-1:0]));
            @(negedge clk);
            queries=queries+1;
        end
    endtask

    task automatic race_policy;
        begin
            cfg_valid=1;
            {cfg_op,cfg_scenario,cfg_instrument,cfg_shock,cfg_limit,cfg_epoch} =
                {2'd2,{CASE_W{1'b0}},{INS_W{1'b0}},{SHOCK_W{1'b0}},{EXPO_W{1'b0}},b[EPOCH_W-1:0]};
            decision_valid=1;
            {decision_tag,decision_commit}={a[15:0],1'b1};
            @(posedge clk);
            if (!cfg_ready || !decision_ready)
                $fatal(1,"policy change and decision must share one edge");
            @(negedge clk);
            {cfg_valid,decision_valid}=0;
            config_reply(3'd0,c[EPOCH_W-1:0]);
        end
    endtask

    initial begin
        if (!$value$plusargs("vectors=%s",vectors))
            $fatal(1,"+vectors=PATH is required");
        if ($value$plusargs("wave=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(1,tb_risk_scenario_gate);
        end
        descriptor=$fopen(vectors,"r");
        if (!descriptor)
            $fatal(1,"cannot open vector stream %s",vectors);
        repeat (3) @(negedge clk);
        rst=0;
        while (!$feof(descriptor)) begin
            fields=$fscanf(descriptor,"%h %h %h %h %h %h %h %h %h\n",op,a,b,c,d,e,f,g,h);
            if (fields==9) begin
                events=events+1;
                case (op)
                    0: put_config();
                    1: put_header();
                    2: put_row();
                    3: score_word();
                    4: send_decision();
                    5: expect_done();
                    6: check_position();
                    7: race_policy();
                    8: begin
                        {query_account,query_instrument}={a[AC_W-1:0],b[INS_W-1:0]};
                        #1;
                        if ({query_valid,query_position} !== '0)
                            $fatal(1,"invalid position index produced a value");
                        @(negedge clk);
                    end
                    default: $fatal(1,"unknown vector operation %0d",op);
                endcase
            end else if (!$feof(descriptor))
                $fatal(1,"malformed vector event %0d (%0d columns)",events,fields);
        end
        $fclose(descriptor);
        if (events==0 || scores==0 || queries==0 || receipts==0)
            $fatal(1,"missing checked protocol activity");
        $display("PASS scenario gate %0d/%0d/%0d/%0d: clocks=%0d scores=%0d receipts=%0d positions=%0d",
            ACCOUNTS,INSTRUMENTS,SCENARIOS,MAX_ROWS,cycles,scores,receipts,queries);
        $finish;
    end
endmodule

`default_nettype wire
