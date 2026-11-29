`timescale 1ns/1ps
`default_nettype none

// Classify fresh, two-sided venue views and compute an exact robust reference
// from the records sampled with an immutable trust vector on the query edge.
module quote_midpoint_consensus #(
    parameter integer INSTRUMENTS=4,
    parameter integer VENUES=4,
    parameter integer PRICE_W=20,
    parameter integer QTY_W=14,
    parameter integer TIME_W=16,
    parameter integer SEQ_W=12,
    parameter integer TAG_W=16,
    parameter integer WEIGHT_W=5,
    parameter integer INST_W=$clog2(INSTRUMENTS+1),
    localparam integer MID_W=PRICE_W+1,
    localparam integer N_W=$clog2(VENUES+1),
    localparam integer SUM_W=WEIGHT_W+N_W,
    localparam integer RECORD_W=2*(PRICE_W+QTY_W)+TIME_W+SEQ_W
) (
    input wire clk,rst,
    input wire [TIME_W-1:0] now_tick,

    input wire query_valid,
    output wire query_ready,
    input wire [INST_W-1:0] query_instrument,
    input wire [TAG_W-1:0] query_tag,
    input wire [15:0] query_policy,
    input wire [TIME_W-1:0] query_max_age,
    input wire [PRICE_W-1:0] query_max_spread,
    input wire [MID_W-1:0] query_deviation,
    input wire [VENUES-1:0] query_venues,
    input wire [VENUES*WEIGHT_W-1:0] query_weights,
    input wire [N_W-1:0] query_min_venues,
    input wire [SUM_W-1:0] query_min_weight,
    input wire [VENUES-1:0] read_enabled,read_present,
    input wire [VENUES*RECORD_W-1:0] read_records,

    output logic result_valid,
    input wire result_ready,
    output logic [TAG_W-1:0] result_tag,
    output logic [15:0] result_policy,
    output logic [TIME_W-1:0] result_tick,
    output logic [2:0] result_status,
    output logic [VENUES-1:0] result_candidates,result_stale,result_one_sided,result_wide,
    output logic [VENUES-1:0] result_inliers,
    output logic [N_W-1:0] result_inlier_count,
    output logic [SUM_W-1:0] result_weight,result_inlier_weight,
    output logic [MID_W-1:0] result_lower,result_median,result_upper,result_reference
);
    localparam logic [2:0] OK=0,BAD_KEY=1,BAD_AGE=2,BAD_FIELDS=3,EMPTY=4,NO_QUORUM=5;

    typedef struct packed {
        logic [TAG_W-1:0] tag;
        logic [15:0] policy;
        logic [TIME_W-1:0] tick;
        logic [2:0] status;
        logic [MID_W-1:0] tolerance;
        logic [N_W-1:0] min_count;
        logic [SUM_W-1:0] min_weight;
    } contract_t;
    typedef struct packed {
        logic [VENUES-1:0] candidates,stale,one_sided,wide;
        logic [VENUES*MID_W-1:0] midpoint;
        logic [VENUES*WEIGHT_W-1:0] weights;
    } samples_t;

    logic sampled,ranked;
    contract_t request_q,request_rank;
    samples_t samples_q,samples_rank;
    wire [SUM_W-1:0] raw_weight;
    wire [MID_W-1:0] lower,median,upper;
    logic [SUM_W-1:0] rank_weight;
    logic [MID_W-1:0] rank_lower,rank_median,rank_upper;

    wire result_space=!result_valid || result_ready;
    wire rank_space=!ranked || result_space;
    wire sample_space=!sampled || rank_space;
    assign query_ready=!rst && sample_space;

    wire [2:0] query_status=int'(query_instrument)>=INSTRUMENTS ? BAD_KEY :
                            query_max_age[TIME_W-1] ? BAD_AGE :
                            (query_min_venues==0 || int'(query_min_venues)>VENUES ||
                             query_min_weight==0) ? BAD_FIELDS : OK;
    wire [VENUES-1:0] chosen,stale,one_sided,wide;
    wire [VENUES*MID_W-1:0] midpoint;
    for (genvar v=0;v<VENUES;v=v+1) begin : g_quality
        wire [RECORD_W-1:0] quote=read_records[v*RECORD_W+:RECORD_W];
        wire [PRICE_W-1:0] bid=quote[PRICE_W+:PRICE_W];
        wire [PRICE_W-1:0] ask=quote[0+:PRICE_W];
        wire [QTY_W-1:0] ask_qty=quote[2*PRICE_W+:QTY_W];
        wire [QTY_W-1:0] bid_qty=quote[2*PRICE_W+QTY_W+:QTY_W];
        wire [TIME_W-1:0] captured=quote[2*(PRICE_W+QTY_W)+:TIME_W];
        wire [TIME_W-1:0] age=now_tick-captured;
        // Quote history sequence belongs to the store and is not part of
        // the reference calculation.
        /* verilator lint_off UNUSEDSIGNAL */
        wire [SEQ_W-1:0] ignored_sequence=quote[RECORD_W-1-:SEQ_W];
        /* verilator lint_on UNUSEDSIGNAL */
        wire available=query_status==OK && query_venues[v] && read_enabled[v] && read_present[v] &&
                       query_weights[v*WEIGHT_W+:WEIGHT_W]!=0;
        wire older=age[TIME_W-1] || age>query_max_age;
        wire complete=bid!=0 && ask!=0 && bid_qty!=0 && ask_qty!=0;
        wire offside=ask<bid || ask-bid>query_max_spread;
        assign stale[v]=available && older;
        assign one_sided[v]=available && !older && !complete;
        assign wide[v]=available && !older && complete && offside;
        assign chosen[v]=available && !older && complete && !offside;
        assign midpoint[v*MID_W+:MID_W]={1'b0,bid}+{1'b0,ask};
    end

    quote_weighted_quantiles #(.VENUES(VENUES),.MID_W(MID_W),.WEIGHT_W(WEIGHT_W)) determine_ranks (
        .eligible(samples_q.candidates),.midpoint(samples_q.midpoint),.weights(samples_q.weights),
        .total(raw_weight),.lower,.median,.upper
    );

    logic [VENUES-1:0] inliers;
    logic [N_W-1:0] contributor_count;
    logic [SUM_W-1:0] contributor_weight;
    logic [MID_W-1:0] observed,difference;
    wire [VENUES-1:0] ranked_candidates=samples_rank.candidates;
    wire [VENUES*MID_W-1:0] ranked_midpoints=samples_rank.midpoint;
    wire [VENUES*WEIGHT_W-1:0] ranked_weights=samples_rank.weights;
    wire [MID_W-1:0] ranked_tolerance=request_rank.tolerance;
    always_comb begin
        inliers=0;
        contributor_count=0;
        contributor_weight=0;
        for (integer v=0;v<VENUES;v=v+1) begin
            observed=ranked_midpoints[v*MID_W+:MID_W];
            difference=observed>=rank_median ? observed-rank_median : rank_median-observed;
            if (ranked_candidates[v] && difference<=ranked_tolerance) begin
                inliers[v]=1;
                contributor_count=contributor_count+1'b1;
                contributor_weight=contributor_weight+
                        SUM_W'(ranked_weights[v*WEIGHT_W+:WEIGHT_W]);
            end
        end
    end

    wire [2:0] qualified=request_rank.status!=OK ? request_rank.status :
                          rank_weight==0 ? EMPTY :
                          (contributor_count<request_rank.min_count ||
                           contributor_weight<request_rank.min_weight) ? NO_QUORUM : OK;
    always_ff @(posedge clk) begin
        if (rst)
            {sampled,ranked,result_valid}<='0;
        else begin
            if (sample_space) begin
                sampled<=query_valid;
                if (query_valid) begin
                    request_q<={query_tag,query_policy,now_tick,query_status,query_deviation,
                                query_min_venues,query_min_weight};
                    samples_q<={chosen,stale,one_sided,wide,midpoint,query_weights};
                end
            end
            if (rank_space) begin
                ranked<=sampled;
                if (sampled) begin
                    request_rank<=request_q;
                    samples_rank<=samples_q;
                    {rank_weight,rank_lower,rank_median,rank_upper}<={raw_weight,lower,median,upper};
                end
            end
            if (result_space) begin
                result_valid<=ranked;
                if (ranked) begin
                    {result_tag,result_policy,result_tick,result_status}<=
                        {request_rank.tag,request_rank.policy,request_rank.tick,qualified};
                    {result_candidates,result_stale,result_one_sided,result_wide}<=
                        {samples_rank.candidates,samples_rank.stale,samples_rank.one_sided,samples_rank.wide};
                    {result_inliers,result_inlier_count,result_weight,result_inlier_weight}<=
                        {inliers,contributor_count,rank_weight,contributor_weight};
                    {result_lower,result_median,result_upper}<={rank_lower,rank_median,rank_upper};
                    result_reference<=qualified==OK ? rank_median : '0;
                end
            end
        end
    end

`ifdef FORMAL_QUOTE_CONSENSUS
    logic started=0;
    always_ff @(posedge clk) begin
        started<=1;
        if (!started) assume(rst);
        if (started && !rst && !$past(rst)) begin
            if ($past(result_valid && !result_ready))
                assert(result_valid && $stable({result_tag,result_policy,result_tick,result_status,
                    result_candidates,result_stale,result_one_sided,result_wide,result_inliers,
                    result_inlier_count,result_weight,result_inlier_weight,result_lower,
                    result_median,result_upper,result_reference}));
            if (result_valid) begin
                assert((result_inliers & ~result_candidates)==0);
                assert(result_inlier_weight<=result_weight);
                assert(result_lower<=result_median && result_median<=result_upper);
                if (result_status==OK)
                    assert(result_reference==result_median && result_inlier_count!=0);
                else
                    assert(result_reference==0);
            end
            cover(result_valid && result_status==OK && result_inlier_count>1);
            cover(result_valid && result_status==NO_QUORUM && result_inliers!=result_candidates);
        end
    end
`endif
endmodule

`default_nettype wire
