`timescale 1ns/1ps
`default_nettype none

// Independent native packet sources share one bounded byte store. An unused
// guaranteed slot can never be borrowed at another flow's expense.
module channel_packet_pool #(
    parameter integer FLOWS=3,
    parameter integer SLOTS=5,
    parameter integer IN_BYTES=8,
    parameter integer OUT_BYTES=5,
    parameter integer MAX_FRAME=128,
    localparam integer FLOW_W=$clog2(FLOWS+1),
    localparam integer QUOTA_W=$clog2(SLOTS+1)
) (
    input wire clk,
    input wire rst,
    input wire [FLOWS-1:0] s_valid,
    output logic [FLOWS-1:0] s_ready,
    input wire [FLOWS*IN_BYTES*8-1:0] s_data,
    input wire [FLOWS*IN_BYTES-1:0] s_keep,
    input wire [FLOWS-1:0] s_first,s_last,
    input wire [FLOWS*16-1:0] s_tag,
    input wire [FLOWS-1:0] abort_valid,
    output wire [FLOWS-1:0] abort_ready,

    output wire m_valid,
    input wire m_ready,
    output logic [OUT_BYTES*8-1:0] m_data,
    output logic [OUT_BYTES-1:0] m_keep,
    output wire m_first,m_last,
    output wire [FLOW_W-1:0] m_flow,
    output wire [15:0] m_tag,

    output wire [FLOWS-1:0] report_valid,
    input wire [FLOWS-1:0] report_ready,
    output wire [FLOWS*16-1:0] report_tag,report_bytes,
    output wire [FLOWS*3-1:0] report_status,

    input wire cfg_valid,
    output wire cfg_ready,
    input wire [FLOW_W-1:0] cfg_flow,
    input wire [QUOTA_W-1:0] cfg_guarantee,cfg_limit,
    output wire cfg_result_valid,
    input wire cfg_result_ready,
    output logic [2:0] cfg_status,
    output logic [FLOW_W-1:0] cfg_result_flow,
    output logic [QUOTA_W-1:0] cfg_result_guarantee,cfg_result_limit,

    output wire [FLOWS*QUOTA_W-1:0] flow_occupied,
    output logic [QUOTA_W-1:0] free_slots
);
    localparam integer FLOW_INDEX_W=FLOWS>1 ? $clog2(FLOWS) : 1;
    localparam integer SLOT_W=SLOTS>1 ? $clog2(SLOTS) : 1;
    localparam integer START_GUARANTEE=SLOTS>=FLOWS ? 1 : 0;
    localparam logic [1:0] IDLE=0,CAPTURE=1,DRAIN=2;
    localparam logic [2:0] OK=0,BAD_KEEP=1,BAD_TAG=2,TOO_LONG=3,BAD_FIRST=4,ABORTED=5;
    localparam logic [2:0] CFG_OK=0,BAD_FLOW=1,BAD_LIMIT=2,BUSY=3,NO_RESERVE=4;

    logic [7:0] memory [0:SLOTS*MAX_FRAME-1];
    logic [SLOTS-1:0] busy_slots;
    logic [15:0] lengths [0:SLOTS-1], tags [0:SLOTS-1];
    logic [QUOTA_W-1:0] guarantees [0:FLOWS-1], limits [0:FLOWS-1], occupancy [0:FLOWS-1];
    logic [1:0] input_state [0:FLOWS-1];
    logic [SLOT_W-1:0] write_slot [0:FLOWS-1];
    logic [15:0] input_tag [0:FLOWS-1], stored [0:FLOWS-1], observed [0:FLOWS-1];
    logic [2:0] sticky [0:FLOWS-1];

    logic [SLOT_W-1:0] fifo [0:FLOWS-1][0:SLOTS-1];
    logic [SLOT_W-1:0] fifo_head [0:FLOWS-1], fifo_tail [0:FLOWS-1];
    logic [QUOTA_W-1:0] fifo_size [0:FLOWS-1];
    logic [FLOWS-1:0] verdict_pending;
    logic [15:0] verdict_tag [0:FLOWS-1], verdict_bytes [0:FLOWS-1];
    logic [2:0] verdict_status [0:FLOWS-1];

    logic free_found, input_found, output_found;
    logic [SLOT_W-1:0] free_index;
    logic [FLOW_INDEX_W-1:0] ingress_cursor, ingress_index;
    logic [FLOW_INDEX_W-1:0] egress_cursor, egress_index, egress_hold;
    logic egress_locked;
    logic [15:0] offset;
    wire [FLOW_INDEX_W-1:0] selected_flow=egress_locked ? egress_hold : egress_index;
    wire [SLOT_W-1:0] read_slot=fifo[selected_flow][fifo_head[selected_flow]];
    wire [15:0] output_remaining=lengths[read_slot]-offset;
    wire finish_output=m_valid && m_ready && m_last;

    wire [FLOWS-1:0] candidates, releases, take_abort, can_allocate;
    wire [FLOWS-1:0] pushes, pops;
    wire [IN_BYTES-1:0] input_masks [0:FLOWS-1];
    wire [15:0] incoming [0:FLOWS-1];
    wire [16:0] length_after [0:FLOWS-1], total_after [0:FLOWS-1];
    logic [2:0] input_error [0:FLOWS-1];

    wire [SLOT_W-1:0] capture_index=input_state[ingress_index]==CAPTURE ?
                                   write_slot[ingress_index] : free_index;
    wire allocates=!rst && input_found && input_state[ingress_index]==IDLE &&
                   input_error[ingress_index]==OK;
    logic cfg_pending;
    logic [2:0] cfg_outcome;
    logic [31:0] reserved_deficit;
    wire cfg_legal_flow=int'(cfg_flow)<FLOWS;
    wire [FLOW_INDEX_W-1:0] cfg_index=cfg_legal_flow ? FLOW_INDEX_W'(cfg_flow) : '0;
    wire cfg_take=cfg_valid && cfg_ready;
    wire cfg_apply=cfg_take && cfg_outcome==CFG_OK;
    assign cfg_result_valid=!rst && cfg_pending;
    assign cfg_ready=!rst && (!cfg_pending || cfg_result_ready);
    assign m_valid=!rst && (egress_locked || output_found);
    assign m_flow=m_valid ? FLOW_W'(selected_flow) : '0;
    assign m_tag=m_valid ? tags[read_slot] : '0;
    assign m_first=m_valid && offset==0;
    assign m_last=m_valid && int'(output_remaining)<=OUT_BYTES;

    function automatic logic [15:0] lane_count(input logic [IN_BYTES-1:0] mask);
        logic [15:0] count;
        count='0;
        for(integer lane=0;lane<IN_BYTES;lane=lane+1)
            count=count+16'(mask[lane]);
        return count;
    endfunction

    function automatic logic [FLOW_INDEX_W-1:0] after_flow(input logic [FLOW_INDEX_W-1:0] n);
        after_flow=n==FLOW_INDEX_W'(FLOWS-1) ? '0 : n+1'b1;
    endfunction

    function automatic logic [SLOT_W-1:0] after_slot(input logic [SLOT_W-1:0] n);
        after_slot=n==SLOT_W'(SLOTS-1) ? '0 : n+1'b1;
    endfunction

    always @* begin : capacity
        logic [31:0] changed_reserve,changed_deficit;
        integer guarantee;
        free_found=0;
        free_index='0;
        free_slots='0;
        for(integer slot=0;slot<SLOTS;slot=slot+1) begin
            if(!busy_slots[slot]) begin
                if(!free_found) free_index=SLOT_W'(slot);
                free_found=1;
                free_slots=free_slots+1'b1;
            end
        end
        {reserved_deficit,changed_reserve,changed_deficit}='0;
        for(integer flow=0;flow<FLOWS;flow=flow+1) begin
            if(guarantees[flow]>occupancy[flow])
                reserved_deficit=reserved_deficit+32'(guarantees[flow]-occupancy[flow]);
            guarantee=flow==int'(cfg_index) ? int'(cfg_guarantee) : int'(guarantees[flow]);
            changed_reserve=changed_reserve+32'(guarantee);
            if(guarantee>int'(occupancy[flow]))
                changed_deficit=changed_deficit+32'(guarantee-int'(occupancy[flow]));
        end
        cfg_outcome=CFG_OK;
        if(!cfg_legal_flow)
            cfg_outcome=BAD_FLOW;
        else if(cfg_guarantee>cfg_limit || int'(cfg_limit)>SLOTS)
            cfg_outcome=BAD_LIMIT;
        else if(cfg_limit<occupancy[cfg_index])
            cfg_outcome=BUSY;
        else if(changed_reserve>32'(SLOTS) || changed_deficit>32'(free_slots))
            cfg_outcome=NO_RESERVE;
    end

    for(genvar flow=0;flow<FLOWS;flow=flow+1) begin : flows
        wire idle=input_state[flow]==IDLE;
        wire collecting=input_state[flow]==CAPTURE;
        wire matched_input=!rst && input_found && ingress_index==FLOW_INDEX_W'(flow);
        wire end_input=matched_input && s_last[flow];
        wire verdict_open=!verdict_pending[flow] || report_ready[flow];
        assign input_masks[flow]=s_keep[IN_BYTES*flow+:IN_BYTES];
        assign incoming[flow]=lane_count(input_masks[flow]);
        assign length_after[flow]={1'b0,stored[flow]}+{1'b0,incoming[flow]};
        assign total_after[flow]={1'b0,observed[flow]}+{1'b0,incoming[flow]};
        assign report_valid[flow]=!rst && verdict_pending[flow];
        assign report_tag[16*flow+:16]=verdict_tag[flow];
        assign report_bytes[16*flow+:16]=verdict_bytes[flow];
        assign report_status[3*flow+:3]=verdict_status[flow];
        assign flow_occupied[QUOTA_W*flow+:QUOTA_W]=occupancy[flow];
        assign abort_ready[flow]=!rst && !idle;
        assign take_abort[flow]=abort_valid[flow] && abort_ready[flow];
        assign can_allocate[flow]=!cfg_apply && free_found && occupancy[flow]<limits[flow] &&
            (occupancy[flow]<guarantees[flow] || 32'(free_slots)>reserved_deficit);
        assign candidates[flow]=!take_abort[flow] && s_valid[flow] &&
            (!idle || (verdict_open && (input_error[flow]!=OK || can_allocate[flow])));
        assign releases[flow]=collecting && (take_abort[flow] || (matched_input && input_error[flow]!=OK));
        assign pushes[flow]=end_input && input_error[flow]==OK;
        assign pops[flow]=finish_output && selected_flow==FLOW_INDEX_W'(flow);

        always @* begin : check_input
            logic [IN_BYTES-1:0] mask;
            mask=input_masks[flow];
            input_error[flow]=sticky[flow];
            if(sticky[flow]==OK) begin
                if(mask==0 || (mask & (mask+1'b1))!=0 || (!s_last[flow] && mask!='1))
                    input_error[flow]=BAD_KEEP;
                else if(s_first[flow]!=idle)
                    input_error[flow]=BAD_FIRST;
                else if(!idle && s_tag[16*flow+:16]!=input_tag[flow])
                    input_error[flow]=BAD_TAG;
                else if(int'(length_after[flow])>MAX_FRAME || length_after[flow][16])
                    input_error[flow]=TOO_LONG;
            end
        end

        always_ff @(posedge clk) begin : flow_registers
            if(rst) begin
                {input_state[flow],write_slot[flow],input_tag[flow],stored[flow],observed[flow],sticky[flow]}<='0;
                {verdict_pending[flow],verdict_tag[flow],verdict_bytes[flow],verdict_status[flow]}<='0;
                {fifo_head[flow],fifo_tail[flow],fifo_size[flow],occupancy[flow]}<='0;
                guarantees[flow]<=QUOTA_W'(START_GUARANTEE);
                limits[flow]<=QUOTA_W'(SLOTS);
            end else begin
                if(cfg_apply && cfg_index==FLOW_INDEX_W'(flow)) begin
                    guarantees[flow]<=cfg_guarantee;
                    limits[flow]<=cfg_limit;
                end
                occupancy[flow]<=occupancy[flow]-QUOTA_W'(pops[flow])-QUOTA_W'(releases[flow])+
                    QUOTA_W'(allocates && ingress_index==FLOW_INDEX_W'(flow));
                fifo_size[flow]<=fifo_size[flow]+QUOTA_W'(pushes[flow])-QUOTA_W'(pops[flow]);
                if(pushes[flow]) begin
                    fifo[flow][fifo_tail[flow]]<=capture_index;
                    fifo_tail[flow]<=after_slot(fifo_tail[flow]);
                end
                if(pops[flow])
                    fifo_head[flow]<=after_slot(fifo_head[flow]);
                if(report_ready[flow])
                    verdict_pending[flow]<=0;
                if(take_abort[flow] || end_input) begin
                    verdict_pending[flow]<=1;
                    verdict_tag[flow]<=idle ? s_tag[16*flow+:16] : input_tag[flow];
                    verdict_bytes[flow]<=take_abort[flow] ? observed[flow] :
                        total_after[flow][16] ? 16'hffff : total_after[flow][15:0];
                    verdict_status[flow]<=take_abort[flow] ? (sticky[flow]==OK ? ABORTED : sticky[flow]) :
                                          input_error[flow];
                    {input_state[flow],stored[flow],observed[flow],sticky[flow]}<='0;
                end else if(matched_input) begin
                    if(idle) begin
                        input_tag[flow]<=s_tag[16*flow+:16];
                        write_slot[flow]<=capture_index;
                    end
                    input_state[flow]<=input_error[flow]==OK ? CAPTURE : DRAIN;
                    sticky[flow]<=input_error[flow];
                    observed[flow]<=total_after[flow][16] ? 16'hffff : total_after[flow][15:0];
                    if(input_error[flow]==OK)
                        stored[flow]<=length_after[flow][15:0];
                end
            end
        end
    end

    always @* begin : select_ports
        integer index_in,index_out;
        {s_ready,input_found,output_found,ingress_index,egress_index}='0;
        for(integer distance=0;distance<FLOWS;distance=distance+1) begin
            index_in=int'(ingress_cursor)+distance;
            index_out=int'(egress_cursor)+distance;
            if(index_in>=FLOWS) index_in=index_in-FLOWS;
            if(index_out>=FLOWS) index_out=index_out-FLOWS;
            if(!input_found && candidates[index_in]) begin
                input_found=1;
                ingress_index=FLOW_INDEX_W'(index_in);
                if(!rst) s_ready[index_in]=1;
            end
            if(!output_found && fifo_size[index_out]!=0) begin
                output_found=1;
                egress_index=FLOW_INDEX_W'(index_out);
            end
        end
    end

    always @* begin : output_bytes
        {m_keep,m_data}='0;
        for(integer lane=0;lane<OUT_BYTES;lane=lane+1) begin
            if(m_valid && lane<int'(output_remaining)) begin
                m_keep[lane]=1;
                m_data[lane*8+:8]=memory[int'(read_slot)*MAX_FRAME+int'(offset)+lane];
            end
        end
    end

    always_ff @(posedge clk) begin
        if(rst) begin
            {busy_slots,ingress_cursor,egress_cursor,egress_hold,egress_locked,offset}<='0;
            {cfg_pending,cfg_status,cfg_result_flow,cfg_result_guarantee,cfg_result_limit}<='0;
        end else begin
            if(cfg_ready)
                cfg_pending<=cfg_valid;
            if(cfg_take) begin
                cfg_status<=cfg_outcome;
                cfg_result_flow<=cfg_flow;
                cfg_result_guarantee<=!cfg_legal_flow ? '0 : cfg_apply ? cfg_guarantee : guarantees[cfg_index];
                cfg_result_limit<=!cfg_legal_flow ? '0 : cfg_apply ? cfg_limit : limits[cfg_index];
            end
            for(integer flow=0;flow<FLOWS;flow=flow+1)
                if(releases[flow])
                    busy_slots[write_slot[flow]]<=0;
            if(allocates)
                busy_slots[capture_index]<=1;
            if(finish_output)
                busy_slots[read_slot]<=0;

            if(input_found) begin
                ingress_cursor<=after_flow(ingress_index);
                if(input_error[ingress_index]==OK) begin
                    for(integer lane=0;lane<IN_BYTES;lane=lane+1)
                        if(input_masks[ingress_index][lane])
                            memory[int'(capture_index)*MAX_FRAME+int'(stored[ingress_index])+lane]<=
                                s_data[(int'(ingress_index)*IN_BYTES+lane)*8+:8];
                    if(s_last[ingress_index]) begin
                        lengths[capture_index]<=length_after[ingress_index][15:0];
                        tags[capture_index]<=input_state[ingress_index]==IDLE ?
                            s_tag[16*ingress_index+:16] : input_tag[ingress_index];
                    end
                end
            end
            if(m_valid) begin
                if(finish_output) begin
                    {offset,egress_locked}<='0;
                    egress_cursor<=after_flow(selected_flow);
                end else begin
                    egress_locked<=1;
                    egress_hold<=selected_flow;
                    if(m_ready)
                        offset<=offset+16'(OUT_BYTES);
                end
            end
        end
    end

`ifdef FORMAL_POOL
    logic past_valid=0;
    logic [31:0] owned_total;
    always @* begin
        owned_total=0;
        for(integer flow=0;flow<FLOWS;flow=flow+1)
            owned_total=owned_total+32'(occupancy[flow]);
    end
    always_ff @(posedge clk) begin
        past_valid<=1;
        if(!past_valid)
            assume(rst);
        if(past_valid && !rst && !$past(rst)) begin
            assert($onehot0(s_ready));
            assert(owned_total+32'(free_slots)==32'(SLOTS));
            assert(32'(free_slots)>=reserved_deficit);
            if(allocates)
                assert(!busy_slots[capture_index] && can_allocate[ingress_index]);
            if($past(cfg_result_valid && !cfg_result_ready))
                assert(cfg_result_valid && $stable({cfg_status,cfg_result_flow,cfg_result_guarantee,cfg_result_limit}));
            if($past(m_valid && !m_ready))
                assert(m_valid && $stable({m_data,m_keep,m_first,m_last,m_flow,m_tag}));
            if($past(m_valid && !m_last))
                assert(m_valid && $stable({m_flow,m_tag}));
            if(m_valid)
                assert(m_keep!=0 && (m_keep & (m_keep+1'b1))==0 && busy_slots[read_slot]);
            for(integer flow=0;flow<FLOWS;flow=flow+1) begin
                assert(occupancy[flow]<=limits[flow]);
                assert(occupancy[flow]==fifo_size[flow]+QUOTA_W'(input_state[flow]==CAPTURE));
                if($past(report_valid[flow] && !report_ready[flow]))
                    assert(report_valid[flow] && $stable({verdict_status[flow],verdict_tag[flow],verdict_bytes[flow]}));
            end
            cover(allocates && finish_output && free_slots==1);
            cover(|take_abort && m_valid && !m_ready);
            cover(cfg_result_valid && cfg_status==NO_RESERVE);
        end
    end
`endif
endmodule

`default_nettype wire
