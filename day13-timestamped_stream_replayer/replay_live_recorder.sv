`timescale 1ns/1ps
`default_nettype none

// Observe already-transferred beats without flow control. Commit only whole
// selected packets, and expose a sealed bank as verbatim 16-byte TRP1 words.
module replay_live_recorder #(
    parameter integer DEPTH=16,
    parameter integer GEN_W=12,
    parameter integer LOSS_W=24,
    localparam integer COUNT_W=$clog2(DEPTH+1)
) (
    input wire clk,rst,

    input wire ctrl_valid,
    output wire ctrl_ready,
    input wire [2:0] ctrl_op,
    input wire ctrl_bank,
    input wire [GEN_W-1:0] ctrl_generation,
    input wire [15:0] ctrl_tag,ctrl_filter,ctrl_mask,
    input wire [63:0] ctrl_origin,

    output wire response_valid,
    input wire response_ready,
    output logic [15:0] response_tag,
    output logic response_bank,
    output logic [2:0] response_status,
    output logic [1:0] response_state,
    output logic [GEN_W-1:0] response_generation,
    output logic [COUNT_W-1:0] response_records,
    output logic [LOSS_W-1:0] response_dropped,response_filtered,response_unframed,
    output logic [31:0] response_crc,

    input wire sample_valid,
    input wire [63:0] sample_tick,
    input wire [63:0] sample_data,
    input wire [15:0] sample_tag,
    input wire [7:0] sample_keep,
    input wire sample_first,sample_last,

    output wire image_valid,
    input wire image_ready,
    output wire image_bank,
    output wire [GEN_W-1:0] image_generation,
    output wire [127:0] image_data,
    output wire image_first,image_last
);
    localparam integer PTR_W=DEPTH>1 ? $clog2(DEPTH) : 1;
    localparam logic [2:0] ARM=0,SEAL=1,EXPORT=2,RELEASE=3,ABORT=4,INSPECT=5;
    localparam logic [1:0] FREE=0,CAPTURING=1,SEALED=2,EXPORTING=3;
    localparam logic [2:0] OK=0,BAD_FIELDS=1,STALE=2,BUSY=3,INACTIVE=4,EXHAUSTED=5;
    typedef enum logic [1:0] {WAIT_FIRST,COLLECT,FILTERED,DISCARD} packet_t;

    logic [1:0] bank_state [0:1];
    logic [GEN_W-1:0] generation [0:1];
    logic [COUNT_W-1:0] stored [0:1];
    logic [31:0] stored_crc [0:1];
    logic [LOSS_W-1:0] dropped [0:1],filtered [0:1],unframed [0:1];
    logic capture_active,capture_bank,export_active,export_bank,reply_pending;
    logic [COUNT_W-1:0] export_index;

    logic [63:0] origin;
    logic [15:0] mask,filter,packet_tag;
    logic [COUNT_W-1:0] candidate_count;
    logic [31:0] candidate_crc,confirmed_tick,candidate_tick;
    packet_t packet_state;

    function automatic logic [31:0] fold_crc(
        input logic [31:0] crc,
        input logic [127:0] value
    );
        logic [31:0] next_crc;
        begin
            next_crc=crc;
            for (integer bit_number=0;bit_number<128;bit_number=bit_number+1)
                next_crc=(next_crc>>1) ^ ((next_crc[0]^value[bit_number]) ? 32'hedb88320 : 0);
            fold_crc=next_crc;
        end
    endfunction

    function automatic logic [LOSS_W-1:0] increment_loss(
        input logic [LOSS_W-1:0] value,input logic [1:0] increment
    );
        logic [LOSS_W+1:0] next_value;
        begin
            next_value=(LOSS_W+2)'(value)+(LOSS_W+2)'(increment);
            increment_loss=(|next_value[LOSS_W+1:LOSS_W]) ? '1 : LOSS_W'(next_value);
        end
    endfunction

    function automatic logic [63:0] clean_word(
        input logic [63:0] value,input logic [7:0] keep
    );
        logic [63:0] cleaned;
        begin
            for (integer lane=0;lane<8;lane=lane+1)
                cleaned[lane*8+:8]=keep[lane] ? value[lane*8+:8] : 8'b0;
            clean_word=cleaned;
        end
    endfunction

    wire [1:0] old_state=bank_state[ctrl_bank];
    wire owner=ctrl_generation==generation[ctrl_bank];
    wire cfg_empty={ctrl_origin,ctrl_filter,ctrl_mask}==0;
    logic [2:0] status;
    always_comb begin
        status=OK;
        if (ctrl_op>INSPECT || (ctrl_op==ARM ? (ctrl_filter & ~ctrl_mask)!=0 : !cfg_empty))
            status=BAD_FIELDS;
        else if (!owner)
            status=STALE;
        else begin
            case (ctrl_op)
                ARM: if (capture_active || old_state!=FREE)
                         status=BUSY;
                     else if (&generation[ctrl_bank])
                         status=EXHAUSTED;
                SEAL,ABORT: if (old_state!=CAPTURING) status=INACTIVE;
                EXPORT: if (export_active) status=BUSY;
                        else if (old_state!=SEALED) status=INACTIVE;
                RELEASE: if (old_state==EXPORTING) status=BUSY;
                         else if (old_state!=SEALED) status=INACTIVE;
                default: ;
            endcase
        end
    end

    assign ctrl_ready=!rst && (!reply_pending || response_ready);
    assign response_valid=!rst && reply_pending;
    wire control=ctrl_valid && ctrl_ready;
    wire arm=control && status==OK && ctrl_op==ARM;
    wire seal=control && status==OK && ctrl_op==SEAL;
    wire release_bank=control && status==OK && ctrl_op==RELEASE;
    wire abort_recording=control && status==OK && ctrl_op==ABORT;
    wire begin_export=control && status==OK && ctrl_op==EXPORT;

    wire observe=sample_valid && capture_active && !seal && !abort_recording;
    wire starts=observe && sample_first;
    wire match_filter=(sample_tag & mask)==filter;
    wire try_record=observe && (sample_first ? match_filter : packet_state==COLLECT);
    wire [COUNT_W-1:0] prior_count=sample_first ? stored[capture_bank] : candidate_count;
    wire [31:0] prior_crc=sample_first ? stored_crc[capture_bank] : candidate_crc;
    wire [31:0] prior_due=sample_first ? confirmed_tick : candidate_tick;
    wire [63:0] relative=sample_tick-origin;
    wire due_ok=sample_tick>=origin && relative[63:32]==0 &&
                (prior_count==0 || relative[31:0]>=prior_due);
    wire valid_keep=sample_keep!=0 && (sample_keep & (sample_keep+8'd1))==0 &&
                    (sample_last || (&sample_keep));
    wire valid_tag=sample_first || sample_tag==packet_tag;
    wire write_event=try_record && prior_count<COUNT_W'(DEPTH) && valid_keep && due_ok && valid_tag;
    wire commit_packet=write_event && sample_last;
    wire abandoned=starts && packet_state==COLLECT;
    wire rejected=try_record && !write_event;
    wire [1:0] loss=(2'(abandoned)+2'(rejected));
    wire closing_loss=(seal || abort_recording) && packet_state==COLLECT;
    wire [127:0] record_word={7'b0,sample_last,sample_keep,sample_tag,
                               clean_word(sample_data,sample_keep),relative[31:0]};
    wire [31:0] new_crc=fold_crc(prior_crc,record_word);

    assign image_valid=!rst && export_active;
    assign image_bank=export_bank;
    assign image_generation=generation[export_bank];
    assign image_first=export_index==0;
    assign image_last=export_index==stored[export_bank];
    wire [127:0] header_word={~stored_crc[export_bank],32'(stored[export_bank]),
                               16'd16,16'd1,32'h31505254};
    wire [PTR_W-1:0] read_address=PTR_W'(export_index)-PTR_W'(1);
    wire [127:0] image_words [0:1];
    assign image_data=image_first ? header_word : image_words[export_bank];

    for (genvar bank=0;bank<2;bank=bank+1) begin : g_memory
        replay_event_store #(.DEPTH(DEPTH),.INDEX_W(PTR_W),.WORD_W(128)) tape (
            .clk,.write_enable(!rst && write_event && capture_bank==1'(bank)),
            .write_index(PTR_W'(prior_count)),.write_word(record_word),
            .read_index(read_address),.read_word(image_words[bank])
        );
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            {capture_active,capture_bank,export_active,export_bank,export_index,reply_pending} <= '0;
            {origin,mask,filter,packet_tag,candidate_count,candidate_tick,confirmed_tick} <= '0;
            candidate_crc <= '1;
            packet_state <= WAIT_FIRST;
            {response_tag,response_bank,response_status,response_state,response_generation,
             response_records,response_dropped,response_filtered,response_unframed,response_crc} <= '0;
            for (integer bank=0;bank<2;bank=bank+1) begin
                {bank_state[bank],generation[bank],stored[bank],dropped[bank],
                 filtered[bank],unframed[bank]} <= '0;
                stored_crc[bank] <= '1;
            end
        end else begin
            if (response_ready) reply_pending<=0;
            if (control) begin
                {reply_pending,response_tag,response_bank,response_status} <= {1'b1,ctrl_tag,ctrl_bank,status};
                response_generation <= generation[ctrl_bank]+GEN_W'(arm);
                response_state <= arm ? CAPTURING : seal ? SEALED : begin_export ? EXPORTING :
                                   release_bank || abort_recording ? FREE : old_state;
                response_records <= arm ? '0 : stored[ctrl_bank];
                response_dropped <= arm ? '0 : increment_loss(dropped[ctrl_bank],{1'b0,closing_loss});
                response_filtered <= arm ? '0 : filtered[ctrl_bank];
                response_unframed <= arm ? '0 : unframed[ctrl_bank];
                response_crc <= arm ? 32'd0 : ~stored_crc[ctrl_bank];
            end
            if (arm) begin
                {capture_active,capture_bank,origin,mask,filter} <=
                    {1'b1,ctrl_bank,ctrl_origin,ctrl_mask,ctrl_filter};
                bank_state[ctrl_bank]<=CAPTURING;
                generation[ctrl_bank]<=generation[ctrl_bank]+1'b1;
                {stored[ctrl_bank],dropped[ctrl_bank],filtered[ctrl_bank],unframed[ctrl_bank]}<='0;
                stored_crc[ctrl_bank]<='1;
                {confirmed_tick,candidate_count,candidate_tick}<='0;
                candidate_crc<='1;
                packet_state<=WAIT_FIRST;
            end
            if (observe) begin
                if (loss!=0)
                    dropped[capture_bank]<=increment_loss(dropped[capture_bank],loss);
                if (sample_first) begin
                    packet_tag<=sample_tag;
                    if (!match_filter)
                        filtered[capture_bank]<=increment_loss(filtered[capture_bank],2'd1);
                    if (sample_last)
                        packet_state<=WAIT_FIRST;
                    else if (!match_filter)
                        packet_state<=FILTERED;
                    else if (!write_event)
                        packet_state<=DISCARD;
                    else
                        packet_state<=COLLECT;
                end else begin
                    if (packet_state==WAIT_FIRST)
                        unframed[capture_bank]<=increment_loss(unframed[capture_bank],2'd1);
                    if (sample_last)
                        packet_state<=WAIT_FIRST;
                    else if (rejected)
                        packet_state<=DISCARD;
                end
                if (write_event) begin
                    {candidate_count,candidate_crc,candidate_tick} <=
                        {prior_count+COUNT_W'(1),new_crc,relative[31:0]};
                    if (commit_packet) begin
                        {stored[capture_bank],stored_crc[capture_bank],confirmed_tick} <=
                            {prior_count+COUNT_W'(1),new_crc,relative[31:0]};
                    end
                end
            end
            if (seal || abort_recording) begin
                capture_active<=0;
                bank_state[ctrl_bank]<=seal ? SEALED : FREE;
                if (closing_loss)
                    dropped[ctrl_bank]<=increment_loss(dropped[ctrl_bank],2'd1);
                packet_state<=WAIT_FIRST;
            end
            if (release_bank)
                bank_state[ctrl_bank]<=FREE;
            if (begin_export) begin
                {export_active,export_bank,export_index}<={1'b1,ctrl_bank,{COUNT_W{1'b0}}};
                bank_state[ctrl_bank]<=EXPORTING;
            end
            if (image_valid && image_ready) begin
                if (image_last) begin
                    export_active<=0;
                    bank_state[export_bank]<=SEALED;
                end else
                    export_index<=export_index+1'b1;
            end
        end
    end

`ifdef FORMAL_LIVE_RECORDER
    logic started=0;
    always_ff @(posedge clk) begin
        started<=1;
        if (!started) assume(rst);
        if (started && !rst && !$past(rst)) begin
            if ($past(response_valid && !response_ready))
                assert(response_valid && $stable({response_tag,response_bank,response_status,response_state,
                    response_generation,response_records,response_dropped,response_filtered,response_unframed,response_crc}));
            if ($past(image_valid && !image_ready))
                assert(image_valid && $stable({image_bank,image_generation,image_data,image_first,image_last}));
            if (capture_active)
                assert(bank_state[capture_bank]==CAPTURING);
            if (image_valid) begin
                assert(bank_state[export_bank]==EXPORTING && export_index<=stored[export_bank]);
                assert(!capture_active || capture_bank!=export_bank);
            end
            if (write_event)
                assert(prior_count<COUNT_W'(DEPTH));
            for (integer bank=0;bank<2;bank=bank+1)
                if (!$past((commit_packet && capture_bank==1'(bank)) || (arm && ctrl_bank==1'(bank))))
                    assert($stable({stored[bank],stored_crc[bank]}));
            cover(image_valid && image_last && !image_first);
            cover(image_valid && !image_ready && capture_active && commit_packet);
            cover(abandoned && rejected);
        end
    end
`endif
endmodule

`default_nettype wire
