`timescale 1ns/1ps
`default_nettype none

// Weighted deficit arbitration over native vector-credit-eligible heads.
// Virtual rounds advance only on an actual booking, never under a stall.
module vector_credit_scheduler #(
    parameter integer LANES=3,
    parameter integer DEPTH=4,
    parameter integer SLOTS=9,
    parameter integer DESC_W=6,
    parameter integer BYTE_W=12,
    parameter integer GEN_W=12,
    parameter integer RUN_W=12,
    parameter integer DATA_W=64,
    parameter integer DESCRIPTOR_WORK=64,
    parameter logic [DESC_W-1:0] PORT_DESCRIPTORS=DESC_W'(12),
    parameter logic [BYTE_W-1:0] PORT_BYTES=BYTE_W'(2048),
    parameter logic [LANES*DESC_W-1:0] LANE_DESCRIPTORS={LANES{DESC_W'(6)}},
    parameter logic [LANES*BYTE_W-1:0] LANE_BYTES={LANES{BYTE_W'(1024)}},
    parameter logic [LANES*BYTE_W-1:0] QUANTA={LANES{BYTE_W'(256)}},
    localparam integer LANE_W=$clog2(LANES+1),
    localparam integer SLOT_W=$clog2(SLOTS+1),
    localparam integer COUNT_W=$clog2(DEPTH+1),
    localparam integer DESCRIPTOR_W=DESC_W+$clog2(DESCRIPTOR_WORK+1),
    localparam integer COST_W=(DESCRIPTOR_W>BYTE_W ? DESCRIPTOR_W : BYTE_W)+1,
    localparam integer BALANCE_W=COST_W+1
) (
    input wire clk,rst,
    input wire [RUN_W-1:0] run_identity,
    input wire [LANES-1:0] s_valid,
    output wire [LANES-1:0] s_ready,s_rejected,
    input wire [LANES*DESC_W-1:0] s_descriptors,
    input wire [LANES*BYTE_W-1:0] s_bytes,
    input wire [LANES*16-1:0] s_tags,
    input wire [LANES*DATA_W-1:0] s_payloads,

    output wire g_valid,
    input wire g_ready,
    output wire [2:0] g_status,
    output wire [SLOT_W-1:0] g_slot,
    output wire [LANE_W-1:0] g_lane,
    output wire [RUN_W-1:0] g_run,
    output wire [GEN_W-1:0] g_generation,
    output wire [DESC_W-1:0] g_descriptors,
    output wire [BYTE_W-1:0] g_bytes,
    output wire [15:0] g_tag,
    output wire [DATA_W-1:0] g_payload,
    output wire [3:0] g_blocked,

    input wire r_valid,
    output wire r_ready,
    input wire [SLOT_W-1:0] r_slot,
    input wire [RUN_W-1:0] r_run,
    input wire [GEN_W-1:0] r_generation,
    input wire [1:0] r_mask,
    input wire [DESC_W-1:0] r_descriptor_total,
    input wire [BYTE_W-1:0] r_byte_total,
    input wire [15:0] r_tag,
    output wire a_valid,
    input wire a_ready,
    output wire [2:0] a_status,
    output wire [SLOT_W-1:0] a_slot,
    output wire [RUN_W-1:0] a_run,
    output wire [GEN_W-1:0] a_generation,
    output wire [15:0] a_tag,
    output wire [DESC_W-1:0] a_released_descriptors,
    output wire [BYTE_W-1:0] a_released_bytes,
    output wire a_closed,

    output wire [DESC_W-1:0] used_port_descriptors,
    output wire [BYTE_W-1:0] used_port_bytes,
    output wire [LANES*DESC_W-1:0] used_lane_descriptors,
    output wire [LANES*BYTE_W-1:0] used_lane_bytes,
    output wire [SLOTS-1:0] active_slots,exhausted_slots,
    output wire [LANES*COUNT_W-1:0] queue_depth,
    output wire [LANES-1:0] credit_eligible,
    output wire [LANES*BALANCE_W-1:0] lane_deficits,
    output wire [BALANCE_W-1:0] advances
);
    localparam integer QUEUE_W=DESC_W+BYTE_W+16+DATA_W;
    localparam integer POINTER_W=DEPTH>1 ? $clog2(DEPTH) : 1;
    localparam integer LANE_INDEX_W=LANES>1 ? $clog2(LANES) : 1;
    localparam integer SLOT_INDEX_W=SLOTS>1 ? $clog2(SLOTS) : 1;

    logic [RUN_W-1:0] active_run;
    logic [LANE_INDEX_W-1:0] lane_cursor, selected_lane;
    logic [SLOT_INDEX_W-1:0] slot_cursor, selected_slot;
    logic slot_found, have_funded, lane_found;
    logic [BALANCE_W-1:0] jump;
    wire [SLOTS-1:0] bookable_slots;
    wire [DESC_W-1:0] effective_port_descriptors;
    wire [BYTE_W-1:0] effective_port_bytes;
    wire [LANES*DESC_W-1:0] effective_lane_descriptors;
    wire [LANES*BYTE_W-1:0] effective_lane_bytes;
    wire [LANES-1:0] has_funds, now_funded;
    wire [BALANCE_W-1:0] rounds_needed [0:LANES-1];
    wire [QUEUE_W-1:0] head [0:LANES-1];
    wire gate_ready;
    wire issue=gate_ready && lane_found;
    wire [DESC_W-1:0] issue_descriptors;
    wire [BYTE_W-1:0] issue_bytes;
    wire [15:0] issue_tag;
    wire [DATA_W-1:0] issue_payload;
    assign {issue_descriptors,issue_bytes,issue_tag,issue_payload}=head[selected_lane];
    assign advances=issue ? jump : '0;

    function automatic logic [POINTER_W-1:0] advance_pointer(input logic [POINTER_W-1:0] pointer);
        advance_pointer=pointer==POINTER_W'(DEPTH-1) ? '0 : pointer+1'b1;
    endfunction

    always @* begin : choose_slot
        integer at;
        {slot_found,selected_slot}='0;
        for(integer step=0;step<SLOTS;step=step+1) begin
            at=int'(slot_cursor)+step;
            if(at>=SLOTS) at=at-SLOTS;
            if(!slot_found && bookable_slots[at]) begin
                selected_slot=SLOT_INDEX_W'(at);
                slot_found=1;
            end
        end
    end

    // A jump compresses empty DRR rounds. Its minimum guarantees that
    // some currently feasible head is funded on the same booking edge.
    always @* begin : choose_jump
        have_funded=|(credit_eligible & has_funds);
        jump='0;
        if(!have_funded) begin
            for(integer lane=0;lane<LANES;lane=lane+1)
                if(credit_eligible[lane] && (jump==0 || rounds_needed[lane]<jump))
                    jump=rounds_needed[lane];
        end
    end

    always @* begin : choose_head
        integer at;
        {lane_found,selected_lane}='0;
        for(integer step=0;step<LANES;step=step+1) begin
            at=int'(lane_cursor)+step;
            if(at>=LANES) at=at-LANES;
            if(!lane_found && credit_eligible[at] && now_funded[at]) begin
                selected_lane=LANE_INDEX_W'(at);
                lane_found=1;
            end
        end
    end

    for(genvar lane=0;lane<LANES;lane=lane+1) begin : queues
        localparam logic [BYTE_W-1:0] CONFIGURED_QUANTUM=QUANTA[lane*BYTE_W+:BYTE_W];
        localparam logic [BALANCE_W-1:0] QUANTUM=CONFIGURED_QUANTUM==0 ? BALANCE_W'(1) :
                                                                       BALANCE_W'(CONFIGURED_QUANTUM);
        logic [QUEUE_W-1:0] data [0:DEPTH-1];
        logic [POINTER_W-1:0] reader,writer;
        logic [COUNT_W-1:0] count;
        logic [BALANCE_W-1:0] deficit;
        wire [DESC_W-1:0] input_d=s_descriptors[lane*DESC_W+:DESC_W];
        wire [BYTE_W-1:0] input_b=s_bytes[lane*BYTE_W+:BYTE_W];
        wire acceptable=active_run!=0 && input_d!=0 && input_b!=0 &&
            input_d<=PORT_DESCRIPTORS && input_b<=PORT_BYTES &&
            input_d<=LANE_DESCRIPTORS[lane*DESC_W+:DESC_W] &&
            input_b<=LANE_BYTES[lane*BYTE_W+:BYTE_W];
        wire pop=issue && selected_lane==LANE_INDEX_W'(lane);
        wire push=s_valid[lane] && s_ready[lane] && acceptable;
        wire [COUNT_W-1:0] next_count=count-COUNT_W'(pop)+COUNT_W'(push);
        wire [DESC_W-1:0] head_d=head[lane][QUEUE_W-1-:DESC_W];
        wire [BYTE_W-1:0] head_b=head[lane][DATA_W+16+:BYTE_W];
        wire [BALANCE_W-1:0] charge=BALANCE_W'(head_b)+
            BALANCE_W'(DESCRIPTOR_WORK)*BALANCE_W'(head_d);
        wire [BALANCE_W-1:0] missing=charge-deficit;
        wire [BALANCE_W-1:0] funded=deficit+jump*QUANTUM;
        assign s_ready[lane]=!rst && (!acceptable || count<COUNT_W'(DEPTH) || pop);
        assign s_rejected[lane]=s_valid[lane] && s_ready[lane] && !acceptable;
        assign head[lane]=data[reader];
        assign queue_depth[lane*COUNT_W+:COUNT_W]=count;
        assign lane_deficits[lane*BALANCE_W+:BALANCE_W]=deficit;
        assign credit_eligible[lane]=!rst && count!=0 && slot_found &&
            head_d<=effective_port_descriptors && head_b<=effective_port_bytes &&
            head_d<=effective_lane_descriptors[lane*DESC_W+:DESC_W] &&
            head_b<=effective_lane_bytes[lane*BYTE_W+:BYTE_W];
        assign has_funds[lane]=deficit>=charge;
        assign now_funded[lane]=funded>=charge;
        assign rounds_needed[lane]=has_funds[lane] ? '0 : ((missing-1'b1)/QUANTUM)+1'b1;

        always_ff @(posedge clk) begin
            if(rst) begin
                {reader,writer,count,deficit}<='0;
            end else begin
                if(push) begin
                    data[writer]<={input_d,input_b,s_tags[lane*16+:16],s_payloads[lane*DATA_W+:DATA_W]};
                    writer<=advance_pointer(writer);
                end
                if(pop)
                    reader<=advance_pointer(reader);
                count<=next_count;
                if(next_count==0)
                    deficit<='0;
                else if(issue && credit_eligible[lane])
                    deficit<=funded-(pop ? charge : BALANCE_W'(0));
            end
        end

`ifdef FORMAL_SELECT
        logic observed=0;
        always_ff @(posedge clk) begin
            observed<=1;
            if(observed && !rst && !$past(rst)) begin
                assert(count<=COUNT_W'(DEPTH));
                assert(int'(reader)<DEPTH && int'(writer)<DEPTH);
                if(count==0)
                    assert(deficit==0);
                if(pop)
                    assert(credit_eligible[lane] && count!=0 && funded>=charge);
                if($past(count!=0 && !pop))
                    assert($stable(head[lane]));
                if($past(count==COUNT_W'(DEPTH) && push && pop))
                    assert(count==COUNT_W'(DEPTH));
            end
        end
`endif
    end

    always_ff @(posedge clk) begin
        if(rst) begin
            active_run<=run_identity;
            {slot_cursor,lane_cursor}<='0;
        end else if(issue) begin
            slot_cursor<=selected_slot==SLOT_INDEX_W'(SLOTS-1) ? '0 : selected_slot+1'b1;
            lane_cursor<=selected_lane==LANE_INDEX_W'(LANES-1) ? '0 : selected_lane+1'b1;
        end
    end

    vector_credit_gate #(
        .LANES(LANES),.SLOTS(SLOTS),.DESC_W(DESC_W),.BYTE_W(BYTE_W),.GEN_W(GEN_W),.RUN_W(RUN_W),
        .DATA_W(DATA_W),.PORT_DESCRIPTORS(PORT_DESCRIPTORS),.PORT_BYTES(PORT_BYTES),
        .LANE_DESCRIPTORS(LANE_DESCRIPTORS),.LANE_BYTES(LANE_BYTES)
    ) ledger (
        .s_valid(issue),.s_ready(gate_ready),.s_slot(SLOT_W'(selected_slot)),.s_lane(LANE_W'(selected_lane)),
        .s_run(active_run),.s_descriptors(issue_descriptors),.s_bytes(issue_bytes),
        .s_tag(issue_tag),.s_payload(issue_payload),.*
    );

`ifdef FORMAL_SELECT
    logic sampled=0;
    always_ff @(posedge clk) begin
        sampled<=1;
        if(!sampled)
            assume(rst);
        if(sampled && !rst && !$past(rst)) begin
            assert(!g_valid || (g_status==0 && g_generation!=0 && g_blocked==0));
            assert(!gate_ready || !(|credit_eligible) || issue);
            if(issue)
                assert(bookable_slots[selected_slot]);
            if($past(issue)) begin
                assert(g_valid && g_slot==$past(SLOT_W'(selected_slot)) &&
                       g_lane==$past(LANE_W'(selected_lane)) && g_run==$past(active_run));
                assert({g_descriptors,g_bytes,g_tag,g_payload}==
                       $past({issue_descriptors,issue_bytes,issue_tag,issue_payload}));
            end
            if($past(g_valid && !g_ready))
                assert(g_valid && $stable({g_status,g_slot,g_lane,g_run,g_generation,g_descriptors,g_bytes,g_tag,g_payload,g_blocked}));
            cover(issue && jump>1);
            cover(issue && queue_depth[0+:COUNT_W]!=0 && !credit_eligible[0]);
            cover(issue && active_slots[selected_slot] && bookable_slots[selected_slot]);
        end
    end
`endif
endmodule

`default_nettype wire
