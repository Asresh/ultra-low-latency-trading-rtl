`timescale 1ns/1ps
`default_nettype none
`include "market_codes.svh"

// A committed-feed tap. A row's possible predecessor set contains the
// definite predecessors plus unordered snapshot peers at the same price.
module market_queue_position #(
    parameter integer BANKS=2,
    parameter integer SLOTS=16,
    parameter integer LEVELS=32,
    parameter integer QTY_W=12,
    parameter integer SEQ_W=16,
    parameter integer EPOCH_W=8,
    parameter integer GEN_W=32,
    parameter integer RUN_W=32,
    parameter integer TAG_W=16,
    localparam integer BANK_W=$clog2(BANKS+1),
    localparam integer ID_W=$clog2(SLOTS+1),
    localparam integer PRICE_W=$clog2(LEVELS+1),
    localparam integer DEPTH_W=QTY_W+ID_W,
    localparam integer RESP_W=3+BANK_W+RUN_W+EPOCH_W+ID_W+GEN_W+TAG_W+SEQ_W+
                              3+PRICE_W+3*QTY_W+8*DEPTH_W+2*ID_W
) (
    input wire clk,rst,
    input wire [RUN_W-1:0] run_identity,
    input wire [BANKS-1:0] book_live,
    input wire [BANKS*EPOCH_W-1:0] book_epochs,
    input wire x_valid,
    input wire [BANK_W-1:0] x_instrument,
    input wire [3:0] x_op,
    input wire [SEQ_W-1:0] x_seq,
    input wire [EPOCH_W-1:0] x_epoch,
    input wire [ID_W-1:0] x_id,x_new_id,
    input wire x_side,
    input wire [PRICE_W-1:0] x_price,
    input wire [QTY_W-1:0] x_quantity,
    input wire snapshot_ordered,
    output logic [31:0] lost_witnesses,
    output wire [BANKS-1:0] synchronized_books,

    input wire q_valid,
    output wire q_ready,
    input wire [BANK_W-1:0] q_instrument,
    input wire [RUN_W-1:0] q_run,
    input wire [EPOCH_W-1:0] q_epoch,
    input wire [ID_W-1:0] q_id,
    input wire [GEN_W-1:0] q_generation,
    input wire [TAG_W-1:0] q_tag,
    output wire m_valid,
    input wire m_ready,
    output logic [RESP_W-1:0] m_response
);
    localparam integer BANK_INDEX_W=BANKS>1 ? $clog2(BANKS) : 1;
    localparam integer SLOT_W=SLOTS>1 ? $clog2(SLOTS) : 1;
    localparam integer EXTRA_W=SEQ_W+3+PRICE_W+3*QTY_W+8*DEPTH_W+2*ID_W;
    localparam logic [1:0] NO_BOOK=0, SNAPSHOT=1, TRACKING=2;
    localparam logic [1:0] WORKING=0, FILLED=1, REMOVED=2, MOVED=3;
    localparam logic [2:0] OK=0,BAD_ADDRESS=1,WRONG_RUN=2,FENCED=3,WRONG_EPOCH=4,
                           ABSENT=5,WRONG_GENERATION=6;

    logic [RUN_W-1:0] active_run;
    logic pending;
    wire [BANKS-1:0] malformed;
    wire [RESP_W-1:0] view [0:BANKS-1];
    wire q_key=int'(q_instrument)<BANKS;
    wire [BANK_INDEX_W-1:0] q_bank=q_key ? BANK_INDEX_W'(q_instrument) : '0;
    wire q_slot_legal=int'(q_id)<SLOTS;
    wire [SLOT_W-1:0] q_slot=q_slot_legal ? SLOT_W'(q_id) : '0;
    wire x_key=int'(x_instrument)<BANKS;
    wire x_origin_legal=int'(x_id)<SLOTS;
    wire x_replacement_legal=int'(x_new_id)<SLOTS;
    wire [SLOT_W-1:0] origin=x_origin_legal ? SLOT_W'(x_id) : '0;
    wire replacing=x_op==`MOP_REPLACE;
    wire [SLOT_W-1:0] target=replacing ?
                (x_replacement_legal ? SLOT_W'(x_new_id) : '0) : origin;
    wire inserting=x_op==`MOP_ADD || x_op==`MOP_SNAP_ADD || replacing;
    wire canceling=x_op==`MOP_CANCEL || x_op==`MOP_DELETE;
    wire executing=x_op==`MOP_EXECUTE;
    wire changes_existing=canceling || executing || replacing;

    assign q_ready=!rst && (!pending || m_ready);
    assign m_valid=!rst && pending;

    for(genvar bank=0;bank<BANKS;bank=bank+1) begin : books
        logic [1:0] mode;
        logic [EPOCH_W-1:0] epoch;
        logic [SEQ_W-1:0] expected,as_of;
        logic trusted_order;
        logic [SLOTS-1:0] live,shown,side_bits;
        logic [GEN_W-1:0] generations [0:SLOTS-1];
        logic [PRICE_W-1:0] prices [0:SLOTS-1];
        logic [QTY_W-1:0] leaves [0:SLOTS-1], own_traded [0:SLOTS-1], own_canceled [0:SLOTS-1];
        logic [1:0] why [0:SLOTS-1];
        logic [SLOTS-1:0] sure [0:SLOTS-1], possible [0:SLOTS-1];
        logic [DEPTH_W-1:0] volume_min [0:SLOTS-1], volume_max [0:SLOTS-1];
        logic [ID_W-1:0] rank_min [0:SLOTS-1], rank_max [0:SLOTS-1];
        logic [DEPTH_W-1:0] traded_min [0:SLOTS-1], traded_max [0:SLOTS-1];
        logic [DEPTH_W-1:0] canceled_min [0:SLOTS-1], canceled_max [0:SLOTS-1];
        logic [DEPTH_W-1:0] moved_min [0:SLOTS-1], moved_max [0:SLOTS-1];
        wire [EPOCH_W-1:0] context_epoch=book_epochs[bank*EPOCH_W+:EPOCH_W];
        wire incoming=x_valid && x_instrument==BANK_W'(bank);
        wire starting=incoming && active_run!=0 && x_op==`MOP_SNAP_BEGIN;
        wire snapshot_op=x_op==`MOP_SNAP_ADD || x_op==`MOP_SNAP_END;
        wire grammar=(x_op<=`MOP_HEARTBEAT && mode==TRACKING) || (snapshot_op && mode==SNAPSHOT);
        wire metadata=active_run!=0 && grammar && epoch==x_epoch && expected==x_seq;
        wire insert_ok=!inserting || (x_origin_legal && (!replacing || x_replacement_legal) &&
                     !live[target] && !(&generations[target]) && int'(x_price)<LEVELS && x_quantity!=0);
        wire remove_ok=!changes_existing || (x_origin_legal && live[origin] &&
                     (!executing || (x_quantity!=0 && x_quantity<=leaves[origin])) &&
                     (x_op!=`MOP_CANCEL || (x_quantity!=0 && x_quantity<leaves[origin])));
        wire apply=incoming && metadata && insert_ok && remove_ok;
        assign malformed[bank]=incoming && !starting && !apply;
        assign synchronized_books[bank]=!rst && active_run!=0 && mode==TRACKING &&
                                       book_live[bank] && context_epoch==epoch;

        wire removes_whole=apply && (x_op==`MOP_DELETE || replacing ||
                                    (executing && x_quantity==leaves[origin]));
        wire [QTY_W-1:0] delta=x_op==`MOP_DELETE || replacing ? leaves[origin] : x_quantity;
        wire chosen_side=replacing ? side_bits[origin] : x_side;
        wire unordered=x_op==`MOP_SNAP_ADD && !trusted_order;
        logic [SLOTS-1:0] predecessors;
        logic [DEPTH_W-1:0] predecessor_qty;
        logic [ID_W-1:0] predecessor_count;
        logic [2:0] status;
        logic [EXTRA_W-1:0] details;

        always @* begin : age_and_depth
            {predecessors,predecessor_qty,predecessor_count}='0;
            for(integer row=0;row<SLOTS;row=row+1)
                if(live[row] && side_bits[row]==chosen_side && prices[row]==x_price &&
                   (!replacing || SLOT_W'(row)!=origin)) begin
                    predecessors[row]=1;
                    predecessor_qty=predecessor_qty+DEPTH_W'(leaves[row]);
                    predecessor_count=predecessor_count+1'b1;
                end
        end

        always @* begin
            status=OK;
            if(!q_slot_legal)
                status=BAD_ADDRESS;
            else if(q_run!=active_run || active_run==0)
                status=WRONG_RUN;
            else if(!synchronized_books[bank])
                status=FENCED;
            else if(q_epoch!=epoch)
                status=WRONG_EPOCH;
            else if(!shown[q_slot])
                status=ABSENT;
            else if(q_generation!=0 && q_generation!=generations[q_slot])
                status=WRONG_GENERATION;
            details=status==OK ? {as_of,why[q_slot],side_bits[q_slot],prices[q_slot],
                leaves[q_slot],own_traded[q_slot],own_canceled[q_slot],
                volume_min[q_slot],volume_max[q_slot],rank_min[q_slot],rank_max[q_slot],
                traded_min[q_slot],traded_max[q_slot],canceled_min[q_slot],canceled_max[q_slot],
                moved_min[q_slot],moved_max[q_slot]} : '0;
        end
        assign view[bank]={status,q_instrument,active_run,epoch,q_id,
                           status==OK ? generations[q_slot] : {GEN_W{1'b0}},q_tag,details};

        always_ff @(posedge clk) begin
            if(rst) begin
                {mode,epoch,expected,as_of,trusted_order}<='0;
            end else if(starting) begin
                mode<=SNAPSHOT;
                epoch<=x_epoch;
                expected<=x_seq+1'b1;
                as_of<=x_seq;
                trusted_order<=snapshot_ordered;
            end else if(apply) begin
                expected<=x_seq+1'b1;
                as_of<=x_seq;
                if(x_op==`MOP_SNAP_END)
                    mode<=TRACKING;
            end else if(malformed[bank]) begin
                mode<=NO_BOOK;
            end
        end

        for(genvar row=0;row<SLOTS;row=row+1) begin : orders
            wire placed=apply && inserting && target==SLOT_W'(row);
            wire changes_own=apply && changes_existing && origin==SLOT_W'(row);
            wire certain=apply && changes_existing && sure[row][origin];
            wire may_be=apply && changes_existing && possible[row][origin];
            wire young_snapshot=apply && inserting && unordered && predecessors[row];
            wire [DEPTH_W-1:0] known_delta=certain ? DEPTH_W'(delta) : '0;
            wire [DEPTH_W-1:0] possible_delta=may_be ? DEPTH_W'(delta) : '0;
            always_ff @(posedge clk) begin
                if(rst || starting) begin
                    live[row]<=0;
                    shown[row]<=0;
                    side_bits[row]<=0;
                    prices[row]<='0;
                    leaves[row]<='0;
                    own_traded[row]<='0;
                    own_canceled[row]<='0;
                    why[row]<=WORKING;
                    sure[row]<='0;
                    possible[row]<='0;
                    volume_min[row]<='0;
                    volume_max[row]<='0;
                    rank_min[row]<='0;
                    rank_max[row]<='0;
                    traded_min[row]<='0;
                    traded_max[row]<='0;
                    canceled_min[row]<='0;
                    canceled_max[row]<='0;
                    moved_min[row]<='0;
                    moved_max[row]<='0;
                    if(rst)
                        generations[row]<='0;
                end else if(placed) begin
                    live[row]<=1;
                    shown[row]<=1;
                    side_bits[row]<=chosen_side;
                    generations[row]<=generations[row]+1'b1;
                    prices[row]<=x_price;
                    leaves[row]<=x_quantity;
                    own_traded[row]<='0;
                    own_canceled[row]<='0;
                    why[row]<=WORKING;
                    sure[row]<=unordered ? '0 : predecessors;
                    possible[row]<=predecessors;
                    volume_min[row]<=unordered ? '0 : predecessor_qty;
                    volume_max[row]<=predecessor_qty;
                    rank_min[row]<=unordered ? '0 : predecessor_count;
                    rank_max[row]<=predecessor_count;
                    traded_min[row]<='0;
                    traded_max[row]<='0;
                    canceled_min[row]<='0;
                    canceled_max[row]<='0;
                    moved_min[row]<='0;
                    moved_max[row]<='0;
                end else if(live[row]) begin
                    if(changes_own) begin
                        leaves[row]<=leaves[row]-delta;
                        if(removes_whole) begin
                            live[row]<=0;
                            why[row]<=executing ? FILLED : replacing ? MOVED : REMOVED;
                        end
                        if(executing)
                            own_traded[row]<=own_traded[row]+delta;
                        if(canceling)
                            own_canceled[row]<=own_canceled[row]+delta;
                    end
                    if(young_snapshot) begin
                        possible[row][target]<=1;
                        volume_max[row]<=volume_max[row]+DEPTH_W'(x_quantity);
                        rank_max[row]<=rank_max[row]+1'b1;
                    end else if(may_be) begin
                        if(removes_whole) begin
                            sure[row][origin]<=0;
                            possible[row][origin]<=0;
                            rank_min[row]<=rank_min[row]-ID_W'(certain);
                            rank_max[row]<=rank_max[row]-1'b1;
                        end
                        volume_min[row]<=volume_min[row]-known_delta;
                        volume_max[row]<=volume_max[row]-possible_delta;
                        if(executing) begin
                            traded_min[row]<=traded_min[row]+known_delta;
                            traded_max[row]<=traded_max[row]+possible_delta;
                        end else if(canceling) begin
                            canceled_min[row]<=canceled_min[row]+known_delta;
                            canceled_max[row]<=canceled_max[row]+possible_delta;
                        end else if(replacing) begin
                            moved_min[row]<=moved_min[row]+known_delta;
                            moved_max[row]<=moved_max[row]+possible_delta;
                        end
                    end
                end
            end
        end

`ifdef FORMAL_QUEUE
        for(genvar row=0;row<SLOTS;row=row+1) begin : rank_proof
            logic [DEPTH_W-1:0] lower,upper;
            always @* begin
                {lower,upper}='0;
                for(integer predecessor=0;predecessor<SLOTS;predecessor=predecessor+1) begin
                    if(sure[row][predecessor])
                        lower=lower+DEPTH_W'(leaves[predecessor]);
                    if(possible[row][predecessor])
                        upper=upper+DEPTH_W'(leaves[predecessor]);
                end
            end
            always_ff @(posedge clk)
                if(!rst && !$past(rst) && live[row]) begin
                    assert(volume_min[row]==lower && volume_max[row]==upper);
                    assert(rank_min[row]==ID_W'($countones(sure[row])));
                    assert(rank_max[row]==ID_W'($countones(possible[row])));
                end
        end

        logic sampled=0;
        always_ff @(posedge clk) begin
            sampled<=1;
            if(!sampled)
                assume(rst);
            if(sampled && !rst && !$past(rst)) begin
                for(integer row=0;row<SLOTS;row=row+1) begin
                    if(shown[row]) begin
                        assert(generations[row]!=0);
                        assert((sure[row] & ~possible[row])==0);
                        assert(rank_min[row]<=rank_max[row] && volume_min[row]<=volume_max[row]);
                        assert(traded_min[row]<=traded_max[row] && canceled_min[row]<=canceled_max[row]);
                        assert(moved_min[row]<=moved_max[row]);
                        if(live[row]) begin
                            assert(leaves[row]!=0 && !possible[row][row] && (possible[row] & ~live)==0);
                        end
                    end
                end
                if(q_valid && q_ready && q_instrument==BANK_W'(bank) && status==OK)
                    assert(synchronized_books[bank]);
                cover(apply && executing && (|possible[0]));
                cover(apply && unordered && (|predecessors));
                cover(synchronized_books[bank] && q_valid && q_ready && status==WRONG_GENERATION);
            end
        end
`endif
    end

    always_ff @(posedge clk) begin
        if(rst) begin
            active_run<=run_identity;
            {pending,m_response,lost_witnesses}<='0;
        end else begin
            if(q_ready) begin
                pending<=q_valid;
                if(q_valid)
                    m_response<=q_key ? view[q_bank] :
                        {BAD_ADDRESS,q_instrument,active_run,{EPOCH_W{1'b0}},q_id,{GEN_W{1'b0}},q_tag,{EXTRA_W{1'b0}}};
            end
            if(x_valid && (!x_key || (|malformed)) && !(&lost_witnesses))
                lost_witnesses<=lost_witnesses+1'b1;
        end
    end

`ifdef FORMAL_QUEUE
    always_ff @(posedge clk)
        if(!rst && !$past(rst) && $past(m_valid && !m_ready))
            assert(m_valid && $stable(m_response));
`endif
endmodule

`default_nettype wire
