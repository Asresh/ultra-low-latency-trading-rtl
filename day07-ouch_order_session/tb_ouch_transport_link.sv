`timescale 1ns/1ps
`default_nettype none

module tb_ouch_transport_link;
    import ouch_wire_pkg::*;
    localparam integer GENERATION_W=3, OFFSET_W=12;
    logic clk=0,rst=1;
    always #5 clk=!clk;

    logic c_valid=0,ctl_ready=1,close_ready=0;
    wire c_ready,ctl_valid,close_valid;
    logic [1:0] c_op=0;
    wire [1:0] ctl_op,ctl_state,transport_state;
    wire [2:0] ctl_status;
    logic [GENERATION_W-1:0] c_generation=0;
    wire [GENERATION_W-1:0] ctl_generation,close_generation,generation;
    wire [3:0] close_reason;

    logic link_rx_valid=0,report_ready=1;
    wire link_rx_ready,report_valid;
    logic [GENERATION_W-1:0] link_rx_generation=0;
    wire [GENERATION_W-1:0] report_generation;
    logic [OFFSET_W-1:0] link_rx_offset=0;
    wire [OFFSET_W-1:0] report_offset,rx_next,tx_next;
    logic [63:0] link_rx_data=0;
    logic [7:0] link_rx_keep=0;
    wire [63:0] core_rx_data,core_tx_data,link_tx_data;
    wire [7:0] core_rx_keep,core_tx_keep,link_tx_keep;
    wire [3:0] report_status,report_bytes;

    logic link_tx_ready=1;
    wire core_close,core_up,core_rx_valid,core_rx_ready,core_tx_valid,core_tx_ready,core_tx_last;
    wire link_tx_valid,link_tx_last;
    wire [GENERATION_W-1:0] link_tx_generation;
    wire [OFFSET_W-1:0] link_tx_offset;
    ouch_transport_fence #(.GENERATION_W(GENERATION_W),.OFFSET_W(OFFSET_W)) bridge (.*);

    login_t login1,login2,login3;
    command_t enter;
    logic [431:0] expected_login1,expected_login2,expected_login3;
    logic [63:0] expected_prefix;
    logic [263:0] accept1,accept3;
    logic [103:0] opening,repeated,newer;
    logic s_login_valid=0,s_logout_valid=0,s_cmd_valid=0;
    login_t s_login;
    wire s_login_ready,s_logout_ready,s_cmd_ready,m_notice_valid,market_open,replaying;
    notice_t m_notice;
    session_state_t session_state;
    status_t last_fault;
    wire [63:0] next_sequence;
    wire [7:0] pending_count;
    ouch_order_session #(
        .ORDER_SLOTS(2),.REPLAY_HISTORY_DEPTH(3),.TX_HEARTBEAT_TICKS(0),.RX_TIMEOUT_TICKS(0)
    ) native (
        .clk,.rst,.transport_up(core_up),.close_transport(core_close),.time_tick(1'b0),.kill_req(1'b0),.kill_latched(),
        .s_login_valid,.s_login_ready,.s_login,.s_logout_valid,.s_logout_ready,
        .s_cmd_valid,.s_cmd_ready,.s_cmd(enter),
        .s_rx_valid(core_rx_valid),.s_rx_ready(core_rx_ready),.s_rx_data(core_rx_data),.s_rx_keep(core_rx_keep),
        .m_tx_valid(core_tx_valid),.m_tx_ready(core_tx_ready),.m_tx_data(core_tx_data),
        .m_tx_keep(core_tx_keep),.m_tx_last(core_tx_last),
        .m_notice_valid,.m_notice_ready(1'b1),.m_notice,.query_slot(8'b0),.query_view(),.metrics(),
        .session_state,.last_fault,.session_id(),.next_sequence,.replaying,.market_open,
        .highest_order_ref(),.live_count(),.pending_count
    );

    integer sent_bytes [0:3];
    integer stale_count=0,replay_count=0,close_count=0,parser_failures=0;
    always @(posedge clk) begin : verify_output
        logic [431:0] expected;
        integer amount,at;
        if(!rst) begin
            if(close_valid && close_ready)
                close_count++;
            if(report_valid && report_ready && report_status==1)
                stale_count++;
            if(m_notice_valid && m_notice.kind==N_REPLAY)
                replay_count++;
            if(m_notice_valid && m_notice.kind==N_FAULT)
                parser_failures++;
            if(link_tx_valid && link_tx_ready) begin
                at=sent_bytes[link_tx_generation];
                if(link_tx_generation==1)
                    expected=expected_login1;
                else if(link_tx_generation==2)
                    expected=expected_login2;
                else if(link_tx_generation==3)
                    expected=expected_login3;
                else
                    $fatal(1,"unopened socket transmitted");
                if(link_tx_offset!=OFFSET_W'(at))
                    $fatal(1,"adapter TX offset changed across channel stall");
                if(at<54) begin
                    amount=54-at<8 ? 54-at : 8;
                    if(link_tx_keep!=8'((1<<amount)-1) || link_tx_last!=(at+amount==54))
                        $fatal(1,"native login beat boundaries changed");
                    for(integer lane=0;lane<amount;lane=lane+1)
                        if(link_tx_data[8*lane+:8]!==expected[8*(at+lane)+:8])
                            $fatal(1,"native login bytes changed on generation %0d at %0d",
                                   link_tx_generation,at+lane);
                end else if(link_tx_generation==1 && at==54) begin
                    amount=8;
                    if({link_tx_keep,link_tx_last,link_tx_data}!=={8'hff,1'b0,expected_prefix})
                        $fatal(1,"wrong held Enter prefix at cut");
                end else if(link_tx_generation==3 && at==54) begin
                    amount=3;
                    if({link_tx_keep,link_tx_last,link_tx_data[23:0]}!=={8'h07,1'b1,24'h4f0100})
                        $fatal(1,"native logout did not finish at the wire boundary");
                end else begin
                    $fatal(1,"socket emitted unexpected byte range");
                end
                sent_bytes[link_tx_generation]=at+amount;
            end
        end
    end

    task automatic control(input logic [1:0] op,input integer previous_gen,status,state_after,claimed_gen);
        @(negedge clk);
        {c_valid,c_op,c_generation}={1'b1,op,GENERATION_W'(previous_gen)};
        do @(posedge clk); while(!c_ready);
        @(negedge clk);
        c_valid=0;
        if(!ctl_valid || {ctl_op,ctl_status,ctl_state,ctl_generation}!==
           {op,3'(status),2'(state_after),GENERATION_W'(claimed_gen)})
            $fatal(1,"control operation %0d got status %0d gen %0d state %0d",
                   op,ctl_status,ctl_generation,ctl_state);
    endtask

    task automatic login(input login_t request);
        @(negedge clk);
        s_login=request;
        s_login_valid=1;
        do @(posedge clk); while(!s_login_ready);
        @(negedge clk);
        s_login_valid=0;
    endtask

    task automatic chunk(input integer socket,offset,length,expected_status,input logic [63:0] bytes);
        @(negedge clk);
        link_rx_valid=1;
        link_rx_generation=GENERATION_W'(socket);
        link_rx_offset=OFFSET_W'(offset);
        link_rx_data=bytes;
        link_rx_keep=8'((1<<length)-1);
        do @(posedge clk); while(!link_rx_ready);
        @(negedge clk);
        link_rx_valid=0;
        if(!report_valid || {report_status,report_generation,report_offset,report_bytes}!==
           {4'(expected_status),GENERATION_W'(socket),OFFSET_W'(offset),4'(length)})
            $fatal(1,"RX disposition mismatch at generation %0d offset %0d",socket,offset);
    endtask

    task automatic frame(input integer socket,start,length,stride,input logic [263:0] bytes);
        integer count;
        for(integer at=0;at<length;at=at+stride) begin
            count=length-at<stride ? length-at : stride;
            chunk(socket,start+at,count,0,64'(bytes>>(8*at)));
        end
    endtask

    string inputs,wave;
    initial begin
        integer fd;
        if(!$value$plusargs("inputs=%s",inputs)) $fatal(1,"missing native fence vectors");
        if($value$plusargs("wave=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(0,tb_ouch_transport_link);
        end
        fd=$fopen({inputs,"/native.hex"},"r");
        if(!fd || $fscanf(fd,"%h %h %h %h %h %h %h %h %h %h %h %h %h",
            login1,login2,enter,expected_login1,expected_login2,expected_prefix,accept1,opening,
            repeated,newer,login3,expected_login3,accept3)!=13)
            $fatal(1,"could not load native fence vectors");
        for(integer i=0;i<4;i=i+1) sent_bytes[i]=0;
        repeat(3) @(negedge clk);
        rst=0;
        control(0,0,0,1,1);
        login(login1);
        wait(sent_bytes[1]==54);
        frame(1,0,33,8,accept1);
        wait(session_state==S_ACTIVE);
        frame(1,33,13,7,264'(opening));
        wait(next_sequence==2 && market_open);

        chunk(1,46,5,0,64'(newer));
        @(negedge clk);
        link_tx_ready=0;
        s_cmd_valid=1;
        do @(posedge clk); while(!s_cmd_ready);
        @(negedge clk);
        s_cmd_valid=0;
        wait(link_tx_valid && pending_count==1);
        control(1,1,0,2,1);
        control(2,1,4,2,1);
        control(0,1,3,2,1);
        if(core_up || !link_tx_valid || link_tx_generation!=1 || link_tx_offset!=54)
            $fatal(1,"cut lost an already offered transport record");
        @(negedge clk);
        close_ready=1;
        link_tx_ready=1;
        wait(close_count==1 && sent_bytes[1]==62);
        control(2,1,0,0,1);
        control(0,1,0,1,2);
        control(1,1,2,1,2);
        login(login2);
        wait(sent_bytes[2]==54);
        chunk(2,0,5,0,64'(accept1));
        chunk(1,51,8,1,64'(newer>>40));
        chunk(2,0,5,8,64'(accept1)|64'hffffff0000000000);
        frame(2,5,28,7,accept1>>40);
        wait(replaying);
        frame(2,33,13,5,264'(repeated));
        wait(!replaying);
        if(next_sequence!=2 || pending_count!=1)
            $fatal(1,"replay changed the committed cursor or pending command");
        frame(2,46,13,5,264'(newer));
        wait(next_sequence==3 && !replaying);
        chunk(2,60,3,5,64'h480100);
        wait(close_count==2);
        if(close_reason!=3 || next_sequence!=3 || core_up || parser_failures!=0)
            $fatal(1,"gap crossed the Soup boundary");
        control(2,2,0,0,2);
        control(0,2,0,1,3);
        login(login3);
        wait(sent_bytes[3]==54);
        frame(3,0,33,7,accept3);
        wait(session_state==S_ACTIVE);

        @(negedge clk);
        link_tx_ready=0;
        s_logout_valid=1;
        do @(posedge clk); while(!s_logout_ready);
        @(negedge clk);
        s_logout_valid=0;
        wait(core_close && link_tx_valid && link_tx_last);
        repeat(4) @(negedge clk);
        if(!core_up || close_valid || close_count!=2 || !link_tx_valid)
            $fatal(1,"graceful native logout was closed before adapter handoff");
        link_tx_ready=1;
        wait(close_count==3 && sent_bytes[3]==57);
        if(close_reason!=1 || replay_count!=1 || stale_count!=1 || next_sequence!=3 || pending_count!=1)
            $fatal(1,"unexpected preserved native session state");
        control(2,3,0,0,3);
        $display("PASS native transport generation fence: byte-exact login, cut Enter, verified replay and drained logout");
        $finish;
    end

    initial begin #45000; $fatal(1,"native transport link timed out"); end
endmodule

`default_nettype wire
