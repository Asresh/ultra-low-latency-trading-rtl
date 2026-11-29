`timescale 1ns/1ps
`default_nettype none

module tb_fragment_lane_reassembler #(
    parameter integer LANES=3, FLOWS=2, WINDOW=3, MAX_FRAME=24, IN_BYTES=4, OUT_BYTES=3
);
    localparam integer SEQ_W=5, RUN_W=4, FLOW_W=$clog2(FLOWS+1), ROWS=FLOWS*WINDOW;
    localparam integer ID_W=FLOW_W+RUN_W+SEQ_W, FRAG_W=ID_W+32+9*IN_BYTES;
    localparam integer REPORT_W=1+4+ID_W+16, DROP_W=1+2+ID_W+16, PACKET_W=1+ID_W+16+9*OUT_BYTES+2;
    logic clk=0,rst=1;
    always #2 clk=!clk;

    logic [RUN_W-1:0] run_identity=0;
    logic [LANES-1:0] s_valid='0,report_ready='0;
    wire [LANES-1:0] s_ready,report_valid;
    wire [LANES*FLOW_W-1:0] s_flows,report_flows;
    wire [LANES*RUN_W-1:0] s_runs,report_runs;
    wire [LANES*SEQ_W-1:0] s_sequences,report_sequences;
    wire [LANES*16-1:0] s_totals,s_offsets,report_covered;
    wire [LANES*IN_BYTES-1:0] s_keeps;
    wire [LANES*8*IN_BYTES-1:0] s_data;
    wire [LANES*4-1:0] report_status;
    logic [LANES*FRAG_W-1:0] frag_word='0;
    wire [LANES*REPORT_W-1:0] fragment_verdicts;
    for(genvar lane=0;lane<LANES;lane=lane+1) begin : lanes
        assign {s_flows[lane*FLOW_W+:FLOW_W],s_runs[lane*RUN_W+:RUN_W],
            s_sequences[lane*SEQ_W+:SEQ_W],s_totals[lane*16+:16],s_offsets[lane*16+:16],
            s_keeps[lane*IN_BYTES+:IN_BYTES],s_data[lane*IN_BYTES*8+:IN_BYTES*8]}=frag_word[lane*FRAG_W+:FRAG_W];
        assign fragment_verdicts[lane*REPORT_W+:REPORT_W]=report_valid[lane] ?
            {report_valid[lane],report_status[lane*4+:4],report_flows[lane*FLOW_W+:FLOW_W],
             report_runs[lane*RUN_W+:RUN_W],report_sequences[lane*SEQ_W+:SEQ_W],report_covered[lane*16+:16]} : '0;
    end

    logic drop_valid=0,d_ready=0,m_ready=0;
    wire drop_ready,d_valid,m_valid,m_first,m_last;
    wire [FLOW_W-1:0] drop_flow,d_flow,m_flow;
    wire [RUN_W-1:0] drop_run,d_run,m_run;
    wire [SEQ_W-1:0] drop_sequence,d_sequence,m_sequence;
    wire [15:0] d_discarded,m_length;
    wire [1:0] d_status;
    wire [OUT_BYTES-1:0] m_keep;
    wire [OUT_BYTES*8-1:0] m_data;
    wire [FLOWS*SEQ_W-1:0] expected_sequences;
    wire [FLOWS-1:0] exhausted_flows;
    wire [ROWS-1:0] occupied_contexts,complete_contexts;
    logic [ID_W-1:0] drop_word='0;
    assign {drop_flow,drop_run,drop_sequence}=drop_word;
    wire [DROP_W-1:0] drop_verdict=d_valid ? {d_valid,d_status,d_flow,d_run,d_sequence,d_discarded} : '0;
    wire [PACKET_W-1:0] packet=m_valid ? {m_valid,m_flow,m_run,m_sequence,m_length,m_data,m_keep,m_first,m_last} : '0;
    fragment_lane_reassembler #(
        .LANES(LANES),.FLOWS(FLOWS),.WINDOW(WINDOW),.MAX_FRAME(MAX_FRAME),
        .IN_BYTES(IN_BYTES),.OUT_BYTES(OUT_BYTES),.SEQ_W(SEQ_W),.RUN_W(RUN_W)
    ) dut (.*);

    logic [LANES-1:0] expect_ready,report_held='0;
    logic [LANES*REPORT_W-1:0] expect_fragments,last_reports;
    logic expect_drop_ready;
    logic [DROP_W-1:0] expect_drop,last_drop;
    logic [PACKET_W-1:0] expect_packet,last_packet;
    logic packet_held=0,drop_held=0;
    logic [FLOWS*SEQ_W-1:0] expect_next;
    logic [FLOWS-1:0] expect_exhausted;
    logic [ROWS-1:0] expect_occupied,expect_complete;
    integer packets=0,fragments=0,skips=0,cycles=0,overlaps=0,duplicates=0,past_exhaustion=0;
    string tape,wave;

    initial begin
        integer fd,fields;
        if(!$value$plusargs("tape=%s",tape))
            $fatal(1,"missing fragment tape");
        if($value$plusargs("wave=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(0,tb_fragment_lane_reassembler);
        end
        fd=$fopen(tape,"r");
        if(!fd)
            $fatal(1,"could not open fragment tape");
        repeat(2) @(negedge clk);
        do begin
            fields=$fscanf(fd,"%h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h\n",
                rst,run_identity,s_valid,frag_word,report_ready,drop_valid,drop_word,d_ready,m_ready,
                expect_ready,expect_fragments,expect_drop_ready,expect_drop,expect_packet,
                expect_next,expect_exhausted,expect_occupied,expect_complete);
            if(fields==18) begin
                #1;
                if({s_ready,fragment_verdicts,drop_ready,drop_verdict}!==
                   {expect_ready,expect_fragments,expect_drop_ready,expect_drop})
                    $fatal(1,"cycle %0d fragment/skip mismatch ready %h/%h reports %h/%h skip %h/%h",
                           cycles,s_ready,expect_ready,fragment_verdicts,expect_fragments,drop_verdict,expect_drop);
                if(packet!==expect_packet)
                    $fatal(1,"cycle %0d packet %h does not match %h",cycles,packet,expect_packet);
                if(!rst && {expected_sequences,exhausted_flows,occupied_contexts,complete_contexts}!==
                           {expect_next,expect_exhausted,expect_occupied,expect_complete})
                    $fatal(1,"cycle %0d context mismatch",cycles);
                if(!rst) begin
                    if((packet_held && packet!==last_packet) || (drop_held && drop_verdict!==last_drop))
                        $fatal(1,"cycle %0d output or skip report changed under stall",cycles);
                    for(integer lane=0;lane<LANES;lane=lane+1) begin
                        if(report_held[lane] &&
                           fragment_verdicts[lane*REPORT_W+:REPORT_W]!==last_reports[lane*REPORT_W+:REPORT_W])
                            $fatal(1,"cycle %0d fragment report changed under stall",cycles);
                        if(report_valid[lane] && report_ready[lane]) begin
                            overlaps=overlaps+int'(report_status[lane*4+:4]==8);
                            duplicates=duplicates+int'(report_status[lane*4+:4]==2);
                        end
                    end
                    if(exhausted_flows!=0)
                        past_exhaustion=past_exhaustion+1;
                end
                packet_held=m_valid && !m_ready;
                drop_held=d_valid && !d_ready;
                report_held=report_valid & ~report_ready;
                {last_packet,last_drop,last_reports}={packet,drop_verdict,fragment_verdicts};
                fragments=fragments+$countones(s_ready & s_valid);
                packets=packets+int'(m_valid && m_ready && m_last);
                skips=skips+int'(d_valid && d_ready && d_status==0);
                cycles=cycles+1;
                @(negedge clk);
            end
        end while(fields==18);
        if(fields!=-1 || cycles<115 || packets<3 || skips==0 || overlaps==0 || duplicates==0 ||
           (FLOWS>1 && past_exhaustion==0))
            $fatal(1,"missing fragment coverage (%0d/%0d/%0d/%0d/%0d)",packets,skips,overlaps,duplicates,past_exhaustion);
        $display("PASS fragment assembly %0d lanes/%0d flows/%0d window, %0d cycles, %0d fragments, %0d packets, %0d skips, %0d overlap rejects",
                 LANES,FLOWS,WINDOW,cycles,fragments,packets,skips,overlaps);
        $finish;
    end

    initial begin
        #2000000;
        $fatal(1,"fragment comparison timed out");
    end
endmodule

`default_nettype wire
