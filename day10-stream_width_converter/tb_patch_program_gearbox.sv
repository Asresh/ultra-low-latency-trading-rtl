`timescale 1ns/1ps
`default_nettype none

module tb_patch_program_gearbox #(
    parameter integer IN_BYTES=8, OUT_BYTES=5, MAX_FRAME=64, MAX_PREFIX=6, PATCH_OPS=3,
    parameter bit INPUT_FCS=0
);
    localparam integer PREFIX_W=$clog2(MAX_PREFIX+1);
    localparam integer DATA_W=9*OUT_BYTES+18, REPORT_W=51;
    logic clk=0,rst=1;
    always #5 clk=!clk;

    logic edit_valid=0,edit_crc=0,edit_crc32c=0;
    wire edit_ready;
    logic [15:0] edit_tag,edit_length,edit_trim_head,edit_trim_tail;
    logic [PREFIX_W-1:0] edit_prefix_length;
    logic [8*MAX_PREFIX-1:0] edit_prefix;
    logic [16*PATCH_OPS-1:0] edit_patch_offsets;
    logic [4*PATCH_OPS-1:0] edit_write_mask,edit_expect_mask;
    logic [32*PATCH_OPS-1:0] edit_replacements,edit_expect_bytes;
    logic s_valid=0,s_first,s_last;
    wire s_ready;
    logic [8*IN_BYTES-1:0] s_data;
    logic [IN_BYTES-1:0] s_keep;
    logic m_ready=0,report_ready=0;
    wire m_valid,m_first,m_last,report_valid;
    wire [8*OUT_BYTES-1:0] m_data;
    wire [OUT_BYTES-1:0] m_keep;
    wire [15:0] m_tag,report_tag,report_input_bytes,report_output_bytes;
    wire [2:0] report_status;
    patch_program_gearbox #(
        .IN_BYTES(IN_BYTES),.OUT_BYTES(OUT_BYTES),.MAX_FRAME(MAX_FRAME),.MAX_PREFIX(MAX_PREFIX),
        .PATCH_OPS(PATCH_OPS),.INPUT_FCS(INPUT_FCS)
    ) dut (.*);

    wire [DATA_W-1:0] converted={m_data,m_keep,m_first,m_last,m_tag};
    wire [REPORT_W-1:0] report={report_tag,report_input_bytes,report_output_bytes,report_status};
    logic data_held=0,report_held=0;
    logic [DATA_W-1:0] previous_data;
    logic [REPORT_W-1:0] previous_report;
    integer index_cycle=0,actual_beats=0,actual_reports=0,output_frames=0,allowed_frames=0;
    integer preapproval_holds=0,output_holds=0,report_holds=0,failure_while_good_held=0;
    integer outcomes [0:7];
    integer data_file,report_file;
    string folder,wave;

    always @(negedge clk) begin
        m_ready <= !rst && index_cycle>=34 && index_cycle%29<23 && index_cycle%4!=0;
        report_ready <= !rst && index_cycle>=12 && index_cycle%31<25 && index_cycle%5!=1;
    end

    always @(posedge clk) begin : check_program
        logic [8*OUT_BYTES-1:0] expect_data;
        logic [OUT_BYTES-1:0] expect_keep;
        logic expect_first,expect_last;
        logic [15:0] expect_tag,expect_wire,expect_output;
        logic [2:0] expect_status;
        if(!rst) begin
            index_cycle<=index_cycle+1;
            if(data_held && (!m_valid || converted!==previous_data))
                $fatal(1,"program output changed despite backpressure");
            if(report_held && (!report_valid || report!==previous_report))
                $fatal(1,"program verdict changed despite backpressure");
            if(m_valid && output_frames>=allowed_frames)
                $fatal(1,"unchecked patch program appeared at output");
            data_held<=m_valid && !m_ready;
            report_held<=report_valid && !report_ready;
            previous_data<=converted;
            previous_report<=report;
            output_holds<=output_holds+(m_valid && !m_ready);
            report_holds<=report_holds+(report_valid && !report_ready);
            preapproval_holds<=preapproval_holds+(report_valid && !report_ready && report_status==0 &&
                                                  output_frames==allowed_frames);
            failure_while_good_held<=failure_while_good_held+(report_valid && report_status==7 && m_valid && !m_ready);
            if(m_valid && m_ready) begin
                if($fscanf(data_file,"%h %h %h %h %h\n",expect_data,expect_keep,expect_first,expect_last,expect_tag)!=5)
                    $fatal(1,"unexpected programmed output beat");
                if(converted!=={expect_data,expect_keep,expect_first,expect_last,expect_tag})
                    $fatal(1,"program byte-exact mismatch at beat %0d",actual_beats);
                actual_beats<=actual_beats+1;
                output_frames<=output_frames+m_last;
            end
            if(report_valid && report_ready) begin
                if($fscanf(report_file,"%h %h %h %h\n",expect_tag,expect_wire,expect_output,expect_status)!=4)
                    $fatal(1,"unexpected program report");
                if(report!=={expect_tag,expect_wire,expect_output,expect_status})
                    $fatal(1,"program verdict mismatch tag=%h got %0d expected %0d",
                           report_tag,report_status,expect_status);
                actual_reports<=actual_reports+1;
                allowed_frames<=allowed_frames+(expect_status==0);
                outcomes[expect_status]<=outcomes[expect_status]+1;
            end
        end
    end

    initial begin : run
        integer commands,totals,fields,beats,end_reports,end_beats;
        if(!$value$plusargs("vectors=%s",folder))
            $fatal(1,"missing patch program vectors");
        if($value$plusargs("wave=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(0,tb_patch_program_gearbox);
        end
        commands=$fopen({folder,"/commands.txt"},"r");
        data_file=$fopen({folder,"/packets.txt"},"r");
        report_file=$fopen({folder,"/reports.txt"},"r");
        totals=$fopen({folder,"/totals.txt"},"r");
        if(!commands || !data_file || !report_file || !totals || $fscanf(totals,"%h %h\n",end_reports,end_beats)!=2)
            $fatal(1,"unable to open patch program scoreboard");
        for(integer code=0;code<8;code=code+1)
            outcomes[code]=0;
        repeat(3) @(negedge clk);
        rst=0;
        do begin
            fields=$fscanf(commands,"%h %h %h %h %h %h %h %h %h %h %h %h %h %h\n",
                edit_tag,edit_length,edit_trim_head,edit_trim_tail,edit_prefix_length,edit_prefix,
                edit_patch_offsets,edit_write_mask,edit_expect_mask,edit_replacements,edit_expect_bytes,
                edit_crc,edit_crc32c,beats);
            if(fields==14) begin
                edit_valid=1;
                do @(posedge clk); while(!edit_ready);
                @(negedge clk);
                edit_valid=0;
                for(integer beat=0;beat<beats;beat=beat+1) begin
                    if($fscanf(commands,"%h %h %h %h\n",s_data,s_keep,s_first,s_last)!=4)
                        $fatal(1,"invalid input row");
                    if(index_cycle>50 && index_cycle%7==1)
                        @(negedge clk);
                    s_valid=1;
                    do @(posedge clk); while(!s_ready);
                    @(negedge clk);
                    s_valid=0;
                end
            end
        end while(fields==14);
        if(fields!=-1)
            $fatal(1,"invalid program descriptor");
        wait(actual_reports==end_reports && actual_beats==end_beats);
        repeat(15) @(negedge clk);
        if(m_valid || report_valid || output_frames!=allowed_frames || !output_holds ||
           !report_holds || !preapproval_holds || !failure_while_good_held)
            $fatal(1,"patch program did not reach independent failure/hold coverage");
        for(integer code=0;code<8;code=code+1)
            if((INPUT_FCS || code!=6) && !outcomes[code])
                $fatal(1,"missing program status %0d",code);
        $display("PASS checked patch %0d:%0d with %0d operations FCS=%0d: %0d reports, %0d packets, %0d predicate failures",
                 IN_BYTES,OUT_BYTES,PATCH_OPS,INPUT_FCS,actual_reports,output_frames,outcomes[7]);
        $finish;
    end

    initial begin #2500000; $fatal(1,"patch program fixture timed out"); end
endmodule

`default_nettype wire
