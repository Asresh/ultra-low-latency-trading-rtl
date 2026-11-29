`timescale 1ns/1ps
`default_nettype none
`include "reconcile_defs.svh"

// Verify source-local stream continuity before the native reconciler sees
// normalized observations. Source ordinal and native evidence key are distinct.
module drop_copy_evidence_gate #(
    parameter integer NAMESPACES=3, DEPTH=4, GENERATION_W=16, SEQUENCE_W=48,
    localparam integer NS_W=$clog2(NAMESPACES+1),
    localparam integer STREAMS=2*NAMESPACES,
    localparam integer EVIDENCE_W=`DC_KEY_W+`DC_PAYLOAD_W,
    localparam integer REPORT_W=4+NS_W+GENERATION_W+2*SEQUENCE_W+2*EVIDENCE_W
) (
    input wire clk,rst,
    input wire [1:0] s_valid,
    output wire [1:0] s_ready,
    input wire [2*NS_W-1:0] s_namespaces,
    input wire [2*GENERATION_W-1:0] s_generations,
    input wire [2*SEQUENCE_W-1:0] s_sequences,
    input wire [2*`DC_KEY_W-1:0] s_keys,
    input wire [2*`DC_PAYLOAD_W-1:0] s_payloads,

    output wire [1:0] o_valid,
    input wire [1:0] o_ready,
    output wire [2*NS_W-1:0] o_namespaces,
    output wire [2*`DC_KEY_W-1:0] o_keys,
    output wire [2*`DC_PAYLOAD_W-1:0] o_payloads,

    output wire [1:0] report_valid,
    input wire [1:0] report_ready,
    output wire [2*REPORT_W-1:0] report_words,

    input wire c_valid,
    output wire c_ready,
    input wire [NS_W-1:0] c_namespace,
    input wire c_source,
    input wire [GENERATION_W-1:0] c_expected_generation,c_new_generation,
    input wire [SEQUENCE_W-1:0] c_start,
    input wire [15:0] c_tag,
    output wire ctl_valid,
    input wire ctl_ready,
    output logic [2:0] ctl_status,
    output logic [NS_W-1:0] ctl_namespace,
    output logic ctl_source,
    output logic [15:0] ctl_tag,
    output logic [GENERATION_W-1:0] ctl_generation,
    output logic [SEQUENCE_W-1:0] ctl_next,ctl_earliest,

    output wire [STREAMS-1:0] quarantined,replay_required,
    output wire [STREAMS*GENERATION_W-1:0] generations,
    output wire [STREAMS*SEQUENCE_W-1:0] committed_next,socket_next,required_start
);
`ifdef FORMAL_EVIDENCE
    logic sampled=0;
`endif
    localparam integer INDEX_W=$clog2(STREAMS);
    localparam integer ROW_W=DEPTH>1 ? $clog2(DEPTH) : 1;
    localparam integer LENGTH_W=$clog2(DEPTH+1);
    localparam logic [3:0] FORWARDED=0, REPLAY_CHECKED=1, DUPLICATE=2, CONFLICT=3, GAP=4,
                           EXPIRED=5, STALE=6, FENCED=7, BAD_NAMESPACE=8, EXHAUSTED=9;
    localparam logic [2:0] CTL_OK=0, CTL_NAMESPACE=1, CTL_GENERATION=2, CTL_BUSY=3, CTL_RANGE=4, CTL_VERIFY=5;

    wire [GENERATION_W-1:0] generation [0:STREAMS-1];
    wire [SEQUENCE_W-1:0] native_next [0:STREAMS-1], receive_next [0:STREAMS-1];
    wire [SEQUENCE_W-1:0] earliest [0:STREAMS-1], required [0:STREAMS-1];
    wire [ROW_W-1:0] history_tail [0:STREAMS-1];
    wire [EVIDENCE_W-1:0] history [0:STREAMS*DEPTH-1];
    wire [INDEX_W-1:0] pending_stream [0:1], request_stream [0:1];
    wire [SEQUENCE_W-1:0] pending_sequence [0:1], request_sequence [0:1];
    wire [EVIDENCE_W-1:0] pending_evidence [0:1];
    wire [3:0] verdict [0:1];
    wire [1:0] send, take;

    wire c_known=int'(c_namespace)<NAMESPACES;
    wire [INDEX_W-1:0] stream_select=c_known ? INDEX_W'(2*int'(c_namespace)+int'(c_source)) : '0;
    wire first_attach=generation[stream_select]==0;
    wire pending_control_target=o_valid[c_source] && pending_stream[c_source]==stream_select;
    logic ctl_pending;
    assign c_ready=!rst && (!ctl_pending || ctl_ready);
    assign ctl_valid=!rst && ctl_pending;
    wire take_control=c_valid && c_ready;
    wire [2:0] control_status=!c_known ? CTL_NAMESPACE :
        (c_expected_generation!=generation[stream_select] || c_new_generation<=generation[stream_select])
            ? CTL_GENERATION : pending_control_target ? CTL_BUSY :
        (!first_attach && (c_start<earliest[stream_select] || c_start>native_next[stream_select]))
            ? CTL_RANGE : (!first_attach && replay_required[stream_select] && c_start>required[stream_select])
            ? CTL_VERIFY : CTL_OK;
    wire attach=take_control && control_status==CTL_OK;

    function automatic logic [ROW_W-1:0] history_index(
        input logic [ROW_W-1:0] tail,
        input logic [LENGTH_W-1:0] behind
    );
        integer row;
        row=int'(tail)-int'(behind);
        if(row<0)
            row=row+DEPTH;
        history_index=ROW_W'(row);
    endfunction

    always_ff @(posedge clk) begin
        if(rst) begin
            {ctl_pending,ctl_status,ctl_namespace,ctl_source,ctl_tag,ctl_generation,ctl_next,ctl_earliest}<='0;
        end else begin
            if(ctl_ready)
                ctl_pending<=0;
            if(take_control) begin
                ctl_pending<=1;
                {ctl_status,ctl_namespace,ctl_source,ctl_tag}<={control_status,c_namespace,c_source,c_tag};
                ctl_generation<=!c_known ? '0 : attach ? c_new_generation : generation[stream_select];
                ctl_next<=!c_known ? '0 : attach && first_attach ? c_start : native_next[stream_select];
                ctl_earliest<=!c_known ? '0 : attach && first_attach ? c_start : earliest[stream_select];
            end
        end
    end

    for(genvar lane=0;lane<2;lane=lane+1) begin : sources
        wire [NS_W-1:0] ns=s_namespaces[lane*NS_W+:NS_W];
        wire [GENERATION_W-1:0] identity=s_generations[lane*GENERATION_W+:GENERATION_W];
        wire [SEQUENCE_W-1:0] sequence_number=s_sequences[lane*SEQUENCE_W+:SEQUENCE_W];
        wire [EVIDENCE_W-1:0] record={s_keys[lane*`DC_KEY_W+:`DC_KEY_W],s_payloads[lane*`DC_PAYLOAD_W+:`DC_PAYLOAD_W]};
        wire known=int'(ns)<NAMESPACES;
        wire [INDEX_W-1:0] stream=known ? INDEX_W'(2*int'(ns)+lane) : INDEX_W'(lane);
        wire [SEQUENCE_W-1:0] committed=native_next[stream], expected=receive_next[stream];
        wire [LENGTH_W-1:0] behind=LENGTH_W'(committed-sequence_number);
        wire [ROW_W-1:0] row=history_index(history_tail[stream],behind);
        wire historical=known && sequence_number<committed && sequence_number>=earliest[stream];
        wire [EVIDENCE_W-1:0] retained=historical ? history[int'(stream)*DEPTH+int'(row)] : '0;
        wire exact=record==retained;
        assign verdict[lane]=!known ? BAD_NAMESPACE :
            (identity==0 || identity!=generation[stream]) ? STALE :
            quarantined[stream] ? FENCED : sequence_number>expected ? GAP :
            sequence_number==committed ? ((&committed) ? EXHAUSTED : FORWARDED) :
            !historical ? EXPIRED : !exact ? CONFLICT :
            sequence_number==expected ? REPLAY_CHECKED : DUPLICATE;

        logic forwarding,report_pending;
        logic [NS_W-1:0] send_namespace;
        logic [INDEX_W-1:0] send_index;
        logic [GENERATION_W-1:0] send_generation;
        logic [SEQUENCE_W-1:0] send_sequence;
        logic [EVIDENCE_W-1:0] send_record;
        logic [REPORT_W-1:0] receipt;
        assign pending_stream[lane]=send_index;
        assign pending_sequence[lane]=send_sequence;
        assign pending_evidence[lane]=send_record;
        assign request_stream[lane]=stream;
        assign request_sequence[lane]=sequence_number;
        assign o_valid[lane]=!rst && forwarding;
        assign o_namespaces[lane*NS_W+:NS_W]=send_namespace;
        assign {o_keys[lane*`DC_KEY_W+:`DC_KEY_W],o_payloads[lane*`DC_PAYLOAD_W+:`DC_PAYLOAD_W]}=send_record;
        assign report_valid[lane]=!rst && report_pending;
        assign report_words[lane*REPORT_W+:REPORT_W]=receipt;
        wire control_fence=attach && known && stream==stream_select;
        assign s_ready[lane]=!rst && !forwarding && (!report_pending || report_ready[lane]) && !control_fence;
        assign take[lane]=s_valid[lane] && s_ready[lane];
        assign send[lane]=o_valid[lane] && o_ready[lane];

`ifdef FORMAL_EVIDENCE
        always_ff @(posedge clk)
            if(sampled && !rst && !$past(rst)) begin
                if($past(o_valid[lane] && !o_ready[lane]))
                    assert(o_valid[lane] && $stable({send_namespace,send_index,send_generation,send_sequence,send_record}));
                if($past(report_valid[lane] && !report_ready[lane]))
                    assert(report_valid[lane] && $stable(receipt));
                if(o_valid[lane])
                    assert(!quarantined[send_index] && !replay_required[send_index] &&
                           send_generation==generation[send_index] && send_sequence==native_next[send_index] &&
                           send_sequence==receive_next[send_index]);
                if(take[lane] && verdict[lane]==FORWARDED)
                    assert(sequence_number==committed && sequence_number==expected && !(&committed));
                if($past(take[lane] && verdict[lane]!=FORWARDED))
                    assert(!o_valid[lane]);
                cover(take[lane] && verdict[lane]==CONFLICT);
                cover(take[lane] && verdict[lane]==REPLAY_CHECKED);
            end
`endif
        always_ff @(posedge clk) begin
            if(rst) begin
                {forwarding,report_pending,send_namespace,send_index,send_generation,send_sequence,send_record,receipt}<='0;
            end else begin
                if(report_ready[lane])
                    report_pending<=0;
                if(take[lane]) begin
                    if(verdict[lane]==FORWARDED) begin
                        forwarding<=1;
                        {send_namespace,send_index,send_generation,send_sequence,send_record}<=
                            {ns,stream,identity,sequence_number,record};
                    end else begin
                        report_pending<=1;
                        receipt<={verdict[lane],ns,identity,sequence_number,known ? expected : {SEQUENCE_W{1'b0}},
                                  (verdict[lane]==CONFLICT || verdict[lane]==REPLAY_CHECKED || verdict[lane]==DUPLICATE) ?
                                    retained : {EVIDENCE_W{1'b0}},record};
                    end
                end
                if(send[lane]) begin
                    forwarding<=0;
                    report_pending<=1;
                    receipt<={FORWARDED,send_namespace,send_generation,send_sequence,send_sequence,
                              {EVIDENCE_W{1'b0}},send_record};
                end
            end
        end
    end

    for(genvar stream=0;stream<STREAMS;stream=stream+1) begin : contexts
        localparam integer SOURCE=stream%2;
        localparam logic [INDEX_W-1:0] INDEX=INDEX_W'(stream);
        logic [GENERATION_W-1:0] active_generation;
        logic [SEQUENCE_W-1:0] committed,receive_cursor,ceiling;
        logic fenced,need_overlap;
        logic [ROW_W-1:0] tail;
        logic [LENGTH_W-1:0] retained_count;
        logic [EVIDENCE_W-1:0] entries [0:DEPTH-1];
        wire commit=send[SOURCE] && pending_stream[SOURCE]==INDEX;
        wire observed=take[SOURCE] && request_stream[SOURCE]==INDEX;
        wire [SEQUENCE_W-1:0] ordinal=request_sequence[SOURCE];
        wire [SEQUENCE_W-1:0] advanced=receive_cursor+1'b1;
        assign generation[stream]=active_generation;
        assign native_next[stream]=committed;
        assign receive_next[stream]=receive_cursor;
        assign earliest[stream]=committed-SEQUENCE_W'(retained_count);
        assign required[stream]=ceiling;
        assign history_tail[stream]=tail;
        assign quarantined[stream]=fenced;
        assign replay_required[stream]=need_overlap;
        assign generations[stream*GENERATION_W+:GENERATION_W]=active_generation;
        assign committed_next[stream*SEQUENCE_W+:SEQUENCE_W]=committed;
        assign socket_next[stream*SEQUENCE_W+:SEQUENCE_W]=receive_cursor;
        assign required_start[stream*SEQUENCE_W+:SEQUENCE_W]=need_overlap ? ceiling : '0;
        for(genvar row=0;row<DEPTH;row=row+1) begin : retained
            assign history[stream*DEPTH+row]=entries[row];
        end

`ifdef FORMAL_EVIDENCE
        always_ff @(posedge clk)
            if(sampled && !rst && !$past(rst)) begin
                assert(receive_cursor<=committed && retained_count<=LENGTH_W'(DEPTH) && int'(tail)<DEPTH);
                if(need_overlap)
                    assert(ceiling>=earliest[stream] && ceiling<committed);
                if(commit)
                    assert(!fenced && !need_overlap && pending_sequence[SOURCE]==committed);
                if($past(attach && stream_select==INDEX)) begin
                    assert(active_generation==$past(c_new_generation) && active_generation>$past(active_generation));
                    assert(receive_cursor==$past(c_start) && !fenced);
                    if($past(active_generation!=0))
                        assert($stable(committed) && $stable(retained_count));
                end else if($past(commit)) begin
                    assert(committed==$past(committed)+1'b1 && receive_cursor==committed);
                end else begin
                    assert($stable(committed));
                end
                if($past(observed && (verdict[SOURCE]==CONFLICT || verdict[SOURCE]==GAP)))
                    assert(fenced);
                if($past(observed && verdict[SOURCE]==CONFLICT))
                    assert(need_overlap && ceiling<=$past(ordinal));
            end
`endif
        always_ff @(posedge clk) begin
            if(rst) begin
                {active_generation,committed,receive_cursor,ceiling,fenced,need_overlap,tail,retained_count}<='0;
            end else if(attach && stream_select==INDEX) begin
                active_generation<=c_new_generation;
                receive_cursor<=c_start;
                fenced<=0;
                need_overlap<=active_generation!=0 && c_start<committed;
                ceiling<=c_start;
                if(active_generation==0)
                    committed<=c_start;
            end else if(commit) begin
                entries[tail]<=pending_evidence[SOURCE];
                tail<=tail==ROW_W'(DEPTH-1) ? '0 : tail+1'b1;
                if(retained_count<LENGTH_W'(DEPTH))
                    retained_count<=retained_count+1'b1;
                committed<=pending_sequence[SOURCE]+1'b1;
                receive_cursor<=pending_sequence[SOURCE]+1'b1;
            end else if(observed) begin
                if(verdict[SOURCE]==REPLAY_CHECKED) begin
                    receive_cursor<=advanced;
                    need_overlap<=advanced<committed;
                    ceiling<=advanced;
                end
                if(verdict[SOURCE]==GAP || verdict[SOURCE]==CONFLICT)
                    fenced<=1;
                if(verdict[SOURCE]==CONFLICT) begin
                    if(!need_overlap || ordinal<ceiling)
                        ceiling<=ordinal;
                    need_overlap<=1;
                end
            end
        end
    end
`ifdef FORMAL_EVIDENCE
    always_ff @(posedge clk) begin
        sampled<=1;
        if(!sampled)
            assume(rst);
        if(sampled && !rst && !$past(rst)) begin
            if(attach && replay_required[stream_select])
                assert(c_start<=required[stream_select]);
            if($past(ctl_valid && !ctl_ready))
                assert(ctl_valid && $stable({ctl_status,ctl_namespace,ctl_source,ctl_tag,ctl_generation,ctl_next,ctl_earliest}));
            cover(take_control && control_status==CTL_VERIFY);
            cover(|quarantined && |send);
        end
    end
`endif
endmodule

`default_nettype wire
