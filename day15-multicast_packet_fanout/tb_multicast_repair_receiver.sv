`timescale 1ns/1ps
`default_nettype none

module tb_multicast_repair_receiver #(parameter integer WINDOW=5,RETRY_CYCLES=7);
    localparam integer SW=8,EW=4,PW=6,TW=8,DB=2,MB=3;
    localparam integer FRAME_W=TW+$clog2(MB+1)+9*DB*MB;
    localparam integer REP_W=2+PW+EW+2*SW+TW+FRAME_W, LIVE_W=EW+PW+2*SW+1+FRAME_W;
    localparam integer CMD_W=EW+2*PW+SW, CTL_W=1+2+PW+SW;
    localparam integer RPT_W=1+4+1+2*SW, N_W=1+EW+PW+SW+TW, M_W=1+EW+PW+SW+FRAME_W;
    logic clk=0,rst=1;
    always #2 clk=!clk;
    logic c_valid=0,ctl_ready=0,h_valid=0,l_valid=0,r_valid=0,r_applicable=0,report_ready=0,n_ready=0,m_ready=0;
    wire c_ready,ctl_valid,h_ready,l_ready,r_ready,report_valid,n_valid,m_valid;
    wire [1:0] ctl_status;
    wire [EW-1:0] c_epoch,h_epoch,l_epoch,n_epoch,m_epoch,active_epoch;
    wire [PW-1:0] c_expected_session,c_new_session,ctl_session,l_session,n_session,m_session,active_session;
    wire [SW-1:0] c_start,ctl_next,h_next,l_sequence,l_resume,report_sequence,report_resume,n_sequence,m_sequence;
    wire [SW-1:0] expected_sequence,known_next,gap_first,gap_end;
    wire [FRAME_W-1:0] l_frame,m_frame;
    wire l_gap,report_repair,gap_present,blocked_head,faulted;
    wire [3:0] report_status;
    wire [TW-1:0] n_tag;
    wire [WINDOW-1:0] covered,unavailable;
    logic [CMD_W-1:0] c_word;
    logic [EW+SW-1:0] h_word;
    logic [LIVE_W-1:0] l_word;
    logic [REP_W-1:0] r_result;
    assign {c_epoch,c_expected_session,c_new_session,c_start}=c_word;
    assign {h_epoch,h_next}=h_word;
    assign {l_epoch,l_session,l_sequence,l_resume,l_gap,l_frame}=l_word;
    wire [CTL_W-1:0] ctl_word=ctl_valid ? {ctl_valid,ctl_status,ctl_session,ctl_next} : '0;
    wire [RPT_W-1:0] rpt_word=report_valid ?
        {report_valid,report_status,report_repair,report_sequence,report_resume} : '0;
    wire [N_W-1:0] n_word=n_valid ? {n_valid,n_epoch,n_session,n_sequence,n_tag} : '0;
    wire [M_W-1:0] m_word=m_valid ? {m_valid,m_epoch,m_session,m_sequence,m_frame} : '0;

    multicast_repair_receiver #(.WINDOW(WINDOW),.RETRY_CYCLES(RETRY_CYCLES),.MAX_BEATS(MB),.DATA_BYTES(DB),
        .SEQUENCE_W(SW),.EPOCH_W(EW),.SESSION_W(PW),.TAG_W(TW)) dut (.*);

    logic expect_c,expect_h,expect_l,expect_r,expect_gap,expect_blocked,expect_fault;
    logic [CTL_W-1:0] expect_ctl,last_ctl;
    logic [RPT_W-1:0] expect_report,last_report;
    logic [N_W-1:0] expect_n,last_n;
    logic [M_W-1:0] expect_m,last_m;
    logic [EW-1:0] expect_epoch;
    logic [PW-1:0] expect_session;
    logic [SW-1:0] expect_next,expect_known,expect_first,expect_end;
    logic [WINDOW-1:0] expect_covered,expect_unavailable;
    logic hold_ctl=0,hold_report=0,hold_n=0,hold_m=0;
    integer cycles=0,nacks=0,deliveries=0,misses=0,conflicts=0;
    string tape;

    initial begin
        integer fd,fields;
        if(!$value$plusargs("tape=%s",tape)) $fatal(1,"missing receive tape");
        fd=$fopen(tape,"r");
        if(!fd) $fatal(1,"cannot read receive tape");
        repeat(2) @(negedge clk);
        do begin
            fields=$fscanf(fd,"%h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h\n",
                rst,c_valid,c_word,ctl_ready,h_valid,h_word,l_valid,l_word,r_valid,r_applicable,r_result,
                report_ready,n_ready,m_ready,expect_c,expect_ctl,expect_h,expect_l,expect_r,expect_report,expect_n,expect_m,
                expect_epoch,expect_session,expect_next,expect_known,expect_gap,expect_first,expect_end,
                expect_blocked,expect_fault,expect_covered,expect_unavailable);
            if(fields==33) begin
                #1;
                if({c_ready,ctl_word,h_ready,l_ready,r_ready,rpt_word,n_word,m_word}!==
                   {expect_c,expect_ctl,expect_h,expect_l,expect_r,expect_report,expect_n,expect_m})
                   $fatal(1,"cycle %0d receive I/O mismatch l/r=%b%b report %h/%h nack %h/%h tx %h/%h",
                      cycles,l_ready,r_ready,rpt_word,expect_report,n_word,expect_n,m_word,expect_m);
                if(!rst && {active_epoch,active_session,expected_sequence,known_next,gap_present,gap_first,gap_end,
                            blocked_head,faulted,covered,unavailable}!==
                           {expect_epoch,expect_session,expect_next,expect_known,expect_gap,expect_first,expect_end,
                            expect_blocked,expect_fault,expect_covered,expect_unavailable})
                    $fatal(1,"cycle %0d coverage or cursor differs, expected %0d..%0d",cycles,expect_first,expect_end);
                if(!rst && ((hold_ctl && ctl_word!==last_ctl) || (hold_report && rpt_word!==last_report) ||
                   (hold_n && n_word!==last_n) || (hold_m && m_word!==last_m)))
                    $fatal(1,"receiver changed a held offer");
                {hold_ctl,hold_report,hold_n,hold_m}={ctl_valid&&!ctl_ready,report_valid&&!report_ready,
                                                     n_valid&&!n_ready,m_valid&&!m_ready};
                {last_ctl,last_report,last_n,last_m}={ctl_word,rpt_word,n_word,m_word};
                nacks+=int'(n_valid && n_ready);
                deliveries+=int'(m_valid && m_ready);
                misses+=int'(report_valid && report_ready && report_status==7);
                conflicts+=int'(report_valid && report_ready && report_status==6);
                cycles++;
                @(negedge clk);
            end
        end while(fields==33);
        if(fields!=-1 || cycles<70 || nacks==0 || deliveries<3 || !misses || !conflicts)
            $fatal(1,"receive coverage incomplete %0d %0d %0d %0d",nacks,deliveries,misses,conflicts);
        $display("PASS receiver W%0d/retry %0d, %0d cycles, %0d NACKs, %0d ordered packets, %0d misses, %0d conflicts",
                 WINDOW,RETRY_CYCLES,cycles,nacks,deliveries,misses,conflicts);
        $finish;
    end
    initial begin #2000000; $fatal(1,"receiver comparison timeout"); end
endmodule

`default_nettype wire
