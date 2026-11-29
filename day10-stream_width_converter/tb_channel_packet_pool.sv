`timescale 1ns/1ps
`default_nettype none

module tb_channel_packet_pool #(
    parameter integer FLOWS=3,SLOTS=5,IN_BYTES=3,OUT_BYTES=4,MAX_FRAME=24,
    localparam integer FLOW_W=$clog2(FLOWS+1),QUOTA_W=$clog2(SLOTS+1),
    localparam integer IN_W=9*IN_BYTES+18,
    localparam integer OUT_W=9*OUT_BYTES+18+FLOW_W,
    localparam integer CFG_W=FLOW_W+2*QUOTA_W
);
    logic clk=0,rst=1;
    always #2 clk=!clk;
    logic [FLOWS-1:0] s_valid=0,abort_valid=0,report_ready=0;
    logic [FLOWS*IN_W-1:0] input_bits=0;
    wire [FLOWS-1:0] s_ready,abort_ready,report_valid,s_first,s_last;
    wire [FLOWS*8*IN_BYTES-1:0] s_data;
    wire [FLOWS*IN_BYTES-1:0] s_keep;
    wire [FLOWS*16-1:0] s_tag,report_tag,report_bytes;
    wire [FLOWS*3-1:0] report_status;
    wire [FLOWS*QUOTA_W-1:0] flow_occupied;
    wire [QUOTA_W-1:0] free_slots;

    logic m_ready=0,cfg_valid=0,cfg_result_ready=0;
    logic [CFG_W-1:0] config_bits=0;
    wire m_valid,m_first,m_last,cfg_ready,cfg_result_valid;
    wire [FLOW_W-1:0] m_flow,cfg_flow,cfg_result_flow;
    wire [15:0] m_tag;
    wire [OUT_BYTES*8-1:0] m_data;
    wire [OUT_BYTES-1:0] m_keep;
    wire [QUOTA_W-1:0] cfg_guarantee,cfg_limit,cfg_result_guarantee,cfg_result_limit;
    wire [2:0] cfg_status;
    wire [OUT_W-1:0] payload={m_data,m_keep,m_first,m_last,m_flow,m_tag};
    wire [CFG_W+2:0] config_reply={cfg_status,cfg_result_flow,cfg_result_guarantee,cfg_result_limit};
    wire [FLOWS*35-1:0] reports;
    logic [FLOWS-1:0] input_fire=0,released=0;
    wire transfer_out=m_valid && m_ready;
    always @(posedge clk) begin
        input_fire<=rst ? '0 : s_valid & s_ready;
        released<=rst ? '0 : dut.releases;
    end

    assign {cfg_flow,cfg_guarantee,cfg_limit}=config_bits;
    for(genvar flow=0;flow<FLOWS;flow=flow+1) begin : lanes
        assign {s_data[flow*8*IN_BYTES+:8*IN_BYTES],s_keep[flow*IN_BYTES+:IN_BYTES],
                s_first[flow],s_last[flow],s_tag[flow*16+:16]}=input_bits[flow*IN_W+:IN_W];
        assign reports[flow*35+:35]={report_tag[16*flow+:16],report_bytes[16*flow+:16],report_status[3*flow+:3]};
    end
    channel_packet_pool #(.FLOWS(FLOWS),.SLOTS(SLOTS),.IN_BYTES(IN_BYTES),.OUT_BYTES(OUT_BYTES),.MAX_FRAME(MAX_FRAME))
        dut (.*);

    initial begin
        string vectors,wave;
        integer fd,fields,cycles,frames,beats,verdicts;
        logic [FLOWS-1:0] want_s,want_abort,want_report,held_reports,held_source;
        logic [FLOWS*35-1:0] want_receipts,last_report;
        logic [FLOWS*IN_W-1:0] last_input;
        logic [FLOWS*QUOTA_W-1:0] want_owned;
        logic [QUOTA_W-1:0] want_free;
        logic want_m,want_cfg_ready,want_cfg_valid,held_output,held_cfg;
        logic [OUT_W-1:0] want_payload,last_output;
        logic [CFG_W+2:0] want_cfg,last_cfg;
        logic saw_saturation;
        if(!$value$plusargs("vectors=%s",vectors))
            $fatal(1,"missing frame pool vectors");
        if($value$plusargs("wave=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(0,tb_channel_packet_pool);
        end
        fd=$fopen(vectors,"r");
        if(!fd) $fatal(1,"could not open frame pool vectors");
        {cycles,frames,beats,verdicts,held_reports,held_source,held_output,held_cfg,saw_saturation}='0;
        @(negedge clk);
        fields=$fscanf(fd,"%h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h",
                       rst,s_valid,input_bits,abort_valid,m_ready,report_ready,cfg_valid,config_bits,cfg_result_ready,
                       want_s,want_abort,want_m,want_payload,want_report,want_receipts,
                       want_cfg_ready,want_cfg_valid,want_cfg,want_owned,want_free);
        while(fields==20) begin
            @(posedge clk);
            if({s_ready,abort_ready,m_valid,report_valid,cfg_ready,cfg_result_valid} !==
               {want_s,want_abort,want_m,want_report,want_cfg_ready,want_cfg_valid} ||
               (!rst && {flow_occupied,free_slots} !== {want_owned,want_free}) ||
               (m_valid && payload!==want_payload) || (cfg_result_valid && config_reply!==want_cfg))
                $fatal(1,"frame pool mismatch cycle=%0d rdy=%b/%b out=%h/%h cfg=%h/%h owned=%h/%h free=%0d/%0d",
                       cycles,s_ready,want_s,payload,want_payload,config_reply,want_cfg,flow_occupied,want_owned,
                       free_slots,want_free);
            if(!rst && held_output && (!m_valid || payload!==last_output))
                $fatal(1,"held frame output changed");
            if(!rst && held_cfg && (!cfg_result_valid || config_reply!==last_cfg))
                $fatal(1,"held config response changed");
            for(integer flow=0;flow<FLOWS;flow=flow+1) begin
                if(report_valid[flow] && reports[35*flow+:35]!==want_receipts[35*flow+:35])
                    $fatal(1,"wrong frame verdict for flow %0d cycle %0d",flow,cycles);
                if(!rst && held_reports[flow] &&
                   (!report_valid[flow] || reports[35*flow+:35]!==last_report[35*flow+:35]))
                    $fatal(1,"held frame verdict changed");
                if(!rst && held_source[flow] &&
                   (!s_valid[flow] || input_bits[IN_W*flow+:IN_W]!==last_input[IN_W*flow+:IN_W]))
                    $fatal(1,"vector source changed an unaccepted beat");
                verdicts+=int'(report_valid[flow] && report_ready[flow]);
                if(report_valid[flow] && report_bytes[flow*16+:16]==16'hffff)
                    saw_saturation=1;
            end
            held_reports=report_valid & ~report_ready;
            held_source=rst ? '0 : s_valid & ~s_ready & ~(abort_valid & abort_ready);
            held_output=m_valid && !m_ready;
            held_cfg=cfg_result_valid && !cfg_result_ready;
            {last_input,last_output,last_report,last_cfg}={input_bits,payload,reports,config_reply};
            cycles++;
            beats+=int'(transfer_out);
            frames+=int'(transfer_out && m_last);
            @(negedge clk);
            fields=$fscanf(fd,"%h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h",
                           rst,s_valid,input_bits,abort_valid,m_ready,report_ready,cfg_valid,config_bits,cfg_result_ready,
                           want_s,want_abort,want_m,want_payload,want_report,want_receipts,
                           want_cfg_ready,want_cfg_valid,want_cfg,want_owned,want_free);
        end
        if(fields>0 || !$feof(fd) || !frames || !verdicts ||
           ($test$plusargs("saturation") && !saw_saturation))
            $fatal(1,"incomplete frame-pool tape");
        $display("PASS channel pool flows=%0d, slots=%0d, %0d samples, %0d frames, %0d output beats, %0d verdicts",
                 FLOWS,SLOTS,cycles,frames,beats,verdicts);
        $fclose(fd);
        $finish;
    end
endmodule

`default_nettype wire
