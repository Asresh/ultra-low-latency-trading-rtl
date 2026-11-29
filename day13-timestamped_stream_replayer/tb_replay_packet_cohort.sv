`timescale 1ns/1ps
`default_nettype none

module tb_replay_packet_cohort #(
    parameter integer LANES=3,DEPTH=5,DATA_W=32
);
    localparam integer TIME_W=10,RUN_W=7,DELAY_W=4,KEEP_W=DATA_W/8;
    localparam integer COUNT_W=$clog2(DEPTH+1);
    localparam integer LANE_W=3+RUN_W+DATA_W+KEEP_W+DELAY_W;
    localparam integer BEGIN_W=17+LANES+LANES*RUN_W+2*TIME_W;
    localparam integer DONE_W=20+2*LANES+2*LANES*COUNT_W;
    logic clk=0,rst=1;
    always #5 clk=!clk;
    logic s_begin_valid=0,done_ready=0;
    logic [15:0] s_experiment;
    logic [LANES-1:0] s_members;
    logic [LANES*RUN_W-1:0] s_runs;
    logic [TIME_W-1:0] s_release,s_prepare_ticks;
    wire s_begin_ready,launched,done_valid;
    wire [TIME_W-1:0] wall_tick,launch_tick;
    logic [LANES-1:0] i_valid,i_first,i_last,m_ready;
    wire [LANES-1:0] i_ready,m_valid,m_first,m_last,done_invalid,done_incomplete;
    logic [LANES*RUN_W-1:0] i_run;
    wire [LANES*RUN_W-1:0] m_run;
    logic [LANES*DATA_W-1:0] i_data;
    wire [LANES*DATA_W-1:0] m_data;
    logic [LANES*KEEP_W-1:0] i_keep;
    wire [LANES*KEEP_W-1:0] m_keep;
    logic [LANES*DELAY_W-1:0] i_delay;
    wire [LANES*DELAY_W-1:0] m_delay;
    wire [15:0] done_experiment;
    wire [2:0] done_status;
    wire [LANES*COUNT_W-1:0] done_beats,done_late;

    replay_packet_cohort #(.LANES(LANES),.DEPTH(DEPTH),.DATA_W(DATA_W),.RUN_W(RUN_W),
        .TIME_W(TIME_W),.DELAY_W(DELAY_W)) dut (.*);

    logic [BEGIN_W-1:0] begin_word;
    logic [LANE_W*LANES-1:0] input_word,expect_output;
    wire [LANE_W*LANES-1:0] output_word;
    logic expect_begin,expect_launch;
    logic [LANES-1:0] expect_input,was_held='0;
    logic [TIME_W-1:0] expect_time,expect_start;
    logic [DONE_W-1:0] expect_done;
    wire [DONE_W-1:0] receipt=done_valid ? {done_valid,done_experiment,done_status,
        done_invalid,done_incomplete,done_beats,done_late} : '0;
    logic [LANE_W*LANES-1:0] held_output;
    string tape,wave;
    integer cycles=0,beat_count=0,done_count=0,launches=0;

    for (genvar lane=0;lane<LANES;lane=lane+1) begin : g_words
        always @*
            {i_valid[lane],i_first[lane],i_last[lane],i_run[lane*RUN_W+:RUN_W],
             i_data[lane*DATA_W+:DATA_W],i_keep[lane*KEEP_W+:KEEP_W],i_delay[lane*DELAY_W+:DELAY_W]}
             = input_word[lane*LANE_W+:LANE_W];
        assign output_word[lane*LANE_W+:LANE_W] = m_valid[lane] ?
            {1'b1,m_first[lane],m_last[lane],m_run[lane*RUN_W+:RUN_W],
             m_data[lane*DATA_W+:DATA_W],m_keep[lane*KEEP_W+:KEEP_W],m_delay[lane*DELAY_W+:DELAY_W]}
             : '0;
    end

    initial begin
        integer file,rc;
        if (!$value$plusargs("tape=%s",tape)) $fatal(1,"no cohort reference tape");
        if ($value$plusargs("wave=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(0,tb_replay_packet_cohort);
        end
        file=$fopen(tape,"r");
        if (!file) $fatal(1,"could not read cohort reference");
        repeat(3) @(negedge clk);
        do begin
            rc=$fscanf(file,"%h %h %h %h %h %h %h %h %h %h %h %h\n",
                rst,m_ready,done_ready,begin_word,input_word,expect_begin,expect_input,
                expect_output,expect_time,expect_launch,expect_start,expect_done);
            if (rc==12) begin
                {s_begin_valid,s_experiment,s_members,s_runs,s_release,s_prepare_ticks}=begin_word;
                #1;
                if ({s_begin_ready,i_ready,output_word,receipt} !==
                    {expect_begin,expect_input,expect_output,expect_done})
                    $fatal(1,"cycle %0d current=%h expected=%h (report %h expected %h)",
                        cycles,output_word,expect_output,receipt,expect_done);
                if (!rst && {wall_tick,launched,launch_tick} !== {expect_time,expect_launch,expect_start})
                    $fatal(1,"common launch boundary changed at cycle %0d",cycles);
                if (!rst)
                    for (integer lane=0;lane<LANES;lane=lane+1)
                        if (was_held[lane] && output_word[lane*LANE_W+:LANE_W] !==
                           held_output[lane*LANE_W+:LANE_W])
                            $fatal(1,"held cohort output changed");
                was_held=m_valid & ~m_ready;
                held_output=output_word;
                cycles=cycles+1;
                beat_count=beat_count+$countones(m_valid & m_ready);
                done_count=done_count+int'(done_valid && done_ready);
                launches=launches+int'(!rst && launched);
                @(negedge clk);
            end
        end while (rc==12);
        if (rc!=-1 || !beat_count || !done_count || !launches) $fatal(1,"cohort trace incomplete");
        $display("PASS cohort %0d/%0d lanes/depth: %0d cycles %0d launches %0d beats %0d receipts",
                 LANES,DEPTH,cycles,launches,beat_count,done_count);
        $finish;
    end

    initial begin
        #2000000;
        $fatal(1,"cohort trace timed out");
    end
endmodule

`default_nettype wire
