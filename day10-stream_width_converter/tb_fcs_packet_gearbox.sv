`timescale 1ns/1ps
`default_nettype none

module tb_fcs_packet_gearbox #(
    parameter integer IN_BYTES=8, OUT_BYTES=5, MAX_FRAME=64, MAX_PREFIX=8
);
    localparam integer PREFIX_W=$clog2(MAX_PREFIX+1);
    localparam integer OUTPUT_W=9*OUT_BYTES+18;
    localparam integer REPORT_W=51;

    logic clk=0,rst=1;
    always #5 clk=!clk;
    logic edit_valid=0,edit_crc=0,edit_crc32c=0;
    wire edit_ready;
    logic [15:0] edit_tag=0,edit_length=0,edit_trim_head=0,edit_trim_tail=0,edit_patch_offset=0;
    logic [PREFIX_W-1:0] edit_prefix_length=0;
    logic [8*MAX_PREFIX-1:0] edit_prefix='0;
    logic [3:0] edit_patch_keep=0;
    logic [31:0] edit_patch_bytes=0;
    logic s_valid=0,s_first=0,s_last=0;
    wire s_ready;
    logic [8*IN_BYTES-1:0] s_data='0;
    logic [IN_BYTES-1:0] s_keep='0;
    logic m_ready=0,report_ready=0;
    wire m_valid,m_first,m_last,report_valid;
    wire [8*OUT_BYTES-1:0] m_data;
    wire [OUT_BYTES-1:0] m_keep;
    wire [15:0] m_tag,report_tag,report_input_bytes,report_output_bytes;
    wire [2:0] report_status;

    fcs_packet_gearbox #(
        .IN_BYTES(IN_BYTES),.OUT_BYTES(OUT_BYTES),.MAX_FRAME(MAX_FRAME),.MAX_PREFIX(MAX_PREFIX)
    ) dut (.*);

    wire [OUTPUT_W-1:0] output_word={m_data,m_keep,m_first,m_last,m_tag};
    wire [REPORT_W-1:0] report_word={report_tag,report_input_bytes,report_output_bytes,report_status};
    logic running=0,output_held=0,report_held=0;
    logic [OUTPUT_W-1:0] held_output;
    logic [REPORT_W-1:0] held_report;
    integer cycle=0,out_rows=0,report_rows=0,output_frames=0,accepted_frames=0;
    integer output_stalls=0,report_stalls=0,edit_stalls=0,preapproval_stalls=0,overlap_stalls=0;
    integer statuses [0:6];
    integer expected_output_fd,expected_report_fd;
    string folder,wave;

    // Independent sink stalls exercise the completion fence and the
    // distinction between a later bank's verdict and an older output.
    always @(negedge clk) begin
        m_ready <= running && !rst && cycle>=37 && cycle%31<23 && cycle%4!=0;
        report_ready <= running && !rst && cycle>=15 && cycle%29<24 && cycle%5!=1;
    end

    always @(posedge clk) begin : monitor
        logic [8*OUT_BYTES-1:0] expected_data;
        logic [OUT_BYTES-1:0] expected_keep;
        logic expected_first,expected_last;
        logic [15:0] expected_tag,expected_wire,expected_edited;
        logic [2:0] expected_status;
        if(running && !rst) begin
            cycle<=cycle+1;
            if(output_held && (!m_valid || output_word!==held_output))
                $fatal(1,"FCS output changed while stalled");
            if(report_held && (!report_valid || report_word!==held_report))
                $fatal(1,"FCS verdict changed while stalled");
            if(m_valid && output_frames>=accepted_frames)
                $fatal(1,"unapproved frame presented tag %h at cycle %0d",m_tag,cycle);
            output_held<=m_valid && !m_ready;
            report_held<=report_valid && !report_ready;
            held_output<=output_word;
            held_report<=report_word;
            output_stalls<=output_stalls+(m_valid && !m_ready);
            report_stalls<=report_stalls+(report_valid && !report_ready);
            edit_stalls<=edit_stalls+(edit_valid && !edit_ready);
            preapproval_stalls<=preapproval_stalls+
                (report_valid && !report_ready && report_status==0 && output_frames==accepted_frames);
            overlap_stalls<=overlap_stalls+
                (report_valid && !report_ready && report_status==0 && m_valid);
            if(m_valid && m_ready) begin
                if($fscanf(expected_output_fd,"%h %h %h %h %h\n",
                    expected_data,expected_keep,expected_first,expected_last,expected_tag)!=5)
                    $fatal(1,"unexpected FCS egress beat");
                if(output_word!=={expected_data,expected_keep,expected_first,expected_last,expected_tag})
                    $fatal(1,"FCS output mismatch beat %0d: tag=%h data=%h, expected tag=%h data=%h",
                           out_rows,m_tag,m_data,expected_tag,expected_data);
                out_rows<=out_rows+1;
                output_frames<=output_frames+m_last;
            end
            if(report_valid && report_ready) begin
                if($fscanf(expected_report_fd,"%h %h %h %h\n",
                    expected_tag,expected_wire,expected_edited,expected_status)!=4 ||
                    report_word!=={expected_tag,expected_wire,expected_edited,expected_status})
                    $fatal(1,"verdict mismatch row %0d: tag=%h status=%0d, expected tag=%h status=%0d",
                           report_rows,report_tag,report_status,expected_tag,expected_status);
                report_rows<=report_rows+1;
                statuses[expected_status]<=statuses[expected_status]+1;
                accepted_frames<=accepted_frames+(expected_status==0);
            end
        end
    end

    task automatic send_descriptor;
        edit_valid=1;
        @(posedge clk);
        while(!edit_ready) @(posedge clk);
        @(negedge clk);
        edit_valid=0;
    endtask

    task automatic send_beat;
        s_valid=1;
        @(posedge clk);
        while(!s_ready) @(posedge clk);
        @(negedge clk);
        s_valid=0;
    endtask

    task automatic warmup_reset;
        // "123456789" with its canonical IEEE trailer, lane 0 first.
        localparam logic [103:0] KNOWN_IEEE_WIRE=104'hcbf43926393837363534333231;
        edit_length=13;
        edit_tag=16'h12;
        send_descriptor();
        for(integer at=0;at<13;at=at+IN_BYTES) begin
            s_data='0;
            s_keep='0;
            for(integer lane=0;lane<IN_BYTES;lane=lane+1)
                if(at+lane<13) begin
                    s_data[8*lane+:8]=KNOWN_IEEE_WIRE[8*(at+lane)+:8];
                    s_keep[lane]=1;
                end
            s_first=at==0;
            s_last=at+IN_BYTES>=13;
            send_beat();
        end
        if(!report_valid || report_status!=0 || m_valid)
            $fatal(1,"canonical IEEE frame did not wait for its verdict");
        rst=1;
        @(negedge clk);
        if(report_valid || m_valid)
            $fatal(1,"reset leaked a preapproval bank");
        rst=0;
        @(negedge clk);
        if(report_valid || m_valid || !edit_ready)
            $fatal(1,"reset did not restore FCS intake");
    endtask

    initial begin : run
        integer commands,totals,fields,beats,end_output,end_reports;
        if(!$value$plusargs("vectors=%s",folder))
            $fatal(1,"missing FCS vectors");
        if($value$plusargs("wave=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(0,tb_fcs_packet_gearbox);
        end
        commands=$fopen({folder,"/commands.txt"},"r");
        expected_output_fd=$fopen({folder,"/packets.txt"},"r");
        expected_report_fd=$fopen({folder,"/reports.txt"},"r");
        totals=$fopen({folder,"/totals.txt"},"r");
        if(!commands || !expected_output_fd || !expected_report_fd || !totals ||
           $fscanf(totals,"%h %h\n",end_output,end_reports)!=2)
            $fatal(1,"could not open FCS scoreboards");
        for(integer code=0;code<7;code=code+1)
            statuses[code]=0;
        repeat(3) @(negedge clk);
        rst=0;
        warmup_reset();
        running=1;
        do begin
            fields=$fscanf(commands,"%h %h %h %h %h %h %h %h %h %h %h %h\n",
                edit_tag,edit_length,edit_trim_head,edit_trim_tail,edit_prefix_length,edit_prefix,
                edit_patch_offset,edit_patch_keep,edit_patch_bytes,edit_crc,edit_crc32c,beats);
            if(fields==12) begin
                send_descriptor();
                for(integer beat=0;beat<beats;beat=beat+1) begin
                    if($fscanf(commands,"%h %h %h %h\n",s_data,s_keep,s_first,s_last)!=4)
                        $fatal(1,"invalid FCS input vector");
                    if(cycle>=50 && cycle%9==2)
                        @(negedge clk);
                    send_beat();
                end
            end
        end while(fields==12);
        if(fields!=-1)
            $fatal(1,"invalid FCS descriptor vector");
        wait(out_rows==end_output && report_rows==end_reports);
        repeat(15) @(negedge clk);
        if(m_valid || report_valid || output_frames!=accepted_frames ||
           !output_stalls || !report_stalls || !edit_stalls || !preapproval_stalls || !overlap_stalls)
            $fatal(1,"missing FCS drain/hold coverage (%0d/%0d/%0d/%0d/%0d)",
                   output_stalls,report_stalls,edit_stalls,preapproval_stalls,overlap_stalls);
        for(integer code=0;code<7;code=code+1)
            if(!statuses[code])
                $fatal(1,"missing FCS status coverage %0d",code);
        $display("PASS in-band FCS %0d:%0d cap=%0d verdicts=%0d frames=%0d beats=%0d FCS rejections=%0d",
                 IN_BYTES,OUT_BYTES,MAX_FRAME,report_rows,output_frames,out_rows,statuses[6]);
        $finish;
    end

    initial begin
        #3000000;
        $fatal(1,"FCS fixture timed out");
    end
endmodule

`default_nettype wire
