`timescale 1ns/1ps
`default_nettype none

module tb_eth_gate_scheduler #(
    parameter integer PHASE_W=6,
    parameter integer HIGH_BURST=3
);
    logic clk=0,rst=1;
    always #5 clk=!clk;
    logic cfg_valid=0,m_ready=0;
    logic [PHASE_W-1:0] cfg_period;
    logic [2*PHASE_W-1:0] cfg_open,cfg_close,cfg_guard;
    wire cfg_ready,cfg_error,m_valid,m_lane;
    wire [2:0] active_epoch;
    wire [PHASE_W-1:0] phase;
    logic [1:0] s_valid=0;
    wire [1:0] s_ready,overrun;
    logic [147:0] s_beats;
    wire [73:0] m_beat;
    wire [63:0] sent_count,overrun_count,blocked_offer_cycles;

    eth_gate_scheduler #(.PHASE_W(PHASE_W),.HIGH_BURST(HIGH_BURST),.EPOCH_W(3)) dut (.*);

    logic ref_cfg_ready,ref_cfg_error,ref_valid,ref_lane;
    logic [2:0] ref_epoch;
    logic [PHASE_W-1:0] ref_phase;
    logic [1:0] ref_ready,ref_late;
    logic [73:0] ref_beat;
    logic [63:0] ref_sent,ref_overrun,ref_blocked;
    logic held=0;
    logic [74:0] payload;
    string wave,tape;
    integer cycles=0, transfers=0;

    initial begin
        integer fh,rc;
        if(!$value$plusargs("tape=%s",tape)) $fatal(1,"missing gate reference tape");
        if($value$plusargs("wave=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(0,tb_eth_gate_scheduler);
        end
        fh=$fopen(tape,"r");
        if(!fh) $fatal(1,"gate reference tape unreadable");
        repeat(3) @(negedge clk);
        rst=0;
        do begin
            rc=$fscanf(fh,"%h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h\n",
                       cfg_valid,cfg_period,cfg_open,cfg_close,cfg_guard,s_valid,s_beats,m_ready,
                       ref_cfg_ready,ref_cfg_error,ref_epoch,ref_phase,ref_ready,ref_valid,
                       ref_lane,ref_beat,ref_late,ref_sent,ref_overrun,ref_blocked);
            if(rc==20) begin
                #1;
                if({cfg_ready,cfg_error,active_epoch,phase,s_ready,m_valid} !==
                   {ref_cfg_ready,ref_cfg_error,ref_epoch,ref_phase,ref_ready,ref_valid})
                    $fatal(1,"gate control cycle %0d got v/r=%b/%b phase=%0d ref=%b/%b phase=%0d",
                           cycles,m_valid,s_ready,phase,ref_valid,ref_ready,ref_phase);
                if(ref_valid && {m_lane,m_beat}!=={ref_lane,ref_beat})
                    $fatal(1,"gate output bytes or route differ at cycle %0d",cycles);
                if({overrun,sent_count,overrun_count,blocked_offer_cycles} !==
                   {ref_late,ref_sent,ref_overrun,ref_blocked})
                    $fatal(1,"gate counters differ at cycle %0d",cycles);
                if(held && (!m_valid || {m_lane,m_beat}!==payload))
                    $fatal(1,"held MAC offer changed");
                held=m_valid && !m_ready;
                payload={m_lane,m_beat};
                transfers=transfers+int'(m_valid && m_ready);
                cycles=cycles+1;
                @(negedge clk);
            end
        end while(rc==20);
        if(rc!=-1 || cycles<1000 || transfers==0) $fatal(1,"invalid or incomplete gate compare");
        $display("PASS scheduled Ethernet gate %0d cycles %0d exact MAC beats",cycles,transfers);
        $finish;
    end
    initial begin
        #2000000;
        $fatal(1,"Ethernet gate timeout");
    end
endmodule

`default_nettype wire
