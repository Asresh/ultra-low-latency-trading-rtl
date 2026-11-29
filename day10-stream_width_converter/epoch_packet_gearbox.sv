`timescale 1ns/1ps
`default_nettype none

// Cross only ownership of complete, converted packets. The shared RAM bank
// stays immutable until the destination's accepted terminal word returns it.
module epoch_packet_gearbox #(
    parameter integer IN_BYTES=4,
    parameter integer OUT_BYTES=8,
    parameter integer MAX_FRAME=128,
    parameter integer SLOT_W=2,
    parameter integer EPOCH_W=16,
    localparam integer SLOTS=1 << SLOT_W,
    localparam integer BEATS=(MAX_FRAME+OUT_BYTES-1)/OUT_BYTES,
    localparam integer BEAT_W=$clog2(BEATS+1)
) (
    input wire source_clk,
    input wire dest_clk,
    input wire power_reset,
    input wire source_flush,
    input wire dest_flush,
    output wire source_up,
    output wire dest_up,
    output logic [EPOCH_W-1:0] source_epoch,
    output logic epoch_exhausted,
    output wire dest_epoch_valid,
    input wire dest_epoch_ready,
    output logic [EPOCH_W-1:0] dest_epoch,
    output wire [SLOTS-1:0] source_free_slots,
    output logic source_fault,
    output logic dest_fault,

    input wire s_valid,
    output wire s_ready,
    input wire [8*IN_BYTES-1:0] s_data,
    input wire [IN_BYTES-1:0] s_keep,
    input wire s_last,
    input wire [15:0] s_tag,
    output wire report_valid,
    input wire report_ready,
    output wire [15:0] report_tag, report_bytes,
    output wire [2:0] report_status,

    output wire m_valid,
    input wire m_ready,
    output wire [8*OUT_BYTES-1:0] m_data,
    output wire [OUT_BYTES-1:0] m_keep,
    output wire m_first,
    output wire m_last,
    output logic [15:0] m_tag,
    output wire [EPOCH_W-1:0] m_epoch
);
    localparam integer DESC_W=1+EPOCH_W+SLOT_W+BEAT_W+16;
    localparam integer CREDIT_W=1+EPOCH_W+SLOT_W;
    localparam integer INDEX_W=$clog2(SLOTS*BEATS);
    localparam integer WORD_W=9*OUT_BYTES;
    wire flush_any=power_reset || source_flush || dest_flush;
    wire source_reset,dest_reset,source_power_reset;
    latency_reset_sync source_release (.clk(source_clk),.power_reset(flush_any),.reset(source_reset));
    latency_reset_sync dest_release (.clk(dest_clk),.power_reset(flush_any),.reset(dest_reset));
    latency_reset_sync source_manager (.clk(source_clk),.power_reset(power_reset),.reset(source_power_reset));

    logic marker_sent, source_established;
    wire [EPOCH_W-1:0] next_epoch=source_epoch+1'b1;
    wire marker_valid=!source_reset && !marker_sent && !epoch_exhausted && !source_fault && !(&source_epoch);
    wire descriptor_ready;
    wire marker_sent_now=marker_valid && descriptor_ready;

    wire packed_valid,packed_ready,packed_last,native_ready,native_report;
    wire [8*OUT_BYTES-1:0] packed_data;
    wire [OUT_BYTES-1:0] packed_keep;
    wire [15:0] packed_tag;
    wire [31:0] unused_accepted,unused_rejected,unused_emitted,unused_bytes;
    assign source_up=!source_reset && source_established && !source_fault;
    assign s_ready=source_up && native_ready;
    assign report_valid=source_up && native_report;

    packet_gearbox #(.IN_BYTES(IN_BYTES),.OUT_BYTES(OUT_BYTES),.MAX_FRAME(MAX_FRAME)) converter (
        .clk(source_clk),.rst(source_reset),.s_valid(s_valid && source_up),.s_ready(native_ready),
        .s_data,.s_keep,.s_last,.s_tag,.m_valid(packed_valid),.m_ready(packed_ready),
        .m_data(packed_data),.m_keep(packed_keep),.m_last(packed_last),.m_tag(packed_tag),
        .report_valid(native_report),.report_ready(report_ready && source_up),
        .report_tag,.report_bytes,.report_status,.accepted_packets(unused_accepted),
        .rejected_packets(unused_rejected),.emitted_packets(unused_emitted),.emitted_bytes(unused_bytes)
    );

    wire can_store, filling, duplicate_credit;
    wire [SLOT_W-1:0] write_slot;
    logic [BEAT_W-1:0] write_beat;
    wire [BEAT_W-1:0] next_beat=filling ? write_beat+1'b1 : BEAT_W'(1);
    wire packed_fire=packed_valid && packed_ready;
    wire seal=packed_fire && packed_last;
    assign packed_ready=source_up && can_store && (!packed_last || descriptor_ready);

    wire descriptor_valid, descriptor_take;
    wire [DESC_W-1:0] offered_desc,received_desc;
    assign offered_desc=marker_valid ?
        {1'b1,next_epoch,{(SLOT_W+BEAT_W+16){1'b0}}} :
        {1'b0,source_epoch,write_slot,next_beat,packed_tag};
    latency_async_fifo #(.WIDTH(DESC_W),.ADDRESS_W(SLOT_W)) descriptors (
        .wclk(source_clk),.wreset(source_reset),.s_valid(marker_valid || seal),
        .s_ready(descriptor_ready),.s_data(offered_desc),.rclk(dest_clk),.rreset(dest_reset),
        .m_valid(descriptor_valid),.m_ready(descriptor_take),.m_data(received_desc)
    );

    wire credit_valid,credit_write_ready,credit_notice,credit_write_valid;
    wire [CREDIT_W-1:0] credit_input,credit_output;
    wire [EPOCH_W-1:0] returned_epoch;
    wire [SLOT_W-1:0] returned_slot;
    assign {credit_notice,returned_epoch,returned_slot}=credit_output;
    wire notice_matches=credit_notice && marker_sent && !source_established &&
                        returned_epoch==source_epoch && returned_slot==0;
    wire frame_credit=credit_valid && !credit_notice && source_up && returned_epoch==source_epoch;
    latency_async_fifo #(.WIDTH(CREDIT_W),.ADDRESS_W(SLOT_W)) credits (
        .wclk(dest_clk),.wreset(dest_reset),.s_valid(credit_write_valid),
        .s_ready(credit_write_ready),.s_data(credit_input),.rclk(source_clk),
        .rreset(source_reset),.m_valid(credit_valid),.m_ready(1'b1),.m_data(credit_output)
    );
    frame_credit_ledger #(.SLOT_W(SLOT_W)) ownership (
        .clk(source_clk),.reset(source_reset),.capture_fire(packed_fire),.capture_last(packed_last),
        .can_capture(can_store),.write_slot,.filling,.free_slots(source_free_slots),
        .return_valid(frame_credit),.return_slot(returned_slot),.bad_return(duplicate_credit)
    );

    always_ff @(posedge source_clk or posedge source_power_reset) begin
        if (source_power_reset) begin
            {source_epoch,epoch_exhausted,marker_sent,source_established,source_fault}<='0;
        end else if (source_reset) begin
            {marker_sent,source_established,source_fault}<='0;
        end else begin
            if (!marker_sent && (&source_epoch))
                epoch_exhausted<=1;
            if (marker_sent_now) begin
                source_epoch<=next_epoch;
                marker_sent<=1;
            end
            if (credit_valid) begin
                if (notice_matches)
                    source_established<=1;
                else if (!frame_credit || duplicate_credit)
                    source_fault<=1;
            end
        end
    end

    logic [WORD_W-1:0] memory [0:SLOTS*BEATS-1];
    logic [WORD_W-1:0] held_word;
    wire [INDEX_W-1:0] write_address=INDEX_W'(int'(write_slot)*BEATS+int'(write_beat));
    always_ff @(posedge source_clk)
        if (packed_fire)
            memory[write_address]<={packed_keep,packed_data};

    always_ff @(posedge source_clk or posedge source_reset) begin
        if (source_reset)
            write_beat<=0;
        else if (packed_fire)
            write_beat<=packed_last ? BEAT_W'(0) : next_beat;
    end

    typedef enum logic [2:0] {WAIT_MARKER,NOTICE,MARKER_ACK,WAIT_FRAME,STREAM,FRAME_ACK,FAILED} dest_state_t;
    dest_state_t dest_state;
    wire got_marker;
    wire [EPOCH_W-1:0] got_epoch;
    wire [SLOT_W-1:0] got_slot;
    wire [BEAT_W-1:0] got_beats;
    wire [15:0] got_tag;
    assign {got_marker,got_epoch,got_slot,got_beats,got_tag}=received_desc;
    logic [SLOT_W-1:0] read_slot;
    logic [BEAT_W-1:0] read_beat,read_count;
    wire marker_shape=got_marker && got_epoch!=0 && {got_slot,got_beats,got_tag}==0;
    wire count_fits;
    if (BEATS==(1 << BEAT_W)-1) begin : full_count_range
        assign count_fits=1;
    end else begin : bounded_count_range
        assign count_fits=got_beats<=BEAT_W'(BEATS);
    end
    wire frame_shape=!got_marker && got_epoch==dest_epoch && got_beats!=0 && count_fits;
    wire frame_start=descriptor_valid && descriptor_take && dest_state==WAIT_FRAME && frame_shape;
    wire reading_next=m_valid && m_ready && !m_last;
    assign credit_write_valid=!dest_reset && (dest_state==MARKER_ACK || dest_state==FRAME_ACK);
    assign credit_input=dest_state==MARKER_ACK ? {1'b1,dest_epoch,{SLOT_W{1'b0}}} :
                                                  {1'b0,dest_epoch,read_slot};
    assign descriptor_take=!dest_reset && (dest_state==WAIT_MARKER || dest_state==WAIT_FRAME);
    assign dest_epoch_valid=!dest_reset && dest_state==NOTICE;
    assign dest_up=!dest_reset &&
                   (dest_state==MARKER_ACK || dest_state==WAIT_FRAME ||
                    dest_state==STREAM || dest_state==FRAME_ACK);
    assign m_valid=dest_up && dest_state==STREAM;
    assign {m_keep,m_data}=m_valid ? held_word : WORD_W'(0);
    assign m_first=m_valid && read_beat==0;
    assign m_last=m_valid && read_beat+1'b1==read_count;
    assign m_epoch=dest_epoch;

    wire [INDEX_W-1:0] read_address=frame_start ? INDEX_W'(int'(got_slot)*BEATS) :
                                         INDEX_W'(int'(read_slot)*BEATS+int'(read_beat)+1);
    always_ff @(posedge dest_clk)
        if (frame_start || reading_next)
            held_word<=memory[read_address];

    always_ff @(posedge dest_clk or posedge dest_reset) begin
        if (dest_reset) begin
            dest_state<=WAIT_MARKER;
            {dest_epoch,dest_fault,read_slot,read_beat,read_count,m_tag}<='0;
        end else begin
            case (dest_state)
                WAIT_MARKER: if (descriptor_valid) begin
                    if (marker_shape) begin
                        dest_epoch<=got_epoch;
                        dest_state<=NOTICE;
                    end else begin
                        dest_fault<=1;
                        dest_state<=FAILED;
                    end
                end
                NOTICE: if (dest_epoch_ready)
                    dest_state<=MARKER_ACK;
                MARKER_ACK: if (credit_write_ready)
                    dest_state<=WAIT_FRAME;
                WAIT_FRAME: if (descriptor_valid) begin
                    if (frame_shape) begin
                        {read_slot,read_count,m_tag}<={got_slot,got_beats,got_tag};
                        read_beat<=0;
                        dest_state<=STREAM;
                    end else begin
                        dest_fault<=1;
                        dest_state<=FAILED;
                    end
                end
                STREAM: if (m_ready) begin
                    if (m_last)
                        dest_state<=FRAME_ACK;
                    else
                        read_beat<=read_beat+1'b1;
                end
                FRAME_ACK: if (credit_write_ready)
                    dest_state<=WAIT_FRAME;
                FAILED: ;
                default: dest_state<=FAILED;
            endcase
        end
    end

    initial begin
        if (IN_BYTES<1 || OUT_BYTES<1 || MAX_FRAME<1 || MAX_FRAME>65535 ||
            SLOT_W<1 || SLOT_W>6 || EPOCH_W<1 || EPOCH_W>32)
            $fatal(1,"unsupported packet epoch bridge geometry");
    end
endmodule

`default_nettype wire
