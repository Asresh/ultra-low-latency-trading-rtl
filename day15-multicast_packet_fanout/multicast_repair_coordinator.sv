`timescale 1ns/1ps
`default_nettype none

// Batch one sequence for a frozen audience, fetch it over a private journal
// port, and make an atomic frame offer to each still-current requesting peer.
module multicast_repair_coordinator #(
    parameter integer PEERS=3,
    parameter integer ENTRIES=4,
    parameter integer COALESCE_CYCLES=6,
    parameter integer MAX_BEATS=8,
    parameter integer DATA_BYTES=4,
    parameter integer SEQUENCE_W=48,
    parameter integer EPOCH_W=16,
    parameter integer SESSION_W=32,
    parameter integer TAG_W=16,
    localparam integer DATA_W=DATA_BYTES*8,
    localparam integer PEER_W=$clog2(PEERS+1),
    localparam integer COUNT_W=$clog2(MAX_BEATS+1),
    localparam integer NACK_W=3+PEER_W+SESSION_W+EPOCH_W+SEQUENCE_W+TAG_W,
    localparam integer REPAIR_W=2+SESSION_W+EPOCH_W+2*SEQUENCE_W+2*TAG_W+
                               COUNT_W+MAX_BEATS*(DATA_W+DATA_BYTES),
    localparam integer QUEUED_W=$clog2(ENTRIES+1)
) (
    input wire clk,rst,
    input wire [EPOCH_W-1:0] journal_epoch,
    input wire [SEQUENCE_W-1:0] journal_next,
    input wire [PEERS-1:0] peer_enabled,
    input wire [PEERS*SESSION_W-1:0] peer_sessions,

    input wire n_valid,
    output wire n_ready,
    input wire [PEER_W-1:0] n_peer,
    input wire [SESSION_W-1:0] n_session,
    input wire [EPOCH_W-1:0] n_epoch,
    input wire [SEQUENCE_W-1:0] n_sequence,
    input wire [TAG_W-1:0] n_tag,
    output wire n_result_valid,
    input wire n_result_ready,
    output logic [NACK_W-1:0] n_result,

    output wire seek_valid,
    input wire seek_ready,
    output wire [EPOCH_W-1:0] seek_epoch,
    output wire [SEQUENCE_W-1:0] seek_sequence,
    input wire seek_result_valid,
    output wire seek_result_ready,
    input wire [2:0] seek_status,
    input wire j_valid,
    output wire j_ready,
    input wire j_gap,j_first,j_last,
    input wire [SEQUENCE_W-1:0] j_sequence,j_resume,
    input wire [DATA_W-1:0] j_data,
    input wire [DATA_BYTES-1:0] j_keep,
    input wire [TAG_W-1:0] j_tag,

    output wire [PEERS-1:0] m_valid,m_applicable,
    input wire [PEERS-1:0] m_ready,
    output wire [PEERS*REPAIR_W-1:0] m_result,
    output logic [QUEUED_W-1:0] queued
);
    localparam integer STATE_W=3;
    localparam integer ENTRY_W=ENTRIES>1 ? $clog2(ENTRIES) : 1;
    localparam integer PEER_INDEX_W=PEERS>1 ? $clog2(PEERS) : 1;
    localparam integer WAIT_W=COALESCE_CYCLES>0 ? $clog2(COALESCE_CYCLES+1) : 1;
    localparam logic [STATE_W-1:0] IDLE=0, SEEK=1, RESPONSE=2, FETCH=3, REPAIR=4;
    localparam logic [2:0] NEW=0, JOIN=1, DUPLICATE=2, BAD_PEER=3,
                          BAD_SESSION=4, BAD_EPOCH=5, FUTURE=6, FULL=7;
    localparam logic [1:0] PACKET=0, MISS=1, BACKEND_FAULT=2;

    logic [STATE_W-1:0] state;
    logic [ENTRIES-1:0] used;
    logic [EPOCH_W-1:0] epochs [0:ENTRIES-1];
    logic [SEQUENCE_W-1:0] sequences [0:ENTRIES-1];
    logic [WAIT_W-1:0] delay_count [0:ENTRIES-1];
    logic [PEERS-1:0] requested [0:ENTRIES-1];
    logic [SESSION_W-1:0] sessions [0:ENTRIES-1][0:PEERS-1];
    logic [TAG_W-1:0] tags [0:ENTRIES-1][0:PEERS-1];
    wire [PEERS-1:0] live [0:ENTRIES-1];
    logic [ENTRY_W-1:0] current, cursor, launch, free_index, join_index;
    logic has_job, has_space, has_join, duplicate;
    logic receipt_pending;
    logic [2:0] disposition;
    wire legal_peer=int'(n_peer)<PEERS;
    wire [PEER_INDEX_W-1:0] requester=legal_peer ? PEER_INDEX_W'(n_peer) : '0;
    assign n_ready=!rst && (!receipt_pending || n_result_ready);
    assign n_result_valid=!rst && receipt_pending;
    wire take_nack=n_valid && n_ready;
    wire allocate=take_nack && disposition==NEW;
    wire joins=take_nack && disposition==JOIN;
    wire [ENTRY_W-1:0] add_index=joins ? join_index : free_index;

    logic [MAX_BEATS*DATA_W-1:0] packet_data;
    logic [MAX_BEATS*DATA_BYTES-1:0] packet_keep;
    logic [COUNT_W-1:0] packet_count;
    logic [TAG_W-1:0] packet_tag;
    logic malformed;
    logic [1:0] repair_status;
    logic [SEQUENCE_W-1:0] resume_at;
    logic [PEERS-1:0] outstanding, fenced;
    wire [PEERS-1:0] remaining=outstanding & ~m_ready;
    wire end_repair=state==REPAIR && remaining==0;
    wire take_beat=j_valid && j_ready;
    wire prefix_ok=j_keep!=0 && (j_keep & (j_keep+1'b1))==0 && (j_last || (&j_keep));
    wire data_good=!j_gap && prefix_ok && j_sequence==sequences[current] &&
                  j_first==(packet_count==0) && (packet_count==0 || j_tag==packet_tag) &&
                  packet_count<COUNT_W'(MAX_BEATS);
    wire gap_good=j_gap && j_first && j_last && packet_count==0 &&
                  j_keep==0 && j_data==0 && j_tag==0 &&
                  j_sequence==sequences[current] && j_resume>j_sequence;
    wire fetch_reply=seek_result_valid && seek_result_ready;
    wire finish_fetch=(fetch_reply && seek_status!=0) || (take_beat && j_last);
    assign seek_valid=!rst && state==SEEK;
    assign seek_epoch=epochs[current];
    assign seek_sequence=sequences[current];
    assign seek_result_ready=!rst && state==RESPONSE;
    assign j_ready=!rst && state==FETCH;

    function automatic logic [ENTRY_W-1:0] next_entry(input logic [ENTRY_W-1:0] entry);
        next_entry=entry==ENTRY_W'(ENTRIES-1) ? '0 : entry+1'b1;
    endfunction

    function automatic logic [DATA_W-1:0] canonical(input logic [DATA_W-1:0] data,
                                                      input logic [DATA_BYTES-1:0] keep);
        logic [DATA_W-1:0] cleaned;
        for(integer byte_id=0;byte_id<DATA_BYTES;byte_id=byte_id+1)
            cleaned[8*byte_id+:8]=keep[byte_id] ? data[8*byte_id+:8] : '0;
        return cleaned;
    endfunction

    always @* begin : select_entry
        integer at;
        {has_space,has_join,has_job,duplicate,free_index,join_index,launch,queued}='0;
        for(integer entry=0;entry<ENTRIES;entry=entry+1) begin
            if(!used[entry] && !has_space) begin
                free_index=ENTRY_W'(entry);
                has_space=1;
            end
            if(used[entry]) begin
                queued=queued+1'b1;
                if(epochs[entry]==n_epoch && sequences[entry]==n_sequence) begin
                    if(live[entry][requester])
                        duplicate=1;
                    if((state==IDLE || current!=ENTRY_W'(entry)) && !has_join) begin
                        join_index=ENTRY_W'(entry);
                        has_join=1;
                    end
                end
            end
        end
        for(integer offset=0;offset<ENTRIES;offset=offset+1) begin
            at=int'(cursor)+offset;
            if(at>=ENTRIES) at=at-ENTRIES;
            if(!has_job && used[at] && (|live[at]) && delay_count[at]==0) begin
                launch=ENTRY_W'(at);
                has_job=1;
            end
        end

        if(!legal_peer)
            disposition=BAD_PEER;
        else if(!peer_enabled[requester] || n_session==0 ||
                n_session!=peer_sessions[requester*SESSION_W+:SESSION_W])
            disposition=BAD_SESSION;
        else if(n_epoch!=journal_epoch)
            disposition=BAD_EPOCH;
        else if(n_sequence>=journal_next)
            disposition=FUTURE;
        else if(duplicate)
            disposition=DUPLICATE;
        else if(has_join)
            disposition=JOIN;
        else
            disposition=has_space ? NEW : FULL;
    end

    for(genvar entry=0;entry<ENTRIES;entry=entry+1) begin : entries
        wire insert=allocate && free_index==ENTRY_W'(entry);
        wire merge=joins && join_index==ENTRY_W'(entry);
        wire owned=state!=IDLE && current==ENTRY_W'(entry);
        always_ff @(posedge clk) begin
            if(rst) begin
                used[entry]<=0;
                epochs[entry]<='0;
                sequences[entry]<='0;
                delay_count[entry]<='0;
            end else if(insert) begin
                used[entry]<=1;
                epochs[entry]<=n_epoch;
                sequences[entry]<=n_sequence;
                delay_count[entry]<=WAIT_W'(COALESCE_CYCLES);
            end else if(used[entry]) begin
                if((owned && end_repair) || (!owned && !merge && !(|live[entry])))
                    used[entry]<=0;
                if(delay_count[entry]!=0)
                    delay_count[entry]<=delay_count[entry]-1'b1;
            end
        end

        for(genvar peer=0;peer<PEERS;peer=peer+1) begin : audience
            assign live[entry][peer]=requested[entry][peer] && peer_enabled[peer] &&
                sessions[entry][peer]==peer_sessions[peer*SESSION_W+:SESSION_W];
            wire add_peer=(allocate || joins) && add_index==ENTRY_W'(entry) &&
                          requester==PEER_INDEX_W'(peer);
            always_ff @(posedge clk) begin
                if(rst) begin
                    requested[entry][peer]<=0;
                    sessions[entry][peer]<='0;
                    tags[entry][peer]<='0;
                end else if(add_peer) begin
                    requested[entry][peer]<=1;
                    sessions[entry][peer]<=n_session;
                    tags[entry][peer]<=n_tag;
                end else if(insert || !live[entry][peer] || (owned && end_repair)) begin
                    requested[entry][peer]<=0;
                end
            end
        end
    end

    for(genvar peer=0;peer<PEERS;peer=peer+1) begin : ports
        assign m_valid[peer]=!rst && state==REPAIR && outstanding[peer];
        assign m_applicable[peer]=m_valid[peer] && live[current][peer] && !fenced[peer];
        assign m_result[peer*REPAIR_W+:REPAIR_W]=m_valid[peer] ?
            {repair_status,sessions[current][peer],epochs[current],sequences[current],resume_at,
             tags[current][peer],repair_status==PACKET ? packet_tag : TAG_W'(0),
             repair_status==PACKET ? packet_count : COUNT_W'(0),
             repair_status==PACKET ? packet_keep : {MAX_BEATS*DATA_BYTES{1'b0}},
             repair_status==PACKET ? packet_data : {MAX_BEATS*DATA_W{1'b0}}} : '0;
    end

    always_ff @(posedge clk) begin
        if(rst) begin
            {state,current,cursor,receipt_pending,n_result,outstanding,fenced}<='0;
            {packet_data,packet_keep,packet_count,packet_tag,malformed,repair_status,resume_at}<='0;
        end else begin
            if(n_ready)
                receipt_pending<=n_valid;
            if(take_nack)
                n_result<={disposition,n_peer,n_session,n_epoch,n_sequence,n_tag};
            if(finish_fetch) begin
                outstanding<=live[current];
                fenced<='0;
                state<=REPAIR;
            end
            case(state)
                IDLE: if(has_job) begin
                    current<=launch;
                    cursor<=next_entry(launch);
                    state<=SEEK;
                    {packet_data,packet_keep,packet_count,packet_tag,malformed,repair_status,resume_at}<='0;
                end
                SEEK: if(seek_ready)
                    state<=RESPONSE;
                RESPONSE: if(fetch_reply) begin
                    if(seek_status==0)
                        state<=FETCH;
                    else
                        repair_status<=BACKEND_FAULT;
                end
                FETCH: if(take_beat) begin
                    if(data_good && !malformed) begin
                        packet_data[int'(packet_count)*DATA_W+:DATA_W]<=canonical(j_data,j_keep);
                        packet_keep[int'(packet_count)*DATA_BYTES+:DATA_BYTES]<=j_keep;
                        packet_count<=packet_count+1'b1;
                        if(packet_count==0)
                            packet_tag<=j_tag;
                    end
                    if(!data_good)
                        malformed<=1;
                    if(j_last) begin
                        if(gap_good && !malformed) begin
                            repair_status<=MISS;
                            resume_at<=j_resume;
                        end else if(!data_good || malformed) begin
                            repair_status<=BACKEND_FAULT;
                        end
                    end
                end
                REPAIR: begin
                    outstanding<=remaining;
                    fenced<=fenced | (outstanding & ~live[current]);
                    if(end_repair)
                        state<=IDLE;
                end
                default: state<=IDLE;
            endcase
        end
    end

`ifdef FORMAL_REPAIR
    logic sampled=0;
    always_ff @(posedge clk) begin
        sampled<=1;
        if(!sampled)
            assume(rst);
        if(sampled && !rst && !$past(rst)) begin
            assert(queued<=QUEUED_W'(ENTRIES));
            assert(packet_count<=COUNT_W'(MAX_BEATS));
            if($past(n_result_valid && !n_result_ready))
                assert(n_result_valid && $stable(n_result));
            if($past(seek_valid && !seek_ready))
                assert(seek_valid && $stable({seek_epoch,seek_sequence}));
            for(integer peer=0;peer<PEERS;peer=peer+1) begin
                if(!m_valid[peer])
                    assert(m_result[peer*REPAIR_W+:REPAIR_W]==0);
                if($past(m_valid[peer] && !m_ready[peer])) begin
                    assert(m_valid[peer] && $stable(m_result[peer*REPAIR_W+:REPAIR_W]));
                    if(!$past(m_applicable[peer]))
                        assert(!m_applicable[peer]);
                end
                if(m_applicable[peer])
                    assert(m_valid[peer] && live[current][peer] && !fenced[peer]);
            end
            cover(joins);
            cover($countones(m_valid)>1);
            cover(|(m_valid & ~m_applicable));
            cover(repair_status==MISS && (|m_valid));
        end
    end
`endif
endmodule

`default_nettype wire
