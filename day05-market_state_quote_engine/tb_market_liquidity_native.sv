`timescale 1ns/1ps
`default_nettype none
`include "market_liquidity_fields.svh"

module tb_market_liquidity_native #(
    parameter integer BANKS=2, LEVELS=5, SLOTS=5, QTY_W=6,
    parameter integer SEQ_W=5, EPOCH_W=3, GEN_W=4, RUN_W=8, TAG_W=9,
    parameter integer VOLUME_W=6, WINDOW_TICKS=3,
    parameter integer STAT_W=32, REV_W=16, MAX_IDLE_TICKS=5,
    parameter integer QUOTE_SIZE=12, HALF_SPREAD=1, SKEW_TICKS=1,
    parameter integer MIN_MARKET_SPREAD=2, IMBALANCE_Q8=64
);
    localparam integer BANK_W=$clog2(BANKS+1), PRICE_W=$clog2(LEVELS+1), ID_W=$clog2(SLOTS+1);
    localparam integer DEPTH_W=QTY_W+ID_W, AGE_W=$clog2(WINDOW_TICKS+1);
    localparam integer LEG_W=`ML_LEG_W(PRICE_W,DEPTH_W,ID_W,QTY_W);
    localparam integer EPISODE_W=`ML_EPISODE_W(SEQ_W,DEPTH_W,VOLUME_W,AGE_W);
    localparam integer RESULT_W=`ML_QUERY_W(BANK_W,RUN_W,EPOCH_W,GEN_W,TAG_W,PRICE_W,SEQ_W,DEPTH_W,ID_W,EPISODE_W);
    localparam integer INPUT_W=6+RUN_W+2+1+BANK_W+4+SEQ_W+2*ID_W+1+PRICE_W+QTY_W+4+TAG_W
                             +1+BANK_W+RUN_W+EPOCH_W+GEN_W+TAG_W+1+PRICE_W+1;
    localparam integer NATIVE_W=7+EPOCH_W+2*LEG_W+BANKS+BANKS*EPOCH_W;
    localparam integer AUDIT_W=2+BANKS+BANKS*GEN_W+32+RESULT_W;

    logic clk=0, rst=1;
    always #5 clk=!clk;
    logic native_tick, timer, s_valid=0, r_ready=0, quote_ready=0;
    logic [BANK_W-1:0] s_instrument;
    logic [3:0] s_op, s_stat_index;
    logic [SEQ_W-1:0] s_seq;
    logic [ID_W-1:0] s_id, s_new_id;
    logic s_side;
    logic [PRICE_W-1:0] s_price;
    logic [QTY_W-1:0] s_qty;
    logic [TAG_W-1:0] s_tag;
    wire s_ready, r_valid;
    wire [3:0] r_status;
    wire [BANKS-1:0] o_live;
    wire [BANKS*EPOCH_W-1:0] o_epoch;
    wire o_feed_commit;
    wire [EPOCH_W-1:0] o_feed_epoch;
    wire [2*LEG_W-1:0] o_level_flow;

    market_state_quote_engine_core #(
        .BANKS(BANKS), .LEVELS(LEVELS), .SLOTS(SLOTS), .QTY_W(QTY_W),
        .SEQ_W(SEQ_W), .EPOCH_W(EPOCH_W), .TAG_W(TAG_W), .STAT_W(STAT_W), .REV_W(REV_W),
        .MAX_IDLE_TICKS(MAX_IDLE_TICKS), .QUOTE_SIZE(QUOTE_SIZE), .HALF_SPREAD(HALF_SPREAD),
        .SKEW_TICKS(SKEW_TICKS), .MIN_MARKET_SPREAD(MIN_MARKET_SPREAD), .IMBALANCE_Q8(IMBALANCE_Q8)
    ) native (
        .clk, .rst, .tick(native_tick), .s_valid, .s_ready, .s_instrument,
        .s_op, .s_seq, .s_id, .s_new_id, .s_side, .s_price, .s_qty, .s_stat_index, .s_tag,
        .r_valid, .r_ready, .r_status, .o_live, .o_epoch, .o_feed_commit, .o_feed_epoch, .o_level_flow,
        .r_instrument(), .r_op(), .r_seq(), .r_id(), .r_tag(), .r_epoch(), .r_mode(),
        .r_next_seq(), .r_present(), .r_side(), .r_price(), .r_qty(), .r_count(), .r_stat(),
        .r_bid_present(), .r_ask_present(), .r_bid(), .r_ask(), .r_bid_qty(), .r_ask_qty(),
        .r_bid_count(), .r_ask_count(), .q_ready(quote_ready), .q_valid(), .q_current(),
        .q_instrument(), .q_active(), .q_epoch(), .q_revision(), .q_bid(), .q_ask(),
        .q_size(), .q_reason(), .o_eligible(), .o_up_pressure(), .o_down_pressure()
    );

    logic [RUN_W-1:0] run_identity;
    logic [1:0] fault;
    logic q_valid=0, m_ready=0, q_side, q_last;
    logic [BANK_W-1:0] q_instrument;
    logic [RUN_W-1:0] q_run;
    logic [EPOCH_W-1:0] q_epoch;
    logic [GEN_W-1:0] q_generation;
    logic [TAG_W-1:0] q_tag;
    logic [PRICE_W-1:0] q_price;
    wire [BANKS-1:0] synchronized_books;
    wire [BANKS*GEN_W-1:0] active_generations;
    wire [31:0] lost_witnesses;
    wire q_ready, m_valid;
    wire [RESULT_W-1:0] m_result;
    wire [2*LEG_W-1:0] audited_flow=o_level_flow ^
        (fault==1 ? ((2*LEG_W)'(1)<<LEG_W) : '0);
    market_liquidity_observer #(
        .BANKS(BANKS), .SLOTS(SLOTS), .LEVELS(LEVELS), .QTY_W(QTY_W),
        .SEQ_W(SEQ_W), .EPOCH_W(EPOCH_W), .GEN_W(GEN_W), .RUN_W(RUN_W),
        .TAG_W(TAG_W), .VOLUME_W(VOLUME_W), .WINDOW_TICKS(WINDOW_TICKS)
    ) dut (
        .clk, .rst, .tick(timer), .run_identity, .book_live(o_live), .book_epochs(o_epoch),
        .x_valid(o_feed_commit && fault!=2), .x_instrument(s_instrument), .x_op(s_op),
        .x_seq(s_seq), .x_epoch(o_feed_epoch), .x_flow(audited_flow),
        .synchronized_books, .active_generations, .lost_witnesses,
        .q_valid, .q_ready, .q_instrument, .q_run, .q_epoch, .q_generation, .q_tag,
        .q_side, .q_price, .q_last, .m_valid, .m_ready, .m_result
    );
    wire [NATIVE_W-1:0] native_bus = {
        s_ready,r_valid,(r_valid?r_status:4'd0),o_feed_commit,o_feed_epoch,o_level_flow,
        o_live,(rst ? {(BANKS*EPOCH_W){1'b0}} : o_epoch)
    };
    wire [AUDIT_W-1:0] audit_bus = {
        q_ready,m_valid,synchronized_books,(rst ? {(BANKS*GEN_W){1'b0}} : active_generations),
        (rst ? 32'd0 : lost_witnesses),(m_valid ? m_result : {RESULT_W{1'b0}})
    };

    wire [2:0] report_status=m_result[RESULT_W-1-:3];
    wire [2:0] report_reason=m_result[EPISODE_W-1-:3];
    wire [DEPTH_W-1:0] report_depth=m_result[EPISODE_W+ID_W+:DEPTH_W];
    wire [VOLUME_W-1:0] report_executed=m_result[5*VOLUME_W+:VOLUME_W];
    wire [VOLUME_W-1:0] report_fresh=m_result[4*VOLUME_W+:VOLUME_W];
    wire [VOLUME_W-1:0] report_moved=m_result[3*VOLUME_W+:VOLUME_W];
    wire [VOLUME_W-1:0] report_requeued=m_result[0+:VOLUME_W];
    wire first_leg_valid=o_level_flow[LEG_W-1];
    wire second_leg_valid=o_level_flow[2*LEG_W-1];

    string vectors, waves;
    integer fd, fields, steps=0, witnesses=0, held=0, queries=0, replace_pairs=0;
    logic [INPUT_W-1:0] input_word;
    logic [NATIVE_W-1:0] expected_native;
    logic [AUDIT_W-1:0] expected_audit;
    initial begin
        if (!$value$plusargs("vectors=%s",vectors))
            $fatal(1,"specify +vectors=FILE");
        if ($value$plusargs("wave=%s",waves)) begin
            $dumpfile(waves);
            $dumpvars(1,tb_market_liquidity_native);
        end
        fd=$fopen(vectors,"r");
        if (!fd)
            $fatal(1,"cannot open vectors");
        @(negedge clk);
        while (!$feof(fd)) begin
            fields=$fscanf(fd,"%h %h %h",input_word,expected_native,expected_audit);
            if (fields==3) begin
                {rst,native_tick,timer,r_ready,m_ready,quote_ready,run_identity,fault,
                 s_valid,s_instrument,s_op,s_seq,s_id,s_new_id,s_side,s_price,s_qty,s_stat_index,s_tag,
                 q_valid,q_instrument,q_run,q_epoch,q_generation,q_tag,q_side,q_price,q_last}=input_word;
                @(posedge clk);
                if (native_bus !== expected_native)
                    $fatal(1,"native edge %0d: expected %h got %h",steps,expected_native,native_bus);
                if (audit_bus !== expected_audit)
                    $fatal(1,"observer edge %0d: expected %h got %h",steps,expected_audit,audit_bus);
                if (o_feed_commit)
                    witnesses=witnesses+1;
                if (second_leg_valid)
                    replace_pairs=replace_pairs+1;
                if (m_valid && m_ready)
                    queries=queries+1;
                if (m_valid && !m_ready)
                    held=held+1;
                steps=steps+1;
                @(negedge clk);
            end else if (!$feof(fd)) begin
                $fatal(1,"invalid vector at edge %0d",steps);
            end
        end
        $fclose(fd);
        $display("PASS native liquidity: %0d exact clocks, %0d witnesses, %0d paired replaces, %0d query transfers, %0d hold cycles",
                 steps,witnesses,replace_pairs,queries,held);
        $finish;
    end
endmodule

`default_nettype wire
