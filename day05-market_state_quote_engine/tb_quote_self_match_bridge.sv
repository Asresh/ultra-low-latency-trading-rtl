`timescale 1ns/1ps
`default_nettype none

// One real quote bridge shares a guard with a second strategy's working ask.
module tb_quote_self_match_bridge;
    logic clk=0,rst=1;
    always #5 clk=!clk;

    logic intent=0,rearm=0;
    wire intent_ready,action,action_ready,applicable,cancel,ask;
    wire [3:0] order_generation,request_id;
    wire [11:0] price;
    wire [7:0] size;
    wire [1:0] bridge_rejected;
    logic [3:0] reply_generation,reply_request;
    wire grant_valid,grant_ask;
    wire [2:0] grant_status;
    wire [15:0] grant_tag;
    wire bridge_reply=grant_valid && grant_tag==16'hb001;
    logic bridge_ack=0,bridge_ack_ok=0,bridge_ack_ask=0;
    logic [3:0] bridge_ack_generation=0,bridge_ack_request=0,bridge_guard_generation=0;
    logic [1:0] bridge_guard_slot=0;
    quote_order_bridge #(
        .INSTRUMENTS(1),.PRICE_W(12),.QTY_W(8),.EPOCH_W(2),.GEN_W(4),.REQUEST_W(4)
    ) bridge (
        .clk,.rst,.s_valid(intent),.s_ready(intent_ready),.s_instrument(1'b0),.s_active(1'b1),
        .s_current(1'b1),.s_epoch(2'd1),.s_bid(12'd101),.s_ask(12'd104),.s_size(8'd7),
        .eligible(1'b1),.epoch(2'd1),
        .m_valid(action),.m_ready(action_ready),.m_applicable(applicable),.m_cancel(cancel),
        .m_instrument(),.m_ask(ask),.m_generation(order_generation),.m_request(request_id),
        .m_epoch(),.m_price(price),.m_size(size),
        .ack_valid(bridge_ack),.ack_ready(),.ack_cancel(1'b0),.ack_instrument(1'b0),
        .ack_ask(bridge_ack_ask),.ack_generation(bridge_ack_generation),.ack_request(bridge_ack_request),
        .ack_ok(bridge_ack_ok),.rearm_valid(rearm),.rearm_instrument(1'b0),
        .rejected(bridge_rejected),.exhausted(),.stale_intents(),.bad_intents(),
        .aborted_adds(),.stale_acks()
    );

    logic ext_valid=0,proof=0;
    logic [1:0] proof_op=0;
    wire admit_ready,proof_ready,proof_reply;
    wire [1:0] proof_status,grant_slot,blocker;
    wire [3:0] guard_generation;
    wire [2:0] active_slots,confirmed_slots;
    assign action_ready=!ext_valid && (admit_ready || !applicable);
    quote_self_match_guard #(
        .SLOTS(3),.INSTRUMENTS(1),.VENUES(1),.GROUP_W(2),.PRICE_W(12),.QTY_W(8),.GEN_W(4)
    ) guard (
        .clk,.rst,.s_valid(ext_valid || (action && applicable && !cancel)),.s_ready(admit_ready),
        .s_slot(ext_valid ? 2'd0 : ask ? 2'd2 : 2'd1),.s_instrument(1'b0),
        .s_venue(1'b0),.s_group(2'd1),.s_ask(ext_valid || ask),
        .s_price(ext_valid ? 12'd100 : price),.s_quantity(ext_valid ? 8'd9 : size),
        .s_tag(ext_valid ? 16'ha001 : 16'hb001),
        .m_valid(grant_valid),.m_ready(1'b1),.m_status(grant_status),.m_slot(grant_slot),
        .m_instrument(),.m_venue(),.m_group(),.m_ask(grant_ask),.m_price(),.m_quantity(),
        .m_tag(grant_tag),.m_generation(guard_generation),.m_blocker(blocker),.m_blocker_generation(),
        .m_blocker_price(),.m_blocker_confirmed(),
        .e_valid(proof || (bridge_ack && bridge_ack_ok)),.e_ready(proof_ready),
        .e_op(proof ? proof_op : 2'd0),.e_slot(proof ? 2'd0 : bridge_guard_slot),
        .e_generation(proof ? 4'd1 : bridge_guard_generation),
        .a_valid(proof_reply),.a_ready(1'b1),.a_status(proof_status),.a_op(),.a_slot(),
        .a_generation(),.a_before(),.a_after(),.active_slots,.confirmed_slots
    );

    integer held_off=0,admitted_bid=0,admitted_ask=0;
    always @(posedge clk) begin
        if(!rst && action && action_ready && applicable) begin
            if(cancel) $fatal(1,"unexpected cancel in bridge handoff fixture");
            {reply_generation,reply_request}<={order_generation,request_id};
        end
        // Local denials complete without a wire send. The simulated venue
        // confirms successful sends one edge later with both identities.
        bridge_ack<=!rst && bridge_reply;
        if(!rst && bridge_reply) begin
            {bridge_ack_ask,bridge_ack_generation,bridge_ack_request}<=
                {grant_ask,reply_generation,reply_request};
            {bridge_ack_ok,bridge_guard_slot,bridge_guard_generation}<=
                {grant_status==0,grant_slot,guard_generation};
            if(grant_status==4 && !grant_ask && grant_slot==1 && blocker==0)
                held_off<=held_off+1;
            else if(grant_status==0 && grant_ask && grant_slot==2)
                admitted_ask<=admitted_ask+1;
            else if(grant_status==0 && !grant_ask && grant_slot==1)
                admitted_bid<=admitted_bid+1;
            else
                $fatal(1,"bad bridge guard handoff status=%d slot=%d",grant_status,grant_slot);
        end
    end

    task automatic settle_external(input logic [1:0] op);
        @(negedge clk);
        {proof,proof_op}={1'b1,op};
        @(posedge clk);
        if(!proof_ready) $fatal(1,"external evidence not accepted");
        @(negedge clk);
        proof=0;
        if(!proof_reply || proof_status!=0)
            $fatal(1,"external evidence refused");
    endtask

    initial begin
        repeat(2) @(negedge clk);
        rst=0;
        ext_valid=1;
        @(posedge clk);
        if(!admit_ready) $fatal(1,"external quote not accepted");
        @(negedge clk);
        ext_valid=0;
        if(!grant_valid || grant_status!=0 || grant_slot!=0)
            $fatal(1,"external order failed to reserve");
        settle_external(0);
        if(!confirmed_slots[0]) $fatal(1,"external ask did not become live");
        intent=1;
        @(posedge clk);
        if(!intent_ready) $fatal(1,"bridge quote not accepted");
        @(negedge clk);
        intent=0;
        repeat(12) @(negedge clk);
        if(held_off!=1 || admitted_bid!=0 || admitted_ask!=1 || bridge_rejected!=2'b01)
            $fatal(1,"crossing bid reached the venue or safe ask failed to progress");
        settle_external(2);
        rearm=1;
        @(negedge clk);
        rearm=0;
        repeat(12) @(negedge clk);
        if(held_off!=1 || admitted_bid!=1 || admitted_ask!=1 ||
           active_slots!=3'b110 || confirmed_slots!=3'b110)
            $fatal(1,"qualified retry failed after independent close");
        $display("PASS real quote bridge: one own-order block and one defensible retry after confirmed close");
        $finish;
    end

    initial begin #10000; $fatal(1,"self-match bridge handoff timeout"); end
endmodule

`default_nettype wire
