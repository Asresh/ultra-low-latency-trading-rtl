`timescale 1ns/1ps
`default_nettype none

// Shared admission ledger for independent quote adapters. A grant counts as
// potential venue exposure until definitive, generation-matched evidence.
module quote_self_match_guard #(
    parameter integer SLOTS=8,
    parameter integer INSTRUMENTS=3,
    parameter integer VENUES=2,
    parameter integer GROUP_W=6,
    parameter integer PRICE_W=16,
    parameter integer QTY_W=16,
    parameter integer GEN_W=16,
    localparam integer SLOT_W=$clog2(SLOTS+1),
    localparam integer INST_W=$clog2(INSTRUMENTS+1),
    localparam integer VENUE_W=$clog2(VENUES+1)
) (
    input wire clk,
    input wire rst,
    input wire s_valid,
    output wire s_ready,
    input wire [SLOT_W-1:0] s_slot,
    input wire [INST_W-1:0] s_instrument,
    input wire [VENUE_W-1:0] s_venue,
    input wire [GROUP_W-1:0] s_group,
    input wire s_ask,
    input wire [PRICE_W-1:0] s_price,
    input wire [QTY_W-1:0] s_quantity,
    input wire [15:0] s_tag,

    output wire m_valid,
    input wire m_ready,
    output logic [2:0] m_status,
    output logic [SLOT_W-1:0] m_slot,
    output logic [INST_W-1:0] m_instrument,
    output logic [VENUE_W-1:0] m_venue,
    output logic [GROUP_W-1:0] m_group,
    output logic m_ask,
    output logic [PRICE_W-1:0] m_price,
    output logic [QTY_W-1:0] m_quantity,
    output logic [15:0] m_tag,
    output logic [GEN_W-1:0] m_generation,
    output logic [SLOT_W-1:0] m_blocker,
    output logic [GEN_W-1:0] m_blocker_generation,
    output logic [PRICE_W-1:0] m_blocker_price,
    output logic m_blocker_confirmed,

    input wire e_valid,
    output wire e_ready,
    input wire [1:0] e_op,
    input wire [SLOT_W-1:0] e_slot,
    input wire [GEN_W-1:0] e_generation,
    output wire a_valid,
    input wire a_ready,
    output logic [1:0] a_status,
    output logic [1:0] a_op,
    output logic [SLOT_W-1:0] a_slot,
    output logic [GEN_W-1:0] a_generation,
    output logic [1:0] a_before,
    output logic [1:0] a_after,
    output wire [SLOTS-1:0] active_slots,
    output wire [SLOTS-1:0] confirmed_slots
);
    localparam integer INDEX_W=SLOTS>1 ? $clog2(SLOTS) : 1;
    localparam logic [1:0] FREE=0, RESERVED=1, LIVE=2;
    localparam logic [1:0] ACCEPTED=0, NEVER_LIVE=1, CLOSED=2;
    localparam logic [2:0] GRANTED=0, BAD_REQUEST=1, OCCUPIED=2, EXHAUSTED=3, CROSSING=4;
    localparam logic [1:0] APPLIED=0, BAD_SLOT=1, STALE=2, BAD_TRANSITION=3;

    logic [1:0] phase [0:SLOTS-1];
    logic [GEN_W-1:0] generation [0:SLOTS-1];
    logic [INST_W-1:0] instrument [0:SLOTS-1];
    logic [VENUE_W-1:0] venue [0:SLOTS-1];
    logic [GROUP_W-1:0] groups [0:SLOTS-1];
    logic [SLOTS-1:0] asks;
    logic [PRICE_W-1:0] price [0:SLOTS-1];
    logic pending_grant, pending_ack;

    wire input_in_range=int'(s_slot)<SLOTS;
    wire evidence_in_range=int'(e_slot)<SLOTS;
    wire [INDEX_W-1:0] input_index=input_in_range ? INDEX_W'(s_slot) : '0;
    wire [INDEX_W-1:0] evidence_index=evidence_in_range ? INDEX_W'(e_slot) : '0;
    wire input_key_ok=input_in_range && int'(s_instrument)<INSTRUMENTS &&
                      int'(s_venue)<VENUES && s_quantity!=0;
    wire [1:0] prior_phase=phase[evidence_index];
    wire evidence_matches=prior_phase!=FREE && e_generation==generation[evidence_index];
    wire transition_ok=(prior_phase==RESERVED && (e_op==ACCEPTED || e_op==NEVER_LIVE)) ||
                       (prior_phase==LIVE && e_op==CLOSED);
    wire [1:0] evidence_status=!evidence_in_range ? BAD_SLOT : !evidence_matches ? STALE :
                               !transition_ok ? BAD_TRANSITION : APPLIED;
    wire [1:0] confirmed_phase=e_op==ACCEPTED ? LIVE : FREE;

    assign m_valid=!rst && pending_grant;
    assign a_valid=!rst && pending_ack;
    assign s_ready=!rst && (!pending_grant || m_ready);
    assign e_ready=!rst && (!pending_ack || a_ready);
    wire take_request=s_valid && s_ready;
    wire take_evidence=e_valid && e_ready;
    wire settle=take_evidence && evidence_status==APPLIED;
    wire [SLOTS-1:0] crossing, effective_live, effective_active;
    logic crossing_found;
    logic [INDEX_W-1:0] blocker_index;
    wire [2:0] request_status=!input_key_ok ? BAD_REQUEST : effective_active[input_index] ? OCCUPIED :
                              (&generation[input_index]) ? EXHAUSTED : crossing_found ? CROSSING : GRANTED;
    wire grant=take_request && request_status==GRANTED;

    for(genvar row=0;row<SLOTS;row=row+1) begin : rows
        wire update=settle && evidence_index==INDEX_W'(row);
        wire [1:0] effective_phase=update ? confirmed_phase : phase[row];
        assign active_slots[row]=phase[row]!=FREE;
        assign confirmed_slots[row]=phase[row]==LIVE;
        assign effective_active[row]=effective_phase!=FREE;
        assign effective_live[row]=effective_phase==LIVE;
        assign crossing[row]=effective_active[row] &&
               {instrument[row],venue[row],groups[row]}=={s_instrument,s_venue,s_group} &&
               asks[row]!=s_ask && (s_ask ? s_price<=price[row] : s_price>=price[row]);

        always_ff @(posedge clk) begin
            if(rst) begin
                {phase[row],generation[row],instrument[row],venue[row],groups[row],asks[row],price[row]}<='0;
            end else if(grant && input_index==INDEX_W'(row)) begin
                phase[row]<=RESERVED;
                generation[row]<=generation[row]+1'b1;
                {instrument[row],venue[row],groups[row],asks[row],price[row]}<=
                    {s_instrument,s_venue,s_group,s_ask,s_price};
            end else if(update) begin
                phase[row]<=confirmed_phase;
            end
        end
    end

    always @* begin
        crossing_found=0;
        blocker_index='0;
        for(integer row=0;row<SLOTS;row=row+1)
            if(!crossing_found && crossing[row]) begin
                crossing_found=1;
                blocker_index=INDEX_W'(row);
            end
    end

    always_ff @(posedge clk) begin
        if(rst) begin
            {pending_grant,m_status,m_slot,m_instrument,m_venue,m_group,m_ask,m_price,m_quantity,m_tag,
             m_generation,m_blocker,m_blocker_generation,m_blocker_price,m_blocker_confirmed}<='0;
            {pending_ack,a_status,a_op,a_slot,a_generation,a_before,a_after}<='0;
        end else begin
            if(s_ready)
                pending_grant<=s_valid;
            if(e_ready)
                pending_ack<=e_valid;
            if(take_request) begin
                {m_status,m_slot,m_instrument,m_venue,m_group,m_ask,m_price,m_quantity,m_tag}<=
                    {request_status,s_slot,s_instrument,s_venue,s_group,s_ask,s_price,s_quantity,s_tag};
                m_generation<=grant ? generation[input_index]+1'b1 : '0;
                m_blocker<=request_status==CROSSING ? SLOT_W'(blocker_index) : SLOT_W'(SLOTS);
                {m_blocker_generation,m_blocker_price,m_blocker_confirmed}<=request_status==CROSSING ?
                    {generation[blocker_index],price[blocker_index],effective_live[blocker_index]} : '0;
            end
            if(take_evidence) begin
                {a_status,a_op,a_slot,a_generation}<={evidence_status,e_op,e_slot,e_generation};
                a_before<=evidence_in_range ? prior_phase : FREE;
                a_after<=settle ? confirmed_phase : evidence_in_range ? prior_phase : FREE;
            end
        end
    end

`ifdef FORMAL_SELF_MATCH
    logic initialized=0;
    always_ff @(posedge clk) begin
        initialized<=1;
        if(!initialized)
            assume(rst);
        if(initialized && !rst && !$past(rst)) begin
            if($past(m_valid && !m_ready))
                assert(m_valid && $stable({m_status,m_slot,m_instrument,m_venue,m_group,m_ask,m_price,
                    m_quantity,m_tag,m_generation,m_blocker,m_blocker_generation,m_blocker_price,m_blocker_confirmed}));
            if($past(a_valid && !a_ready))
                assert(a_valid && $stable({a_status,a_op,a_slot,a_generation,a_before,a_after}));
            assert(!grant || !(|crossing));
            for(integer lo=0;lo<SLOTS;lo=lo+1)
                for(integer hi=lo+1;hi<SLOTS;hi=hi+1)
                    if(active_slots[lo] && active_slots[hi] && asks[lo]!=asks[hi] &&
                       {instrument[lo],venue[lo],groups[lo]}=={instrument[hi],venue[hi],groups[hi]})
                        assert(asks[lo] ? price[lo]>price[hi] : price[hi]>price[lo]);
            cover(settle && grant && evidence_index==input_index && e_op==CLOSED);
            cover(m_valid && m_status==CROSSING && m_blocker_confirmed);
            cover(m_valid && m_status==CROSSING && !m_blocker_confirmed);
        end
    end
`endif
endmodule

`default_nettype wire
