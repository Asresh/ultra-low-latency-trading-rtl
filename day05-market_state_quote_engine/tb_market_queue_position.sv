`timescale 1ns/1ps
`default_nettype none

module tb_market_queue_position #(
    parameter integer BANKS=2,SLOTS=5
);
    localparam integer LEVELS=16,QTY_W=6,SEQ_W=5,EPOCH_W=3,GEN_W=4,RUN_W=8,TAG_W=8;
    localparam integer BANK_W=$clog2(BANKS+1),ID_W=$clog2(SLOTS+1),PRICE_W=$clog2(LEVELS+1),DEPTH_W=QTY_W+ID_W;
    localparam integer REQ_W=BANK_W+RUN_W+EPOCH_W+ID_W+GEN_W+TAG_W;
    localparam integer X_W=BANK_W+4+SEQ_W+EPOCH_W+2*ID_W+PRICE_W+QTY_W+2;
    localparam integer RESP_W=3+REQ_W+SEQ_W+3+PRICE_W+3*QTY_W+8*DEPTH_W+2*ID_W;
    logic clk=0,rst=1;
    always #2 clk=!clk;
    logic [RUN_W-1:0] run_identity=0;
    logic [BANKS-1:0] book_live=0;
    logic [BANKS*EPOCH_W-1:0] book_epochs=0;
    logic x_valid=0,q_valid=0,m_ready=0;
    logic [X_W-1:0] event_word=0;
    logic [REQ_W-1:0] query_word=0;
    wire [BANK_W-1:0] x_instrument,q_instrument;
    wire [3:0] x_op;
    wire [SEQ_W-1:0] x_seq;
    wire [EPOCH_W-1:0] x_epoch,q_epoch;
    wire [ID_W-1:0] x_id,x_new_id,q_id;
    wire x_side,snapshot_ordered;
    wire [PRICE_W-1:0] x_price;
    wire [QTY_W-1:0] x_quantity;
    wire [RUN_W-1:0] q_run;
    wire [GEN_W-1:0] q_generation;
    wire [TAG_W-1:0] q_tag;
    wire q_ready,m_valid;
    wire [RESP_W-1:0] m_response;
    wire [BANKS-1:0] synchronized_books;
    wire [31:0] lost_witnesses;

    assign {x_instrument,x_op,x_seq,x_epoch,x_id,x_new_id,x_side,x_price,x_quantity,snapshot_ordered}=event_word;
    assign {q_instrument,q_run,q_epoch,q_id,q_generation,q_tag}=query_word;
    wire [2:0] reply_code=m_response[RESP_W-1-:3];
    wire [DEPTH_W-1:0] ahead_min=m_response[7*DEPTH_W+2*ID_W+:DEPTH_W];
    wire [DEPTH_W-1:0] ahead_max=m_response[6*DEPTH_W+2*ID_W+:DEPTH_W];
    wire [DEPTH_W-1:0] trade_max=m_response[4*DEPTH_W+:DEPTH_W];
    wire [DEPTH_W-1:0] cancel_max=m_response[2*DEPTH_W+:DEPTH_W];

    market_queue_position #(
        .BANKS(BANKS),.SLOTS(SLOTS),.LEVELS(LEVELS),.QTY_W(QTY_W),.SEQ_W(SEQ_W),.EPOCH_W(EPOCH_W),
        .GEN_W(GEN_W),.RUN_W(RUN_W),.TAG_W(TAG_W)
    ) dut (.*);

    initial begin
        string vectors,wave;
        integer fd,fields,cycles,reads,held_reads;
        logic want_q,want_m,held,query_held;
        logic [RESP_W-1:0] want_response,last_response;
        logic [REQ_W-1:0] last_query;
        logic [BANKS-1:0] want_live;
        logic [31:0] want_lost;
        if(!$value$plusargs("vectors=%s",vectors)) $fatal(1,"missing queue position vectors");
        if($value$plusargs("wave=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(0,tb_market_queue_position);
        end
        fd=$fopen(vectors,"r");
        if(!fd) $fatal(1,"could not open queue position vectors");
        {cycles,reads,held_reads,held,query_held}='0;
        @(negedge clk);
        fields=$fscanf(fd,"%h %h %h %h %h %h %h %h %h %h %h %h %h %h",rst,run_identity,
             book_live,book_epochs,x_valid,event_word,q_valid,query_word,m_ready,
             want_q,want_m,want_response,want_lost,want_live);
        while(fields==14) begin
            @(posedge clk);
            if({q_ready,m_valid}!=={want_q,want_m} || (m_valid && m_response!==want_response) ||
               (!rst && {lost_witnesses,synchronized_books}!=={want_lost,want_live}))
                $fatal(1,"queue position cycle=%0d q=%b/%b m=%b/%b reply=%h/%h lost=%0d/%0d sync=%b/%b",
                       cycles,q_ready,want_q,m_valid,want_m,m_response,want_response,
                       lost_witnesses,want_lost,synchronized_books,want_live);
            if(!rst && held && (!m_valid || m_response!==last_response))
                $fatal(1,"held queue response changed");
            if(!rst && query_held && (!q_valid || query_word!==last_query))
                $fatal(1,"test changed a stalled query");
            held=m_valid && !m_ready;
            query_held=q_valid && !q_ready && !rst;
            {last_response,last_query}={m_response,query_word};
            held_reads+=int'(held);
            reads+=int'(m_valid && m_ready);
            cycles++;
            @(negedge clk);
            fields=$fscanf(fd,"%h %h %h %h %h %h %h %h %h %h %h %h %h %h",rst,run_identity,
                 book_live,book_epochs,x_valid,event_word,q_valid,query_word,m_ready,
                 want_q,want_m,want_response,want_lost,want_live);
        end
        if(fields>0 || !$feof(fd) || !reads || !held_reads)
            $fatal(1,"incomplete queue position exercise");
        $display("PASS queue position banks=%0d slots=%0d cycles=%0d responses=%0d stalls=%0d",
                 BANKS,SLOTS,cycles,reads,held_reads);
        $fclose(fd);
        $finish;
    end
endmodule

`default_nettype wire
