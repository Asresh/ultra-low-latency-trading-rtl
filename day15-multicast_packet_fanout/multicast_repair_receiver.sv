`timescale 1ns/1ps
`default_nettype none

// Receiver-side ordered coverage over live packets and native repair records.
module multicast_repair_receiver #(
    parameter integer WINDOW=5, RETRY_CYCLES=12, MAX_BEATS=4, DATA_BYTES=4,
    parameter integer SEQUENCE_W=32, EPOCH_W=16, SESSION_W=24, TAG_W=16,
    localparam integer COUNT_W=$clog2(MAX_BEATS+1),
    localparam integer KEEP_W=MAX_BEATS*DATA_BYTES,
    localparam integer DATA_W=8*KEEP_W,
    localparam integer FRAME_W=TAG_W+COUNT_W+KEEP_W+DATA_W,
    localparam integer REPAIR_W=2+SESSION_W+EPOCH_W+2*SEQUENCE_W+TAG_W+FRAME_W
)(
    input wire clk,rst,
    input wire c_valid,
    output wire c_ready,
    input wire [EPOCH_W-1:0] c_epoch,
    input wire [SESSION_W-1:0] c_expected_session,c_new_session,
    input wire [SEQUENCE_W-1:0] c_start,
    output wire ctl_valid,
    input wire ctl_ready,
    output logic [1:0] ctl_status,
    output logic [SESSION_W-1:0] ctl_session,
    output logic [SEQUENCE_W-1:0] ctl_next,

    input wire h_valid,
    output wire h_ready,
    input wire [EPOCH_W-1:0] h_epoch,
    input wire [SEQUENCE_W-1:0] h_next,

    input wire l_valid,
    output wire l_ready,
    input wire [EPOCH_W-1:0] l_epoch,
    input wire [SESSION_W-1:0] l_session,
    input wire [SEQUENCE_W-1:0] l_sequence,l_resume,
    input wire l_gap,
    input wire [FRAME_W-1:0] l_frame,

    input wire r_valid,r_applicable,
    output wire r_ready,
    input wire [REPAIR_W-1:0] r_result,
    output wire report_valid,
    input wire report_ready,
    output logic [3:0] report_status,
    output logic report_repair,
    output logic [SEQUENCE_W-1:0] report_sequence,report_resume,

    output wire n_valid,
    input wire n_ready,
    output wire [EPOCH_W-1:0] n_epoch,
    output wire [SESSION_W-1:0] n_session,
    output logic [SEQUENCE_W-1:0] n_sequence,
    output wire [TAG_W-1:0] n_tag,

    output wire m_valid,
    input wire m_ready,
    output wire [EPOCH_W-1:0] m_epoch,
    output wire [SESSION_W-1:0] m_session,
    output wire [SEQUENCE_W-1:0] m_sequence,
    output wire [FRAME_W-1:0] m_frame,

    output logic [EPOCH_W-1:0] active_epoch,
    output logic [SESSION_W-1:0] active_session,
    output logic [SEQUENCE_W-1:0] expected_sequence,known_next,
    output logic gap_present,
    output logic [SEQUENCE_W-1:0] gap_first,gap_end,
    output wire blocked_head,
    output logic faulted,
    output logic [WINDOW-1:0] covered,unavailable
);
    localparam integer ROW_W=WINDOW>1 ? $clog2(WINDOW) : 1;
    localparam integer WAIT_W=RETRY_CYCLES>0 ? $clog2(RETRY_CYCLES+1) : 1;
    localparam logic [3:0] BUFFERED=0,DUPLICATE=1,OLD=2,AHEAD=3,STALE=4,BAD_RECORD=5,
                           CONFLICT=6,LOST=7,BACKEND_FAULT=8,UNSOLICITED=9,GAP_EVIDENCE=10;
    localparam logic [1:0] CTL_OK=0,CTL_SESSION=1,CTL_BUSY=2;
    logic ctl_pending,report_pending,tx_pending,request_pending,prefer_repair;
    logic [ROW_W-1:0] scan_from,head;
    logic [WINDOW-1:0] requested;
    logic [WAIT_W-1:0] cooldown [0:WINDOW-1];
    logic [FRAME_W-1:0] frames [0:WINDOW-1];

    function automatic logic [ROW_W-1:0] window_slot(
        input logic [ROW_W-1:0] first,
        input logic [ROW_W-1:0] offset
    );
        logic [ROW_W:0] sum;
        sum={1'b0,first}+{1'b0,offset};
        window_slot=ROW_W'(sum>=(ROW_W+1)'(WINDOW) ? sum-(ROW_W+1)'(WINDOW) : sum);
    endfunction

    assign m_valid=!rst && tx_pending;
    assign m_epoch=m_valid ? active_epoch : '0;
    assign m_session=m_valid ? active_session : '0;
    assign m_sequence=m_valid ? expected_sequence : '0;
    assign m_frame=m_valid ? frames[head] : '0;
    assign blocked_head=active_session!=0 && unavailable[head] && !covered[head];
    wire take_frame=m_valid && m_ready;

    assign n_valid=!rst && request_pending;
    assign n_epoch=n_valid ? active_epoch : '0;
    assign n_session=n_valid ? active_session : '0;
    assign n_tag=n_valid ? TAG_W'(n_sequence) : '0;
    wire take_nack=n_valid && n_ready;
    wire [SEQUENCE_W:0] nack_distance={1'b0,n_sequence}-{1'b0,expected_sequence};
    wire nack_inside=n_sequence>=expected_sequence && nack_distance<(SEQUENCE_W+1)'(WINDOW);
    wire [ROW_W-1:0] nack_row=nack_inside ? window_slot(head,ROW_W'(nack_distance)) : '0;
    wire mark_request=take_nack && nack_inside;

    assign c_ready=!rst && (!ctl_pending || ctl_ready);
    assign ctl_valid=!rst && ctl_pending;
    wire take_control=c_valid && c_ready;
    wire [1:0] control_result=(c_expected_session!=active_session || c_new_session<=active_session)
        ? CTL_SESSION : (tx_pending || request_pending) ? CTL_BUSY : CTL_OK;
    wire bind_context=take_control && control_result==CTL_OK;
    assign h_ready=!rst && !bind_context && active_session!=0;

    wire [1:0] r_status;
    wire [SESSION_W-1:0] r_session;
    wire [EPOCH_W-1:0] r_epoch;
    wire [SEQUENCE_W-1:0] r_sequence,r_resume;
    wire [TAG_W-1:0] r_request_tag;
    wire [FRAME_W-1:0] r_frame;
    assign {r_status,r_session,r_epoch,r_sequence,r_resume,r_request_tag,r_frame}=r_result;

    wire report_room=!rst && !bind_context && (!report_pending || report_ready);
    wire from_repair=r_valid && (!l_valid || prefer_repair);
    assign l_ready=report_room && !from_repair;
    assign r_ready=report_room && from_repair;
    assign report_valid=!rst && report_pending;
    wire take_input=report_room && (l_valid || r_valid);
    wire [EPOCH_W-1:0] offered_epoch=from_repair ? r_epoch : l_epoch;
    wire [SESSION_W-1:0] offered_session=from_repair ? r_session : l_session;
    wire [SEQUENCE_W-1:0] sequence_number=from_repair ? r_sequence : l_sequence;
    wire [SEQUENCE_W-1:0] resume=from_repair ? r_resume : l_resume;
    wire [FRAME_W-1:0] offered_frame=from_repair ? r_frame : l_frame;
    wire [TAG_W-1:0] packet_tag=offered_frame[FRAME_W-1-:TAG_W];
    wire [COUNT_W-1:0] packet_beats=offered_frame[DATA_W+KEEP_W+:COUNT_W];
    wire [KEEP_W-1:0] byte_keep=offered_frame[DATA_W+:KEEP_W];
    wire [SEQUENCE_W:0] distance={1'b0,sequence_number}-{1'b0,expected_sequence};
    wire [ROW_W-1:0] target=distance<(SEQUENCE_W+1)'(WINDOW) ? window_slot(head,ROW_W'(distance)) : '0;
    logic [DATA_W-1:0] canonical_data;
    logic good_shape;
    logic [3:0] disposition;
    wire [FRAME_W-1:0] canonical_frame={packet_tag,packet_beats,byte_keep,canonical_data};
    wire store=take_input && disposition==BUFFERED;
    wire record_loss=take_input && disposition==LOST && !covered[target];
    wire conflict=take_input && disposition==CONFLICT;

    always @* begin : canonicalize
        logic [DATA_BYTES-1:0] mask;
        canonical_data='0;
        good_shape=packet_beats!=0 && int'(packet_beats)<=MAX_BEATS;
        for(integer beat=0;beat<MAX_BEATS;beat=beat+1) begin
            mask=byte_keep[beat*DATA_BYTES+:DATA_BYTES];
            if(beat<int'(packet_beats)) begin
                if(mask==0 || (mask & (mask+1'b1))!=0 ||
                   (beat+1<int'(packet_beats) && !(&mask)))
                    good_shape=0;
                for(integer lane=0;lane<DATA_BYTES;lane=lane+1)
                    if(mask[lane])
                        canonical_data[8*(beat*DATA_BYTES+lane)+:8]=offered_frame[8*(beat*DATA_BYTES+lane)+:8];
            end else if(mask!=0) begin
                good_shape=0;
            end
        end

    end

    always @* begin : classify
        disposition=BUFFERED;
        if(active_session==0 || offered_session!=active_session || offered_epoch!=active_epoch ||
           (from_repair && !r_applicable))
            disposition=STALE;
        else if(!from_repair && l_gap)
            disposition=(resume>sequence_number && offered_frame==0) ? GAP_EVIDENCE : BAD_RECORD;
        else if(&sequence_number)
            disposition=BAD_RECORD;
        else if(sequence_number<expected_sequence)
            disposition=OLD;
        else if(distance>=(SEQUENCE_W+1)'(WINDOW))
            disposition=AHEAD;
        else if(from_repair && (!requested[target] || r_request_tag!=TAG_W'(sequence_number)))
            disposition=UNSOLICITED;
        else if(from_repair && r_status!=0) begin
            if(offered_frame!=0)
                disposition=BAD_RECORD;
            else if(r_status==1)
                disposition=resume>sequence_number ? LOST : BAD_RECORD;
            else
                disposition=(r_status==2 && resume==0) ? BACKEND_FAULT : BAD_RECORD;
        end else if(!good_shape || resume!=0)
            disposition=BAD_RECORD;
        else if(covered[target])
            disposition=frames[target]==canonical_frame ? DUPLICATE : CONFLICT;
    end

    // Keep newly demonstrated sequence coverage separate from packet storage.
    wire current_live=take_input && !from_repair && offered_session==active_session &&
                      offered_epoch==active_epoch && active_session!=0;
    wire [SEQUENCE_W-1:0] live_boundary=disposition==GAP_EVIDENCE ? resume :
        (disposition==BUFFERED || disposition==DUPLICATE || (disposition==AHEAD && good_shape && resume==0))
        ? sequence_number+1'b1 : '0;
    wire [SEQUENCE_W-1:0] high_from_hint=h_valid && h_ready && h_epoch==active_epoch ? h_next : '0;
    wire [SEQUENCE_W-1:0] high_from_live=current_live ? live_boundary : '0;
    wire [SEQUENCE_W-1:0] high_update=high_from_hint>high_from_live ? high_from_hint : high_from_live;

    logic found_request;
    logic [ROW_W-1:0] chosen_offset;
    logic [SEQUENCE_W-1:0] chosen_sequence;
    always @* begin : score_window
        logic stopped;
        integer offset;
        logic [SEQUENCE_W:0] at;
        logic [ROW_W-1:0] row;
        {found_request,chosen_offset,chosen_sequence,gap_present,gap_first,gap_end,stopped}='0;
        for(integer pos=0;pos<WINDOW;pos=pos+1) begin
            at={1'b0,expected_sequence}+(SEQUENCE_W+1)'(pos);
            row=window_slot(head,ROW_W'(pos));
            if(!rst && active_session!=0 && at<{1'b0,known_next}) begin
                if(!stopped && !covered[row]) begin
                    if(!gap_present)
                        gap_first=at[SEQUENCE_W-1:0];
                    gap_present=1;
                    gap_end=at[SEQUENCE_W-1:0]+1'b1;
                end else if(gap_present) begin
                    stopped=1;
                end
            end
            offset=int'(scan_from)+pos;
            if(offset>=WINDOW)
                offset=offset-WINDOW;
            at={1'b0,expected_sequence}+(SEQUENCE_W+1)'(offset);
            row=window_slot(head,ROW_W'(offset));
            if(!found_request && at<{1'b0,known_next} && !covered[row] && !unavailable[row] && cooldown[row]==0) begin
                found_request=1;
                chosen_sequence=at[SEQUENCE_W-1:0];
                chosen_offset=ROW_W'(offset);
            end
        end
    end

    always_ff @(posedge clk) begin
        if(rst) begin
            {active_epoch,active_session,expected_sequence,known_next,ctl_pending,report_pending,prefer_repair}<='0;
            {covered,unavailable,requested,tx_pending,request_pending,scan_from,head,n_sequence,faulted}<='0;
            {ctl_status,ctl_session,ctl_next,report_status,report_repair,report_sequence,report_resume}<='0;
            for(integer row=0;row<WINDOW;row=row+1)
                cooldown[row]<='0;
        end else begin
            if(ctl_ready)
                ctl_pending<=0;
            if(take_control) begin
                ctl_pending<=1;
                ctl_status<=control_result;
                ctl_session<=bind_context ? c_new_session : active_session;
                ctl_next<=bind_context ? c_start : expected_sequence;
            end
            if(report_ready)
                report_pending<=0;
            if(take_input) begin
                prefer_repair<=!from_repair;
                report_pending<=1;
                {report_status,report_repair,report_sequence,report_resume}<=
                    {disposition,from_repair,sequence_number,resume};
            end
            if(bind_context) begin
                {active_epoch,active_session,expected_sequence,known_next}<={c_epoch,c_new_session,c_start,c_start};
                {covered,unavailable,requested,scan_from,faulted}<='0;
                head<=ROW_W'({1'b0,c_start}%(SEQUENCE_W+1)'(WINDOW));
                for(integer row=0;row<WINDOW;row=row+1)
                    cooldown[row]<='0;
            end else begin
                if(high_update>known_next)
                    known_next<=high_update;
                if(conflict)
                    faulted<=1;
                for(integer row=0;row<WINDOW;row=row+1)
                    if(cooldown[row]!=0)
                        cooldown[row]<=cooldown[row]-1'b1;
                if(take_nack) begin
                    request_pending<=0;
                    if(mark_request) begin
                        requested[nack_row]<=1;
                        cooldown[nack_row]<=WAIT_W'(RETRY_CYCLES);
                    end
                end else if(!request_pending && active_session!=0 && !faulted && !conflict && found_request &&
                            !(store && chosen_sequence==sequence_number)) begin
                    request_pending<=1;
                    n_sequence<=chosen_sequence;
                    scan_from<=chosen_offset==ROW_W'(WINDOW-1) ? '0 : chosen_offset+1'b1;
                end
                if(record_loss) begin
                    unavailable[target]<=1;
                    if(resume>known_next && resume>high_update)
                        known_next<=resume;
                end
                if(store) begin
                    frames[target]<=canonical_frame;
                    covered[target]<=1;
                    unavailable[target]<=0;
                end
                if(take_frame) begin
                    tx_pending<=0;
                    covered[head]<=0;
                    unavailable[head]<=0;
                    requested[head]<=0;
                    cooldown[head]<='0;
                    expected_sequence<=expected_sequence+1'b1;
                    head<=head==ROW_W'(WINDOW-1) ? '0 : head+1'b1;
                end else if(!tx_pending && !faulted && !conflict && covered[head]) begin
                    tx_pending<=1;
                end
            end
        end
    end
`ifdef FORMAL_RECEIVER
    logic sampled=0;
    logic [SEQUENCE_W-1:0] stored_sequence [0:WINDOW-1];
    always_ff @(posedge clk) begin
        sampled<=1;
        if(!sampled)
            assume(rst);
        if(store)
            stored_sequence[target]<=sequence_number;
        if(sampled && !rst && !$past(rst)) begin
            assert((covered & unavailable)==0);
            assert(expected_sequence<=known_next);
            assert(int'(scan_from)<WINDOW && int'(head)<WINDOW);
            if(m_valid)
                assert(covered[head] && stored_sequence[head]==expected_sequence);
            if(store)
                assert(!covered[target] && distance<(SEQUENCE_W+1)'(WINDOW) && good_shape);
            if(store && from_repair)
                assert(requested[target] && r_applicable && r_status==0);
            if(!($past(bind_context))) begin
                if($past(take_frame))
                    assert(expected_sequence==$past(expected_sequence)+1'b1);
                else
                    assert($stable(expected_sequence));
            end
            if($past(m_valid && !m_ready))
                assert(m_valid && $stable({m_epoch,m_session,m_sequence,m_frame}));
            if($past(n_valid && !n_ready))
                assert(n_valid && $stable({n_epoch,n_session,n_sequence,n_tag}));
            if($past(report_valid && !report_ready))
                assert(report_valid && $stable({report_status,report_repair,report_sequence,report_resume}));
            if($past(ctl_valid && !ctl_ready))
                assert(ctl_valid && $stable({ctl_status,ctl_session,ctl_next}));
            if($past(conflict))
                assert(faulted);
            if($past(record_loss && target==head))
                assert(blocked_head);
            cover(store && from_repair && target==head);
            cover(blocked_head && (|covered));
            cover(faulted && m_valid && !m_ready);
            cover(gap_present && gap_end-gap_first>1);
        end
    end
`endif
endmodule

`default_nettype wire
