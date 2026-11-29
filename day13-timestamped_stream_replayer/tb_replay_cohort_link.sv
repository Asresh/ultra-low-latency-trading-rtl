`timescale 1ns/1ps
`default_nettype none
`include "replay_codes.svh"

module tb_replay_cohort_link;
    localparam integer DATA_W=64,RUN_W=7,TIME_W=16,DELAY_W=4,DEPTH=3;
    logic clk=0,rst=1;
    always #5 clk=!clk;
    logic [1:0] cfg_valid=0;
    logic cfg_last;
    logic [2:0] cfg_op;
    logic [31:0] cfg_tick;
    logic [63:0] cfg_data;
    logic [15:0] release_tick;
    wire [1:0] cfg_ready,rsp_valid;
    wire [3:0] rsp_status [0:1];

    wire [1:0] i_valid,i_ready,i_last;
    logic [1:0] packet_open=0;
    wire [2*RUN_W-1:0] i_run;
    wire [127:0] i_data;
    wire [15:0] i_keep;
    wire [2*DELAY_W-1:0] i_delay;
    logic s_begin_valid=0,done_ready=0;
    wire s_begin_ready,launched,done_valid;
    wire [TIME_W-1:0] wall_tick,launch_tick;
    wire [1:0] m_valid,m_first,m_last;
    logic [1:0] m_ready=0;
    wire [127:0] m_data;
    wire [15:0] m_keep,done_experiment;
    wire [7:0] m_delay;
    wire [3:0] done_beats,done_late;
    wire [2:0] done_status;

    for (genvar lane=0;lane<2;lane=lane+1) begin : g_native
        wire [47:0] native_due;
        banked_stream_replayer #(.DEPTH(DEPTH),.RUN_W(RUN_W)) source (
            .clk,.rst,.cfg_valid(cfg_valid[lane]),.cfg_ready(cfg_ready[lane]),
            .cfg_op,.cfg_bank(1'b0),.cfg_run_id(RUN_W'(0)),.cfg_tick,.cfg_data,
            .cfg_keep(8'hff),.cfg_last,.cfg_tag(16'(lane+1)),.cfg_repeats(16'd1),
            .cfg_gap(32'd0),.cfg_release_tick(64'(0)),.rsp_valid(rsp_valid[lane]),
            .rsp_ready(1'b1),.rsp_status(rsp_status[lane]),.m_valid(i_valid[lane]),.m_ready(i_ready[lane]),
            .m_data(i_data[64*lane+:64]),.m_keep(i_keep[8*lane+:8]),
            .m_last(i_last[lane]),.m_run_id(i_run[RUN_W*lane+:RUN_W]),.m_due(native_due)
        );
        assign i_delay[4*lane+:4]=DELAY_W'(native_due);
        always @(posedge clk)
            if (rst) packet_open[lane]<=0;
            else if (i_valid[lane] && i_ready[lane]) packet_open[lane]<=!i_last[lane];
    end

    replay_packet_cohort #(.LANES(2),.DEPTH(DEPTH),.RUN_W(RUN_W),.TIME_W(TIME_W),.DELAY_W(DELAY_W)) dut (
        .clk,.rst,.s_begin_valid,.s_begin_ready,.s_experiment(16'h9012),.s_members(2'b11),
        .s_runs({7'd1,7'd1}),.s_release(release_tick),.s_prepare_ticks(16'd32),.wall_tick,
        .i_valid,.i_ready,.i_first(~packet_open),.i_last,.i_run,.i_data,.i_keep,.i_delay,
        .m_valid,.m_ready,.m_first,.m_last,.m_data,.m_keep,.m_delay,.launched,.launch_tick,
        .done_valid,.done_ready,.done_experiment,.done_status,.done_beats,.done_late
    );

    task automatic command(
        input integer lane,input logic [2:0] op,input logic [31:0] due,
        input logic [63:0] data,input logic last
    );
        @(negedge clk);
        {cfg_op,cfg_tick,cfg_data,cfg_last}={op,due,data,last};
        cfg_valid[lane]=1;
        do @(posedge clk); while (!cfg_ready[lane]);
        @(negedge clk);
        cfg_valid[lane]=0;
        while (!rsp_valid[lane]) @(negedge clk);
        if (rsp_status[lane]!==`RP_OK) $fatal(1,"native tape program failed");
    endtask

    integer sent0=0,sent1=0;
    always @(posedge clk) begin
        if (m_valid[0] && m_ready[0]) begin
            if (m_data[63:0] !== 64'(16'h2000+sent0) || m_first[0] !== (sent0==0) ||
                m_last[0] !== (sent0==1) || m_delay[3:0] !== 4'(sent0*3))
                $fatal(1,"first native stream corrupted");
            sent0<=sent0+1;
        end
        if (m_valid[1] && m_ready[1]) begin
            if (m_data[127:64] !== 64'(16'h2100+sent1) || m_first[1] !== (sent1==0) ||
                m_last[1] !== (sent1==1) || m_delay[7:4] !== 4'(sent1*2))
                $fatal(1,"second native stream corrupted");
            sent1<=sent1+1;
        end
    end

    initial begin
        repeat (3) @(negedge clk);
        rst=0;
        command(0,`RP_APPEND,0,64'h2000,0);
        command(0,`RP_APPEND,3,64'h2001,1);
        command(1,`RP_APPEND,0,64'h2100,0);
        command(1,`RP_APPEND,2,64'h2101,1);
        command(0,`RP_START,0,0,0);
        repeat(4) @(negedge clk);
        command(1,`RP_START,0,0,0);
        @(negedge clk);
        release_tick=wall_tick+16'd20;
        s_begin_valid=1;
        do @(posedge clk); while (!s_begin_ready);
        @(negedge clk);
        s_begin_valid=0;
        m_ready=2'b10;
        while (!launched) begin
            if (m_valid!=0) $fatal(1,"experiment showed data before common launch");
            @(negedge clk);
        end
        if (m_valid!==2'b11 || m_first!==2'b11 || launch_tick!==release_tick+1'b1 ||
            wall_tick!==launch_tick || m_keep!==16'hffff)
            $fatal(1,"native tapes did not share first eligibility");
        repeat(5) @(negedge clk);
        if (sent0!=0 || sent1!=2 || !m_valid[0]) $fatal(1,"held lane blocked a healthy peer");
        m_ready=2'b11;
        wait(done_valid);
        @(negedge clk);
        if ({done_status,done_experiment,done_beats,done_late} !== {3'd0,16'h9012,4'b1010,4'b0010})
            $fatal(1,"native experiment receipt differs");
        done_ready=1;
        @(negedge clk);
        if (sent0!=2 || sent1!=2) $fatal(1,"native cohort lost a tape beat");
        $display("PASS native independent replay tapes align first beats and preserve later offsets");
        $finish;
    end
    initial begin
        #15000;
        $fatal(1,"native cohort composition timed out");
    end
endmodule

`default_nettype wire
