`timescale 1ns/1ps
`default_nettype none

// Route booked leases by logical lane. Only an adapter transfer publishes
// its provenance for an external return; upstream grants are local bookings.
module vector_lease_failover #(
    parameter integer LANES=3, PATHS=2, SLOTS=9,
    parameter integer DESC_W=6, BYTE_W=12, GEN_W=12, RUN_W=12, DATA_W=64, EPOCH_W=8,
    localparam integer LANE_W=$clog2(LANES+1), PATH_W=$clog2(PATHS+1),
    localparam integer SLOT_W=$clog2(SLOTS+1),
    parameter logic [LANES*PATH_W-1:0] RESET_PATHS='0
) (
    input wire clk,rst,
    input wire [RUN_W-1:0] run_identity,

    input wire g_valid,
    output wire g_ready,
    input wire [2:0] g_status,
    input wire [SLOT_W-1:0] g_slot,
    input wire [LANE_W-1:0] g_lane,
    input wire [RUN_W-1:0] g_run,
    input wire [GEN_W-1:0] g_generation,
    input wire [DESC_W-1:0] g_descriptors,
    input wire [BYTE_W-1:0] g_bytes,
    input wire [15:0] g_tag,
    input wire [DATA_W-1:0] g_payload,

    input wire c_valid,
    output wire c_ready,
    input wire [LANE_W-1:0] c_lane,
    input wire [RUN_W-1:0] c_run,
    input wire [EPOCH_W-1:0] c_expected_epoch,
    input wire c_enable,
    input wire [PATH_W-1:0] c_path,
    output wire cfg_valid,
    input wire cfg_ready,
    output logic [2:0] cfg_status,
    output logic [LANE_W-1:0] cfg_lane,
    output logic [RUN_W-1:0] cfg_run,
    output logic [EPOCH_W-1:0] cfg_epoch,
    output logic cfg_enabled,
    output logic [PATH_W-1:0] cfg_path,

    output wire [PATHS-1:0] m_valid,
    input wire [PATHS-1:0] m_ready,
    output wire [PATHS*SLOT_W-1:0] m_slots,
    output wire [PATHS*LANE_W-1:0] m_lanes,
    output wire [PATHS*RUN_W-1:0] m_runs,
    output wire [PATHS*GEN_W-1:0] m_generations,
    output wire [PATHS*EPOCH_W-1:0] m_epochs,
    output wire [PATHS*DESC_W-1:0] m_descriptors,
    output wire [PATHS*BYTE_W-1:0] m_bytes,
    output wire [PATHS*16-1:0] m_tags,
    output wire [PATHS*DATA_W-1:0] m_payloads,

    input wire r_valid,
    output wire r_ready,
    input wire [PATH_W-1:0] r_path,
    input wire [EPOCH_W-1:0] r_epoch,
    input wire [SLOT_W-1:0] r_slot,
    input wire [RUN_W-1:0] r_run,
    input wire [GEN_W-1:0] r_generation,
    input wire [1:0] r_mask,
    input wire [DESC_W-1:0] r_descriptor_total,
    input wire [BYTE_W-1:0] r_byte_total,
    input wire [15:0] r_tag,
    output wire a_valid,
    input wire a_ready,
    output logic [2:0] a_status,
    output logic [PATH_W-1:0] a_path,
    output logic [EPOCH_W-1:0] a_epoch,
    output logic [SLOT_W-1:0] a_slot,
    output logic [RUN_W-1:0] a_run,
    output logic [GEN_W-1:0] a_generation,
    output logic [15:0] a_tag,
    output logic [DESC_W-1:0] a_released_descriptors,
    output logic [BYTE_W-1:0] a_released_bytes,
    output logic a_closed,

    output wire nr_valid,
    input wire nr_ready,
    output wire [SLOT_W-1:0] nr_slot,
    output wire [RUN_W-1:0] nr_run,
    output wire [GEN_W-1:0] nr_generation,
    output wire [1:0] nr_mask,
    output wire [DESC_W-1:0] nr_descriptor_total,
    output wire [BYTE_W-1:0] nr_byte_total,
    output wire [15:0] nr_tag,
    input wire na_valid,
    output wire na_ready,
    input wire [2:0] na_status,
    input wire [SLOT_W-1:0] na_slot,
    input wire [RUN_W-1:0] na_run,
    input wire [GEN_W-1:0] na_generation,
    input wire [15:0] na_tag,
    input wire [DESC_W-1:0] na_released_descriptors,
    input wire [BYTE_W-1:0] na_released_bytes,
    input wire na_closed,

    output wire [LANES*SLOT_W-1:0] queued_counts,
    output wire [LANES*EPOCH_W-1:0] route_epochs,
    output wire [LANES*PATH_W-1:0] route_paths,
    output wire [LANES-1:0] route_enabled,
    output wire [SLOTS-1:0] occupied_slots,published_slots,
    output wire [PATHS-1:0] held_paths
);
    localparam integer LANE_INDEX_W=LANES>1 ? $clog2(LANES) : 1;
    localparam integer SLOT_INDEX_W=SLOTS>1 ? $clog2(SLOTS) : 1;
    localparam logic [2:0] CFG_OK=0, CFG_BAD_ROUTE=1, CFG_STALE=2, CFG_EXHAUSTED=3, CFG_NO_CHANGE=4;
    localparam logic [2:0] APPLIED=0, BAD_RETURN=1, STALE_RETURN=2, WRONG_ROUTE=6, NATIVE_MISMATCH=7;

    logic [RUN_W-1:0] active_run;
    logic [EPOCH_W-1:0] epoch [0:LANES-1];
    logic [PATH_W-1:0] route [0:LANES-1];
    logic [LANES-1:0] enabled;
    wire lane_known=int'(c_lane)<LANES;
    wire path_known=c_enable ? int'(c_path)<PATHS : c_path==0;
    wire [LANE_INDEX_W-1:0] cfg_index=lane_known ? LANE_INDEX_W'(c_lane) : '0;
    wire [2:0] control_status=(!lane_known || !path_known) ? CFG_BAD_ROUTE :
        (active_run==0 || c_run!=active_run || c_expected_epoch!=epoch[cfg_index]) ? CFG_STALE :
        (c_enable==enabled[cfg_index] && c_path==route[cfg_index]) ? CFG_NO_CHANGE :
        (&epoch[cfg_index]) ? CFG_EXHAUSTED : CFG_OK;
    logic pending_cfg;
    assign c_ready=!rst && (!pending_cfg || cfg_ready);
    assign cfg_valid=!rst && pending_cfg;
    wire take_control=c_valid && c_ready;
    wire change_route=take_control && control_status==CFG_OK;

    logic [SLOTS-1:0] occupied,published;
    logic [LANE_INDEX_W-1:0] owners [0:SLOTS-1];
    logic [GEN_W-1:0] tokens [0:SLOTS-1];
    logic [DESC_W-1:0] requested_d [0:SLOTS-1];
    logic [BYTE_W-1:0] requested_b [0:SLOTS-1];
    logic [15:0] tags [0:SLOTS-1];
    logic [DATA_W-1:0] payloads [0:SLOTS-1];
    logic [PATH_W-1:0] sent_path [0:SLOTS-1];
    logic [EPOCH_W-1:0] sent_epoch [0:SLOTS-1];
    wire valid_grant=int'(g_slot)<SLOTS && int'(g_lane)<LANES &&
        g_run==active_run && active_run!=0 && g_generation!=0 && g_descriptors!=0 && g_bytes!=0;
    wire [SLOT_INDEX_W-1:0] grant_index=valid_grant ? SLOT_INDEX_W'(g_slot) : '0;
    assign g_ready=!rst && (g_status!=0 || (valid_grant && !occupied[grant_index]));
    wire book=g_valid && g_ready && g_status==0;
    assign occupied_slots=occupied;
    assign published_slots=published;

    logic pending_a, waiting_native;
    wire room_for_ack=!pending_a || a_ready;
    wire valid_return=int'(r_slot)<SLOTS && int'(r_path)<PATHS && r_epoch!=0;
    wire [SLOT_INDEX_W-1:0] return_index=valid_return ? SLOT_INDEX_W'(r_slot) : '0;
    wire known_return=occupied[return_index] && published[return_index] &&
        r_run==active_run && r_generation==tokens[return_index];
    wire matching_route=r_path==sent_path[return_index] && r_epoch==sent_epoch[return_index];
    wire forward_return=valid_return && known_return && matching_route;
    wire [2:0] early_result=!valid_return ? BAD_RETURN : !known_return ? STALE_RETURN : WRONG_ROUTE;
    assign r_ready=!rst && room_for_ack && !waiting_native && (!forward_return || nr_ready);
    assign nr_valid=!rst && room_for_ack && !waiting_native && r_valid && forward_return;
    assign {nr_slot,nr_run,nr_generation,nr_mask,nr_descriptor_total,nr_byte_total,nr_tag}=
           {r_slot,r_run,r_generation,r_mask,r_descriptor_total,r_byte_total,r_tag};
    assign na_ready=!rst && waiting_native && room_for_ack;
    assign a_valid=!rst && pending_a;
    wire take_return=r_valid && r_ready;
    wire take_native=na_valid && na_ready;
    wire coherent_ack={na_slot,na_run,na_generation,na_tag}=={a_slot,a_run,a_generation,a_tag};
    wire close_slot=take_native && coherent_ack && na_status==APPLIED && na_closed;

`ifdef FORMAL_FAILOVER
    logic sampled=0;
`endif

    wire [LANES-1:0] candidate, engaged;
    wire [SLOT_INDEX_W-1:0] lane_head [0:LANES-1];
    wire [PATH_W-1:0] effective_path [0:LANES-1];
    wire [EPOCH_W-1:0] effective_epoch [0:LANES-1];
    wire [PATHS-1:0] transfer;
    wire [LANE_INDEX_W-1:0] locked_lane [0:PATHS-1], offered_lane [0:PATHS-1];
    wire [SLOT_INDEX_W-1:0] offered_slot [0:PATHS-1];
    wire [EPOCH_W-1:0] offered_epoch [0:PATHS-1];

    function automatic logic [SLOT_INDEX_W-1:0] next_slot(input logic [SLOT_INDEX_W-1:0] pointer);
        next_slot=pointer==SLOT_INDEX_W'(SLOTS-1) ? '0 : pointer+1'b1;
    endfunction

    for(genvar lane=0;lane<LANES;lane=lane+1) begin : queues
        localparam logic [PATH_W-1:0] INITIAL_PATH=RESET_PATHS[lane*PATH_W+:PATH_W];
        logic [SLOT_INDEX_W-1:0] fifo [0:SLOTS-1];
        logic [SLOT_INDEX_W-1:0] rd,wr;
        logic [SLOT_W-1:0] depth;
        wire update=change_route && cfg_index==LANE_INDEX_W'(lane);
        wire push=book && g_lane==LANE_W'(lane);
        wire [PATHS-1:0] involved, consumed;
        for(genvar port=0;port<PATHS;port=port+1) begin : connections
            assign involved[port]=held_paths[port] && locked_lane[port]==LANE_INDEX_W'(lane);
            assign consumed[port]=transfer[port] && offered_lane[port]==LANE_INDEX_W'(lane);
        end
        wire pop=|consumed;
        assign engaged[lane]=|involved;
        assign lane_head[lane]=fifo[rd];
        assign effective_path[lane]=update ? c_path : route[lane];
        assign effective_epoch[lane]=epoch[lane]+EPOCH_W'(update);
        assign candidate[lane]=depth!=0 && !engaged[lane] && (update ? c_enable : enabled[lane]);
        assign queued_counts[lane*SLOT_W+:SLOT_W]=depth;
        assign route_epochs[lane*EPOCH_W+:EPOCH_W]=epoch[lane];
        assign route_paths[lane*PATH_W+:PATH_W]=route[lane];
        assign route_enabled[lane]=enabled[lane];

        always_ff @(posedge clk) begin
            if(rst) begin
                {rd,wr,depth}<='0;
                epoch[lane]<=EPOCH_W'(1);
                route[lane]<=INITIAL_PATH;
                enabled[lane]<=int'(INITIAL_PATH)<PATHS;
            end else begin
                if(update) begin
                    epoch[lane]<=effective_epoch[lane];
                    route[lane]<=c_path;
                    enabled[lane]<=c_enable;
                end
                if(push) begin
                    fifo[wr]<=grant_index;
                    wr<=next_slot(wr);
                end
                if(pop)
                    rd<=next_slot(rd);
                depth<=depth+SLOT_W'(push)-SLOT_W'(pop);
            end
        end

`ifdef FORMAL_FAILOVER
        always_ff @(posedge clk)
            if(sampled && !rst && !$past(rst)) begin
                assert(depth<=SLOT_W'(SLOTS));
                assert(int'(rd)<SLOTS && int'(wr)<SLOTS);
                if(depth!=0) begin
                    assert(occupied[lane_head[lane]] && !published[lane_head[lane]]);
                    assert(owners[lane_head[lane]]==LANE_INDEX_W'(lane));
                end
                if($past(depth!=0 && !pop))
                    assert($stable(lane_head[lane]));
                if($past(update))
                    assert(epoch[lane]==$past(epoch[lane])+1'b1 && epoch[lane]!=0);
            end
`endif
    end

    for(genvar port=0;port<PATHS;port=port+1) begin : outputs
        logic locked;
        logic [SLOT_INDEX_W-1:0] held_slot;
        logic [EPOCH_W-1:0] held_epoch;
        logic [LANE_INDEX_W-1:0] cursor, selected;
        logic found;
        always @* begin : arbitrate
            integer lane;
            {found,selected}='0;
            for(integer step=0;step<LANES;step=step+1) begin
                lane=int'(cursor)+step;
                if(lane>=LANES) lane=lane-LANES;
                if(!found && candidate[lane] && effective_path[lane]==PATH_W'(port)) begin
                    found=1;
                    selected=LANE_INDEX_W'(lane);
                end
            end
        end
        wire [SLOT_INDEX_W-1:0] at=offered_slot[port];
        assign held_paths[port]=locked;
        assign locked_lane[port]=owners[held_slot];
        assign offered_slot[port]=locked ? held_slot : lane_head[selected];
        assign offered_epoch[port]=locked ? held_epoch : effective_epoch[selected];
        assign offered_lane[port]=locked ? locked_lane[port] : selected;
        assign m_valid[port]=!rst && (locked || found);
        assign transfer[port]=m_valid[port] && m_ready[port];
        assign m_slots[port*SLOT_W+:SLOT_W]=m_valid[port] ? SLOT_W'(at) : '0;
        assign m_lanes[port*LANE_W+:LANE_W]=m_valid[port] ? LANE_W'(offered_lane[port]) : '0;
        assign m_runs[port*RUN_W+:RUN_W]=m_valid[port] ? active_run : '0;
        assign m_generations[port*GEN_W+:GEN_W]=m_valid[port] ? tokens[at] : '0;
        assign m_epochs[port*EPOCH_W+:EPOCH_W]=m_valid[port] ? offered_epoch[port] : '0;
        assign m_descriptors[port*DESC_W+:DESC_W]=m_valid[port] ? requested_d[at] : '0;
        assign m_bytes[port*BYTE_W+:BYTE_W]=m_valid[port] ? requested_b[at] : '0;
        assign m_tags[port*16+:16]=m_valid[port] ? tags[at] : '0;
        assign m_payloads[port*DATA_W+:DATA_W]=m_valid[port] ? payloads[at] : '0;

        always_ff @(posedge clk) begin
            if(rst) begin
                {locked,held_slot,held_epoch,cursor}<='0;
            end else if(transfer[port]) begin
                locked<=0;
                cursor<=offered_lane[port]==LANE_INDEX_W'(LANES-1) ? '0 : offered_lane[port]+1'b1;
            end else if(m_valid[port] && !locked) begin
                locked<=1;
                held_slot<=at;
                held_epoch<=offered_epoch[port];
            end
        end

`ifdef FORMAL_FAILOVER
        wire [1+SLOT_W+LANE_W+RUN_W+GEN_W+EPOCH_W+DESC_W+BYTE_W+16+DATA_W-1:0] receipt={
            m_valid[port],m_slots[port*SLOT_W+:SLOT_W],m_lanes[port*LANE_W+:LANE_W],
            m_runs[port*RUN_W+:RUN_W],m_generations[port*GEN_W+:GEN_W],m_epochs[port*EPOCH_W+:EPOCH_W],
            m_descriptors[port*DESC_W+:DESC_W],m_bytes[port*BYTE_W+:BYTE_W],
            m_tags[port*16+:16],m_payloads[port*DATA_W+:DATA_W]};
        always_ff @(posedge clk)
            if(sampled && !rst && !$past(rst)) begin
                if($past(m_valid[port] && !m_ready[port]))
                    assert(m_valid[port] && $stable(receipt));
                if(m_valid[port])
                    assert(occupied[at] && !published[at] && lane_head[offered_lane[port]]==at);
                if($past(transfer[port]))
                    assert(published[$past(at)] && sent_path[$past(at)]==PATH_W'(port) &&
                           sent_epoch[$past(at)]==$past(offered_epoch[port]));
                for(integer other=port+1;other<PATHS;other=other+1)
                    if(m_valid[port] && m_valid[other])
                        assert(at!=offered_slot[other] && offered_lane[port]!=offered_lane[other]);
                cover(transfer[port] && offered_epoch[port]!=epoch[offered_lane[port]]);
            end
`endif
    end

    always_ff @(posedge clk) begin
        if(rst) begin
            active_run<=run_identity;
            {occupied,published,pending_cfg,pending_a,waiting_native}<='0;
            {cfg_status,cfg_lane,cfg_run,cfg_epoch,cfg_enabled,cfg_path}<='0;
            {a_status,a_path,a_epoch,a_slot,a_run,a_generation,a_tag}<='0;
            {a_released_descriptors,a_released_bytes,a_closed}<='0;
        end else begin
            if(cfg_ready) pending_cfg<=0;
            if(take_control) begin
                pending_cfg<=1;
                {cfg_status,cfg_lane,cfg_run}<={control_status,c_lane,active_run};
                cfg_epoch<=lane_known ? effective_epoch[cfg_index] : '0;
                cfg_enabled<=lane_known && (change_route ? c_enable : enabled[cfg_index]);
                cfg_path<=lane_known ? effective_path[cfg_index] : '0;
            end
            if(a_ready) pending_a<=0;
            if(take_return) begin
                {a_path,a_epoch,a_slot,a_run,a_generation,a_tag}<={r_path,r_epoch,r_slot,r_run,r_generation,r_tag};
                if(forward_return) begin
                    waiting_native<=1;
                end else begin
                    pending_a<=1;
                    a_status<=early_result;
                    {a_released_descriptors,a_released_bytes,a_closed}<='0;
                end
            end
            if(take_native) begin
                waiting_native<=0;
                pending_a<=1;
                a_status<=coherent_ack ? na_status : NATIVE_MISMATCH;
                a_released_descriptors<=coherent_ack ? na_released_descriptors : '0;
                a_released_bytes<=coherent_ack ? na_released_bytes : '0;
                a_closed<=close_slot;
            end
            if(close_slot) begin
                occupied[SLOT_INDEX_W'(a_slot)]<=0;
                published[SLOT_INDEX_W'(a_slot)]<=0;
            end
            if(book) begin
                occupied[grant_index]<=1;
                published[grant_index]<=0;
                {owners[grant_index],tokens[grant_index]}<={LANE_INDEX_W'(g_lane),g_generation};
                {requested_d[grant_index],requested_b[grant_index]}<={g_descriptors,g_bytes};
                {tags[grant_index],payloads[grant_index]}<={g_tag,g_payload};
            end
            for(integer port=0;port<PATHS;port=port+1)
                if(transfer[port]) begin
                    published[offered_slot[port]]<=1;
                    sent_path[offered_slot[port]]<=PATH_W'(port);
                    sent_epoch[offered_slot[port]]<=offered_epoch[port];
                end
        end
    end
`ifdef FORMAL_FAILOVER
    integer held_or_queued;
    always @* begin
        held_or_queued=0;
        for(integer lane=0;lane<LANES;lane=lane+1)
            held_or_queued=held_or_queued+int'(queued_counts[lane*SLOT_W+:SLOT_W]);
    end

    always_ff @(posedge clk) begin
        sampled<=1;
        if(!sampled)
            assume(rst);
        if(sampled && !rst && !$past(rst)) begin
            assert((published & ~occupied)==0);
            assert(held_or_queued+$countones(published)==$countones(occupied));
            if(nr_valid)
                assert(r_valid && occupied[return_index] && published[return_index] &&
                       active_run==r_run && tokens[return_index]==r_generation &&
                       sent_path[return_index]==r_path && sent_epoch[return_index]==r_epoch);
            if(close_slot)
                assert(occupied[SLOT_INDEX_W'(a_slot)] && published[SLOT_INDEX_W'(a_slot)]);
            if($past(a_valid && !a_ready))
                assert(a_valid && $stable({a_status,a_path,a_epoch,a_slot,a_run,a_generation,a_tag,
                    a_released_descriptors,a_released_bytes,a_closed}));
            if($past(cfg_valid && !cfg_ready))
                assert(cfg_valid && $stable({cfg_status,cfg_lane,cfg_run,cfg_epoch,cfg_enabled,cfg_path}));
            cover(change_route && engaged[cfg_index]);
            cover(a_valid && a_status==WRONG_ROUTE);
            cover(close_slot);
            cover($countones(transfer)>1);
        end
    end
`endif

endmodule

`default_nettype wire
