`timescale 1ns/1ps
`default_nettype none

// Adapter-side envelope for the native Soup TCP byte-stream boundary.
module ouch_transport_fence #(
    parameter integer GENERATION_W=32, OFFSET_W=48
) (
    input wire clk,rst,

    input wire c_valid,
    output wire c_ready,
    input wire [1:0] c_op,
    input wire [GENERATION_W-1:0] c_generation,
    output wire ctl_valid,
    input wire ctl_ready,
    output logic [1:0] ctl_op,ctl_state,
    output logic [2:0] ctl_status,
    output logic [GENERATION_W-1:0] ctl_generation,

    output wire close_valid,
    input wire close_ready,
    output wire [GENERATION_W-1:0] close_generation,
    output logic [3:0] close_reason,

    input wire link_rx_valid,
    output wire link_rx_ready,
    input wire [GENERATION_W-1:0] link_rx_generation,
    input wire [OFFSET_W-1:0] link_rx_offset,
    input wire [63:0] link_rx_data,
    input wire [7:0] link_rx_keep,
    output wire report_valid,
    input wire report_ready,
    output logic [3:0] report_status,report_bytes,
    output logic [GENERATION_W-1:0] report_generation,
    output logic [OFFSET_W-1:0] report_offset,

    output wire core_up,
    input wire core_close,
    output wire core_rx_valid,
    input wire core_rx_ready,
    output logic [63:0] core_rx_data,
    output logic [7:0] core_rx_keep,
    input wire core_tx_valid,
    output wire core_tx_ready,
    input wire [63:0] core_tx_data,
    input wire [7:0] core_tx_keep,
    input wire core_tx_last,

    output wire link_tx_valid,
    input wire link_tx_ready,
    output logic [GENERATION_W-1:0] link_tx_generation,
    output logic [OFFSET_W-1:0] link_tx_offset,
    output logic [63:0] link_tx_data,
    output logic [7:0] link_tx_keep,
    output logic link_tx_last,

    output logic [1:0] transport_state,
    output logic [GENERATION_W-1:0] generation,
    output logic [OFFSET_W-1:0] rx_next,tx_next
);
    localparam integer SUM_W=(OFFSET_W>4 ? OFFSET_W : 4)+1;
    localparam logic [1:0] DOWN=0, ACTIVE=1, FENCING=2, OPEN=0, CUT=1, FENCED=2;
    localparam logic [2:0] CTL_OK=0, CTL_BAD_OP=1, CTL_STALE=2, CTL_STATE=3,
                           CTL_WAIT_ADAPTER=4, CTL_EXHAUSTED=5;
    localparam logic [3:0] RX_ACCEPTED=0, RX_STALE=1, RX_INACTIVE=2, RX_OLD_PREFIX=3,
                           RX_BAD_KEEP=4, RX_GAP=5, RX_OVERLAP=6, RX_LIMIT=7,
                           RX_DUPLICATE=8, RX_CONFLICT=9;
    localparam logic [3:0] REASON_HOST=0, REASON_CORE=1, REASON_RX_KEEP=2,
                           REASON_RX_GAP=3, REASON_RX_OVERLAP=4, REASON_RX_LIMIT=5,
                           REASON_RX_CONFLICT=6, REASON_TX_KEEP=7, REASON_TX_LIMIT=8;
    logic pending_ctl,pending_report,rx_pending,tx_pending,close_sent;
    logic have_previous;
    logic [OFFSET_W-1:0] previous_offset;
    logic [63:0] previous_data;
    logic [7:0] previous_keep;

    function automatic logic [3:0] selected_count(input logic [7:0] keep);
        selected_count=0;
        for(integer i=0;i<8;i=i+1)
            selected_count=selected_count+4'(keep[i]);
    endfunction

    function automatic logic valid_keep(input logic [7:0] keep);
        valid_keep=keep!=0 && (keep & (keep+1'b1))==0;
    endfunction

    function automatic logic [63:0] canonical_data(input logic [63:0] data,input logic [7:0] keep);
        canonical_data='0;
        for(integer i=0;i<8;i=i+1)
            if(keep[i])
                canonical_data[8*i+:8]=data[8*i+:8];
    endfunction

    wire close_fire=close_valid && close_ready;
    wire tx_fire=link_tx_valid && link_tx_ready;
    wire old_tx_drained=!tx_pending || tx_fire;
    wire close_delivered=close_sent || close_fire;
    assign core_up=!rst && transport_state==ACTIVE;
    assign close_valid=!rst && transport_state==FENCING && !close_sent;
    assign close_generation=generation;
    assign ctl_valid=!rst && pending_ctl;
    assign c_ready=!rst && (!pending_ctl || ctl_ready);
    assign link_tx_valid=!rst && tx_pending;
    assign core_rx_valid=core_up && rx_pending;
    assign report_valid=!rst && pending_report;

    logic [2:0] command_status;
    always @* begin
        command_status=CTL_OK;
        if(c_op!=OPEN && c_op!=CUT && c_op!=FENCED)
            command_status=CTL_BAD_OP;
        else if(c_generation!=generation)
            command_status=CTL_STALE;
        else begin
            case(c_op)
                OPEN: if(transport_state!=DOWN)
                          command_status=CTL_STATE;
                      else if(&generation)
                          command_status=CTL_EXHAUSTED;
                CUT: if(transport_state!=ACTIVE)
                         command_status=CTL_STATE;
                FENCED: if(transport_state!=FENCING)
                            command_status=CTL_STATE;
                        else if(!close_delivered || !old_tx_drained)
                            command_status=CTL_WAIT_ADAPTER;
                default: command_status=CTL_BAD_OP;
            endcase
        end
    end

    wire take_control=c_valid && c_ready;
    wire open_socket=take_control && command_status==CTL_OK && c_op==OPEN;
    wire host_cut=take_control && command_status==CTL_OK && c_op==CUT;
    wire fence_done=take_control && command_status==CTL_OK && c_op==FENCED;
    wire core_cut=core_up && core_close && old_tx_drained;
    wire [GENERATION_W-1:0] next_generation=generation+1'b1;

    wire [3:0] tx_amount=selected_count(core_tx_keep);
    wire [SUM_W-1:0] tx_end=SUM_W'(tx_next)+SUM_W'(tx_amount);
    wire native_tx_offer=core_up && !core_close && !host_cut && core_tx_valid;
    wire tx_bad_keep=native_tx_offer && !valid_keep(core_tx_keep);
    wire tx_exceeds=native_tx_offer && |tx_end[SUM_W-1:OFFSET_W];
    wire tx_abort=tx_bad_keep || tx_exceeds;
    assign core_tx_ready=core_up && !core_close && !host_cut && !tx_abort && old_tx_drained;
    wire take_tx=core_tx_valid && core_tx_ready;

    wire [3:0] rx_amount=selected_count(link_rx_keep);
    wire [63:0] received_data=canonical_data(link_rx_data,link_rx_keep);
    wire [SUM_W-1:0] rx_end=SUM_W'(link_rx_offset)+SUM_W'(rx_amount);
    wire last_record=have_previous && link_rx_offset==previous_offset && link_rx_keep==previous_keep;
    logic [3:0] rx_status;
    logic [3:0] rx_reason;
    logic rx_fatal;
    always @* begin
        rx_status=RX_ACCEPTED;
        rx_reason=REASON_RX_KEEP;
        rx_fatal=0;
        if(link_rx_generation!=generation || link_rx_generation==0)
            rx_status=RX_STALE;
        else if(!core_up || host_cut || core_close || tx_abort)
            rx_status=RX_INACTIVE;
        else if(!valid_keep(link_rx_keep)) begin
            rx_status=RX_BAD_KEEP;
            rx_fatal=1;
        end else if(|rx_end[SUM_W-1:OFFSET_W]) begin
            rx_status=RX_LIMIT;
            rx_reason=REASON_RX_LIMIT;
            rx_fatal=1;
        end else if(link_rx_offset>rx_next) begin
            rx_status=RX_GAP;
            rx_reason=REASON_RX_GAP;
            rx_fatal=1;
        end else if(link_rx_offset<rx_next) begin
            if(rx_end[OFFSET_W-1:0]>rx_next) begin
                rx_status=RX_OVERLAP;
                rx_reason=REASON_RX_OVERLAP;
                rx_fatal=1;
            end else if(last_record) begin
                if(received_data==previous_data)
                    rx_status=RX_DUPLICATE;
                else begin
                    rx_status=RX_CONFLICT;
                    rx_reason=REASON_RX_CONFLICT;
                    rx_fatal=1;
                end
            end else begin
                rx_status=RX_OLD_PREFIX;
            end
        end
    end

    wire room_for_rx=!rx_pending || core_rx_ready;
    assign link_rx_ready=!rst && (!pending_report || report_ready) &&
                          (rx_status!=RX_ACCEPTED || room_for_rx);
    wire take_rx=link_rx_valid && link_rx_ready;
    wire buffer_rx=take_rx && rx_status==RX_ACCEPTED;
    wire cut_socket=host_cut || core_cut || tx_abort || (take_rx && rx_fatal);
    wire [3:0] cut_reason=host_cut ? REASON_HOST : core_cut ? REASON_CORE :
                          tx_bad_keep ? REASON_TX_KEEP : tx_exceeds ? REASON_TX_LIMIT : rx_reason;

    always_ff @(posedge clk) begin
        if(rst) begin
            transport_state<=DOWN;
            {generation,rx_next,tx_next}<='0;
            {pending_ctl,pending_report,rx_pending,tx_pending,close_sent,have_previous}<='0;
            {ctl_op,ctl_state,ctl_status,ctl_generation,close_reason}<='0;
            {report_status,report_bytes,report_generation,report_offset}<='0;
            {core_rx_data,core_rx_keep,previous_offset,previous_data,previous_keep}<='0;
            {link_tx_generation,link_tx_offset,link_tx_data,link_tx_keep,link_tx_last}<='0;
        end else begin
            if(ctl_ready) pending_ctl<=0;
            if(take_control) begin
                pending_ctl<=1;
                ctl_op<=c_op;
                ctl_status<=command_status;
                ctl_generation<=open_socket ? next_generation : generation;
                ctl_state<=open_socket ? ACTIVE : cut_socket ? FENCING : fence_done ? DOWN : transport_state;
            end
            if(report_ready) pending_report<=0;
            if(take_rx) begin
                pending_report<=1;
                {report_status,report_bytes,report_generation,report_offset}<=
                     {rx_status,rx_amount,link_rx_generation,link_rx_offset};
            end

            if(tx_fire) tx_pending<=0;
            if(take_tx) begin
                tx_pending<=1;
                tx_next<=tx_end[OFFSET_W-1:0];
                {link_tx_generation,link_tx_offset,link_tx_data,link_tx_keep,link_tx_last}<=
                    {generation,tx_next,core_tx_data,core_tx_keep,core_tx_last};
            end
            if(core_rx_ready) rx_pending<=0;
            if(buffer_rx) begin
                rx_pending<=1;
                rx_next<=rx_end[OFFSET_W-1:0];
                have_previous<=1;
                {previous_offset,previous_data,previous_keep}<={link_rx_offset,received_data,link_rx_keep};
                {core_rx_data,core_rx_keep}<={received_data,link_rx_keep};
            end

            if(close_fire) close_sent<=1;
            if(cut_socket) begin
                transport_state<=FENCING;
                close_sent<=0;
                close_reason<=cut_reason;
                rx_pending<=0;
            end else if(fence_done) begin
                transport_state<=DOWN;
                close_sent<=0;
            end else if(open_socket) begin
                transport_state<=ACTIVE;
                generation<=next_generation;
                {rx_next,tx_next,have_previous,close_reason}<='0;
            end
        end
    end
`ifdef FORMAL_TRANSPORT
    logic sampled=0;
    always_ff @(posedge clk) begin
        sampled<=1;
        if(!sampled)
            assume(rst);
        if(sampled && !rst && !$past(rst)) begin
            assert(transport_state<=FENCING);
            assert(!core_up || generation!=0);
            assert(!tx_pending || (link_tx_generation==generation && transport_state!=DOWN));
            assert(!rx_pending || core_up);
            if(!core_up)
                assert(!core_rx_valid && !core_tx_ready);
            if(buffer_rx)
                assert(core_up && link_rx_generation==generation && link_rx_offset==rx_next &&
                       !rx_fatal && valid_keep(link_rx_keep));
            if(fence_done)
                assert(close_delivered && old_tx_drained);
            if($past(open_socket))
                assert(core_up && generation==$past(generation)+1'b1 && rx_next==0 && tx_next==0 &&
                       !$past(tx_pending) && !$past(rx_pending));
            else begin
                assert($stable(generation));
                if($past(buffer_rx))
                    assert(rx_next==$past(rx_end[OFFSET_W-1:0]));
                else
                    assert($stable(rx_next));
            end
            if($past(cut_socket))
                assert(!core_up && transport_state==FENCING && !core_rx_valid);
            if($past(fence_done))
                assert(transport_state==DOWN && !link_tx_valid);
            if($past(core_up && core_close && tx_pending && !link_tx_ready && !host_cut))
                assert(core_up && !close_valid);
            if($past(ctl_valid && !ctl_ready))
                assert(ctl_valid && $stable({ctl_op,ctl_status,ctl_state,ctl_generation}));
            if($past(close_valid && !close_ready))
                assert(close_valid && $stable({close_generation,close_reason}));
            if($past(report_valid && !report_ready))
                assert(report_valid && $stable({report_status,report_bytes,report_generation,report_offset}));
            if($past(link_tx_valid && !link_tx_ready))
                assert(link_tx_valid && $stable({link_tx_generation,link_tx_offset,link_tx_data,link_tx_keep,link_tx_last}));
            if(core_up && $past(core_rx_valid && !core_rx_ready))
                assert(core_rx_valid && $stable({core_rx_data,core_rx_keep}));
            cover(!core_up && link_tx_valid && !link_tx_ready && close_valid);
            cover(take_rx && core_up && rx_status==RX_STALE && core_rx_valid && !core_rx_ready);
            cover(take_rx && rx_status==RX_DUPLICATE);
            cover(take_rx && rx_status==RX_CONFLICT);
            cover(transport_state==DOWN && (&generation));
        end
    end
`endif
endmodule

`default_nettype wire
