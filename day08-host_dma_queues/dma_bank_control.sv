`timescale 1ns/1ps
`default_nettype none

// The owning worker checks its local layout and empty-ring rules. This
// transaction reserves the proposed regions against every enabled peer.
module dma_bank_control #(
    parameter integer BANKS = 2,
    parameter integer RING_LOG = 3,
    parameter integer ADDR_W = 64,
    localparam integer BANK_W = BANKS > 1 ? $clog2(BANKS) : 1
) (
    input  wire clk,
    input  wire reset,
    input  wire cfg_valid,
    output wire cfg_ready,
    input  wire [BANK_W-1:0] cfg_bank,
    input  wire cfg_enable,
    input  wire [ADDR_W-1:0] cfg_submission_base,
    input  wire [ADDR_W-1:0] cfg_completion_base,
    input  wire [ADDR_W-1:0] cfg_payload_low,
    input  wire [ADDR_W-1:0] cfg_payload_high,
    output logic cfg_ack,
    output logic cfg_ok,
    input  wire host_valid,
    output wire host_ready,
    input  wire [BANK_W-1:0] host_bank,
    output logic host_ack,
    output wire host_ok,
    output wire [BANKS-1:0] local_cfg_valid,
    input  wire [BANKS-1:0] local_cfg_ready,
    input  wire [BANKS-1:0] local_cfg_ack,
    input  wire [BANKS-1:0] local_cfg_ok,
    output wire [BANKS-1:0] local_host_valid,
    input  wire [BANKS-1:0] local_host_ready,
    input  wire [BANKS-1:0] local_host_ok,
    input  wire [BANKS-1:0] stopped
);
    localparam logic [ADDR_W:0] RING_BYTES = (ADDR_W+1)'(1) << (RING_LOG+5);
    logic [BANKS-1:0] claimed;
    logic [ADDR_W-1:0] submission [0:BANKS-1];
    logic [ADDR_W-1:0] completion [0:BANKS-1];
    logic [ADDR_W-1:0] low [0:BANKS-1], high [0:BANKS-1];
    logic cfg_pending, pending_enable, host_forwarded;
    logic [BANK_W-1:0] pending_bank, ack_bank;
    logic [ADDR_W-1:0] pending_sq, pending_cq, pending_low, pending_high;
    wire [BANKS-1:0] conflicts;

    function automatic logic overlap(input logic [ADDR_W:0] a0, a1, b0, b1);
        overlap = a0 < b1 && b0 < a1;
    endfunction

    wire [ADDR_W:0] proposal_low [0:2], proposal_high [0:2];
    assign proposal_low[0] = {1'b0,cfg_submission_base};
    assign proposal_low[1] = {1'b0,cfg_completion_base};
    assign proposal_low[2] = {1'b0,cfg_payload_low};
    assign proposal_high[0] = proposal_low[0] + RING_BYTES;
    assign proposal_high[1] = proposal_low[1] + RING_BYTES;
    assign proposal_high[2] = {1'b0,cfg_payload_high};
    wire cfg_index_ok = {1'b0,cfg_bank} < (BANK_W+1)'(BANKS);
    wire host_index_ok = {1'b0,host_bank} < (BANK_W+1)'(BANKS);
    wire cfg_forward = cfg_index_ok && !stopped[cfg_bank] && (!cfg_enable || !(|conflicts));
    wire host_forward = host_index_ok && !stopped[host_bank];

    assign cfg_ready = !reset && !cfg_pending && (cfg_forward ? local_cfg_ready[cfg_bank] : 1'b1);
    assign host_ready = !reset && (host_forward ? local_host_ready[host_bank] : 1'b1);
    assign host_ok = host_ack && host_forwarded && local_host_ok[ack_bank];

    for (genvar j = 0; j < BANKS; j++) begin : bay
        wire [ADDR_W:0] peer_low [0:2], peer_high [0:2];
        wire [8:0] intersections;
        assign peer_low[0] = {1'b0,submission[j]};
        assign peer_low[1] = {1'b0,completion[j]};
        assign peer_low[2] = {1'b0,low[j]};
        assign peer_high[0] = peer_low[0] + RING_BYTES;
        assign peer_high[1] = peer_low[1] + RING_BYTES;
        assign peer_high[2] = {1'b0,high[j]};
        for (genvar a = 0; a < 3; a++) begin : proposed
            for (genvar b = 0; b < 3; b++) begin : current
                assign intersections[3*a+b] =
                    overlap(proposal_low[a],proposal_high[a],peer_low[b],peer_high[b]);
            end
        end
        assign conflicts[j] = claimed[j] && cfg_bank != BANK_W'(j) && |intersections;
        assign local_cfg_valid[j] = cfg_valid && cfg_ready && cfg_forward && cfg_bank == BANK_W'(j);
        assign local_host_valid[j] = !reset && host_valid && host_forward && host_bank == BANK_W'(j);
    end

    always_ff @(posedge clk) begin
        if (reset) begin
            {cfg_ack,cfg_ok,cfg_pending,host_ack,host_forwarded,claimed} <= '0;
            {pending_bank,pending_enable,pending_sq,pending_cq,pending_low,pending_high,ack_bank} <= '0;
            for (integer j = 0; j < BANKS; j++) begin
                {submission[j],completion[j],low[j],high[j]} <= '0;
            end
        end else begin
            {cfg_ack,cfg_ok} <= 0;
            host_ack <= host_valid && host_ready;
            host_forwarded <= host_forward;
            ack_bank <= host_bank;
            if (cfg_valid && cfg_ready) begin
                if (cfg_forward) begin
                    cfg_pending <= 1;
                    {pending_bank,pending_enable} <= {cfg_bank,cfg_enable};
                    {pending_sq,pending_cq,pending_low,pending_high} <=
                        {cfg_submission_base,cfg_completion_base,cfg_payload_low,cfg_payload_high};
                end else begin
                    cfg_ack <= 1;
                end
            end else if (cfg_pending && local_cfg_ack[pending_bank]) begin
                cfg_pending <= 0;
                cfg_ack <= 1;
                cfg_ok <= local_cfg_ok[pending_bank];
                if (local_cfg_ok[pending_bank]) begin
                    claimed[pending_bank] <= pending_enable;
                    {submission[pending_bank],completion[pending_bank],low[pending_bank],high[pending_bank]} <=
                        {pending_sq,pending_cq,pending_low,pending_high};
                end
            end
        end
    end

`ifdef FORMAL_BANKED_DMA
    logic formal_started = 0;
    wire accepted_cfg = cfg_valid && cfg_ready;
    always @(posedge clk) begin
        formal_started <= 1;
        if (!formal_started)
            assume(reset);
        if (formal_started && !reset && $past(!reset)) begin
            assert($onehot0(local_cfg_valid) && $onehot0(local_host_valid));
            assert(!cfg_pending || !cfg_ready);
            if (accepted_cfg && cfg_forward)
                assert($onehot(local_cfg_valid));
            if ($past(accepted_cfg && !cfg_forward))
                assert(cfg_ack && !cfg_ok);
            if ($past(accepted_cfg && cfg_forward))
                assert(cfg_pending && pending_bank == $past(cfg_bank));
            if (host_ack && !$past(host_forward))
                assert(!host_ok);
        end
    end

    for (genvar left = 0; left < BANKS; left++) begin : check_bank
        for (genvar right = left+1; right < BANKS; right++) begin : against_bank
            wire [ADDR_W:0] left_lo [0:2], left_hi [0:2], right_lo [0:2], right_hi [0:2];
            assign left_lo[0] = {1'b0,submission[left]};
            assign left_lo[1] = {1'b0,completion[left]};
            assign left_lo[2] = {1'b0,low[left]};
            assign left_hi[0] = left_lo[0]+RING_BYTES;
            assign left_hi[1] = left_lo[1]+RING_BYTES;
            assign left_hi[2] = {1'b0,high[left]};
            assign right_lo[0] = {1'b0,submission[right]};
            assign right_lo[1] = {1'b0,completion[right]};
            assign right_lo[2] = {1'b0,low[right]};
            assign right_hi[0] = right_lo[0]+RING_BYTES;
            assign right_hi[1] = right_lo[1]+RING_BYTES;
            assign right_hi[2] = {1'b0,high[right]};
            for (genvar a = 0; a < 3; a++) begin : left_region
                for (genvar b = 0; b < 3; b++) begin : right_region
                    always @(posedge clk)
                        if (formal_started && !reset && $past(!reset) && claimed[left] && claimed[right])
                            assert(!overlap(left_lo[a],left_hi[a],right_lo[b],right_hi[b]));
                end
            end
        end
    end
`endif
endmodule

`default_nettype wire
