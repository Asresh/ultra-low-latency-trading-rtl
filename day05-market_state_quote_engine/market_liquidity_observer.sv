`timescale 1ns/1ps
`default_nettype none
`include "market_codes.svh"
`include "market_liquidity_fields.svh"

// Validate native atomic level deltas and expose per-level refill episodes.
module market_liquidity_observer #(
    parameter integer BANKS=2,
    parameter integer LEVELS=16,
    parameter integer SLOTS=16,
    parameter integer QTY_W=12,
    parameter integer SEQ_W=16,
    parameter integer EPOCH_W=8,
    parameter integer GEN_W=32,
    parameter integer RUN_W=32,
    parameter integer TAG_W=16,
    parameter integer VOLUME_W=20,
    parameter integer WINDOW_TICKS=8,
    localparam integer BANK_W=$clog2(BANKS+1),
    localparam integer PRICE_W=$clog2(LEVELS+1),
    localparam integer ID_W=$clog2(SLOTS+1),
    localparam integer DEPTH_W=QTY_W+ID_W,
    localparam integer LEG_W=`ML_LEG_W(PRICE_W,DEPTH_W,ID_W,QTY_W),
    localparam integer AGE_W=$clog2(WINDOW_TICKS+1),
    localparam integer EPISODE_W=`ML_EPISODE_W(SEQ_W,DEPTH_W,VOLUME_W,AGE_W),
    localparam integer RESULT_W=`ML_QUERY_W(BANK_W,RUN_W,EPOCH_W,GEN_W,TAG_W,PRICE_W,SEQ_W,DEPTH_W,ID_W,EPISODE_W)
) (
    input wire clk, rst, tick,
    input wire [RUN_W-1:0] run_identity,
    input wire [BANKS-1:0] book_live,
    input wire [BANKS*EPOCH_W-1:0] book_epochs,
    input wire x_valid,
    input wire [BANK_W-1:0] x_instrument,
    input wire [3:0] x_op,
    input wire [SEQ_W-1:0] x_seq,
    input wire [EPOCH_W-1:0] x_epoch,
    input wire [2*LEG_W-1:0] x_flow,

    output wire [BANKS-1:0] synchronized_books,
    output wire [BANKS*GEN_W-1:0] active_generations,
    output logic [31:0] lost_witnesses,

    input wire q_valid,
    output wire q_ready,
    input wire [BANK_W-1:0] q_instrument,
    input wire [RUN_W-1:0] q_run,
    input wire [EPOCH_W-1:0] q_epoch,
    input wire [GEN_W-1:0] q_generation,
    input wire [TAG_W-1:0] q_tag,
    input wire q_side,
    input wire [PRICE_W-1:0] q_price,
    input wire q_last,
    output wire m_valid,
    input wire m_ready,
    output logic [RESULT_W-1:0] m_result
);
    localparam integer BANK_INDEX_W=BANKS>1 ? $clog2(BANKS) : 1;
    localparam integer CELL_W=$clog2(2*LEVELS);
    localparam logic [1:0] INVALID=0, SNAPSHOT=1, TRACKING=2;
    localparam logic [2:0] OK=0, BAD_ADDRESS=1, WRONG_RUN=2, FENCED=3,
                           WRONG_EPOCH=4, WRONG_GENERATION=5;

    typedef struct packed {
        logic valid, side;
        logic [PRICE_W-1:0] price;
        logic [DEPTH_W-1:0] before_depth, after_depth;
        logic [ID_W-1:0] before_count, after_count;
        logic [QTY_W-1:0] removed, added;
    } leg_t;

    logic [RUN_W-1:0] active_run;
    wire [RUN_W-1:0] effective_run=active_run==0 ? run_identity : active_run;
    logic pending;
    wire [BANKS-1:0] malformed;
    wire [RESULT_W-1:0] views [0:BANKS-1];
    wire q_bank_ok=int'(q_instrument)<BANKS;
    wire q_price_ok=int'(q_price)<LEVELS;
    wire [BANK_INDEX_W-1:0] q_bank=q_bank_ok ? BANK_INDEX_W'(q_instrument) : '0;
    wire [CELL_W-1:0] q_cell=q_price_ok ? cell_index(q_side,q_price) : '0;
    wire x_bank_ok=int'(x_instrument)<BANKS;
    leg_t first_leg, second_leg;
    assign {second_leg,first_leg}=x_flow;
    wire [CELL_W-1:0] first_cell=int'(first_leg.price)<LEVELS ?
        cell_index(first_leg.side,first_leg.price) : '0;
    wire [CELL_W-1:0] second_cell=int'(second_leg.price)<LEVELS ?
        cell_index(second_leg.side,second_leg.price) : '0;
    logic valid_shape;

    assign q_ready=!rst && (!pending || m_ready);
    assign m_valid=!rst && pending;

    function automatic logic [CELL_W-1:0] cell_index(
        input logic [0:0] side, input logic [PRICE_W-1:0] price
    );
        cell_index=CELL_W'(price)+(side ? CELL_W'(LEVELS) : '0);
    endfunction

    function automatic logic [DEPTH_W-1:0] maximum_depth(input logic [ID_W-1:0] count);
        maximum_depth=(DEPTH_W'(count)<<QTY_W)-DEPTH_W'(count);
    endfunction

    /* verilator lint_off UNUSEDSIGNAL */
    function automatic logic valid_leg(input leg_t leg);
        logic [DEPTH_W:0] post;
        begin
            post={1'b0,leg.before_depth}-(DEPTH_W+1)'(leg.removed)+(DEPTH_W+1)'(leg.added);
            valid_leg=leg.valid && int'(leg.price)<LEVELS &&
                int'(leg.before_count)<=SLOTS && int'(leg.after_count)<=SLOTS &&
                (leg.before_count==0)==(leg.before_depth==0) &&
                (leg.after_count==0)==(leg.after_depth==0) &&
                DEPTH_W'(leg.before_count)<=leg.before_depth && DEPTH_W'(leg.after_count)<=leg.after_depth &&
                leg.before_depth<=maximum_depth(leg.before_count) &&
                leg.after_depth<=maximum_depth(leg.after_count) &&
                DEPTH_W'(leg.removed)<=leg.before_depth && post=={1'b0,leg.after_depth};
        end
    endfunction

    /* verilator lint_on UNUSEDSIGNAL */

    wire first_increases=int'(first_leg.after_count)==int'(first_leg.before_count)+1;
    wire first_decreases=int'(first_leg.after_count)+1==int'(first_leg.before_count);
    wire first_same=first_leg.after_count==first_leg.before_count;
    wire second_increases=int'(second_leg.after_count)==int'(second_leg.before_count)+1;
    wire no_second=second_leg=='0;

    always @* begin
        valid_shape=0;
        case (x_op)
            `MOP_SNAP_BEGIN,`MOP_SNAP_END,`MOP_HEARTBEAT: valid_shape=x_flow=='0;
            `MOP_SNAP_ADD,`MOP_ADD:
                valid_shape=valid_leg(first_leg) && no_second && first_increases &&
                            first_leg.removed==0 && first_leg.added!=0;
            `MOP_CANCEL,`MOP_EXECUTE,`MOP_DELETE: begin
                valid_shape=valid_leg(first_leg) && no_second && first_leg.removed!=0 &&
                            first_leg.added==0 &&
                            (x_op==`MOP_CANCEL ? first_same :
                             x_op==`MOP_DELETE ? first_decreases : first_same || first_decreases);
            end
            `MOP_REPLACE: begin
                valid_shape=valid_leg(first_leg) && first_leg.removed!=0 &&
                    (no_second ? first_same && first_leg.added!=0 :
                     valid_leg(second_leg) && first_decreases && second_increases &&
                     first_leg.side==second_leg.side && first_leg.price!=second_leg.price &&
                     first_leg.added==0 && second_leg.removed==0 && second_leg.added!=0);
            end
            default: ;
        endcase
    end

    for (genvar bank=0; bank<BANKS; bank++) begin : g_bank
        logic [1:0] mode;
        logic [EPOCH_W-1:0] epoch;
        logic [GEN_W-1:0] generation;
        logic [SEQ_W-1:0] expected, as_of;
        wire [DEPTH_W-1:0] depths [0:2*LEVELS-1];
        wire [ID_W-1:0] counts [0:2*LEVELS-1];
        wire [EPISODE_W-1:0] open_records [0:2*LEVELS-1];
        wire [EPISODE_W-1:0] closed_records [0:2*LEVELS-1];

        wire [EPOCH_W-1:0] context_epoch=book_epochs[bank*EPOCH_W+:EPOCH_W];
        wire incoming=x_valid && x_instrument==BANK_W'(bank);
        wire live_context=book_live[bank] && context_epoch==epoch;
        wire beginning=x_op==`MOP_SNAP_BEGIN;
        wire resnapshot=incoming && beginning && valid_shape && effective_run!=0 &&
                        !(&generation) && x_epoch==context_epoch+EPOCH_W'(1);
        wire live_command=x_op<=`MOP_HEARTBEAT && mode==TRACKING && live_context;
        wire boot_command=(x_op==`MOP_SNAP_ADD || x_op==`MOP_SNAP_END) &&
                          mode==SNAPSHOT && context_epoch==epoch;
        wire same_first=!first_leg.valid ||
                        (depths[first_cell]==first_leg.before_depth && counts[first_cell]==first_leg.before_count);
        wire same_second=!second_leg.valid ||
                         (depths[second_cell]==second_leg.before_depth && counts[second_cell]==second_leg.before_count);
        wire apply=incoming && valid_shape && (live_command || boot_command) &&
                   x_epoch==epoch && x_seq==expected && same_first && same_second;
        wire [SEQ_W-1:0] accepted_cursor=apply ? x_seq : as_of;
        assign malformed[bank]=incoming && !resnapshot && !apply;
        assign synchronized_books[bank]=!rst && active_run!=0 && mode==TRACKING && live_context;
        assign active_generations[GEN_W*bank+:GEN_W]=generation;

        always_ff @(posedge clk) begin
            if (rst) begin
                mode<=INVALID;
                epoch<='0;
                generation<='0;
                expected<='0;
                as_of<='0;
            end else if (resnapshot) begin
                mode<=SNAPSHOT;
                epoch<=x_epoch;
                generation<=generation+1'b1;
                expected<=x_seq+1'b1;
                as_of<=x_seq;
            end else if (malformed[bank] || (mode==TRACKING && !live_context)) begin
                mode<=INVALID;
            end else if (apply) begin
                if (x_op==`MOP_SNAP_END)
                    mode<=TRACKING;
                expected<=x_seq+1'b1;
                as_of<=x_seq;
            end
        end

        for (genvar level=0; level<2*LEVELS; level++) begin : g_cell
            logic [DEPTH_W-1:0] depth;
            logic [ID_W-1:0] count;
            wire first_here=apply && first_leg.valid && first_cell==CELL_W'(level);
            wire second_here=apply && second_leg.valid && second_cell==CELL_W'(level);
            wire touched=first_here || second_here;
            /* verilator lint_off UNUSEDSIGNAL */
            leg_t chosen;
            /* verilator lint_on UNUSEDSIGNAL */
            assign chosen=first_here ? first_leg : second_leg;
            assign depths[level]=depth;
            assign counts[level]=count;

            always_ff @(posedge clk) begin
                if (rst || resnapshot) begin
                    depth<='0;
                    count<='0;
                end else if (touched) begin
                    depth<=chosen.after_depth;
                    count<=chosen.after_count;
                end
            end

`ifdef FORMAL_LIQUIDITY
            logic initialized=0;
            always @(posedge clk) begin
                initialized<=1;
                if (!initialized)
                    assume(rst);
                if (initialized && !rst && !$past(rst)) begin
                    if ($past(resnapshot))
                        assert({depth,count}=='0);
                    else if ($past(touched))
                        assert({depth,count}==$past({chosen.after_depth,chosen.after_count}));
                    else
                        assert($stable({depth,count}));
                    if (malformed[bank])
                        assert(!touched);
                end
            end
`endif

            market_refill_episode #(
                .QTY_W(QTY_W), .DEPTH_W(DEPTH_W), .SEQ_W(SEQ_W),
                .VOLUME_W(VOLUME_W), .WINDOW_TICKS(WINDOW_TICKS)
            ) episode (
                .clk, .rst, .clear(resnapshot), .enabled(synchronized_books[bank]), .tick,
                .touch(touched), .op(x_op), .observed_sequence(accepted_cursor),
                .depth_before(chosen.before_depth), .depth_after(chosen.after_depth),
                .removal(chosen.removed), .addition(chosen.added),
                .current_record(open_records[level]), .closed_record(closed_records[level])
            );
        end

        logic [2:0] status;
        wire [EPISODE_W-1:0] record=q_last ? closed_records[q_cell] : open_records[q_cell];
        always @* begin
            status=OK;
            if (!q_price_ok)
                status=BAD_ADDRESS;
            else if (active_run==0 || q_run!=active_run)
                status=WRONG_RUN;
            else if (!synchronized_books[bank])
                status=FENCED;
            else if (q_epoch!=epoch)
                status=WRONG_EPOCH;
            else if (q_generation!=0 && q_generation!=generation)
                status=WRONG_GENERATION;
        end
        assign views[bank]=
            {status,q_instrument,active_run,epoch,generation,q_tag,q_side,q_price,q_last,as_of,
             (status==OK ? {depths[q_cell],counts[q_cell],record} : {(DEPTH_W+ID_W+EPISODE_W){1'b0}})};

`ifdef FORMAL_LIQUIDITY
        logic initialized = 0;
        always @(posedge clk) begin
            initialized<=1;
            if (!initialized)
                assume(rst);
            if (initialized && !rst && !$past(rst)) begin
                if ($past(resnapshot))
                    assert(generation==$past(generation)+GEN_W'(1));
                else
                    assert($stable({epoch,generation}));
                if ($past(malformed[bank]))
                    assert(!synchronized_books[bank]);
                if (!$past(resnapshot || apply))
                    assert($stable(as_of));
                if (apply && second_leg.valid)
                    assert(first_leg.valid && first_cell!=second_cell);
                if (status!=OK)
                    assert(views[bank][DEPTH_W+ID_W+EPISODE_W-1:0]=='0);
            end
        end
`endif
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            active_run<='0;
            lost_witnesses<='0;
            pending<=0;
            m_result<='0;
        end else begin
            if (active_run==0)
                active_run<=run_identity;
            if (((x_valid && !x_bank_ok) || (|malformed)) && !(&lost_witnesses))
                lost_witnesses<=lost_witnesses+1'b1;
            if (q_ready) begin
                pending<=q_valid;
                if (q_valid)
                    m_result<=q_bank_ok ? views[q_bank] :
                        {BAD_ADDRESS,q_instrument,active_run,{(EPOCH_W+GEN_W){1'b0}},
                         q_tag,q_side,q_price,q_last,{(SEQ_W+DEPTH_W+ID_W+EPISODE_W){1'b0}}};
            end
        end
    end

`ifdef FORMAL_LIQUIDITY
    logic started=0;
    always @(posedge clk) begin
        started<=1;
        if (!started)
            assume(rst);
        if (started && !rst && !$past(rst)) begin
            if ($past(m_valid && !m_ready))
                assert(m_valid && $stable(m_result));
            if ($past(((x_valid && !x_bank_ok) || (|malformed)) && !(&lost_witnesses)))
                assert(lost_witnesses==$past(lost_witnesses)+1'b1);
            else
                assert($stable(lost_witnesses));
            cover(|synchronized_books);
            cover(lost_witnesses != 0);
        end
    end
`endif
endmodule

`default_nettype wire
