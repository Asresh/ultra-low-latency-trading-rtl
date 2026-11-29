`timescale 1ns/1ps
`default_nettype none

module tb_repair_backend_faults;
    localparam integer REPAIR_W=61;
    logic clk=0,rst=1;
    always #2 clk=!clk;
    logic n_valid=0,seek_ready=0,seek_result_valid=0,j_valid=0,j_gap=0,j_first=0,j_last=0,m_ready=0;
    logic [2:0] seek_status=0;
    logic [3:0] j_sequence=0,j_resume=0;
    logic [15:0] j_data=0;
    logic [1:0] j_keep=0;
    logic [3:0] j_tag=0;
    wire n_ready,seek_valid,seek_result_ready,j_ready,m_valid,m_applicable;
    wire [3:0] seek_sequence;
    wire [REPAIR_W-1:0] m_result;

    multicast_repair_coordinator #(
        .PEERS(1),.ENTRIES(1),.COALESCE_CYCLES(0),.MAX_BEATS(2),.DATA_BYTES(2),
        .SEQUENCE_W(4),.EPOCH_W(2),.SESSION_W(3),.TAG_W(4)
    ) dut (
        .clk,.rst,.journal_epoch(2'd2),.journal_next(4'd9),.peer_enabled(1'b1),.peer_sessions(3'd5),
        .n_valid,.n_ready,.n_peer(1'b0),.n_session(3'd5),.n_epoch(2'd2),.n_sequence(4'd3),.n_tag(4'd9),
        .n_result_valid(),.n_result_ready(1'b1),.n_result(),.seek_valid,.seek_ready,.seek_epoch(),.seek_sequence,
        .seek_result_valid,.seek_result_ready,.seek_status,.j_valid,.j_ready,.j_gap,.j_first,.j_last,
        .j_sequence,.j_resume,.j_data,.j_keep,.j_tag,.m_valid,.m_applicable,.m_ready,.m_result,.queued()
    );

    task automatic request(input logic [2:0] status);
        @(negedge clk);
        n_valid=1;
        @(posedge clk);
        if(!n_ready) $fatal(1,"fault case request could not transfer");
        @(negedge clk);
        n_valid=0;
        while(!seek_valid) @(negedge clk);
        if(seek_sequence!=3) $fatal(1,"wrong private seek key");
        seek_ready=1;
        @(negedge clk);
        {seek_ready,seek_result_valid,seek_status}={1'b0,1'b1,status};
        @(posedge clk);
        if(!seek_result_ready) $fatal(1,"backend response unexpectedly stalled");
        @(negedge clk);
        seek_result_valid=0;
    endtask

    task automatic journal_beat(input logic gap,first,last,
                                input logic [3:0] seq,resume_val,tag,
                                input logic [1:0] keep,input logic [15:0] payload);
        {j_valid,j_gap,j_first,j_last,j_sequence,j_resume,j_tag,j_keep,j_data}=
            {1'b1,gap,first,last,seq,resume_val,tag,keep,payload};
        @(posedge clk);
        if(!j_ready) $fatal(1,"backend beat unexpectedly stalled");
        @(negedge clk);
        j_valid=0;
    endtask

    task automatic expect_result(input logic [1:0] code,input logic [3:0] tag,
                                 input logic [1:0] count,input logic [3:0] keep,
                                 input logic [31:0] payload);
        logic [REPAIR_W-1:0] expected;
        expected={code,3'd5,2'd2,4'd3,4'd0,4'd9,tag,count,keep,payload};
        repeat(3) begin
            if(!m_valid || !m_applicable || m_result!==expected)
                $fatal(1,"bad repair fault disposition actual=%h expected=%h",m_result,expected);
            @(negedge clk);
        end
        m_ready=1;
        @(negedge clk);
        m_ready=0;
    endtask

    initial begin
        repeat(2) @(negedge clk);
        rst=0;
        request(3'd5);
        expect_result(2,0,0,0,0);
        request(0);
        journal_beat(0,1,1,4,0,7,2'b11,16'hbeef);
        expect_result(2,0,0,0,0);
        request(0);
        journal_beat(0,1,0,3,0,7,2'b11,16'hbeef);
        journal_beat(0,0,0,3,0,7,2'b11,16'hfeed);
        journal_beat(0,0,1,3,0,7,2'b11,16'hffff);
        expect_result(2,0,0,0,0);
        request(0);
        journal_beat(1,1,1,3,3,0,0,0);
        expect_result(2,0,0,0,0);
        request(0);
        journal_beat(0,1,1,3,0,7,2'b01,16'hfa34);
        expect_result(0,7,1,1,32'h34);
        $display("PASS private journal fault isolation: four rejected results and one canonical packet");
        $finish;
    end
    initial begin #3000; $fatal(1,"repair private fault fixture timed out"); end
endmodule

`default_nettype wire
