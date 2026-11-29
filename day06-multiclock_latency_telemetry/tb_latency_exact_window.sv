`timescale 1ns/1ps
`default_nettype none

module tb_latency_exact_window #(
    parameter integer DEPTH=7,
    parameter integer COUNTER_W=4,
    parameter integer EPOCH_W=4,
    localparam integer COUNT_W=$clog2(DEPTH+1),
    localparam integer REPLY_W=431+EPOCH_W+2*COUNT_W+2*COUNTER_W
);
    logic clk=0,rst=1;
    always #5 clk=!clk;
    logic sample_valid=0,cut_valid=0,m_ready=0;
    logic [319:0] sample_data=0;
    wire [EPOCH_W-1:0] cut_expected_epoch;
    wire [15:0] cut_tag;
    wire [63:0] cut_tick,next_limit;
    wire [23:0] next_path;
    wire [2:0] next_wild;
    logic [EPOCH_W+170:0] command=0;
    wire cut_ready,m_valid;
    wire [EPOCH_W-1:0] active_epoch,m_epoch;
    wire [1:0] m_status;
    wire [15:0] m_tag;
    wire [63:0] m_tick,m_limit,m_minimum,m_p50,m_p95,m_maximum;
    wire [23:0] m_path;
    wire [2:0] m_wild;
    wire [COUNT_W-1:0] m_retained,m_overruns;
    wire [COUNTER_W-1:0] m_seen,m_evicted;
    wire m_counter_overflow;

    latency_exact_window #(.DEPTH(DEPTH),.COUNTER_W(COUNTER_W),.EPOCH_W(EPOCH_W)) dut (.*);
    assign {cut_expected_epoch,cut_tag,cut_tick,next_path,next_wild,next_limit}=command;
    wire [REPLY_W-1:0] actual={m_valid,m_status,m_epoch,m_tag,m_tick,m_path,m_wild,m_limit,
                             m_retained,m_overruns,m_seen,m_evicted,m_counter_overflow,m_minimum,m_p50,m_p95,m_maximum};
    wire [63:0] duration=sample_data[127:64];
    logic [REPLY_W-1:0] held_reply;
    logic stalled=0;

    initial begin
        string vectors,wave;
        integer file,fields,samples,replies,held;
        logic [REPLY_W-1:0] expected;
        logic expected_cut_ready;
        logic [EPOCH_W-1:0] expected_epoch;
        if(!$value$plusargs("vectors=%s",vectors))
            $fatal(1,"missing window vectors");
        if($value$plusargs("wave=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(0,tb_latency_exact_window);
        end
        file=$fopen(vectors,"r");
        if(file==0) $fatal(1,"cannot open window vectors");
        {samples,replies,held}='0;
        @(negedge clk);
        fields=$fscanf(file,"%h %h %h %h %h %h %h %h %h",rst,sample_valid,sample_data,
                        cut_valid,command,
                        m_ready,expected_cut_ready,expected_epoch,expected);
        while(fields==9) begin
            @(posedge clk);
            if(cut_ready!==expected_cut_ready || (!rst && active_epoch!==expected_epoch) ||
               m_valid!==expected[REPLY_W-1] || (m_valid && actual!==expected))
                $fatal(1,"window mismatch cycle=%0d actual=%h expected=%h epoch=%0d/%0d",
                       samples,actual,expected,active_epoch,expected_epoch);
            if(!rst && stalled && (!m_valid || actual!==held_reply))
                $fatal(1,"window reply changed while stalled");
            stalled=m_valid && !m_ready;
            held_reply=actual;
            samples++;
            replies+=int'(m_valid && m_ready);
            held+=int'(stalled);
            @(negedge clk);
            fields=$fscanf(file,"%h %h %h %h %h %h %h %h %h",rst,sample_valid,sample_data,
                            cut_valid,command,
                            m_ready,expected_cut_ready,expected_epoch,expected);
        end
        if(fields>0 || !$feof(file) || samples<20 || !replies || !held)
            $fatal(1,"window scenario incomplete: fields=%0d cycles=%0d replies=%0d stalls=%0d",
                   fields,samples,replies,held);
        $display("PASS exact window depth=%0d cycles=%0d replies=%0d stalls=%0d",DEPTH,samples,replies,held);
        $fclose(file);
        $finish;
    end
endmodule

`default_nettype wire
