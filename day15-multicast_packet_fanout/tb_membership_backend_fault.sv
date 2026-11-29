`timescale 1ns/1ps
`default_nettype none

module tb_membership_backend_fault;
    logic clk=0,rst=1;
    always #2 clk=!clk;
    logic c_valid=0,result_ready=0,reply=0;
    logic [3:0] command_version=0,reply_cursor=0;
    logic [1:0] reply_port=0;
    wire c_ready,result_valid,busy,faulted,checkpoint_ready,cfg_valid,cfg_report_ready;
    wire [2:0] result_status;
    wire [7:0] result_tag;
    wire [3:0] version;
    wire [1:0] members,pause_ports,cfg_port;
    multicast_membership_control #(.PORTS(2),.SEQUENCE_W(4),.EPOCH_W(3),.VERSION_W(4),.TAG_W(8)) dut (
        .clk,.rst,.journal_epoch(3'd1),.journal_next(4'd7),.journal_earliest(4'd4),
        .c_valid,.c_ready,.c_epoch(3'd1),.c_version(command_version),.c_ports(2'b11),.c_enable(2'b11),
        .c_follow(2'b00),.c_starts(8'h65),.c_tag(8'h14),
        .result_valid,.result_ready,.result_status,.result_tag,.result_version(),.result_ports(),.result_cutover(),
        .checkpoint_valid(1'b1),.checkpoint_ready,.snapshot_valid(),.snapshot_ready(1'b1),.snapshot_epoch(),
        .snapshot_version(),.snapshot_next(),.snapshot_earliest(),.snapshot_members(),
        .snapshot_port_versions(),.snapshot_cursors(),
        .pause_ports,.m_valid(2'b0),.m_ready(2'b11),.m_last(2'b0),.m_gap(2'b0),.m_sequence(8'b0),.m_resume(8'b0),
        .cfg_valid,.cfg_ready(1'b1),.cfg_op(),.cfg_port,.cfg_epoch(),.cfg_sequence(),
        .cfg_report_valid(reply),.cfg_report_ready,.cfg_report_status(3'd0),.cfg_report_op(2'd1),
        .cfg_report_port(reply_port),.cfg_report_enabled(1'b1),.cfg_report_cursor(reply_cursor),
        .busy,.faulted,.membership_version(version),.members,.port_versions(),.acknowledged_cursors()
    );

    task automatic native_reply(input logic [1:0] port,input logic [3:0] cursor);
        wait(cfg_valid);
        if(cfg_port!=port || pause_ports!=2'b11 || version!=0 || members!=0 || !busy)
            $fatal(1,"native partial programming escaped membership fence");
        @(negedge clk);
        wait(cfg_report_ready);
        {reply,reply_port,reply_cursor}={1'b1,port,cursor};
        @(posedge clk);
        @(negedge clk);
        reply=0;
    endtask

    initial begin
        repeat(3) @(negedge clk);
        rst=0;
        c_valid=1;
        @(posedge clk);
        if(!c_ready) $fatal(1,"could not start backend-fault scenario");
        @(negedge clk);
        c_valid=0;
        native_reply(0,5);
        native_reply(1,7);
        repeat(4) begin
            if(!result_valid || result_status!=7 || result_tag!=8'h14 || members!=0 ||
               version!=0 || !faulted || busy || checkpoint_ready || pause_ports!=2'b11)
                $fatal(1,"native wrong cursor did not fail closed");
            @(negedge clk);
        end
        result_ready=1;
        c_valid=1;
        @(posedge clk);
        @(negedge clk);
        c_valid=0;
        if(!result_valid || result_status!=7 || !faulted)
            $fatal(1,"non-reset action escaped native-fault fence");
        $display("PASS membership fails closed on an incoherent second native cursor receipt");
        $finish;
    end

    initial begin #600; $fatal(1,"membership backend-fault fixture timed out"); end
endmodule

`default_nettype wire
