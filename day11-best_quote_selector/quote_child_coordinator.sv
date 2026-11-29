`timescale 1ns/1ps
`default_nettype none

// Own the interval between an atomically debited sweep grant and definitive
// per-venue outcomes. A handoff is never retried after ambiguous evidence.
module quote_child_coordinator #(
    parameter integer INSTRUMENTS=4,
    parameter integer VENUES=4,
    parameter integer BUNDLES=4,
    parameter integer RES_SLOTS=8,
    parameter integer TOKEN_W=16,
    parameter integer RUN_W=32,
    parameter integer PROOF_W=16,
    parameter integer TAG_W=16,
    parameter integer PRICE_W=20,
    parameter integer QTY_W=14,
    parameter integer FEE_W=12,
    parameter integer SEQ_W=12,
    parameter integer TIME_W=16,
    localparam integer INST_W=$clog2(INSTRUMENTS+1),
    localparam integer VENUE_W=$clog2(VENUES+1),
    localparam integer SLOT_W=$clog2(RES_SLOTS+1),
    localparam integer CHILD_W=VENUE_W+PRICE_W+QTY_W+FEE_W+SEQ_W+TIME_W,
    localparam integer TOKEN_KEY_W=RUN_W+SLOT_W+TOKEN_W,
    localparam integer TX_W=TOKEN_KEY_W+TAG_W+INST_W+1+CHILD_W,
    localparam integer TOTAL_W=QTY_W+$clog2(VENUES),
    localparam integer PARENT_W=TOKEN_KEY_W+TAG_W+INST_W+1+5*TOTAL_W+VENUES*(4+QTY_W),
    localparam integer EVIDENCE_W=3+TOKEN_KEY_W+VENUE_W+PROOF_W+2+QTY_W
) (
    input wire clk,
    input wire rst,
    input wire [RUN_W-1:0] run_identity,
    input wire [TIME_W-1:0] now_tick,
    input wire grant_valid,
    output wire grant_ready,
    input wire grant_applicable,
    input wire [SLOT_W-1:0] grant_slot,
    input wire [TOKEN_W-1:0] grant_generation,
    input wire [TAG_W-1:0] grant_tag,
    input wire [INST_W-1:0] grant_instrument,
    input wire grant_buy,
    input wire [VENUES*CHILD_W-1:0] grant_children,
    input wire [TIME_W-1:0] send_lifetime,
    input wire [TIME_W-1:0] proof_lifetime,
    output wire [1:0] intake_status,

    output wire [VENUES-1:0] tx_valid,
    input wire [VENUES-1:0] tx_ready,
    output wire [VENUES-1:0] tx_applicable,
    output wire [VENUES*TX_W-1:0] tx_payload,

    input wire e_valid,
    output wire e_ready,
    input wire [RUN_W-1:0] e_run,
    input wire [SLOT_W-1:0] e_slot,
    input wire [TOKEN_W-1:0] e_generation,
    input wire [VENUE_W-1:0] e_venue,
    input wire [PROOF_W-1:0] e_serial,
    input wire [1:0] e_operation,
    input wire [QTY_W-1:0] e_filled,
    output wire evidence_valid,
    input wire evidence_ready,
    output logic [EVIDENCE_W-1:0] evidence_reply,

    output wire parent_valid,
    input wire parent_ready,
    output logic [PARENT_W-1:0] parent_summary,
    output wire [VENUES-1:0] venue_uncertain,
    output logic [VENUES-1:0] venue_fault
);
    localparam integer BUNDLE_W=BUNDLES>1 ? $clog2(BUNDLES) : 1;
    localparam integer RES_INDEX_W=RES_SLOTS>1 ? $clog2(RES_SLOTS) : 1;
    localparam integer V_INDEX_W=VENUES>1 ? $clog2(VENUES) : 1;
    localparam integer QTY_OFFSET=FEE_W+SEQ_W+TIME_W;
    localparam logic [2:0] ABSENT=0, QUEUED=1, SENT=2, UNCERTAIN=3, FINAL=4, NEVER_SENT=5, EXPIRED=6;
    localparam logic [1:0] CLOSE=1, NO_WIRE=2, UNKNOWN=3;
    localparam logic [2:0] APPLY=0, BAD_ID=1, STALE=2, EARLY=3, BAD_QUANTITY=4, REPEAT=5, CONTRADICT=6;

    logic [RUN_W-1:0] active_run;
    logic [BUNDLES-1:0] occupied, reported;
    logic [TOKEN_W-1:0] high_generation [0:RES_SLOTS-1];

    logic [SLOT_W-1:0] slots [0:BUNDLES-1];
    logic [TOKEN_W-1:0] generations [0:BUNDLES-1];
    logic [TAG_W-1:0] tags [0:BUNDLES-1];
    logic [INST_W-1:0] instruments [0:BUNDLES-1];
    logic [BUNDLES-1:0] buys;
    logic [TIME_W-1:0] birth_tick [0:BUNDLES-1];
    logic [TIME_W-1:0] send_limit [0:BUNDLES-1];
    logic [TIME_W-1:0] proof_limit [0:BUNDLES-1];
    logic [CHILD_W-1:0] child [0:BUNDLES-1][0:VENUES-1];
    logic [2:0] phase [0:BUNDLES-1][0:VENUES-1];
    logic [QTY_W-1:0] filled [0:BUNDLES-1][0:VENUES-1];
    logic [TIME_W-1:0] sent_tick [0:BUNDLES-1][0:VENUES-1];
    logic [PROOF_W-1:0] proof_serial [0:BUNDLES-1][0:VENUES-1];
    logic [1:0] proof_op [0:BUNDLES-1][0:VENUES-1];
    logic [VENUES-1:0] saw_uncertainty [0:BUNDLES-1];
    wire [VENUES-1:0] eligible [0:BUNDLES-1];
    wire [VENUES-1:0] timed_out [0:BUNDLES-1];
    wire [BUNDLES-1:0] retire_ready, held_reference;

    logic [VENUES-1:0] parsed_present;
    logic [CHILD_W-1:0] parsed [0:VENUES-1];
    logic malformed, free_found, evidence_found;
    logic [BUNDLE_W-1:0] free_index, evidence_bundle;
    logic [2:0] e_status;
    logic ack_pending, parent_held, parent_found;
    logic [BUNDLE_W-1:0] parent_cursor, parent_index, parent_hold;
    wire [BUNDLE_W-1:0] parent_selected=parent_held ? parent_hold : parent_index;

    logic [VENUES-1:0] tx_held;
    logic [BUNDLE_W-1:0] tx_hold [0:VENUES-1];
    logic [BUNDLE_W-1:0] tx_cursor [0:VENUES-1];
    wire [BUNDLE_W-1:0] tx_index [0:VENUES-1];
    wire [VENUES-1:0] handoff=tx_valid & tx_ready & tx_applicable;
    wire [VENUES-1:0] block_venue;

    wire valid_slot=int'(grant_slot)<RES_SLOTS;
    wire valid_shape=valid_slot && grant_generation!=0 && int'(grant_instrument)<INSTRUMENTS &&
                     send_lifetime!=0 && !send_lifetime[TIME_W-1] &&
                     proof_lifetime!=0 && !proof_lifetime[TIME_W-1] && !malformed;
    wire [RES_INDEX_W-1:0] grant_index=valid_slot ? RES_INDEX_W'(grant_slot) : '0;
    wire increasing=grant_generation>high_generation[grant_index];
    assign intake_status=!grant_applicable ? 2'd1 : !valid_shape ? 2'd2 : !increasing ? 2'd3 : 2'd0;
    // A qualified upstream transfer debits the entire original grant.
    // Advertise ready only when the complete offered bundle can be owned.
    assign grant_ready=!rst && (!grant_applicable ||
        (active_run!=0 && intake_status==0 && free_found));
    wire new_bundle=grant_valid && grant_ready && intake_status==0;

    wire e_key=active_run!=0 && e_run==active_run && int'(e_slot)<RES_SLOTS &&
               int'(e_venue)<VENUES && e_generation!=0 && e_serial!=0;
    wire [V_INDEX_W-1:0] e_column=int'(e_venue)<VENUES ? V_INDEX_W'(e_venue) : '0;
    wire [2:0] e_phase=phase[evidence_bundle][e_column];
    wire [QTY_W-1:0] old_filled=filled[evidence_bundle][e_column];
    wire [PROOF_W-1:0] old_serial=proof_serial[evidence_bundle][e_column];
    wire same_proof=e_operation==proof_op[evidence_bundle][e_column] && e_filled==old_filled;
    wire e_terminal=e_phase==FINAL || e_phase==NEVER_SENT;
    wire e_definitive=e_operation==CLOSE || e_operation==NO_WIRE;

    assign e_ready=!rst && (!ack_pending || evidence_ready);
    assign evidence_valid=!rst && ack_pending;
    wire take_evidence=e_valid && e_ready;
    wire apply_evidence=take_evidence && e_status==APPLY;
    wire conflict=take_evidence && e_status==CONTRADICT;

    assign parent_valid=!rst && (parent_held || parent_found);

    function automatic logic [BUNDLE_W-1:0] after_bundle(input logic [BUNDLE_W-1:0] col);
        after_bundle=col==BUNDLE_W'(BUNDLES-1) ? '0 : col+1'b1;
    endfunction

    // Native plans use consecutive packed rank positions, but ownership is
    // indexed by venue so simultaneous delivery to different venues is safe.
    always @* begin : parse_grant
        logic [CHILD_W-1:0] word_data;
        integer column;
        logic saw_empty;
        parsed_present='0;
        malformed=0;
        saw_empty=0;
        for(integer venue=0;venue<VENUES;venue=venue+1)
            parsed[venue]='0;
        for(integer rank=0;rank<VENUES;rank=rank+1) begin
            word_data=grant_children[rank*CHILD_W+:CHILD_W];
            column=int'(word_data[CHILD_W-1-:VENUE_W]);
            if(word_data==0) begin
                saw_empty=1;
            end else if(column>=VENUES || saw_empty || word_data[QTY_OFFSET+:QTY_W]==0) begin
                malformed=1;
            end else if(parsed_present[column]) begin
                malformed=1;
            end else begin
                parsed_present[column]=1;
                parsed[column]=word_data;
            end
        end
        malformed=malformed || !(|parsed_present);
    end

    always @* begin : lookup
        free_found=0;
        evidence_found=0;
        free_index='0;
        evidence_bundle='0;
        for(integer bundle=0;bundle<BUNDLES;bundle=bundle+1) begin
            if(!occupied[bundle] && !free_found) begin
                free_found=1;
                free_index=BUNDLE_W'(bundle);
            end
            if(occupied[bundle] && slots[bundle]==e_slot && generations[bundle]==e_generation) begin
                evidence_found=1;
                evidence_bundle=BUNDLE_W'(bundle);
            end
        end
    end

    always @* begin
        e_status=APPLY;
        if(!e_key)
            e_status=BAD_ID;
        else if(!evidence_found || e_phase==ABSENT || e_phase==EXPIRED || e_serial<old_serial)
            e_status=STALE;
        else if(e_phase==QUEUED)
            e_status=EARLY;
        else if(e_serial==old_serial || e_terminal)
            e_status=same_proof ? REPEAT : CONTRADICT;
        else if(e_filled<old_filled || e_filled>child[evidence_bundle][e_column][QTY_OFFSET+:QTY_W] ||
                (e_operation==NO_WIRE && e_filled!=0))
            e_status=BAD_QUANTITY;
    end

    for(genvar venue=0;venue<VENUES;venue=venue+1) begin : venues
        wire [BUNDLES-1:0] uncertain_in, unsafe_on_edge;
        logic found;
        logic [BUNDLE_W-1:0] choice;
        assign venue_uncertain[venue]=|uncertain_in;
        assign block_venue[venue]=venue_fault[venue] || (|unsafe_on_edge) ||
                                   (conflict && e_column==V_INDEX_W'(venue));

        for(genvar bundle=0;bundle<BUNDLES;bundle=bundle+1) begin : fence
            wire reports_here=apply_evidence && evidence_bundle==BUNDLE_W'(bundle) && e_column==V_INDEX_W'(venue);
            wire resolves=reports_here && e_definitive;
            assign uncertain_in[bundle]=occupied[bundle] && phase[bundle][venue]==UNCERTAIN;
            assign unsafe_on_edge[bundle]=
                (uncertain_in[bundle] || timed_out[bundle][venue] || (reports_here && e_operation==UNKNOWN)) &&
                !resolves;
        end

        always @* begin : choose
            integer index;
            choice='0;
            found=0;
            for(integer offset=0;offset<BUNDLES;offset=offset+1) begin
                index=int'(tx_cursor[venue])+offset;
                if(index>=BUNDLES)
                    index=index-BUNDLES;
                if(!found && eligible[index][venue]) begin
                    found=1;
                    choice=BUNDLE_W'(index);
                end
            end
        end

        assign tx_index[venue]=tx_held[venue] ? tx_hold[venue] : choice;
        assign tx_valid[venue]=!rst && (tx_held[venue] || found);
        assign tx_applicable[venue]=tx_valid[venue] && eligible[tx_index[venue]][venue];
        assign tx_payload[venue*TX_W+:TX_W]={
            active_run,slots[tx_index[venue]],generations[tx_index[venue]],tags[tx_index[venue]],
            instruments[tx_index[venue]],buys[tx_index[venue]],child[tx_index[venue]][venue]
        };

        always_ff @(posedge clk) begin
            if(rst) begin
                tx_held[venue]<=0;
                tx_hold[venue]<='0;
                tx_cursor[venue]<='0;
            end else if(tx_valid[venue]) begin
                if(!tx_held[venue])
                    tx_cursor[venue]<=after_bundle(tx_index[venue]);
                if(tx_ready[venue])
                    tx_held[venue]<=0;
                else if(!tx_held[venue]) begin
                    tx_held[venue]<=1;
                    tx_hold[venue]<=tx_index[venue];
                end
            end
        end
    end

    for(genvar bundle=0;bundle<BUNDLES;bundle=bundle+1) begin : bundles
        wire add=new_bundle && free_index==BUNDLE_W'(bundle);
        wire [TIME_W-1:0] elapsed=now_tick-birth_tick[bundle];
        wire send_expired=elapsed[TIME_W-1] || elapsed>=send_limit[bundle];
        wire [VENUES-1:0] waiting, held_here;
        assign held_reference[bundle]=|held_here;
        assign retire_ready[bundle]=occupied[bundle] && !reported[bundle] && !(|waiting);

        for(genvar venue=0;venue<VENUES;venue=venue+1) begin : children
            wire [2:0] current=phase[bundle][venue];
            wire [TIME_W-1:0] response_age=now_tick-sent_tick[bundle][venue];
            wire evidence_here=apply_evidence && evidence_bundle==BUNDLE_W'(bundle) && e_column==V_INDEX_W'(venue);
            assign waiting[venue]=current==QUEUED || current==SENT || current==UNCERTAIN;
            assign held_here[venue]=tx_held[venue] && tx_hold[venue]==BUNDLE_W'(bundle);
            assign eligible[bundle][venue]=occupied[bundle] && current==QUEUED && !send_expired && !block_venue[venue];
            assign timed_out[bundle][venue]=occupied[bundle] && current==SENT &&
                (response_age[TIME_W-1] || response_age>=proof_limit[bundle]);

            always_ff @(posedge clk) begin
                if(rst) begin
                    child[bundle][venue]<='0;
                    phase[bundle][venue]<=ABSENT;
                    filled[bundle][venue]<='0;
                    sent_tick[bundle][venue]<='0;
                    proof_serial[bundle][venue]<='0;
                    proof_op[bundle][venue]<='0;
                    saw_uncertainty[bundle][venue]<=0;
                end else if(add) begin
                    child[bundle][venue]<=parsed[venue];
                    phase[bundle][venue]<=parsed_present[venue] ? QUEUED : ABSENT;
                    filled[bundle][venue]<='0;
                    sent_tick[bundle][venue]<='0;
                    proof_serial[bundle][venue]<='0;
                    proof_op[bundle][venue]<='0;
                    saw_uncertainty[bundle][venue]<=0;
                end else if(occupied[bundle]) begin
                    if(current==QUEUED) begin
                        if(send_expired) begin
                            phase[bundle][venue]<=EXPIRED;
                        end else if(handoff[venue] && tx_index[venue]==BUNDLE_W'(bundle)) begin
                            sent_tick[bundle][venue]<=now_tick;
                            phase[bundle][venue]<=SENT;
                        end
                    end
                    if(evidence_here) begin
                        filled[bundle][venue]<=e_filled;
                        proof_serial[bundle][venue]<=e_serial;
                        proof_op[bundle][venue]<=e_operation;
                    end
                    if(evidence_here && e_definitive) begin
                        phase[bundle][venue]<=e_operation==CLOSE ? FINAL : NEVER_SENT;
                    end else if(timed_out[bundle][venue] || (evidence_here && e_operation==UNKNOWN)) begin
                        phase[bundle][venue]<=UNCERTAIN;
                        saw_uncertainty[bundle][venue]<=1;
                    end
                end
            end
        end

        always_ff @(posedge clk) begin
            if(rst) begin
                occupied[bundle]<=0;
                reported[bundle]<=0;
                slots[bundle]<='0;
                generations[bundle]<='0;
                tags[bundle]<='0;
                instruments[bundle]<='0;
                buys[bundle]<=0;
                birth_tick[bundle]<='0;
                send_limit[bundle]<='0;
                proof_limit[bundle]<='0;
            end else if(add) begin
                {occupied[bundle],reported[bundle]}<=2'b10;
                slots[bundle]<=grant_slot;
                generations[bundle]<=grant_generation;
                tags[bundle]<=grant_tag;
                instruments[bundle]<=grant_instrument;
                buys[bundle]<=grant_buy;
                birth_tick[bundle]<=now_tick;
                send_limit[bundle]<=send_lifetime;
                proof_limit[bundle]<=proof_lifetime;
            end else if(occupied[bundle]) begin
                if(parent_valid && parent_ready && parent_selected==BUNDLE_W'(bundle))
                    reported[bundle]<=1;
                if(reported[bundle] && !held_reference[bundle])
                    occupied[bundle]<=0;
            end
        end
    end

    always @* begin : choose_parent
        integer index;
        parent_found=0;
        parent_index='0;
        for(integer offset=0;offset<BUNDLES;offset=offset+1) begin
            index=int'(parent_cursor)+offset;
            if(index>=BUNDLES)
                index=index-BUNDLES;
            if(!parent_found && retire_ready[index]) begin
                parent_found=1;
                parent_index=BUNDLE_W'(index);
            end
        end
    end

    always @* begin : summarize
        logic [TOTAL_W-1:0] planned, transferred, total_filled, expired, no_wire;
        logic [TOTAL_W-1:0] quantity;
        logic [VENUES*3-1:0] end_states;
        logic [VENUES*QTY_W-1:0] amounts;
        {planned,transferred,total_filled,expired,no_wire,end_states,amounts}='0;
        for(integer venue=0;venue<VENUES;venue=venue+1) begin
            quantity=TOTAL_W'(child[parent_selected][venue][QTY_OFFSET+:QTY_W]);
            planned=planned+quantity;
            total_filled=total_filled+TOTAL_W'(filled[parent_selected][venue]);
            if(phase[parent_selected][venue]==FINAL || phase[parent_selected][venue]==NEVER_SENT)
                transferred=transferred+quantity;
            if(phase[parent_selected][venue]==EXPIRED)
                expired=expired+quantity;
            if(phase[parent_selected][venue]==NEVER_SENT)
                no_wire=no_wire+quantity;
            end_states[venue*3+:3]=phase[parent_selected][venue];
            amounts[venue*QTY_W+:QTY_W]=filled[parent_selected][venue];
        end
        parent_summary={active_run,slots[parent_selected],generations[parent_selected],tags[parent_selected],
                        instruments[parent_selected],buys[parent_selected],planned,transferred,total_filled,
                        expired,no_wire,saw_uncertainty[parent_selected],end_states,amounts};
    end

    always_ff @(posedge clk) begin
        if(rst) begin
            active_run<=run_identity;
            {ack_pending,evidence_reply,parent_held,parent_hold,parent_cursor,venue_fault}<='0;
            for(integer slot=0;slot<RES_SLOTS;slot=slot+1)
                high_generation[slot]<='0;
        end else begin
            if(new_bundle)
                high_generation[grant_index]<=grant_generation;
            if(e_ready)
                ack_pending<=e_valid;
            if(take_evidence)
                evidence_reply<={e_status,e_run,e_slot,e_generation,e_venue,e_serial,e_operation,e_filled};
            if(conflict)
                venue_fault[e_column]<=1;
            if(parent_valid) begin
                if(parent_ready) begin
                    parent_held<=0;
                    parent_cursor<=after_bundle(parent_selected);
                end else if(!parent_held) begin
                    parent_held<=1;
                    parent_hold<=parent_selected;
                end
            end
        end
    end

`ifdef FORMAL_CHILD
    localparam integer TOTAL_OFFSET=VENUES*(4+QTY_W);
    wire [TOTAL_W-1:0] settled_planned=parent_summary[TOTAL_OFFSET+4*TOTAL_W+:TOTAL_W];
    wire [TOTAL_W-1:0] settled_handed=parent_summary[TOTAL_OFFSET+3*TOTAL_W+:TOTAL_W];
    wire [TOTAL_W-1:0] settled_filled=parent_summary[TOTAL_OFFSET+2*TOTAL_W+:TOTAL_W];
    wire [TOTAL_W-1:0] settled_expired=parent_summary[TOTAL_OFFSET+TOTAL_W+:TOTAL_W];
    wire [TOTAL_W-1:0] settled_no_wire=parent_summary[TOTAL_OFFSET+:TOTAL_W];
    logic sampled=0;
    always_ff @(posedge clk) begin
        sampled<=1;
        if(!sampled)
            assume(rst);
        if(sampled && !rst && !$past(rst)) begin
            if(grant_valid && grant_ready && grant_applicable)
                assert(new_bundle && valid_shape && increasing && free_found);
            if($past(evidence_valid && !evidence_ready))
                assert(evidence_valid && $stable(evidence_reply));
            if($past(parent_valid && !parent_ready))
                assert(parent_valid && $stable(parent_summary));
            if(parent_valid) begin
                assert(retire_ready[parent_selected]);
                assert({1'b0,settled_planned}=={1'b0,settled_handed}+{1'b0,settled_expired});
                assert({1'b0,settled_filled}+{1'b0,settled_no_wire}<={1'b0,settled_handed});
            end
            for(integer lane=0;lane<VENUES;lane=lane+1) begin
                if($past(tx_valid[lane] && !tx_ready[lane]))
                    assert(tx_valid[lane] && $stable(tx_payload[lane*TX_W+:TX_W]));
                if(handoff[lane])
                    assert(phase[tx_index[lane]][lane]==QUEUED && !block_venue[lane]);
            end
            for(integer b=0;b<BUNDLES;b=b+1)
                for(integer lane=0;lane<VENUES;lane=lane+1)
                    if(occupied[b])
                        assert(filled[b][lane]<=child[b][lane][QTY_OFFSET+:QTY_W]);
            cover(|venue_uncertain);
            cover(parent_valid);
            cover(conflict);
            cover(parent_valid && settled_filled!=0 && settled_expired!=0);
        end
    end
`endif
endmodule

`default_nettype wire
