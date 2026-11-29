`timescale 1ns/1ps
`default_nettype none

module tb_dma_fault_journal #(parameter integer BANKS=3,DEPTH=3);
    localparam integer BANK_W=BANKS>1 ? $clog2(BANKS) : 1;
    localparam integer EVENT_W=282+BANK_W,DOMAINS=2*(BANKS+1),COUNT_W=$clog2(DEPTH+1);
    localparam integer SEQ_W=3,DROP_W=3;
    localparam integer REPORT_W=1+3+2+1+1+BANK_W+32+SEQ_W+COUNT_W+DROP_W+1+EVENT_W;
    logic clk=0,reset=1;
    always #2 clk=!clk;
    logic [31:0] run_identity=0,ctl_run=0;
    wire [31:0] active_run,report_run;
    logic [1:0] event_valid,event_fabric;
    logic [1:0][BANK_W-1:0] event_bank;
    logic [1:0][EVENT_W-1:0] event_payload;
    logic ctl_valid=0,ctl_fabric,ctl_write,report_ready=0;
    wire ctl_ready,report_valid,report_fabric,report_write,report_exhausted;
    logic [1:0] ctl_op;
    wire [1:0] report_op;
    logic [BANK_W-1:0] ctl_bank;
    wire [BANK_W-1:0] report_bank;
    logic [SEQ_W-1:0] ctl_sequence;
    wire [SEQ_W-1:0] report_sequence;
    wire [2:0] report_status;
    wire [COUNT_W-1:0] report_count;
    wire [DROP_W-1:0] report_drops;
    wire [EVENT_W-1:0] report_payload;
    wire [DOMAINS-1:0] pending_domains,overflow_domains,exhausted_domains;
    dma_fault_journal #(.BANKS(BANKS),.DEPTH(DEPTH),.SEQ_W(SEQ_W),.DROP_W(DROP_W)) dut (.*);
    wire [REPORT_W-1:0] report_word=report_valid ?
        {report_valid,report_status,report_op,report_fabric,report_write,report_bank,report_run,report_sequence,
         report_count,report_drops,report_exhausted,report_payload} : '0;

    logic [1+BANK_W+EVENT_W:0] stimulus_read,stimulus_write;
    logic [1+2+1+1+BANK_W+32+SEQ_W-1:0] stimulus_command;
    logic expected_ready,held=0;
    logic [REPORT_W-1:0] expected_report,previous_report;
    logic [DOMAINS-1:0] expected_pending,expected_overflow,expected_exhausted;
    logic [5:0] verdicts='0;
    integer file,fields,cycles=0;
    string tape;
    initial begin
        if(!$value$plusargs("tape=%s",tape)) $fatal(1,"missing DMA fault tape");
        file=$fopen(tape,"r");
        if(!file) $fatal(1,"cannot read DMA fault tape");
        repeat(2) @(negedge clk);
        do begin
            fields=$fscanf(file,"%h %h %h %h %h %h %h %h %h %h %h\n",reset,run_identity,report_ready,
                stimulus_read,stimulus_write,stimulus_command,expected_ready,expected_report,
                expected_pending,expected_overflow,expected_exhausted);
            if(fields==11) begin
                {event_valid[0],event_fabric[0],event_bank[0],event_payload[0]}=stimulus_read;
                {event_valid[1],event_fabric[1],event_bank[1],event_payload[1]}=stimulus_write;
                {ctl_valid,ctl_op,ctl_fabric,ctl_write,ctl_bank,ctl_run,ctl_sequence}=stimulus_command;
                #1;
                if({ctl_ready,report_word}!=={expected_ready,expected_report})
                    $fatal(1,"DMA evidence command differs at cycle %0d actual %h expected %h",
                           cycles,report_word,expected_report);
                if(!reset && ({pending_domains,overflow_domains,exhausted_domains}!==
                             {expected_pending,expected_overflow,expected_exhausted} || active_run!==run_identity))
                    $fatal(1,"DMA evidence domain state differs at cycle %0d",cycles);
                if(!reset && held && previous_report!==report_word)
                    $fatal(1,"DMA evidence receipt changed under backpressure");
                if(report_valid && report_ready)
                    verdicts[report_status]=1;
                held=report_valid && !report_ready;
                previous_report=report_word;
                cycles++;
                @(negedge clk);
            end
        end while(fields==11);
        if(!$feof(file) || verdicts!='1)
            $fatal(1,"incomplete DMA evidence coverage");
        $fclose(file);
        $display("PASS DMA fault journal %0d banks/%0d depth, %0d exact pin cycles",BANKS,DEPTH,cycles);
        $finish;
    end
endmodule

`default_nettype wire
