`timescale 1ns/1ps
`default_nettype none

module tb_ouch_transport_fence #(
    parameter integer GENERATION_W=3, OFFSET_W=8
);
    localparam integer CTL_W=8+GENERATION_W, CLOSE_W=5+GENERATION_W;
    localparam integer META_W=GENERATION_W+OFFSET_W, REPORT_W=9+META_W;
    localparam integer TX_W=74+META_W;
    logic clk=0,rst=1;
    always #2 clk=!clk;
    logic c_valid=0,ctl_ready=0,close_ready=0;
    wire c_ready,ctl_valid,close_valid;
    wire [1:0] c_op,ctl_op,ctl_state,transport_state;
    wire [2:0] ctl_status;
    wire [GENERATION_W-1:0] c_generation,ctl_generation,close_generation,generation;
    wire [3:0] close_reason;
    logic [GENERATION_W+1:0] control_word='0;
    assign {c_op,c_generation}=control_word;
    wire [CTL_W-1:0] ctl_word=ctl_valid ? {ctl_valid,ctl_op,ctl_status,ctl_state,ctl_generation} : '0;
    wire [CLOSE_W-1:0] close_word=close_valid ? {close_valid,close_generation,close_reason} : '0;

    logic link_rx_valid=0,report_ready=0;
    wire link_rx_ready,report_valid;
    wire [GENERATION_W-1:0] link_rx_generation,report_generation;
    wire [OFFSET_W-1:0] link_rx_offset,report_offset,rx_next,tx_next;
    wire [63:0] link_rx_data,core_rx_data,core_tx_data,link_tx_data;
    wire [7:0] link_rx_keep,core_rx_keep,core_tx_keep,link_tx_keep;
    wire [3:0] report_status,report_bytes;
    logic [META_W+71:0] input_word='0;
    assign {link_rx_generation,link_rx_offset,link_rx_data,link_rx_keep}=input_word;
    wire [REPORT_W-1:0] report_word=report_valid ?
        {report_valid,report_status,report_bytes,report_generation,report_offset} : '0;

    logic core_close=0,core_rx_ready=0,core_tx_valid=0,link_tx_ready=0;
    wire core_up,core_rx_valid,core_tx_ready,link_tx_valid,link_tx_last,core_tx_last;
    wire [GENERATION_W-1:0] link_tx_generation;
    wire [OFFSET_W-1:0] link_tx_offset;
    logic [72:0] native_word='0;
    assign {core_tx_data,core_tx_keep,core_tx_last}=native_word;
    wire [72:0] receive_word=core_rx_valid ? {core_rx_valid,core_rx_data,core_rx_keep} : '0;
    wire [TX_W-1:0] tx_word=link_tx_valid ?
        {link_tx_valid,link_tx_generation,link_tx_offset,link_tx_data,link_tx_keep,link_tx_last} : '0;

    ouch_transport_fence #(.GENERATION_W(GENERATION_W),.OFFSET_W(OFFSET_W)) dut (.*);

    logic expect_command,expect_rx,expect_up,expect_core_ready;
    logic [CTL_W-1:0] expect_ctl,last_ctl;
    logic [CLOSE_W-1:0] expect_close,last_close;
    logic [REPORT_W-1:0] expect_report,last_report;
    logic [72:0] expect_receive,last_receive;
    logic [TX_W-1:0] expect_tx,last_tx;
    logic [1:0] expect_state;
    logic [GENERATION_W-1:0] expect_generation;
    logic [OFFSET_W-1:0] expect_rx_next,expect_tx_next;
    logic [3:0] expect_reason;
    logic ctl_held=0,close_held=0,report_held=0,tx_held=0,rx_held=0;
    integer cycles=0,closes=0,stales=0,duplicates=0,shutdown_holds=0;
    string tape,wave;

    initial begin
        integer fd,fields;
        if(!$value$plusargs("tape=%s",tape))
            $fatal(1,"need generation fence comparison tape");
        if($value$plusargs("wave=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(0,tb_ouch_transport_fence);
        end
        fd=$fopen(tape,"r");
        if(!fd) $fatal(1,"cannot read comparison tape");
        repeat(2) @(negedge clk);
        do begin
            fields=$fscanf(fd,"%h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h\n",
                rst,c_valid,control_word,ctl_ready,close_ready,link_rx_valid,input_word,report_ready,core_close,
                core_rx_ready,core_tx_valid,native_word,link_tx_ready,
                expect_command,expect_ctl,expect_close,expect_rx,expect_report,expect_up,expect_receive,
                expect_core_ready,expect_tx,expect_state,expect_generation,expect_rx_next,expect_tx_next,expect_reason);
            if(fields==27) begin
                #1;
                if({c_ready,ctl_word,close_word,link_rx_ready,report_word,core_up,receive_word,core_tx_ready,tx_word}!==
                   {expect_command,expect_ctl,expect_close,expect_rx,expect_report,expect_up,expect_receive,expect_core_ready,expect_tx})
                    $fatal(1,"cycle %0d adapter pins differ: ctl %h/%h close %h/%h rx report %h/%h tx %h/%h",
                           cycles,ctl_word,expect_ctl,close_word,expect_close,report_word,expect_report,tx_word,expect_tx);
                if(!rst && {transport_state,generation,rx_next,tx_next,close_reason}!==
                           {expect_state,expect_generation,expect_rx_next,expect_tx_next,expect_reason})
                    $fatal(1,"cycle %0d transport mode or cursor mismatch",cycles);
                if(!rst && ((ctl_held && last_ctl!==ctl_word) || (close_held && last_close!==close_word) ||
                   (report_held && last_report!==report_word) || (tx_held && last_tx!==tx_word) ||
                   (rx_held && core_up && last_receive!==receive_word)))
                    $fatal(1,"cycle %0d stalled witness changed",cycles);
                ctl_held=ctl_valid && !ctl_ready;
                close_held=close_valid && !close_ready;
                report_held=report_valid && !report_ready;
                tx_held=link_tx_valid && !link_tx_ready;
                rx_held=core_rx_valid && !core_rx_ready;
                {last_ctl,last_close,last_report,last_tx,last_receive}={ctl_word,close_word,report_word,tx_word,receive_word};
                closes=closes+int'(close_valid && close_ready);
                stales=stales+int'(report_valid && report_ready && report_status==1);
                duplicates=duplicates+int'(report_valid && report_ready && report_status==8);
                shutdown_holds=shutdown_holds+int'(tx_held && !core_up);
                cycles=cycles+1;
                @(negedge clk);
            end
        end while(fields==27);
        if(fields!=-1 || cycles<50 || !closes || !stales || !duplicates || !shutdown_holds)
            $fatal(1,"missing directed coverage %0d/%0d/%0d/%0d",closes,stales,duplicates,shutdown_holds);
        $display("PASS transport fence %0d-bit generation/%0d-bit offset, %0d cycles, %0d closes, %0d stale beats, %0d duplicate beats",
                 GENERATION_W,OFFSET_W,cycles,closes,stales,duplicates);
        $finish;
    end

    initial begin #2000000; $fatal(1,"transport fence timed out"); end
endmodule

`default_nettype wire
