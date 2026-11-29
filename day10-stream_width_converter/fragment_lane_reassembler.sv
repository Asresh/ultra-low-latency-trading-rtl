`timescale 1ns/1ps
`default_nettype none

// Physical ingress lanes carry independent, offset-addressed fragments.
// Each logical flow delivers only its complete next sequence.
module fragment_lane_reassembler #(
    parameter integer LANES=3, FLOWS=2, WINDOW=3, MAX_FRAME=64,
    parameter integer IN_BYTES=4, OUT_BYTES=7, SEQ_W=12, RUN_W=8,
    parameter logic [SEQ_W-1:0] START_SEQUENCE='0,
    localparam integer FLOW_W=$clog2(FLOWS+1)
) (
    input wire clk,rst,
    input wire [RUN_W-1:0] run_identity,
    input wire [LANES-1:0] s_valid,
    output logic [LANES-1:0] s_ready,
    input wire [LANES*FLOW_W-1:0] s_flows,
    input wire [LANES*RUN_W-1:0] s_runs,
    input wire [LANES*SEQ_W-1:0] s_sequences,
    input wire [LANES*16-1:0] s_totals,s_offsets,
    input wire [LANES*IN_BYTES-1:0] s_keeps,
    input wire [LANES*8*IN_BYTES-1:0] s_data,

    output wire [LANES-1:0] report_valid,
    input wire [LANES-1:0] report_ready,
    output wire [LANES*4-1:0] report_status,
    output wire [LANES*FLOW_W-1:0] report_flows,
    output wire [LANES*RUN_W-1:0] report_runs,
    output wire [LANES*SEQ_W-1:0] report_sequences,
    output wire [LANES*16-1:0] report_covered,

    input wire drop_valid,
    output wire drop_ready,
    input wire [FLOW_W-1:0] drop_flow,
    input wire [RUN_W-1:0] drop_run,
    input wire [SEQ_W-1:0] drop_sequence,
    output wire d_valid,
    input wire d_ready,
    output logic [1:0] d_status,
    output logic [FLOW_W-1:0] d_flow,
    output logic [RUN_W-1:0] d_run,
    output logic [SEQ_W-1:0] d_sequence,
    output logic [15:0] d_discarded,

    output wire m_valid,
    input wire m_ready,
    output logic [OUT_BYTES*8-1:0] m_data,
    output logic [OUT_BYTES-1:0] m_keep,
    output wire m_first,m_last,
    output wire [FLOW_W-1:0] m_flow,
    output wire [RUN_W-1:0] m_run,
    output wire [SEQ_W-1:0] m_sequence,
    output wire [15:0] m_length,

    output wire [FLOWS*SEQ_W-1:0] expected_sequences,
    output wire [FLOWS-1:0] exhausted_flows,
    output wire [FLOWS*WINDOW-1:0] occupied_contexts,complete_contexts
);
    localparam integer ROWS=FLOWS*WINDOW;
    localparam integer ROW_W=ROWS>1 ? $clog2(ROWS) : 1;
    localparam integer LANE_INDEX_W=LANES>1 ? $clog2(LANES) : 1;
    localparam integer FLOW_INDEX_W=FLOWS>1 ? $clog2(FLOWS) : 1;
    localparam logic [3:0] ADDED=0, COMPLETE=1, DUPLICATE=2, BAD_FLOW=3, BAD_SHAPE=4,
                           STALE=5, TOO_FAR=6, WRONG_TOTAL=7, OVERLAP=8;
    localparam logic [1:0] DROPPED=0, DROP_BAD_FLOW=1, DROP_STALE=2, DROP_COMPLETE=3;

    logic [RUN_W-1:0] active_run;
    logic [SEQ_W-1:0] expected [0:FLOWS-1];
    logic [FLOWS-1:0] exhausted;
    logic [ROWS-1:0] occupied;
    logic [15:0] totals [0:ROWS-1], received [0:ROWS-1];
    logic [MAX_FRAME-1:0] present [0:ROWS-1];
    logic [7:0] memory [0:ROWS*MAX_FRAME-1];
    wire [ROW_W-1:0] head [0:FLOWS-1];
    wire [FLOWS-1:0] frame_available;

    function automatic logic [ROW_W-1:0] row_number(
        input logic [FLOW_INDEX_W-1:0] flow,
        input logic [SEQ_W-1:0] seq
    );
        logic [SEQ_W:0] remainder;
        remainder={1'b0,seq}%(SEQ_W+1)'(WINDOW);
        row_number=ROW_W'(int'(flow)*WINDOW+int'(remainder));
    endfunction

`ifdef FORMAL_FRAGMENT
    logic sampled=0;
`endif

    assign occupied_contexts=occupied;
    assign exhausted_flows=exhausted;
    wire legal_drop_flow=int'(drop_flow)<FLOWS;
    wire [FLOW_INDEX_W-1:0] drop_index=legal_drop_flow ? FLOW_INDEX_W'(drop_flow) : '0;
    wire [ROW_W-1:0] drop_row=head[drop_index];
    wire [1:0] drop_result=!legal_drop_flow ? DROP_BAD_FLOW :
        (active_run==0 || drop_run!=active_run || exhausted[drop_index] || drop_sequence!=expected[drop_index])
        ? DROP_STALE : frame_available[drop_index] ? DROP_COMPLETE : DROPPED;
    logic pending_drop;
    assign drop_ready=!rst && (!pending_drop || d_ready);
    assign d_valid=!rst && pending_drop;
    wire take_drop=drop_valid && drop_ready;
    wire apply_drop=take_drop && drop_result==DROPPED;

    logic [LANES-1:0] pending_reports;
    logic [LANE_INDEX_W-1:0] ingress_cursor, ingress_lane;
    logic input_found;
    wire [FLOW_W-1:0] frag_flow=s_flows[ingress_lane*FLOW_W+:FLOW_W];
    wire [RUN_W-1:0] frag_run=s_runs[ingress_lane*RUN_W+:RUN_W];
    wire [SEQ_W-1:0] frag_sequence=s_sequences[ingress_lane*SEQ_W+:SEQ_W];
    wire [15:0] frag_total=s_totals[ingress_lane*16+:16];
    wire [15:0] frag_offset=s_offsets[ingress_lane*16+:16];
    wire [IN_BYTES-1:0] frag_keep=s_keeps[ingress_lane*IN_BYTES+:IN_BYTES];
    wire [IN_BYTES*8-1:0] frag_data=s_data[ingress_lane*IN_BYTES*8+:IN_BYTES*8];
    wire legal_flow=int'(frag_flow)<FLOWS;
    wire [FLOW_INDEX_W-1:0] fragment_flow=legal_flow ? FLOW_INDEX_W'(frag_flow) : '0;
    wire [ROW_W-1:0] write_row=row_number(fragment_flow,frag_sequence);
    wire [SEQ_W:0] distance={1'b0,frag_sequence}-{1'b0,expected[fragment_flow]};
    wire [15:0] previous_bytes=occupied[write_row] ? received[write_row] : '0;
    wire take_fragment=!rst && input_found;
    logic [15:0] accepted_bytes;
    logic [3:0] fragment_result;
    logic [MAX_FRAME-1:0] updated_presence;
    wire store_fragment=take_fragment && (fragment_result==ADDED || fragment_result==COMPLETE);

    always @* begin : select_ingress
        integer lane;
        {input_found,ingress_lane,s_ready}='0;
        for(integer step=0;step<LANES;step=step+1) begin
            lane=int'(ingress_cursor)+step;
            if(lane>=LANES) lane=lane-LANES;
            if(!rst && !input_found && s_valid[lane] && (!pending_reports[lane] || report_ready[lane]) &&
               !(apply_drop && s_flows[lane*FLOW_W+:FLOW_W]==drop_flow)) begin
                input_found=1;
                ingress_lane=LANE_INDEX_W'(lane);
                s_ready[lane]=1;
            end
        end
    end

    always @* begin : validate_fragment
        logic different;
        integer offset,count,overlap;
        {different,overlap,count}='0;
        offset=int'(frag_offset);
        fragment_result=ADDED;
        accepted_bytes=0;
        updated_presence=occupied[write_row] ? present[write_row] : '0;
        for(integer lane=0;lane<IN_BYTES;lane=lane+1)
            if(frag_keep[lane]) count=count+1;
        if(!legal_flow)
            fragment_result=BAD_FLOW;
        else if(active_run==0 || frag_run!=active_run || exhausted[fragment_flow] ||
                frag_sequence<expected[fragment_flow])
            fragment_result=STALE;
        else if(distance>=(SEQ_W+1)'(WINDOW))
            fragment_result=TOO_FAR;
        else if(frag_keep==0 || (frag_keep & (frag_keep+1'b1))!=0 ||
                frag_total==0 || int'(frag_total)>MAX_FRAME || offset+count>int'(frag_total))
            fragment_result=BAD_SHAPE;
        else if(occupied[write_row] && frag_total!=totals[write_row])
            fragment_result=WRONG_TOTAL;
        else begin
            for(integer lane=0;lane<IN_BYTES;lane=lane+1)
                if(frag_keep[lane]) begin
                    if(updated_presence[offset+lane]) begin
                        overlap=overlap+1;
                        if(memory[int'(write_row)*MAX_FRAME+offset+lane]!=frag_data[lane*8+:8])
                            different=1;
                    end
                    updated_presence[offset+lane]=1;
                end
            if(overlap!=0) begin
                fragment_result=(overlap==count && !different) ? DUPLICATE : OVERLAP;
                accepted_bytes=fragment_result==DUPLICATE ? previous_bytes : 16'd0;
            end else begin
                accepted_bytes=previous_bytes+16'(count);
                fragment_result=accepted_bytes==frag_total ? COMPLETE : ADDED;
            end
        end
    end

    logic output_found,locked;
    logic [FLOW_INDEX_W-1:0] egress_cursor, selected_flow, held_flow;
    logic [15:0] send_offset;
    wire [FLOW_INDEX_W-1:0] output_flow=locked ? held_flow : selected_flow;
    wire [ROW_W-1:0] read_row=head[output_flow];
    wire [15:0] remaining=totals[read_row]-send_offset;
    assign m_valid=!rst && (locked || output_found);
    assign m_first=m_valid && send_offset==0;
    assign m_last=m_valid && int'(remaining)<=OUT_BYTES;
    assign m_flow=m_valid ? FLOW_W'(output_flow) : '0;
    assign m_run=m_valid ? active_run : '0;
    assign m_sequence=m_valid ? expected[output_flow] : '0;
    assign m_length=m_valid ? totals[read_row] : '0;
    wire transfer=m_valid && m_ready;
    wire retire=transfer && m_last;

    always @* begin : select_egress
        integer flow;
        {output_found,selected_flow}='0;
        for(integer step=0;step<FLOWS;step=step+1) begin
            flow=int'(egress_cursor)+step;
            if(flow>=FLOWS) flow=flow-FLOWS;
            if(!output_found && frame_available[flow]) begin
                output_found=1;
                selected_flow=FLOW_INDEX_W'(flow);
            end
        end
    end

    always @* begin : emit
        {m_keep,m_data}='0;
        for(integer lane=0;lane<OUT_BYTES;lane=lane+1)
            if(m_valid && lane<int'(remaining)) begin
                m_keep[lane]=1;
                m_data[8*lane+:8]=memory[int'(read_row)*MAX_FRAME+int'(send_offset)+lane];
            end
    end

    for(genvar row=0;row<ROWS;row=row+1) begin : contexts
        assign complete_contexts[row]=occupied[row] && received[row]==totals[row];
`ifdef FORMAL_FRAGMENT
        localparam integer OWNER=row/WINDOW;
        logic [SEQ_W-1:0] stored_sequence;
        always_ff @(posedge clk) begin
            if(store_fragment && write_row==ROW_W'(row))
                stored_sequence<=frag_sequence;
            if(sampled && !rst && !$past(rst) && occupied[row]) begin
                assert(!exhausted[OWNER] && stored_sequence>=expected[OWNER]);
                assert({1'b0,stored_sequence}-{1'b0,expected[OWNER]}<(SEQ_W+1)'(WINDOW));
                assert(row_number(FLOW_INDEX_W'(OWNER),stored_sequence)==ROW_W'(row));
                assert(received[row]!=0 && received[row]<=totals[row] && int'(totals[row])<=MAX_FRAME);
                assert(int'(received[row])==$countones(present[row]));
                if(store_fragment && write_row==ROW_W'(row))
                    assert(stored_sequence==frag_sequence);
                if(m_valid && read_row==ROW_W'(row))
                    assert(stored_sequence==m_sequence && complete_contexts[row]);
            end
        end
`endif
    end

    for(genvar flow=0;flow<FLOWS;flow=flow+1) begin : streams
        assign head[flow]=row_number(FLOW_INDEX_W'(flow),expected[flow]);
        assign frame_available[flow]=!exhausted[flow] && complete_contexts[head[flow]];
        assign expected_sequences[flow*SEQ_W+:SEQ_W]=expected[flow];
        wire advance=(retire && output_flow==FLOW_INDEX_W'(flow)) ||
                     (apply_drop && drop_index==FLOW_INDEX_W'(flow));
        always_ff @(posedge clk) begin
            if(rst) begin
                expected[flow]<=START_SEQUENCE;
                exhausted[flow]<=0;
            end else if(advance) begin
                if(&expected[flow])
                    exhausted[flow]<=1;
                else
                    expected[flow]<=expected[flow]+1'b1;
            end
        end
    end

    for(genvar lane=0;lane<LANES;lane=lane+1) begin : reports
        logic [3:0] status;
        logic [FLOW_W-1:0] flow_id;
        logic [RUN_W-1:0] epoch_id;
        logic [SEQ_W-1:0] sequence_id;
        logic [15:0] covered;
        assign report_valid[lane]=!rst && pending_reports[lane];
        assign report_status[lane*4+:4]=status;
        assign report_flows[lane*FLOW_W+:FLOW_W]=flow_id;
        assign report_runs[lane*RUN_W+:RUN_W]=epoch_id;
        assign report_sequences[lane*SEQ_W+:SEQ_W]=sequence_id;
        assign report_covered[lane*16+:16]=covered;
        always_ff @(posedge clk) begin
            if(rst) begin
                pending_reports[lane]<=0;
                {status,flow_id,epoch_id,sequence_id,covered}<='0;
            end else begin
                if(report_ready[lane])
                    pending_reports[lane]<=0;
                if(take_fragment && ingress_lane==LANE_INDEX_W'(lane)) begin
                    pending_reports[lane]<=1;
                    {status,flow_id,epoch_id,sequence_id,covered}<=
                        {fragment_result,frag_flow,frag_run,frag_sequence,accepted_bytes};
                end
            end
        end
`ifdef FORMAL_FRAGMENT
        always_ff @(posedge clk)
            if(sampled && !rst && !$past(rst) && $past(report_valid[lane] && !report_ready[lane]))
                assert(report_valid[lane] && $stable({status,flow_id,epoch_id,sequence_id,covered}));
`endif
    end

    always_ff @(posedge clk) begin
        if(store_fragment)
            for(integer lane=0;lane<IN_BYTES;lane=lane+1)
                if(frag_keep[lane])
                    memory[int'(write_row)*MAX_FRAME+int'(frag_offset)+lane]<=frag_data[lane*8+:8];
    end

    always_ff @(posedge clk) begin
        if(rst) begin
            active_run<=run_identity;
            {occupied,pending_drop,ingress_cursor,egress_cursor,locked,held_flow,send_offset}<='0;
            {d_status,d_flow,d_run,d_sequence,d_discarded}<='0;
        end else begin
            if(d_ready)
                pending_drop<=0;
            if(take_drop) begin
                pending_drop<=1;
                {d_status,d_flow,d_run,d_sequence}<={drop_result,drop_flow,drop_run,drop_sequence};
                d_discarded<=apply_drop && occupied[drop_row] ? received[drop_row] : 16'd0;
            end
            if(take_fragment)
                ingress_cursor<=ingress_lane==LANE_INDEX_W'(LANES-1) ? '0 : ingress_lane+1'b1;
            if(apply_drop)
                occupied[drop_row]<=0;
            if(store_fragment) begin
                occupied[write_row]<=1;
                present[write_row]<=updated_presence;
                received[write_row]<=accepted_bytes;
                totals[write_row]<=frag_total;
            end
            if(m_valid) begin
                if(retire) begin
                    occupied[read_row]<=0;
                    egress_cursor<=output_flow==FLOW_INDEX_W'(FLOWS-1) ? '0 : output_flow+1'b1;
                    locked<=0;
                    send_offset<='0;
                end else begin
                    locked<=1;
                    held_flow<=output_flow;
                    if(transfer)
                        send_offset<=send_offset+16'(OUT_BYTES);
                end
            end
        end
    end
`ifdef FORMAL_FRAGMENT
    always_ff @(posedge clk) begin
        sampled<=1;
        if(!sampled)
            assume(rst);
        if(sampled && !rst && !$past(rst)) begin
            assert($countones(s_ready)<=1);
            if(m_valid)
                assert(complete_contexts[read_row] && send_offset<totals[read_row] && m_keep!=0);
            if(store_fragment) begin
                assert(!apply_drop || int'(frag_flow)!=int'(drop_flow));
                assert(int'(frag_offset)+$countones(frag_keep)<=int'(frag_total));
                assert(!retire || write_row!=read_row);
                if(occupied[write_row])
                    for(integer lane=0;lane<IN_BYTES;lane=lane+1)
                        if(frag_keep[lane])
                            assert(!present[write_row][int'(frag_offset)+lane]);
            end
            if($past(m_valid && !m_ready))
                assert(m_valid && $stable({m_data,m_keep,m_first,m_last,m_flow,m_run,m_sequence,m_length}));
            if($past(d_valid && !d_ready))
                assert(d_valid && $stable({d_status,d_flow,d_run,d_sequence,d_discarded}));
            cover(take_fragment && fragment_result==OVERLAP);
            cover(take_fragment && fragment_result==DUPLICATE);
            cover(apply_drop && occupied[drop_row] &&
                  complete_contexts[row_number(drop_index,expected[drop_index]+1'b1)]);
            cover(m_valid && !m_ready && store_fragment && frag_flow!=m_flow);
        end
    end
`endif
endmodule

`default_nettype wire
