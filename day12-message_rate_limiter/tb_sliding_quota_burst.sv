`timescale 1ns/1ps
`default_nettype none

module tb_sliding_quota_burst #(
    parameter integer SESSIONS=3,DEPTH=5
);
    localparam integer COST_W=6,TICK_W=16,EPOCH_W=6,DATA_W=24,HISTORY_LOG=3;
    localparam integer KEY_W=$clog2(SESSIONS+1),COUNT_W=$clog2(DEPTH+1),LEN_W=4;
    logic clk=0,rst=1;
    always #5 clk=!clk;
    logic cfg_valid=0,cfg_private,cfg_enable,cfg_m_ready=1;
    wire cfg_ready,cfg_m_valid;
    logic [KEY_W-1:0] cfg_session;
    logic [LEN_W-1:0] cfg_window;
    logic [COST_W-1:0] cfg_limit;
    logic [EPOCH_W-1:0] cfg_expected_epoch;
    wire [EPOCH_W-1:0] active_epoch,cfg_m_epoch;
    wire [1:0] cfg_m_status;

    logic begin_valid=0,row_valid=0,abort_valid=0,m_ready=0,done_ready=0;
    wire begin_ready,row_ready,abort_ready,m_valid,done_valid,m_last,done_retry_valid;
    logic [15:0] begin_tag,row_tag;
    logic [KEY_W-1:0] begin_session;
    logic [TICK_W-1:0] begin_tick;
    logic [COUNT_W-1:0] begin_count;
    logic [COST_W-1:0] row_cost;
    logic [DATA_W-1:0] row_data;
    logic row_last;
    wire [15:0] m_tag,done_tag;
    wire [COUNT_W-1:0] m_index,done_sent;
    wire [COST_W-1:0] m_cost,done_total_cost;
    wire [DATA_W-1:0] m_data;
    wire [EPOCH_W-1:0] done_epoch;
    wire [3:0] done_status;
    wire [TICK_W-1:0] done_retry_tick;
    sliding_quota_burst #(.SESSIONS(SESSIONS),.DEPTH(DEPTH),.COST_W(COST_W),.TICK_W(TICK_W),
        .HISTORY_LOG(HISTORY_LOG),.EPOCH_W(EPOCH_W),.DATA_W(DATA_W)) dut (.*);

    string tape,vcd;
    integer reports=0,sent=0,holds=0,verdicts[0:12];
    initial begin
        integer fd,rc,op;
        logic [31:0] a,b,c,d,e,f,g,h;
        if (!$value$plusargs("tape=%s",tape)) $fatal(1,"missing burst reference data");
        if ($value$plusargs("wave=%s",vcd)) begin
            $dumpfile(vcd);
            $dumpvars(0,tb_sliding_quota_burst);
        end
        fd=$fopen(tape,"r");
        if (!fd) $fatal(1,"missing burst reference tape");
        for (integer i=0;i<13;i=i+1) verdicts[i]=0;
        repeat(3) @(negedge clk);
        rst=0;
        do begin
            rc=$fscanf(fd,"%h %h %h %h %h %h %h %h %h\n",op,a,b,c,d,e,f,g,h);
            if (rc==9)
                case (op)
                    0: begin
                        {cfg_private,cfg_session,cfg_enable,cfg_window,cfg_limit,cfg_expected_epoch}=
                            {1'(a),KEY_W'(b),1'(c),LEN_W'(d),COST_W'(e),EPOCH_W'(f)};
                        cfg_valid=1;
                        do @(posedge clk); while (!cfg_ready);
                        @(negedge clk);
                        cfg_valid=0;
                        if (!cfg_m_valid || cfg_m_status!=0 || cfg_m_epoch!==EPOCH_W'(f+1))
                            $fatal(1,"burst host policy update failed");
                    end
                    1: begin
                        {begin_tag,begin_session,begin_tick,begin_count}=
                            {16'(a),KEY_W'(b),TICK_W'(c),COUNT_W'(d)};
                        begin_valid=1;
                        do @(posedge clk); while (!begin_ready);
                        @(negedge clk);
                        begin_valid=0;
                    end
                    2: begin
                        {row_tag,row_cost,row_last,row_data}={16'(a),COST_W'(b),1'(c),DATA_W'(d)};
                        row_valid=1;
                        do @(posedge clk); while (!row_ready);
                        @(negedge clk);
                        row_valid=0;
                    end
                    3: begin
                        abort_valid=1;
                        do @(posedge clk); while (!abort_ready);
                        @(negedge clk);
                        abort_valid=0;
                    end
                    4: begin
                        while (!m_valid) begin
                            if (done_valid) $fatal(1,"burst did not deliver a modeled row");
                            @(negedge clk);
                        end
                        repeat (int'(f)+1) begin
                            if (!m_valid || {m_tag,m_index,m_cost,m_last,m_data} !==
                               {16'(a),COUNT_W'(b),COST_W'(c),1'(d),DATA_W'(e)})
                                $fatal(1,"burst row %0d changed under hold",b);
                            @(negedge clk);
                        end
                        holds=holds+int'(f);
                        m_ready=1;
                        @(negedge clk);
                        m_ready=0;
                        sent=sent+1;
                    end
                    5: begin
                        while (!done_valid) begin
                            if (m_valid) $fatal(1,"burst forwarded a rejected or extra row");
                            @(negedge clk);
                        end
                        repeat (int'(h)+1) begin
                            if (!done_valid || {done_tag,done_status,done_sent,done_epoch,
                                done_retry_valid,done_retry_tick,done_total_cost} !==
                                {16'(a),4'(b),COUNT_W'(c),EPOCH_W'(d),1'(e),TICK_W'(f),COST_W'(g)})
                                $fatal(1,"burst receipt mismatch tag=%0d status=%0d expected=%0d",
                                       a,done_status,b);
                            @(negedge clk);
                        end
                        done_ready=1;
                        @(negedge clk);
                        done_ready=0;
                        reports=reports+1;
                        verdicts[b]=verdicts[b]+1;
                    end
                    6: while (!m_valid) @(negedge clk);
                    default: $fatal(1,"unknown burst command");
                endcase
        end while (rc==9);
        if (rc!=-1 || !holds || !sent || !verdicts[0] || !verdicts[1] || !verdicts[6] ||
            !verdicts[8] || !verdicts[9] || !verdicts[10] || !verdicts[11] || !verdicts[12])
            $fatal(1,"burst coverage incomplete");
        $display("PASS quota burst depth=%0d groups=%0d payloads=%0d held=%0d",DEPTH,reports,sent,holds);
        $finish;
    end

    initial begin
        #5000000;
        $fatal(1,"native quota burst test timed out");
    end
endmodule

`default_nettype wire
