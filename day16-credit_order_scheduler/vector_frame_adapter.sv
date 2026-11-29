`timescale 1ns/1ps
`default_nettype none

// One physical route owns a bounded packet capture, an unbroken TX offer and
// the native lease returns for that capture. Venue results are out of band.
module vector_frame_adapter #(
    parameter integer SLOT_W=4,
    parameter integer RUN_W=12,
    parameter integer GEN_W=12,
    parameter integer EPOCH_W=8,
    parameter integer DESC_W=6,
    parameter integer BYTE_W=12,
    parameter integer POINTER_W=64,
    parameter integer BUS_BYTES=8,
    parameter integer MAX_BYTES=128,
    parameter integer IDLE_LIMIT=64,
    localparam integer KEEP_W=BUS_BYTES,
    localparam integer DATA_W=8*BUS_BYTES
) (
    input wire clk,rst,

    input wire s_valid,
    output wire s_ready,
    input wire [SLOT_W-1:0] s_slot,
    input wire [RUN_W-1:0] s_run,
    input wire [GEN_W-1:0] s_generation,
    input wire [EPOCH_W-1:0] s_epoch,
    input wire [DESC_W-1:0] s_descriptors,
    input wire [BYTE_W-1:0] s_bytes,
    input wire [15:0] s_tag,
    input wire [POINTER_W-1:0] s_pointer,

    output wire q_valid,
    input wire q_ready,
    output wire [SLOT_W-1:0] q_slot,
    output wire [RUN_W-1:0] q_run,
    output wire [GEN_W-1:0] q_generation,
    output wire [EPOCH_W-1:0] q_epoch,
    output wire [BYTE_W-1:0] q_bytes,
    output wire [POINTER_W-1:0] q_pointer,

    input wire b_valid,
    output wire b_ready,
    input wire [SLOT_W-1:0] b_slot,
    input wire [RUN_W-1:0] b_run,
    input wire [GEN_W-1:0] b_generation,
    input wire [EPOCH_W-1:0] b_epoch,
    input wire [DATA_W-1:0] b_data,
    input wire [KEEP_W-1:0] b_keep,
    input wire b_last,b_failed,

    output wire m_valid,
    input wire m_ready,
    output wire [DATA_W-1:0] m_data,
    output wire [KEEP_W-1:0] m_keep,
    output wire m_last,
    output wire [15:0] m_tag,

    output wire r_valid,
    input wire r_ready,
    output wire [SLOT_W-1:0] r_slot,
    output wire [RUN_W-1:0] r_run,
    output wire [GEN_W-1:0] r_generation,
    output wire [EPOCH_W-1:0] r_epoch,
    output wire [1:0] r_mask,
    output wire [DESC_W-1:0] r_descriptor_total,
    output wire [BYTE_W-1:0] r_byte_total,
    output wire [15:0] r_tag,
    input wire a_valid,
    output wire a_ready,
    input wire [SLOT_W-1:0] a_slot,
    input wire [RUN_W-1:0] a_run,
    input wire [GEN_W-1:0] a_generation,
    input wire [EPOCH_W-1:0] a_epoch,
    input wire [2:0] a_status,
    input wire [DESC_W-1:0] a_released_descriptors,
    input wire [BYTE_W-1:0] a_released_bytes,
    input wire [15:0] a_tag,
    input wire a_closed,

    output wire log_valid,
    input wire log_ready,
    output wire [15:0] log_tag,
    output wire [3:0] log_result,
    output wire [BYTE_W-1:0] log_captured,log_sent,
    output logic [31:0] unsolicited_beats,
    output logic fenced
);
    localparam integer WORDS=(MAX_BYTES+BUS_BYTES-1)/BUS_BYTES;
    localparam integer MEM_W=WORDS>1 ? $clog2(WORDS) : 1;
    localparam integer WAIT_W=$clog2(IDLE_LIMIT+1);
    localparam integer COUNT_W=BYTE_W+$clog2(BUS_BYTES+1);
    localparam logic [3:0] SENT=0, BAD_TOKEN=1, TOO_LARGE=2, BAD_KEEP=3,
                           BAD_LENGTH=4, FETCH_FAILED=5, FETCH_TIMEOUT=6, CREDIT_FAULT=7;
    typedef enum logic [2:0] {FREE,REQUEST,CAPTURE,TRANSMIT,FINISH,QUARANTINE} phase_t;
    phase_t phase;

    logic [SLOT_W-1:0] slot;
    logic [RUN_W-1:0] run;
    logic [GEN_W-1:0] generation;
    logic [EPOCH_W-1:0] epoch;
    logic [DESC_W-1:0] descriptors;
    logic [BYTE_W-1:0] bytes,captured,sent;
    logic [15:0] tag;
    logic [POINTER_W-1:0] pointer;
    logic [MEM_W-1:0] wr,rd,tail;
    logic [DATA_W-1:0] packet [0:WORDS-1];
    logic [KEEP_W-1:0] lane_mask [0:WORDS-1];
    logic [WAIT_W-1:0] idle_age;
    logic report_pending,token_valid;
    logic [3:0] result;

    logic descriptor_done,byte_done,return_visible,return_waiting;
    logic [1:0] return_mask;

    function automatic logic [COUNT_W-1:0] count_bytes(input logic [KEEP_W-1:0] mask);
        logic [COUNT_W-1:0] quantity;
        begin
            quantity=0;
            for (integer lane=0;lane<BUS_BYTES;lane=lane+1)
                quantity=quantity+COUNT_W'(mask[lane]);
            count_bytes=quantity;
        end
    endfunction

    function automatic logic [DATA_W-1:0] mask_data(
        input logic [DATA_W-1:0] data,input logic [KEEP_W-1:0] mask
    );
        logic [DATA_W-1:0] cleaned;
        begin
            for (integer lane=0;lane<BUS_BYTES;lane=lane+1)
                cleaned[lane*8+:8]=mask[lane] ? data[lane*8+:8] : 8'b0;
            mask_data=cleaned;
        end
    endfunction

    assign s_ready=!rst && phase==FREE && !report_pending;
    wire accept=s_valid && s_ready;
    wire sane=s_run!=0 && s_generation!=0 && s_epoch!=0 && s_descriptors!=0 && s_bytes!=0;
    assign q_valid=!rst && phase==REQUEST;
    assign {q_slot,q_run,q_generation,q_epoch,q_bytes,q_pointer}=
        {slot,run,generation,epoch,bytes,pointer};
    assign b_ready=!rst;

    wire start_capture=q_valid && q_ready;
    wire ingest=b_valid && b_ready;
    wire identity={b_slot,b_run,b_generation,b_epoch}=={slot,run,generation,epoch};
    wire capture_edge=phase==CAPTURE || start_capture;
    wire owned_beat=capture_edge && ingest && identity;
    wire [COUNT_W-1:0] candidate_count=COUNT_W'(captured)+count_bytes(b_keep);
    wire keep_shape=b_keep!=0 && (b_keep & (b_keep+KEEP_W'(1)))==0 &&
                    (b_last || (&b_keep));
    wire length_shape=candidate_count<=COUNT_W'(bytes) &&
                      b_last==(candidate_count==COUNT_W'(bytes));
    wire good_beat=owned_beat && !b_failed && keep_shape && length_shape;

    assign m_valid=!rst && phase==TRANSMIT;
    assign m_data=packet[rd];
    assign m_keep=lane_mask[rd];
    assign m_last=rd==tail;
    assign m_tag=tag;
    wire transfer=m_valid && m_ready;

    wire release_descriptor=phase==TRANSMIT || phase==FINISH;
    wire release_bytes=phase==FINISH;
    wire plan_return=token_valid && !fenced && !return_visible && !return_waiting &&
                     ((release_descriptor && !descriptor_done) || (release_bytes && !byte_done));
    assign r_valid=!rst && return_visible;
    assign {r_slot,r_run,r_generation,r_epoch,r_tag}={slot,run,generation,epoch,tag};
    assign r_mask=return_mask;
    assign r_descriptor_total=return_mask[0] ? descriptors : '0;
    assign r_byte_total=return_mask[1] ? bytes : '0;
    assign a_ready=!rst && return_waiting;
    wire reply=a_valid && a_ready;
    wire coherent={a_slot,a_run,a_generation,a_epoch,a_tag}=={slot,run,generation,epoch,tag} &&
                  a_status==0 && a_released_descriptors==r_descriptor_total &&
                  a_released_bytes==r_byte_total && a_closed==return_mask[1];

    assign log_valid=!rst && report_pending;
    assign {log_tag,log_result,log_captured,log_sent}={tag,result,captured,sent};

    always_ff @(posedge clk) begin
        if (rst) begin
            phase<=FREE;
            {slot,run,generation,epoch,descriptors,bytes,tag,pointer,captured,sent} <= '0;
            {report_pending,token_valid,descriptor_done,byte_done,return_visible,return_waiting,
             return_mask,idle_age,wr,rd,tail,result,unsolicited_beats,fenced} <= '0;
        end else begin
            if (log_ready) report_pending<=0;
            if (ingest && !owned_beat && !(&unsolicited_beats))
                unsolicited_beats<=unsolicited_beats+1'b1;
            if (accept) begin
                {slot,run,generation,epoch,descriptors,bytes,tag,pointer} <=
                    {s_slot,s_run,s_generation,s_epoch,s_descriptors,s_bytes,s_tag,s_pointer};
                {descriptor_done,byte_done,captured,sent,wr,rd,tail,idle_age} <= '0;
                token_valid<=sane;
                if (!sane) begin
                    result<=BAD_TOKEN;
                    report_pending<=1;
                end else if (COUNT_W'(s_bytes)>COUNT_W'(MAX_BYTES)) begin
                    result<=TOO_LARGE;
                    phase<=FINISH;
                end else begin
                    result<=SENT;
                    phase<=REQUEST;
                end
            end
            if (start_capture)
                phase<=CAPTURE;
            if (owned_beat) begin
                idle_age<='0;
                if (good_beat) begin
                    packet[wr]<=mask_data(b_data,b_keep);
                    lane_mask[wr]<=b_keep;
                    captured<=BYTE_W'(candidate_count);
                    if (b_last) begin
                        tail<=wr;
                        phase<=TRANSMIT;
                    end else
                        wr<=wr+1'b1;
                end else begin
                    result<=b_failed ? FETCH_FAILED : !keep_shape ? BAD_KEEP : BAD_LENGTH;
                    phase<=FINISH;
                end
            end else if (phase==CAPTURE) begin
                if (idle_age==WAIT_W'(IDLE_LIMIT-1)) begin
                    result<=FETCH_TIMEOUT;
                    phase<=FINISH;
                end else
                    idle_age<=idle_age+1'b1;
            end
            if (transfer) begin
                sent<=sent+BYTE_W'(count_bytes(m_keep));
                if (m_last)
                    phase<=FINISH;
                else
                    rd<=rd+1'b1;
            end
            if (plan_return) begin
                return_visible<=1;
                return_mask<={release_bytes && !byte_done,release_descriptor && !descriptor_done};
            end
            if (r_valid && r_ready)
                {return_visible,return_waiting}<={1'b0,1'b1};
            if (reply) begin
                return_waiting<=0;
                if (coherent) begin
                    descriptor_done<=descriptor_done || return_mask[0];
                    byte_done<=byte_done || return_mask[1];
                end else begin
                    // An already-held wire packet still finishes. No new
                    // credit request or packet follows incoherent evidence.
                    fenced<=1;
                    result<=CREDIT_FAULT;
                end
            end
            if (phase==FINISH && ((descriptor_done && byte_done) || fenced)) begin
                token_valid<=0;
                report_pending<=1;
                if (fenced) phase<=QUARANTINE;
                else phase<=FREE;
            end
        end
    end

`ifdef FORMAL_VECTOR_FRAME
    logic started=0;
    always_ff @(posedge clk) begin
        started<=1;
        if (!started) assume(rst);
        if (started && !rst && !$past(rst)) begin
            if ($past(q_valid && !q_ready))
                assert(q_valid && $stable({q_slot,q_run,q_generation,q_epoch,q_bytes,q_pointer}));
            if ($past(m_valid && !m_ready))
                assert(m_valid && $stable({m_data,m_keep,m_last,m_tag}));
            if ($past(r_valid && !r_ready))
                assert(r_valid && $stable({r_slot,r_run,r_generation,r_epoch,r_mask,r_descriptor_total,r_byte_total,r_tag}));
            if ($past(log_valid && !log_ready))
                assert(log_valid && $stable({log_tag,log_result,log_captured,log_sent}));
            if (m_valid)
                assert(token_valid && captured==bytes && sent<bytes);
            if (r_valid && r_mask[1])
                assert(phase==FINISH && (sent==bytes || result!=SENT));
            if (fenced)
                assert(!s_ready && !r_valid);
            assert(!(return_visible && return_waiting));
            cover(log_valid && log_result==SENT);
            cover(log_valid && log_result==BAD_LENGTH);
            cover(log_valid && fenced);
        end
    end
`endif
endmodule

`default_nettype wire
