`timescale 1ns/1ps
`default_nettype none

// Exact weighted nearest-rank quartiles. Equal midpoints sort by venue
// number, and a threshold on a cumulative boundary selects the lower row.
module quote_weighted_quantiles #(
    parameter integer VENUES=4,
    parameter integer MID_W=21,
    parameter integer WEIGHT_W=5,
    localparam integer SUM_W=WEIGHT_W+$clog2(VENUES+1)
) (
    input wire [VENUES-1:0] eligible,
    input wire [VENUES*MID_W-1:0] midpoint,
    input wire [VENUES*WEIGHT_W-1:0] weights,
    output logic [SUM_W-1:0] total,
    output logic [MID_W-1:0] lower,median,upper
);
    localparam integer BOUND_W=SUM_W+2;
    wire [MID_W-1:0] prices [0:VENUES-1];
    wire [WEIGHT_W-1:0] weight [0:VENUES-1];
    wire [VENUES-1:0] active;
    for (genvar v=0;v<VENUES;v=v+1) begin : g_decode
        assign prices[v]=midpoint[v*MID_W+:MID_W];
        assign weight[v]=weights[v*WEIGHT_W+:WEIGHT_W];
        assign active[v]=eligible[v] && weight[v]!=0;
    end

    logic [SUM_W-1:0] first_rank,middle_rank,last_rank,before_venue,through_venue;
    logic [BOUND_W-1:0] total_extended;
    always_comb begin
        total=0;
        for (integer v=0;v<VENUES;v=v+1)
            if (active[v]) total=total+SUM_W'(weight[v]);
        total_extended=BOUND_W'(total);
        first_rank=SUM_W'((total_extended+BOUND_W'(3))>>2);
        middle_rank=SUM_W'((total_extended+BOUND_W'(1))>>1);
        last_rank=SUM_W'(((total_extended<<1)+total_extended+BOUND_W'(3))>>2);
        {lower,median,upper}='0;
        before_venue=0;
        through_venue=0;
        for (integer v=0;v<VENUES;v=v+1) begin
            before_venue=0;
            for (integer other=0;other<VENUES;other=other+1)
                if (active[other] &&
                    ((prices[other]<prices[v]) || (prices[other]==prices[v] && other<v)))
                    before_venue=before_venue+SUM_W'(weight[other]);
            through_venue=before_venue+SUM_W'(weight[v]);
            if (active[v]) begin
                if (before_venue<first_rank && through_venue>=first_rank) lower=prices[v];
                if (before_venue<middle_rank && through_venue>=middle_rank) median=prices[v];
                if (before_venue<last_rank && through_venue>=last_rank) upper=prices[v];
            end
        end
    end

`ifdef FORMAL_QUOTE_CONSENSUS
    logic [SUM_W-1:0] strictly_smaller,at_or_below;
    always_comb begin
        strictly_smaller=0;
        at_or_below=0;
        for (integer v=0;v<VENUES;v=v+1) begin
            if (active[v] && prices[v]<median)
                strictly_smaller=strictly_smaller+SUM_W'(weight[v]);
            if (active[v] && prices[v]<=median)
                at_or_below=at_or_below+SUM_W'(weight[v]);
        end
        assert(lower<=median && median<=upper);
        if (total==0) assert({lower,median,upper}==0);
        else begin
            assert((BOUND_W'(strictly_smaller)<<1)<BOUND_W'(total));
            assert((BOUND_W'(at_or_below)<<1)>=BOUND_W'(total));
        end
    end
`endif
endmodule

`default_nettype wire
