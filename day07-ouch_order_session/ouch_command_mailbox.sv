`timescale 1ns/1ps
`default_nettype none

// Sole application ingress to native OUCH. Slot leases and queue receipts
// live here; native admission and exchange outcomes remain in the session.
module ouch_command_mailbox #(
    parameter integer PRODUCERS=3, DEPTH=3, ORDER_SLOTS=8, GENERATION_W=12,
    localparam integer PRODUCER_W=$clog2(PRODUCERS+1),
    localparam integer COUNT_W=$clog2(DEPTH+1),
    localparam integer COMMAND_W=$bits(ouch_wire_pkg::command_t),
    localparam integer REPORT_W=3+16+8+GENERATION_W+32+8
)(
    input wire clk,rst,
    input wire [PRODUCERS-1:0] s_valid,
    output wire [PRODUCERS-1:0] s_ready,
    input wire [PRODUCERS*COMMAND_W-1:0] s_commands,
    input wire [PRODUCERS*GENERATION_W-1:0] s_generations,
    output wire [PRODUCERS-1:0] result_valid,
    input wire [PRODUCERS-1:0] result_ready,
    output wire [PRODUCERS*REPORT_W-1:0] results,

    input wire c_valid,
    output wire c_ready,
    input wire [7:0] c_slot,
    input wire [PRODUCER_W-1:0] c_owner,
    input wire c_enable,
    input wire [GENERATION_W-1:0] c_expected_generation,
    output wire ctl_valid,
    input wire ctl_ready,
    output logic [2:0] ctl_status,
    output logic [7:0] ctl_slot,
    output logic [PRODUCER_W-1:0] ctl_owner,
    output logic ctl_enabled,
    output logic [GENERATION_W-1:0] ctl_generation,

    output wire [7:0] native_query_slot,
    input wire native_slot_live,
    input wire native_slot_pending,
    input wire [31:0] highest_order_ref,
    output wire native_cmd_valid,
    input wire native_cmd_ready,
    output ouch_wire_pkg::command_t native_cmd,
    input wire native_notice_valid,
    output wire native_notice_ready,
    input ouch_wire_pkg::notice_t native_notice,
    output wire notice_valid,
    input wire notice_ready,
    output ouch_wire_pkg::notice_t notice,

    output wire [ORDER_SLOTS-1:0] owned_slots,
    output wire [ORDER_SLOTS*PRODUCER_W-1:0] slot_owners,
    output wire [ORDER_SLOTS*GENERATION_W-1:0] slot_generations,
    output wire [PRODUCERS*COUNT_W-1:0] queue_depths,
    output wire [1:0] phase,
    output logic faulted
);
    import ouch_wire_pkg::*;
    localparam integer PTR_W=DEPTH>1 ? $clog2(DEPTH) : 1;
    localparam integer INDEX_W=PRODUCERS>1 ? $clog2(PRODUCERS) : 1;
    localparam integer SLOT_W=ORDER_SLOTS>1 ? $clog2(ORDER_SLOTS) : 1;
    localparam integer ENTRY_W=3+GENERATION_W+COMMAND_W;
    localparam logic [1:0] IDLE=0,OFFER=1,AWAIT_NOTICE=2;
    localparam logic [2:0] NATIVE=0,BAD_FIELDS=1,BAD_SLOT=2,WRONG_OWNER=3,STALE=4,REF_LIMIT=5,CORRELATION=6;
    localparam logic [2:0] CTL_OK=0,CTL_ADDRESS=1,CTL_STALE=2,CTL_NATIVE_BUSY=3,
                           CTL_NO_CHANGE=4,CTL_QUEUE_BUSY=5,CTL_EXHAUSTED=6,CTL_FAULT=7;
    logic [1:0] state;
    logic [INDEX_W-1:0] cursor,selected,owner_of_offer;
    logic [GENERATION_W-1:0] offer_generation;
    command_t offered;
    notice_t public_notice;
    logic notice_pending,ctl_pending;
    wire [PRODUCER_W-1:0] owner [0:ORDER_SLOTS-1];
    wire [GENERATION_W-1:0] generation [0:ORDER_SLOTS-1];
    wire [PRODUCERS-1:0] candidates,queue_hit;
    wire [ENTRY_W-1:0] head [0:PRODUCERS-1];
    logic found;
    logic [2:0] selection_status;
    logic [GENERATION_W-1:0] selected_generation;
    command_t queued_command,issued_command;
`ifdef FORMAL_MAILBOX
    logic sampled=0;
`endif

    assign phase=state;
    assign native_query_slot=c_slot;
    assign native_cmd_valid=!rst && state==OFFER;
    assign native_cmd=offered;
    assign notice_valid=!rst && notice_pending;
    assign notice=public_notice;
    assign native_notice_ready=!rst && (!notice_pending || notice_ready);
    wire native_fire=native_cmd_valid && native_cmd_ready;
    wire notice_fire=native_notice_valid && native_notice_ready;
    wire command_notice=notice_fire && native_notice.kind==N_COMMAND;
    wire waiting=state==AWAIT_NOTICE || native_fire;
    wire correlated=native_notice.slot==offered.slot && native_notice.tag==offered.tag &&
                    (offered.kind==CMD_QUERY || native_notice.order_ref==offered.order_ref);
    wire finish_command=command_notice && waiting;
    wire bad_notice=command_notice && (!waiting || !correlated);
    wire select_command=!rst && !faulted && !bad_notice && state==IDLE && found;

    wire legal_slot=int'(c_slot)<ORDER_SLOTS;
    wire legal_owner=c_enable ? int'(c_owner)<PRODUCERS : c_owner==0;
    wire [SLOT_W-1:0] ctl_index=legal_slot ? SLOT_W'(c_slot) : '0;
    wire offer_hits=state!=IDLE && offered.slot==c_slot;
    assign c_ready=!rst && (!ctl_pending || ctl_ready);
    assign ctl_valid=!rst && ctl_pending;
    wire take_control=c_valid && c_ready;
    wire [2:0] control_status=(faulted || bad_notice) ? CTL_FAULT :
        (!legal_slot || !legal_owner) ? CTL_ADDRESS :
        (c_expected_generation!=generation[ctl_index]) ? CTL_STALE :
        (c_enable==owned_slots[ctl_index] && c_owner==owner[ctl_index]) ? CTL_NO_CHANGE :
        (native_slot_live || native_slot_pending) ? CTL_NATIVE_BUSY :
        ((|queue_hit) || offer_hits) ? CTL_QUEUE_BUSY :
        (&generation[ctl_index]) ? CTL_EXHAUSTED : CTL_OK;
    wire assign_slot=take_control && control_status==CTL_OK;

    function automatic logic [2:0] qualify(
        input command_t cmd, input logic [GENERATION_W-1:0] token, input logic [PRODUCER_W-1:0] source,
        input logic enabled, input logic [PRODUCER_W-1:0] assigned,
        input logic [GENERATION_W-1:0] version
    );
        begin
            if(int'(cmd.slot)>=ORDER_SLOTS)
                qualify=BAD_SLOT;
            else if(!enabled || assigned!=source)
                qualify=WRONG_OWNER;
            else if(version!=token)
                qualify=STALE;
            else if(cmd.kind>CMD_QUERY ||
                    ((cmd.kind==CMD_ENTER || cmd.kind==CMD_REPLACE) && cmd.order_ref!=0) ||
                    (cmd.kind==CMD_REPLACE && cmd.previous_order_ref==0) ||
                    ((cmd.kind==CMD_CANCEL || cmd.kind==CMD_RETRY) && cmd.order_ref==0))
                qualify=BAD_FIELDS;
            else
                qualify=NATIVE;
        end
    endfunction

    function automatic logic [PTR_W-1:0] advance(input logic [PTR_W-1:0] pointer);
        advance=pointer==PTR_W'(DEPTH-1) ? '0 : pointer+1'b1;
    endfunction

    always @* begin : select_queue
        integer at;
        {found,selected}='0;
        for(integer offset=0;offset<PRODUCERS;offset=offset+1) begin
            at=int'(cursor)+offset;
            if(at>=PRODUCERS) at=at-PRODUCERS;
            if(!found && candidates[at]) begin
                found=1;
                selected=INDEX_W'(at);
            end
        end
    end

    always @* begin : prepare_command
        logic [2:0] admission_code;
        logic generates_ref;
        logic [SLOT_W-1:0] index;
        {admission_code,selected_generation,queued_command}=head[selected];
        index=int'(queued_command.slot)<ORDER_SLOTS ? SLOT_W'(queued_command.slot) : '0;
        selection_status=admission_code==NATIVE ?
            qualify(queued_command,selected_generation,PRODUCER_W'(selected),owned_slots[index],owner[index],
                    generation[index]) : admission_code;
        generates_ref=queued_command.kind==CMD_ENTER || queued_command.kind==CMD_REPLACE;
        issued_command=queued_command;
        if(selection_status==NATIVE && generates_ref) begin
            if(&highest_order_ref)
                selection_status=REF_LIMIT;
            else
                issued_command.order_ref=highest_order_ref+1'b1;
        end
    end

    for(genvar slot=0;slot<ORDER_SLOTS;slot=slot+1) begin : owners
        logic enabled;
        logic [PRODUCER_W-1:0] assigned_owner;
        logic [GENERATION_W-1:0] generation_number;
        assign owner[slot]=assigned_owner;
        assign generation[slot]=generation_number;
        assign owned_slots[slot]=enabled;
        assign slot_owners[slot*PRODUCER_W+:PRODUCER_W]=assigned_owner;
        assign slot_generations[slot*GENERATION_W+:GENERATION_W]=generation_number;
        always_ff @(posedge clk) begin
            if(rst) begin
                {enabled,assigned_owner,generation_number}<='0;
            end else if(assign_slot && ctl_index==SLOT_W'(slot)) begin
                {enabled,assigned_owner}<={c_enable,c_owner};
                generation_number<=generation_number+1'b1;
            end
        end
`ifdef FORMAL_MAILBOX
        always_ff @(posedge clk) begin
            if(sampled && !rst && !$past(rst)) begin
                if($past(assign_slot && ctl_index==SLOT_W'(slot))) begin
                    assert({enabled,assigned_owner}==$past({c_enable,c_owner}));
                    assert(generation_number==$past(generation_number)+1'b1);
                end else begin
                    assert($stable({enabled,assigned_owner,generation_number}));
                end
                if(enabled)
                    assert(int'(assigned_owner)<PRODUCERS && generation_number!=0);
            end
        end
`endif
    end

    for(genvar p=0;p<PRODUCERS;p=p+1) begin : producers
        logic [ENTRY_W-1:0] queue [0:DEPTH-1];
        logic [DEPTH-1:0] occupied;
        logic [PTR_W-1:0] rd,wr;
        logic [COUNT_W-1:0] count;
        logic pending;
        logic [REPORT_W-1:0] receipt;
        command_t incoming;
        assign incoming=s_commands[p*COMMAND_W+:COMMAND_W];
        wire [GENERATION_W-1:0] input_generation=s_generations[p*GENERATION_W+:GENERATION_W];
        wire [SLOT_W-1:0] input_slot=int'(incoming.slot)<ORDER_SLOTS ? SLOT_W'(incoming.slot) : '0;
        wire [2:0] input_status=qualify(incoming,input_generation,PRODUCER_W'(p),owned_slots[input_slot],
                                      owner[input_slot],generation[input_slot]);
        wire pop=select_command && selected==INDEX_W'(p);
        wire push=s_valid[p] && s_ready[p];
        wire local_response=pop && selection_status!=NATIVE;
        wire native_response=finish_command && owner_of_offer==INDEX_W'(p);
        wire control_fence=assign_slot && incoming.slot==c_slot;
        assign s_ready[p]=!rst && !faulted && !bad_notice && !control_fence && (count<COUNT_W'(DEPTH) || pop);
        assign candidates[p]=count!=0 && (!pending || result_ready[p]);
        assign head[p]=queue[rd];
        assign queue_depths[p*COUNT_W+:COUNT_W]=count;
        assign result_valid[p]=!rst && pending;
        assign results[p*REPORT_W+:REPORT_W]=receipt;
        wire [DEPTH-1:0] authorized_hits;
        for(genvar row=0;row<DEPTH;row=row+1) begin : entries
            command_t stored;
            wire [2:0] admitted=queue[row][ENTRY_W-1-:3];
            assign stored=queue[row][0+:COMMAND_W];
            assign authorized_hits[row]=occupied[row] && admitted==NATIVE && stored.slot==c_slot;
        end
        assign queue_hit[p]=|authorized_hits;

        always_ff @(posedge clk) begin
            if(rst) begin
                {occupied,rd,wr,count,pending,receipt}<='0;
            end else begin
                if(pop) begin
                    rd<=advance(rd);
                    occupied[rd]<=0;
                end
                if(push) begin
                    wr<=advance(wr);
                    queue[wr]<={input_status,input_generation,incoming};
                    occupied[wr]<=1;
                end
                count<=count+COUNT_W'(push)-COUNT_W'(pop);
                if(result_ready[p])
                    pending<=0;
                if(local_response) begin
                    pending<=1;
                    receipt<={selection_status,issued_command.tag,issued_command.slot,selected_generation,32'd0,8'd0};
                end
                if(native_response) begin
                    pending<=1;
                    receipt<={correlated && !faulted ? NATIVE : CORRELATION,offered.tag,offered.slot,offer_generation,
                              correlated && !faulted ? native_notice.order_ref : offered.order_ref,
                              correlated && !faulted ? 8'(native_notice.status) : 8'd0};
                end
            end
        end
`ifdef FORMAL_MAILBOX
        always_ff @(posedge clk) begin
            if(sampled && !rst && !$past(rst)) begin
                assert(int'(rd)<DEPTH && int'(wr)<DEPTH && int'(count)<=DEPTH);
                assert($countones(occupied)==int'(count));
                assert(!pop || (count!=0 && occupied[rd] && (!pending || result_ready[p])));
                assert(!native_response || !pending);
                if(pop && selection_status==NATIVE)
                    assert(queue[rd][ENTRY_W-1-:3]==NATIVE);
                if($past(result_valid[p] && !result_ready[p]))
                    assert(result_valid[p] && $stable(receipt));
                if($past(native_response && correlated && !faulted))
                    assert(result_valid[p] &&
                           receipt==$past({NATIVE,offered.tag,offered.slot,offer_generation,
                                          native_notice.order_ref,8'(native_notice.status)}));
                if($past(native_response && (!correlated || faulted)))
                    assert(result_valid[p] && receipt[REPORT_W-1-:3]==CORRELATION);
            end
        end
`endif
    end

    always_ff @(posedge clk) begin
        if(rst) begin
            {state,cursor,owner_of_offer,offer_generation,offered,public_notice,notice_pending,faulted}<='0;
            {ctl_pending,ctl_status,ctl_slot,ctl_owner,ctl_enabled,ctl_generation}<='0;
        end else begin
            if(notice_ready)
                notice_pending<=0;
            if(notice_fire) begin
                public_notice<=native_notice;
                notice_pending<=1;
            end
            if(bad_notice)
                faulted<=1;
            if(ctl_ready)
                ctl_pending<=0;
            if(take_control) begin
                ctl_pending<=1;
                {ctl_status,ctl_slot}<={control_status,c_slot};
                ctl_enabled<=legal_slot && (assign_slot ? c_enable : owned_slots[ctl_index]);
                ctl_owner<=!legal_slot ? '0 : assign_slot ? c_owner : owner[ctl_index];
                ctl_generation<=!legal_slot ? '0 : generation[ctl_index]+GENERATION_W'(assign_slot);
            end
            if(select_command) begin
                cursor<=selected==INDEX_W'(PRODUCERS-1) ? '0 : selected+1'b1;
                if(selection_status==NATIVE) begin
                    {owner_of_offer,offer_generation,offered}<={selected,selected_generation,issued_command};
                    state<=OFFER;
                end
            end
            if(native_fire)
                state<=AWAIT_NOTICE;
            if(finish_command)
                state<=IDLE;
        end
    end
`ifdef FORMAL_MAILBOX
    always_ff @(posedge clk) begin
        sampled<=1;
        if(!sampled)
            assume(rst);
        if(sampled && !rst && !$past(rst)) begin
            assert(state<=AWAIT_NOTICE && int'(cursor)<PRODUCERS);
            assert(!assign_slot || (legal_slot && legal_owner && !native_slot_live && !native_slot_pending &&
                                  !offer_hits && !(|queue_hit) && !faulted && !bad_notice));
            if(state!=IDLE) begin
                assert(int'(offered.slot)<ORDER_SLOTS && int'(owner_of_offer)<PRODUCERS);
                assert(owned_slots[SLOT_W'(offered.slot)] &&
                       generation[SLOT_W'(offered.slot)]==offer_generation &&
                       owner[SLOT_W'(offered.slot)]==PRODUCER_W'(owner_of_offer));
            end
            if($past(native_cmd_valid && !native_cmd_ready))
                assert(native_cmd_valid && $stable(native_cmd));
            if($past(notice_valid && !notice_ready))
                assert(notice_valid && $stable(notice));
            if($past(notice_fire))
                assert(notice_valid && notice==$past(native_notice));
            if($past(ctl_valid && !ctl_ready))
                assert(ctl_valid && $stable({ctl_status,ctl_slot,ctl_owner,ctl_enabled,ctl_generation}));
            if($past(select_command && selection_status==NATIVE &&
                     (queued_command.kind==CMD_ENTER || queued_command.kind==CMD_REPLACE)))
                assert(native_cmd_valid && native_cmd.order_ref==$past(highest_order_ref)+1'b1);
            if($past(bad_notice || faulted))
                assert(faulted && s_ready=='0 && !assign_slot);
            cover(assign_slot);
            cover(finish_command && correlated && !faulted);
            cover(bad_notice && waiting);
            cover(select_command && selected!=0 && result_valid[0] && !result_ready[0]);
        end
    end
`endif
endmodule

`default_nettype wire
