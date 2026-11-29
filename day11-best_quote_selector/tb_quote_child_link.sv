`timescale 1ns/1ps
`default_nettype none

module tb_quote_child_link;
    localparam integer VENUES=2, INSTRUMENTS=1, RES_SLOTS=3, TOKEN_W=5,
                       RUN_W=8, PROOF_W=5, TAG_W=8, PRICE_W=10, QTY_W=6,
                       FEE_W=4, SEQ_W=5, TIME_W=7, INST_W=1, VENUE_W=2, SLOT_W=2;
    localparam integer CHILD_W=VENUE_W+PRICE_W+QTY_W+FEE_W+SEQ_W+TIME_W;
    localparam integer TX_W=RUN_W+SLOT_W+TOKEN_W+TAG_W+INST_W+1+CHILD_W;
    localparam integer TOTAL_W=QTY_W+$clog2(VENUES);
    localparam integer PARENT_W=RUN_W+SLOT_W+TOKEN_W+TAG_W+INST_W+1+5*TOTAL_W+VENUES*(4+QTY_W);
    localparam integer EVIDENCE_W=3+RUN_W+SLOT_W+TOKEN_W+VENUE_W+PROOF_W+2+QTY_W;

    logic clk=0,rst=1;
    always #2 clk=!clk;
    logic [TIME_W-1:0] now_tick=0;
    always @(posedge clk) if(!rst) now_tick<=now_tick+1'b1;

    logic cmd_valid=0;
    logic [VENUE_W-1:0] command_venue=0;
    logic [SEQ_W-1:0] command_sequence=0;
    logic [PRICE_W-1:0] command_price=0;
    logic [QTY_W-1:0] command_quantity=0;
    wire cmd_ready,ack_valid;
    wire [3:0] ack_code;
    logic query_valid=0,result_ready=0;
    logic [TOTAL_W-1:0] query_quantity=0;
    wire query_ready,result_valid;
    wire [3:0] result_status;
    wire [2:0] result_reservation;
    wire [VENUE_W-1:0] result_count;
    wire [TOTAL_W-1:0] result_quantity;
    wire [SLOT_W-1:0] result_slot;
    wire [TOKEN_W-1:0] result_generation;
    logic action_valid=0;
    logic [SLOT_W-1:0] action_slot=0;
    logic [TOKEN_W-1:0] action_generation=0;
    wire action_ready,grant_valid,grant_ready,grant_applicable,grant_buy;
    wire [TAG_W-1:0] grant_tag;
    wire [SLOT_W-1:0] grant_slot;
    wire [TOKEN_W-1:0] grant_generation;
    wire [INST_W-1:0] grant_instrument;
    wire [VENUES*CHILD_W-1:0] grant_children;
    wire [31:0] dispatched_total,revoked_grants;

    quote_reserved_sweep #(
        .INSTRUMENTS(INSTRUMENTS),.VENUES(VENUES),.PRICE_W(PRICE_W),.QTY_W(QTY_W),
        .TIME_W(TIME_W),.SEQ_W(SEQ_W),.TAG_W(TAG_W),.FEE_W(FEE_W),.EPOCH_W(4),
        .RES_SLOTS(RES_SLOTS),.REV_W(6),.TOKEN_W(TOKEN_W)
    ) native (
        .clk,.rst,.now_tick,.cmd_valid,.cmd_ready,.cmd_op(3'd0),.cmd_instrument(1'b0),
        .cmd_venue(command_venue),.cmd_sequence(command_sequence),
        .cmd_bid_price(10'd0),.cmd_ask_price(command_price),
        .cmd_bid_qty(6'd0),.cmd_ask_qty(command_quantity),.cmd_tag(8'h51),
        .ack_valid,.ack_ready(1'b1),.ack_code,.ack_tag(),
        .cfg_valid(1'b0),.cfg_ready(),.cfg_venue(2'b0),.cfg_enabled(1'b0),.cfg_cap(6'b0),.cfg_fee(4'sd0),
        .cfg_error(),.commit_valid(1'b0),.commit_ready(),.policy_epoch(),
        .query_valid,.query_ready,.query_instrument(1'b0),.query_tag(8'h71),.query_buy(1'b1),
        .query_quantity,.query_limit(10'd200),.query_max_age(7'd45),.query_venues(2'b11),
        .query_all_or_none(1'b1),.query_ttl(7'd30),.result_valid,.result_ready,.result_status,
        .result_tag(),.result_tick(),.result_epoch(),.result_eligible(),.result_stale(),.result_count,
        .result_quantity,.result_value(),.result_children(),.result_reservation,.result_slot,
        .result_generation,.result_expires(),
        .action_valid,.action_ready,.action_claim(1'b1),.action_tag(8'h92),.action_slot,.action_generation,
        .grant_valid,.grant_ready,.grant_applicable,.grant_status(),.grant_claim(),.grant_tag,.grant_slot,
        .grant_generation,.grant_instrument,.grant_buy,.grant_children,.reservation_count(),
        .reserved_total(),.dispatched_total,.released_total(),.invalidated_total(),.revoked_grants
    );

    logic [VENUES-1:0] tx_ready=2'b10;
    wire [VENUES-1:0] tx_valid,tx_applicable,venue_uncertain,venue_fault;
    wire [VENUES*TX_W-1:0] tx_payload;
    logic e_valid=0,parent_ready=0;
    logic [SLOT_W-1:0] first_slot;
    logic [TOKEN_W-1:0] first_generation;
    logic [PROOF_W-1:0] e_serial=0;
    logic [1:0] e_operation=0;
    logic [QTY_W-1:0] e_filled=0;
    wire e_ready,evidence_valid,parent_valid;
    wire [EVIDENCE_W-1:0] evidence_reply;
    wire [PARENT_W-1:0] parent_summary;
    wire [1:0] intake_status;
    quote_child_coordinator #(
        .INSTRUMENTS(INSTRUMENTS),.VENUES(VENUES),.BUNDLES(1),.RES_SLOTS(RES_SLOTS),
        .TOKEN_W(TOKEN_W),.RUN_W(RUN_W),.PROOF_W(PROOF_W),.TAG_W(TAG_W),.PRICE_W(PRICE_W),
        .QTY_W(QTY_W),.FEE_W(FEE_W),.SEQ_W(SEQ_W),.TIME_W(TIME_W)
    ) coordinator (
        .clk,.rst,.run_identity(8'h42),.now_tick,.grant_valid,.grant_ready,.grant_applicable,
        .grant_slot,.grant_generation,.grant_tag,.grant_instrument,.grant_buy,.grant_children,
        .send_lifetime(7'd9),.proof_lifetime(7'd5),.intake_status,.tx_valid,.tx_ready,.tx_applicable,.tx_payload,
        .e_valid,.e_ready,.e_run(8'h42),.e_slot(first_slot),.e_generation(first_generation),
        .e_venue(2'd1),.e_serial,.e_operation,.e_filled,.evidence_valid,.evidence_ready(1'b1),
        .evidence_reply,.parent_valid,.parent_ready,.parent_summary,.venue_uncertain,.venue_fault
    );

    integer issued=0;
    always @(posedge clk) if(!rst) begin
        if(tx_valid[0] && tx_ready[0] && tx_applicable[0])
            $fatal(1,"expired or revoked child went to venue zero");
        if(tx_valid[1] && tx_ready[1] && tx_applicable[1]) begin
            if(tx_payload[TX_W+CHILD_W-1-:VENUE_W]!=2'd1 ||
               tx_payload[TX_W+FEE_W+SEQ_W+TIME_W+:QTY_W]!=6'd5)
                $fatal(1,"wrong native child on venue one");
            issued++;
        end
    end

    task automatic replace_quote(input logic [VENUE_W-1:0] venue,
                                 input logic [SEQ_W-1:0] seq,
                                 input logic [PRICE_W-1:0] price,
                                 input logic [QTY_W-1:0] quantity);
        @(negedge clk);
        {cmd_valid,command_venue,command_sequence,command_price,command_quantity}=
            {1'b1,venue,seq,price,quantity};
        @(posedge clk);
        if(!cmd_ready) $fatal(1,"quote command not accepted");
        @(negedge clk);
        cmd_valid=0;
        if(!ack_valid || ack_code!=0) $fatal(1,"quote command not applied");
    endtask

    task automatic reserve(input logic [TOTAL_W-1:0] quantity, input logic [3:0] status,
                           input logic [2:0] booked, input logic [VENUE_W-1:0] children);
        @(negedge clk);
        {query_valid,query_quantity}={1'b1,quantity};
        @(posedge clk);
        if(!query_ready) $fatal(1,"native query did not transfer");
        @(negedge clk);
        query_valid=0;
        while(!result_valid) @(negedge clk);
        if({result_status,result_reservation,result_count,result_quantity} !==
            {status,booked,children,(booked==0 ? quantity : TOTAL_W'(0))})
            $fatal(1,"unexpected native booking status=%0d reservation=%0d count=%0d qty=%0d",
                      result_status,result_reservation,result_count,result_quantity);
        {action_slot,action_generation}={result_slot,result_generation};
        result_ready=1;
        @(negedge clk);
        result_ready=0;
    endtask

    task automatic claim;
        action_valid=1;
        @(posedge clk);
        if(!action_ready) $fatal(1,"native claim not accepted");
        @(negedge clk);
        action_valid=0;
    endtask

    task automatic note(input logic [PROOF_W-1:0] serial_num,
                        input logic [1:0] op, input logic [QTY_W-1:0] fills);
        @(negedge clk);
        {e_valid,e_serial,e_operation,e_filled}={1'b1,serial_num,op,fills};
        @(posedge clk);
        if(!e_ready) $fatal(1,"venue evidence not accepted");
        @(negedge clk);
        e_valid=0;
        if(!evidence_valid || evidence_reply[EVIDENCE_W-1-:3]!=0)
            $fatal(1,"venue evidence not applied");
    endtask

    initial begin
        repeat(2) @(negedge clk);
        rst=0;
        replace_quote(0,1,101,7);
        replace_quote(1,1,102,5);
        reserve(12,0,0,2);
        {first_slot,first_generation}={action_slot,action_generation};
        claim();
        wait(issued==1);
        @(negedge clk);
        note(1,0,2);
        note(2,3,2);
        if(venue_uncertain!=2'b10 || parent_valid) $fatal(1,"ambiguity did not isolate venue one");
        repeat(7) @(negedge clk);
        if(!tx_valid[0] || tx_applicable[0] || parent_valid)
            $fatal(1,"stalled expired child or unresolved parent lost");
        note(3,1,4);
        wait(parent_valid);
        @(negedge clk);
        if(parent_summary!=={8'h42,first_slot,first_generation,8'h92,1'b0,1'b1,
                             7'd12,7'd5,7'd4,7'd7,7'd0,2'b10,3'd4,3'd6,6'd4,6'd0})
            $fatal(1,"wrong native partial settlement %h",parent_summary);
        if(dispatched_total!=1 || venue_uncertain || venue_fault)
            $fatal(1,"qualified parent dispatch or clear did not settle");

        // The original grants stay charged against the old quotes even
        // after this downstream partial outcome.
        reserve(1,3,1,0);
        replace_quote(0,2,101,7);
        reserve(7,0,0,1);
        claim();
        if(!grant_valid || !grant_applicable || grant_ready)
            $fatal(1,"expected still-applicable grant blocked by full coordinator");
        replace_quote(0,3,100,7);
        if(revoked_grants!=1 || dispatched_total!=1)
            $fatal(1,"revoked native grant incorrectly entered the coordinator");
        {parent_ready,tx_ready}={1'b1,2'b11};
        repeat(4) @(negedge clk);
        if(parent_valid || tx_valid || issued!=1 || intake_status!=1)
            $fatal(1,"unexpected retry or retained reports");
        $display("PASS native reservation link: 12 charged, 5 handed off, 4 filled, 7 expired, stale grant drained");
        $finish;
    end

    initial begin #6000; $fatal(1,"native child integration timeout"); end
endmodule

`default_nettype wire
