`timescale 1ns/1ps
`default_nettype none

module tb_native_repair_receiver;
    localparam integer SW=8,EW=4,PW=6,TW=8,DB=2,MB=3,WINDOW=5;
    localparam integer FRAME_W=TW+$clog2(MB+1)+9*DB*MB;
    localparam integer R_W=2+PW+EW+2*SW+TW+FRAME_W;
    logic clk=0,rst=1;
    always #2 clk=!clk;

    logic c_valid=0;
    wire c_ready,ctl_valid;
    logic [PW-1:0] c_expected_session=0,c_new_session=0;
    logic [SW-1:0] c_start=0;
    wire [1:0] ctl_status;
    wire [EW-1:0] active_epoch,l_epoch,n_epoch,m_epoch,journal_epoch;
    wire [PW-1:0] active_session,l_session,n_session,m_session;
    wire [SW-1:0] l_sequence,l_resume,m_sequence,n_sequence,expected_sequence,known_next,gap_first,gap_end;
    wire [SW-1:0] journal_next,journal_earliest,report_sequence;
    wire gap_present,blocked_head,faulted,l_valid,l_ready,l_gap,r_valid,r_applicable,r_ready;
    wire n_valid,n_ready,m_valid,report_valid,report_repair;
    wire [3:0] report_status;
    wire [TW-1:0] n_tag;
    wire [FRAME_W-1:0] l_frame,m_frame;
    wire [R_W-1:0] r_result;
    wire [WINDOW-1:0] covered,unavailable;
    logic m_ready=0;
    multicast_repair_receiver #(
        .WINDOW(WINDOW),.RETRY_CYCLES(8),.MAX_BEATS(MB),.DATA_BYTES(DB),
        .SEQUENCE_W(SW),.EPOCH_W(EW),.SESSION_W(PW),.TAG_W(TW)
    ) dut (
        .c_epoch(4'd5),.ctl_ready(1'b1),.ctl_session(),.ctl_next(),
        .h_valid(1'b0),.h_ready(),.h_next(8'd0),.h_epoch(4'd0),
        .report_ready(1'b1),.report_resume(),.*
    );

    logic s_valid=0,s_last=0;
    wire s_ready;
    logic [15:0] s_data=0;
    logic [1:0] s_keep=0;
    logic [TW-1:0] s_tag=0;
    logic live_cfg_valid=0;
    wire live_cfg_ready,live_report_valid;
    logic [1:0] live_cfg_op=0;
    logic [SW-1:0] live_cfg_sequence=0;
    wire [3+2+1+TW+1+SW-1:0] live_report;
    wire live_valid,live_ready,live_first,live_last,live_gap;
    wire [SW-1:0] live_sequence,live_resume;
    wire [15:0] live_data;
    wire [1:0] live_keep;
    wire [TW-1:0] live_tag;
    multicast_repair_journal #(
        .LIVE_PORTS(1),.PEERS(1),.ENTRIES(3),.COALESCE_CYCLES(1),.RETAIN(3),.MAX_BEATS(MB),
        .DATA_BYTES(DB),.SEQUENCE_W(SW),.EPOCH_W(EW),.SESSION_W(PW),.TAG_W(TW)
    ) native (
        .clk,.rst,.reset_epoch(4'd5),.reset_sequence(8'd10),.journal_epoch,.journal_next,.journal_earliest,
        .s_valid,.s_ready,.s_data,.s_keep,.s_last,.s_tag,
        .ingress_report_valid(),.ingress_report_ready(1'b1),.ingress_status(),.ingress_tag(),.ingress_sequence(),
        .live_cfg_valid,.live_cfg_ready,.live_cfg_op,.live_cfg_port(1'b0),
        .live_cfg_epoch(4'd5),.live_cfg_sequence,.live_cfg_tag(8'd0),
        .live_report_valid,.live_report_ready(1'b1),.live_report,
        .live_valid,.live_ready,.live_gap,.live_first,.live_last,.live_sequence,.live_resume,.live_data,.live_keep,.live_tag,
        .peer_enabled(active_session!=0),.peer_sessions(active_session),
        .n_valid,.n_ready,.n_peer(1'b0),.n_session,.n_epoch,.n_sequence,.n_tag,
        .n_result_valid(),.n_result_ready(1'b1),.n_result(),.m_valid(r_valid),.m_applicable(r_applicable),
        .m_ready(r_ready),.m_result(r_result),.queued()
    );

    wire intentionally_lost=!live_gap && (live_sequence==10 || (live_sequence>=13 && live_sequence<=16));
    wire assembler_ready;
    assign live_ready=intentionally_lost || assembler_ready;
    multicast_receive_assembler #(
        .MAX_BEATS(MB),.DATA_BYTES(DB),.SEQUENCE_W(SW),.EPOCH_W(EW),.SESSION_W(PW),.TAG_W(TW)
    ) collect (
        .clk,.rst,.s_valid(live_valid && !intentionally_lost),.s_ready(assembler_ready),
        .s_first(live_first),.s_last(live_last),.s_gap(live_gap),.s_epoch(journal_epoch),.s_session(active_session),
        .s_sequence(live_sequence),.s_resume(live_resume),.s_tag(live_tag),.s_keep(live_keep),.s_data(live_data),
        .l_valid,.l_ready,.l_epoch,.l_session,.l_sequence,.l_resume,.l_gap,.l_frame
    );

    integer sent=0,seen_repair=0,seen_miss=0,nacks=0;
    always @(posedge clk) if(!rst) begin
        if(n_valid && n_ready) nacks++;
        if(report_valid && report_repair && report_sequence==10 && report_status==0) seen_repair++;
        if(report_valid && report_repair && report_sequence==13 && report_status==7) seen_miss++;
        if(m_valid && m_ready) begin
            if(sent==0) begin
                if({m_sequence,m_epoch,m_session,m_frame}!=={8'd10,4'd5,6'd7,8'h30,2'd2,6'h07,48'h000000332211})
                    $fatal(1,"missing original bytes were not reconstructed by native repair");
            end else if(sent<4) begin
                if(m_sequence!=(sent==3 ? 17 : sent+10) || m_session!=(sent==3 ? 8 : 7) ||
                   m_frame!=={TW'(8'h30+m_sequence-10),2'd1,6'd1,40'b0,m_sequence})
                    $fatal(1,"subscriber packet arrived outside exact coverage order");
            end else begin
                $fatal(1,"native flow transmitted an extra packet");
            end
            sent++;
        end
    end

    task automatic bind_receiver(input integer previous,new_session,start);
        @(negedge clk);
        {c_valid,c_expected_session,c_new_session,c_start}={1'b1,PW'(previous),PW'(new_session),SW'(start)};
        do @(posedge clk); while(!c_ready);
        @(negedge clk);
        c_valid=0;
        if(!ctl_valid || ctl_status!=0) $fatal(1,"receiver could not bind");
    endtask

    task automatic configure_live(input logic [1:0] op,input logic [SW-1:0] seq);
        @(negedge clk);
        {live_cfg_valid,live_cfg_op,live_cfg_sequence}={1'b1,op,seq};
        do @(posedge clk); while(!live_cfg_ready);
        @(negedge clk);
        live_cfg_valid=0;
        wait(live_report_valid);
        if(live_report[3+2+1+TW+1+SW-1-:3]!=0)
            $fatal(1,"native live cursor setup failed");
    endtask

    task automatic beat(input logic [15:0] data,input logic [1:0] keep,input logic last,input logic [7:0] tag);
        @(negedge clk);
        {s_valid,s_data,s_keep,s_last,s_tag}={1'b1,data,keep,last,tag};
        do @(posedge clk); while(!s_ready);
        @(negedge clk);
        s_valid=0;
    endtask

    string wave;
    initial begin
        if($value$plusargs("wave=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(0,tb_native_repair_receiver);
        end
        repeat(3) @(negedge clk);
        rst=0;
        bind_receiver(0,7,10);
        configure_live(0,0);
        beat(16'h2211,2'b11,0,8'h30);
        beat(16'hfe33,2'b01,1,8'h30);
        beat(16'hfe0b,2'b01,1,8'h31);
        beat(16'hfe0c,2'b01,1,8'h32);
        wait(m_valid && m_sequence==10);
        repeat(4) @(negedge clk);
        if(!m_valid || m_sequence!=10 || expected_sequence!=10 || seen_repair!=1)
            $fatal(1,"a held native repair did not become the single ordered head");
        m_ready=1;
        wait(sent==3);
        for(integer seq=13;seq<=17;seq=seq+1)
            beat(16'hfe00|16'(seq),2'b01,1,8'(8'h30+seq-10));
        wait(blocked_head && seen_miss!=0);
        repeat(35) @(negedge clk);
        if(expected_sequence!=13 || m_valid || !gap_present || gap_first!=13 || faulted)
            $fatal(1,"retention miss silently advanced the receiver");
        wait(!n_valid);
        bind_receiver(7,8,17);
        configure_live(1,17);
        wait(sent==4);
        repeat(8) @(negedge clk);
        if(expected_sequence!=18 || blocked_head || nacks<2)
            $fatal(1,"rebound subscriber did not complete at its exact new checkpoint");
        $display("PASS native live loss, exact repair, retained miss and explicit receiver rebind");
        $finish;
    end
    initial begin #12000; $fatal(1,"native repair receiver integration timeout"); end
endmodule

`default_nettype wire
