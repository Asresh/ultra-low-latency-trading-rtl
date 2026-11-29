`timescale 1ns/1ps
`default_nettype none

module tb_native_ouch_mailbox;
    import ouch_wire_pkg::*;
    localparam integer CW=$bits(command_t),GW=3,RW=67+GW;
    logic clk=0,rst=1,transport_up=0;
    always #5 clk=!clk;
    logic [1:0] s_valid=0,result_ready=0;
    wire [1:0] s_ready,result_valid;
    logic [2*CW-1:0] s_commands='0;
    logic [2*GW-1:0] s_generations='0;
    wire [2*RW-1:0] results;

    logic c_valid=0;
    wire c_ready,ctl_valid,ctl_enabled;
    logic [7:0] c_slot=0;
    logic [1:0] c_owner=0;
    logic c_enable=1;
    logic [GW-1:0] c_expected_generation=0;
    wire [2:0] ctl_status;
    wire [7:0] ctl_slot,native_query_slot;
    wire [1:0] ctl_owner,owned_slots,phase;
    wire [GW-1:0] ctl_generation;
    wire [2*GW-1:0] slot_generations;
    wire [3:0] slot_owners,queue_depths;
    wire faulted,native_cmd_valid,native_cmd_ready;
    command_t native_cmd;
    wire [31:0] highest_order_ref;
    slot_view_t query_view;
    wire native_slot_live=query_view.live;
    wire native_slot_pending=query_view.pending!=P_NONE;
    wire native_notice_valid,native_notice_ready,notice_valid;
    logic notice_ready=1;
    notice_t native_notice,notice;
    ouch_command_mailbox #(.PRODUCERS(2),.DEPTH(2),.ORDER_SLOTS(2),.GENERATION_W(GW)) mailboxes (
        .ctl_ready(1'b1),.*
    );

    logic s_login_valid=0,s_rx_valid=0,m_tx_ready=1;
    wire s_login_ready,s_rx_ready,m_tx_valid,m_tx_last,market_open;
    logic [63:0] s_rx_data=0;
    logic [7:0] s_rx_keep=0;
    wire [63:0] m_tx_data,next_sequence;
    wire [7:0] m_tx_keep,live_count,pending_count;
    login_t login;
    command_t first_cmd,second_cmd,third_cmd,fourth_cmd;
    session_state_t session_state;
    ouch_order_session #(.ORDER_SLOTS(2),.REPLAY_HISTORY_DEPTH(3),
        .TX_HEARTBEAT_TICKS(0),.RX_TIMEOUT_TICKS(0)) native (
        .clk,.rst,.transport_up,.time_tick(1'b0),.kill_req(1'b0),.kill_latched(),.close_transport(),
        .s_login_valid,.s_login_ready,.s_login(login),.s_logout_valid(1'b0),.s_logout_ready(),
        .s_cmd_valid(native_cmd_valid),.s_cmd_ready(native_cmd_ready),.s_cmd(native_cmd),
        .s_rx_valid,.s_rx_ready,.s_rx_data,.s_rx_keep,.m_tx_valid,.m_tx_ready,.m_tx_data,.m_tx_keep,.m_tx_last,
        .m_notice_valid(native_notice_valid),.m_notice_ready(native_notice_ready),.m_notice(native_notice),
        .query_slot(native_query_slot),.query_view,.metrics(),.session_state,.last_fault(),.session_id(),.next_sequence,
        .replaying(),.market_open,.highest_order_ref,.live_count,.pending_count
    );

    wire [2:0] p1_result=results[2*RW-1-:3];
    wire [31:0] native_ref=native_cmd.order_ref;
    integer rx_fd,tx_fd,notice_fd;
    integer tx_frames=0,observations=0,native_commands=0;
    integer available_bytes=0;
    logic [8*80-1:0] expected_tx;
    logic held_command=0;
    command_t held_data;
    always @(posedge clk) begin : scoreboard
        notice_t expect_notice;
        integer bytes;
        if(!rst) begin
            if(held_command && (!native_cmd_valid || native_cmd!==held_data))
                $fatal(1,"held native command changed while transport serializer waited");
            held_command=native_cmd_valid && !native_cmd_ready;
            held_data=native_cmd;
            if(native_cmd_valid && native_cmd_ready) begin
                native_commands++;
                if(native_ref!=32'(native_commands))
                    $fatal(1,"native allocator issued wrong reference");
            end
            if(notice_valid && notice_ready) begin
                if($fscanf(notice_fd,"%h\n",expect_notice)!=1 || notice!==expect_notice)
                    $fatal(1,"native notice altered or lost at index %0d kind=%0d",observations,notice.kind);
                observations++;
            end
            if(m_tx_valid && m_tx_ready) begin
                if(available_bytes==0 && $fscanf(tx_fd,"%d %h\n",available_bytes,expected_tx)!=2)
                    $fatal(1,"unexpected native TX frame");
                bytes=available_bytes>8 ? 8 : available_bytes;
                if(m_tx_keep!=8'((1<<bytes)-1) || m_tx_last!=(available_bytes<=8))
                    $fatal(1,"bad native TX framing");
                for(integer i=0;i<bytes;i=i+1)
                    if(m_tx_data[8*i+:8]!==expected_tx[8*i+:8])
                        $fatal(1,"wrong wire byte at TX frame %0d",tx_frames);
                expected_tx=expected_tx>>64;
                available_bytes-=bytes;
                tx_frames+=int'(m_tx_last);
            end
        end
    end

    task automatic configure(input integer slot,owner,expected,status,new_gen);
        @(negedge clk);
        {c_valid,c_slot,c_owner,c_expected_generation}={1'b1,8'(slot),2'(owner),GW'(expected)};
        do @(posedge clk); while(!c_ready);
        @(negedge clk);
        c_valid=0;
        if(!ctl_valid || ctl_status!=3'(status) || ctl_generation!=GW'(new_gen))
            $fatal(1,"unexpected slot ownership verdict %0d",ctl_status);
    endtask

    task automatic receive_frame;
        integer length,bytes;
        logic [8*80-1:0] data;
        if($fscanf(rx_fd,"%d %h\n",length,data)!=2)
            $fatal(1,"missing encoded peer frame");
        for(integer at=0;at<length;at=at+5) begin
            bytes=length-at<5 ? length-at : 5;
            @(negedge clk);
            {s_rx_valid,s_rx_data,s_rx_keep}={1'b1,64'(data>>(8*at)),8'((1<<bytes)-1)};
            do @(posedge clk); while(!s_rx_ready);
            @(negedge clk);
            s_rx_valid=0;
        end
    endtask

    task automatic offer_one(input integer producer,gen,input command_t request);
        @(negedge clk);
        {s_valid[producer],s_generations[producer*GW+:GW],s_commands[producer*CW+:CW]}=
            {1'b1,GW'(gen),request};
        do @(posedge clk); while(!s_ready[producer]);
        @(negedge clk);
        s_valid[producer]=0;
    endtask

    task automatic read_result(input integer producer,status,tag,slot,gen,ref_number);
        while(!result_valid[producer]) @(negedge clk);
        if(results[producer*RW+:RW]!=={3'(status),16'(tag),8'(slot),GW'(gen),32'(ref_number),8'd0})
            $fatal(1,"producer %0d received another slot's or generation's receipt",producer);
        result_ready[producer]=1;
        @(negedge clk);
        result_ready[producer]=0;
    endtask

    string root,wave;
    initial begin
        integer inputs;
        if(!$value$plusargs("inputs=%s",root)) $fatal(1,"no native mailbox inputs");
        if($value$plusargs("wave=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(0,tb_native_ouch_mailbox);
        end
        inputs=$fopen({root,"/mailbox.hex"},"r");
        rx_fd=$fopen({root,"/rx.txt"},"r");
        tx_fd=$fopen({root,"/tx.txt"},"r");
        notice_fd=$fopen({root,"/notice.txt"},"r");
        if(!inputs || !rx_fd || !tx_fd || !notice_fd ||
           $fscanf(inputs,"%h %h %h %h %h",login,first_cmd,second_cmd,third_cmd,fourth_cmd)!=5)
            $fatal(1,"could not load independent native expectations");
        repeat(3) @(negedge clk);
        rst=0;
        transport_up=1;
        configure(0,0,0,0,1);
        configure(1,1,0,0,1);
        s_login_valid=1;
        do @(posedge clk); while(!s_login_ready);
        @(negedge clk);
        s_login_valid=0;
        wait(tx_frames==1);
        receive_frame();
        receive_frame();
        wait(market_open && session_state==S_ACTIVE);

        @(negedge clk);
        m_tx_ready=0;
        {s_valid,s_generations,s_commands}={2'b11,3'd1,3'd1,second_cmd,first_cmd};
        @(posedge clk);
        if(s_ready!=2'b11) $fatal(1,"independent producer offers did not both enter");
        @(negedge clk);
        s_valid=0;
        configure(1,0,1,5,1);
        wait(result_valid[0] && native_cmd_valid && native_ref==2);
        repeat(5) @(negedge clk);
        if(!native_cmd_valid || native_ref!=2)
            $fatal(1,"second offer did not hold its exact issued reference");
        m_tx_ready=1;
        wait(result_valid==2'b11);
        @(negedge clk);
        read_result(1,0,8'h55,1,1,2);
        read_result(0,0,8'h55,0,1,1);
        wait(tx_frames==3);
        receive_frame();
        receive_frame();
        wait(live_count==2 && pending_count==0);
        configure(0,1,1,3,1);

        offer_one(1,1,third_cmd);
        read_result(1,0,8'h56,1,1,3);
        wait(tx_frames==4);
        receive_frame();
        receive_frame();
        wait(live_count==1 && pending_count==0);
        configure(0,1,1,0,2);
        offer_one(1,1,fourth_cmd);
        read_result(1,4,8'h57,0,1,0);
        offer_one(1,2,fourth_cmd);
        read_result(1,0,8'h57,0,2,4);
        wait(tx_frames==5);
        receive_frame();
        wait(observations==11);
        repeat(5) @(negedge clk);
        if(native_commands!=4 || faulted || highest_order_ref!=4 || live_count!=2 || next_sequence!=7)
            $fatal(1,"incorrect final native order state");
        $display("PASS native multi-producer OUCH mailbox with four exact references and peer outcomes");
        $finish;
    end
    initial begin #50000; $fatal(1,"native OUCH mailbox fixture timed out"); end
endmodule

`default_nettype wire
