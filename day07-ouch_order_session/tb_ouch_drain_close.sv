`timescale 1ns/1ps
`default_nettype none

// A native endpoint can commit RX and the final logout beat on one edge.
// Model that registering edge directly, including a fault and socket drop.
module tb_ouch_drain_close;
    import ouch_wire_pkg::*;
    logic clk=0,rst=1,start_valid=0,tx_final=0;
    logic transport_up=1,replaying=0,close_transport=0;
    logic fault_after_tx=0,drop_after_tx=0;
    logic [63:0] next_sequence=41;
    session_state_t session_state=S_ACTIVE;
    command_t host_cmd='0;
    slot_view_t core_query_view='0;
    notice_t core_notice='0;
    wire result_valid;
    wire [2:0] result_status;
    wire [63:0] result_next;
    wire logout_valid,start_ready;
    always #5 clk=~clk;
    ouch_session_drain dut(
        .clk,.rst,.transport_up,.replaying,.time_tick(1'b0),.close_transport,.session_state,
        .next_sequence,.live_count(8'd0),.pending_count(8'd0),
        .start_valid,.start_ready,.start_tag(16'd1),.start_tick_limit(32'd0),
        .result_valid,.result_ready(1'b0),.result_status,.result_next,
        .host_cmd_valid(1'b0),.host_cmd,.host_logout_valid(1'b0),
        .host_query_slot(8'd0),.core_cmd_ready(1'b0),
        .core_logout_valid(logout_valid),.core_logout_ready(1'b1),.core_query_view,
        .core_tx_last_accepted(tx_final),.core_notice_valid(1'b0),.core_notice);
    always @(posedge clk) if(tx_final) begin
        next_sequence <= next_sequence+1;
        close_transport <= 1;
        if(drop_after_tx) transport_up <= 0;
        if(fault_after_tx) session_state <= S_FAULT;
    end
    initial begin
        fault_after_tx=$test$plusargs("fault");
        drop_after_tx=$test$plusargs("drop");
        repeat(2) @(negedge clk);
        rst=0;
        start_valid=1;
        @(negedge clk);
        start_valid=0;
        wait(logout_valid);
        @(posedge clk);
        @(negedge clk);
        tx_final=1;
        @(negedge clk);
        tx_final=0;
        repeat(4) @(negedge clk);
        if(!result_valid || result_next!=42 || result_status!=(fault_after_tx ? 3'd5 : 3'd0))
            $fatal(1,"false or stale close receipt status=%0d seq=%0d fault=%b",
                   result_status,result_next,fault_after_tx);
        $display("PASS independent final TX + peer commit test, fault=%b drop=%b",fault_after_tx,drop_after_tx);
        $finish;
    end
    initial begin
        #1000;
        $fatal(1,"drain test did not exit");
    end
endmodule

`default_nettype wire
