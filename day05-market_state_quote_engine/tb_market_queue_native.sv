`timescale 1ns/1ps
`default_nettype none
`include "market_codes.svh"

module tb_market_queue_native;
    localparam integer DEPTH_W=9,ID_W=3,RESPONSE_W=3+1+8+3+3+4+8+5+3+5+18+8*DEPTH_W+2*ID_W;
    logic clk=0,rst=1;
    always #2 clk=!clk;
    logic s_valid=0,s_side=0;
    logic [3:0] s_op=0;
    logic [4:0] s_seq=0,s_price=0;
    logic [2:0] s_id=0,s_new_id=0;
    logic [5:0] s_qty=0;
    wire s_ready,r_valid,o_live,o_feed_commit;
    wire [3:0] r_status;
    wire [2:0] o_epoch,o_feed_epoch;
    market_state_quote_engine #(.BANKS(1),.SLOTS(5),.LEVELS(16),.QTY_W(6),
        .SEQ_W(5),.EPOCH_W(3),.TAG_W(8)) native (
        .clk,.rst,.tick(1'b0),.s_valid,.s_ready,.s_instrument(1'b0),.s_op,.s_seq,.s_id,
        .s_new_id,.s_side,.s_price,.s_qty,.s_stat_index(4'b0),.s_tag(8'b0),.r_valid,.r_ready(1'b1),
        .r_instrument(),.r_op(),.r_seq(),.r_id(),.r_tag(),.r_status,.r_mode(),.r_next_seq(),.r_epoch(),
        .r_present(),.r_side(),.r_price(),.r_qty(),.r_count(),.r_stat(),.r_bid_present(),.r_ask_present(),
        .r_bid(),.r_ask(),.r_bid_qty(),.r_ask_qty(),.r_bid_count(),.r_ask_count(),
        .q_valid(),.q_ready(1'b1),.q_instrument(),.q_active(),.q_epoch(),.q_revision(),
        .q_bid(),.q_ask(),.q_size(),.q_reason(),.q_current(),.o_live,.o_eligible(),
        .o_up_pressure(),.o_down_pressure(),.o_epoch,.o_feed_commit,.o_feed_epoch
    );

    logic query=0;
    logic [2:0] query_id=0,query_epoch=0;
    logic [3:0] query_generation=0;
    wire q_ready,m_valid,synchronized_books;
    wire [31:0] lost_witnesses;
    wire [RESPONSE_W-1:0] m_response;
    market_queue_position #(.BANKS(1),.SLOTS(5),.LEVELS(16),.QTY_W(6),.SEQ_W(5),
        .EPOCH_W(3),.GEN_W(4),.RUN_W(8),.TAG_W(8)) tap (
        .clk,.rst,.run_identity(8'h51),.book_live(o_live),.book_epochs(o_epoch),
        .x_valid(o_feed_commit),.x_instrument(1'b0),.x_op(s_op),.x_seq(s_seq),.x_epoch(o_feed_epoch),
        .x_id(s_id),.x_new_id(s_new_id),.x_side(s_side),.x_price(s_price),.x_quantity(s_qty),
        .snapshot_ordered(1'b0),.lost_witnesses,.synchronized_books,
        .q_valid(query),.q_ready,.q_instrument(1'b0),.q_run(8'h51),
        .q_epoch(query_epoch),.q_id(query_id),.q_generation(query_generation),.q_tag(8'h55),
        .m_valid,.m_ready(1'b1),.m_response
    );

    task automatic feed(input logic [3:0] op,input logic [4:0] seq,
                        input logic [2:0] id,new_id,input logic side,input logic [5:0] qty,
                        input logic [3:0] verdict);
        @(negedge clk);
        {s_valid,s_op,s_seq,s_id,s_new_id,s_side,s_price,s_qty}={1'b1,op,seq,id,new_id,side,5'd7,qty};
        @(posedge clk);
        if(!s_ready || o_feed_commit!==(verdict==0))
            $fatal(1,"witness and native command handshake disagree");
        @(negedge clk);
        s_valid=0;
        if(!r_valid || r_status!==verdict)
            $fatal(1,"unexpected native command result");
    endtask

    task automatic attempt(input logic [2:0] id,epoch,input logic [3:0] generation);
        @(negedge clk);
        {query,query_id,query_epoch,query_generation}={1'b1,id,epoch,generation};
        @(posedge clk);
        if(!q_ready) $fatal(1,"native position query held");
        @(negedge clk);
        query=0;
        if(!m_valid) $fatal(1,"native queue receipt missing");
    endtask

    task automatic expect_position(input logic [2:0] id,input logic [4:0] seq,
        input logic [1:0] state,input logic [5:0] leaves,
        input logic [8:0] aq_low,aq_high,input logic [2:0] count_low,count_high,
        input logic [8:0] trades_low,trades_high,cancels_low,cancels_high,moves_low,moves_high);
        attempt(id,1,0);
        if(m_response !== {3'd0,1'b0,8'h51,3'd1,id,4'd1,8'h55,seq,state,1'b0,5'd7,
             leaves,6'd0,6'd0,aq_low,aq_high,count_low,count_high,
             trades_low,trades_high,cancels_low,cancels_high,moves_low,moves_high})
            $fatal(1,"incorrect native queue attribution for ID %0d: %h",id,m_response);
    endtask

    initial begin
        repeat(2) @(negedge clk);
        rst=0;
        feed(`MOP_SNAP_BEGIN,28,0,0,0,0,0);
        feed(`MOP_SNAP_ADD,29,0,0,0,8,0);
        feed(`MOP_SNAP_ADD,30,1,0,0,6,0);
        feed(`MOP_SNAP_END,31,0,0,0,0,0);
        expect_position(1,31,0,6,0,8,0,1,0,0,0,0,0,0);
        feed(`MOP_ADD,0,2,0,0,5,0);
        expect_position(2,0,0,5,14,14,2,2,0,0,0,0,0,0);
        feed(`MOP_CANCEL,1,0,0,0,3,0);
        feed(`MOP_EXECUTE,2,0,0,0,5,0);
        expect_position(2,2,0,5,6,6,1,1,5,5,3,3,0,0);
        feed(`MOP_REPLACE,3,1,3,1,4,0);
        expect_position(2,3,0,5,0,0,0,0,5,5,3,3,6,6);
        expect_position(3,3,0,4,5,5,1,1,0,0,0,0,0,0);
        expect_position(1,3,3,0,0,0,0,0,0,5,0,3,0,0);
        feed(`MOP_HEARTBEAT,5,0,0,0,0,`ME_GAP);
        attempt(2,1,1);
        if(synchronized_books || lost_witnesses || m_response[RESPONSE_W-1-:3]!=3)
            $fatal(1,"a rejected native gap was tapped or failed to fence");
        feed(`MOP_SNAP_BEGIN,5,0,0,0,0,0);
        feed(`MOP_SNAP_ADD,6,2,0,0,7,0);
        feed(`MOP_SNAP_END,7,0,0,0,0,0);
        attempt(2,2,1);
        if(m_response[RESPONSE_W-1-:3]!=6)
            $fatal(1,"snapshot reuse accepted an old generation");
        $display("PASS native price-time witness: bounded snapshot, exact live queue, trade/cancel/replace and stale reuse");
        $finish;
    end

    initial begin #4000; $fatal(1,"native queue attribution timeout"); end
endmodule

`default_nettype wire
