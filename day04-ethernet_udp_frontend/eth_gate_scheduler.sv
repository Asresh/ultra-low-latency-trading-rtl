`timescale 1ns/1ps
`default_nettype none

// Periodic launch windows for two native Ethernet TX streams. Once selected,
// a packet retains MAC ownership even if the window closes before acceptance.
module eth_gate_scheduler #(
    parameter integer PHASE_W = 16,
    parameter integer HIGH_BURST = 3,
    parameter integer EPOCH_W = 16
) (
    input wire clk,
    input wire rst,
    input wire cfg_valid,
    output wire cfg_ready,
    input wire [PHASE_W-1:0] cfg_period,
    input wire [2*PHASE_W-1:0] cfg_open,
    input wire [2*PHASE_W-1:0] cfg_close,
    input wire [2*PHASE_W-1:0] cfg_guard,
    output logic cfg_error,
    output logic [EPOCH_W-1:0] active_epoch,
    output logic [PHASE_W-1:0] phase,

    input wire [1:0] s_valid,
    output wire [1:0] s_ready,
    input wire [147:0] s_beats,
    output wire m_valid,
    input wire m_ready,
    output wire [73:0] m_beat,
    output wire m_lane,
    output logic [1:0] overrun,
    output logic [63:0] sent_count,
    output logic [63:0] overrun_count,
    output logic [63:0] blocked_offer_cycles
);
    logic configured, busy;
    logic [PHASE_W-1:0] period, clocks_left;
    logic [2*PHASE_W-1:0] opens, closes, guards;
    wire [1:0] eligible, valid_window;
    wire [1:0] packet_valid = s_valid & (busy ? 2'b11 : eligible);
    wire [1:0] last = {s_beats[146],s_beats[72]};
    wire [PHASE_W-1:0] selected_close = closes[PHASE_W*m_lane+:PHASE_W];
    wire config_transfer = cfg_valid && cfg_ready;
    wire final_transfer = m_valid && m_ready && m_beat[72];

    assign cfg_ready = !rst && !busy;

    for(genvar lane=0;lane<2;lane++) begin : g_window
        localparam integer BITS=PHASE_W*lane;
        wire [PHASE_W-1:0] open_at=opens[BITS+:PHASE_W];
        wire [PHASE_W-1:0] close_at=closes[BITS+:PHASE_W];
        wire [PHASE_W-1:0] guard=guards[BITS+:PHASE_W];
        wire [PHASE_W-1:0] proposed_open=cfg_open[BITS+:PHASE_W];
        wire [PHASE_W-1:0] proposed_close=cfg_close[BITS+:PHASE_W];
        wire [PHASE_W-1:0] proposed_guard=cfg_guard[BITS+:PHASE_W];

        // Equal endpoints close the lane; the dormant guard must be zero.
        assign valid_window[lane]=proposed_open<=proposed_close && proposed_close<=cfg_period &&
            (proposed_open==proposed_close ? proposed_guard==0 :
             proposed_guard!=0 && proposed_guard<=proposed_close-proposed_open);
        assign eligible[lane]=!configured || (phase>=open_at && phase<close_at &&
                                              close_at-phase>=guard);

        always_ff @(posedge clk) begin
            if(rst) begin
                overrun[lane] <= 0;
                sent_count[32*lane+:32] <= '0;
                overrun_count[32*lane+:32] <= '0;
                blocked_offer_cycles[32*lane+:32] <= '0;
            end else begin
                overrun[lane] <= 0;
                if(final_transfer && m_lane==1'(lane)) begin
                    sent_count[32*lane+:32] <= sent_count[32*lane+:32]+1'b1;
                    if(configured && busy && clocks_left==0) begin
                        overrun[lane] <= 1;
                        overrun_count[32*lane+:32] <= overrun_count[32*lane+:32]+1'b1;
                    end
                end
                if(!busy && !config_transfer && s_valid[lane] && !eligible[lane])
                    blocked_offer_cycles[32*lane+:32] <= blocked_offer_cycles[32*lane+:32]+1'b1;
            end
        end
    end

    eth_packet_arbiter #(.HIGH_BURST(HIGH_BURST),.WIDTH(74)) arbiter (
        .clk,.rst,.in_valid(packet_valid & {2{!config_transfer}}),.in_ready(s_ready),
        .in_last(last),.in_data(s_beats),.out_valid(m_valid),.out_ready(m_ready),
        .out_data(m_beat),.out_lane(m_lane)
    );

    always_ff @(posedge clk) begin
        if(rst) begin
            {configured,busy,period,phase,clocks_left,opens,closes,guards} <= '0;
            {cfg_error,active_epoch} <= '0;
        end else begin
            cfg_error <= 0;
            if(configured) begin
                phase <= phase==period-1'b1 ? '0 : phase+1'b1;
                if(busy && clocks_left!=0)
                    clocks_left <= clocks_left-1'b1;
            end
            if(config_transfer) begin
                if(cfg_period==0 || !(&valid_window)) begin
                    cfg_error <= 1;
                end else begin
                    {period,opens,closes,guards} <= {cfg_period,cfg_open,cfg_close,cfg_guard};
                    active_epoch <= active_epoch+1'b1;
                    configured <= 1;
                    phase <= '0;
                end
            end
            if(m_valid && !busy && !final_transfer) begin
                busy <= 1;
                clocks_left <= configured ? selected_close-phase-1'b1 : '0;
            end
            if(final_transfer)
                busy <= 0;
        end
    end

`ifdef FORMAL_GATE
    logic seen=0;
    always_ff @(posedge clk) begin
        seen <= 1;
        if(!seen) assume(rst);
        if(seen && !rst && !$past(rst)) begin
            for(integer lane=0;lane<2;lane=lane+1)
                if($past(s_valid[lane] && !s_ready[lane]))
                    assume(s_valid[lane] && s_beats[74*lane+:74]==$past(s_beats[74*lane+:74]));
            if($past(m_valid && !m_ready))
                assert(m_valid && {m_lane,m_beat}==$past({m_lane,m_beat}));
            assert(!$past(busy) || !$past(cfg_ready));
            assert(!m_valid || busy || eligible[m_lane]);
            assert(!(s_ready[0] && s_ready[1]));
            assert(!configured || phase<period);
            cover(overrun[0]);
            cover(configured && blocked_offer_cycles[63:32]!=0 && sent_count[63:32]!=0);
        end
    end
`endif
endmodule

`default_nettype wire
