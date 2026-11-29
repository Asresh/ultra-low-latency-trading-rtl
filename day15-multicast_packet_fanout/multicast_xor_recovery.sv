`timescale 1ns/1ps
`default_nettype none

// A synthetic local XOR parity cohort. No repaired byte becomes visible
// until the reconstructed data CRC and every padded byte have passed.
module multicast_xor_recovery #(
    parameter integer MEMBERS=4,
    parameter integer BUS_BYTES=8,
    parameter integer MAX_BYTES=64,
    parameter integer SEQ_W=32,
    parameter integer GEN_W=12,
    localparam integer DATA_W=BUS_BYTES*8,
    localparam integer LEN_W=$clog2(MAX_BYTES+1),
    localparam integer INDEX_W=$clog2(MEMBERS+2)
) (
    input wire clk,rst,
    input wire cfg_valid,
    output wire cfg_ready,
    input wire [GEN_W-1:0] cfg_generation,
    input wire [SEQ_W-1:0] cfg_first_sequence,
    input wire [MEMBERS*LEN_W-1:0] cfg_lengths,
    input wire [(MEMBERS+1)*32-1:0] cfg_checksums,
    output wire cfg_m_valid,
    input wire cfg_m_ready,
    output logic [2:0] cfg_m_status,
    output logic [GEN_W-1:0] active_generation,

    input wire frame_valid,
    output wire frame_ready,
    input wire [GEN_W-1:0] frame_generation,
    input wire [INDEX_W-1:0] frame_index,
    input wire [SEQ_W-1:0] frame_sequence,
    input wire [15:0] frame_tag,
    input wire body_valid,
    output wire body_ready,
    input wire [DATA_W-1:0] body_data,
    input wire [BUS_BYTES-1:0] body_keep,
    input wire body_last,body_abort,

    output wire frame_m_valid,
    input wire frame_m_ready,
    output logic [15:0] frame_m_tag,
    output logic [INDEX_W-1:0] frame_m_index,
    output logic [3:0] frame_m_status,
    output logic [MEMBERS:0] frame_m_present,

    input wire recover_valid,
    output wire recover_ready,
    input wire [GEN_W-1:0] recover_generation,
    input wire [15:0] recover_tag,
    output wire recover_m_valid,
    input wire recover_m_ready,
    output logic [15:0] recover_m_tag,
    output logic [3:0] recover_m_status,
    output logic [INDEX_W-1:0] recover_m_index,
    output logic [MEMBERS:0] recover_m_present,
    output wire [MEMBERS:0] present,

    output wire m_valid,
    input wire m_ready,
    output wire [DATA_W-1:0] m_data,
    output wire [BUS_BYTES-1:0] m_keep,
    output wire m_first,m_last,
    output wire [SEQ_W-1:0] m_sequence,
    output wire [GEN_W-1:0] m_generation
);
    localparam integer WORDS=(MAX_BYTES+BUS_BYTES-1)/BUS_BYTES;
    localparam integer PTR_W=WORDS>1 ? $clog2(WORDS) : 1;
    localparam integer SIZE_W=LEN_W+$clog2(BUS_BYTES+1);
    localparam logic [INDEX_W-1:0] NONE=INDEX_W'(MEMBERS+1);
    localparam logic [2:0] CFG_OK=0,CFG_STALE=1,CFG_BAD=2,CFG_EXHAUSTED=3;
    localparam logic [3:0] OK=0,STALE=1,BAD_HEADER=2,DUPLICATE=3,BAD_SHAPE=4,
                           CRC=5,ABORT=6,NO_LOSS=7,TOO_MANY_MISSING=8,NO_PARITY=9,
                           MISMATCH=10;
    typedef enum logic [1:0] {READY,CAPTURE,RECONSTRUCT,EMIT} phase_t;
    phase_t phase;

    logic armed,cfg_pending,frame_pending,recovery_pending;
    logic [SEQ_W-1:0] first_sequence;
    logic [MEMBERS:0] received;
    logic [LEN_W-1:0] lengths [0:MEMBERS];
    logic [31:0] checksums [0:MEMBERS];
    logic [DATA_W-1:0] frames [0:MEMBERS][0:WORDS-1];

    logic [INDEX_W-1:0] capture_index,missing_index;
    logic [15:0] capture_tag,repair_tag;
    logic [LEN_W-1:0] bytes_received;
    logic [PTR_W-1:0] word_address;
    logic [31:0] running_crc;
    logic bad_padding;

    function automatic logic [31:0] update_crc(
        input logic [31:0] prior,
        input logic [DATA_W-1:0] word,
        input logic [BUS_BYTES-1:0] keep
    );
        logic [31:0] result;
        begin
            result=prior;
            for (integer lane=0;lane<BUS_BYTES;lane=lane+1)
                if (keep[lane])
                    for (integer bit_offset=0;bit_offset<8;bit_offset=bit_offset+1)
                        result=(result>>1) ^
                               ((result[0]^word[lane*8+bit_offset]) ? 32'hedb88320 : 32'h0);
            update_crc=result;
        end
    endfunction

    function automatic logic [DATA_W-1:0] masked(
        input logic [DATA_W-1:0] data,input logic [BUS_BYTES-1:0] keep
    );
        logic [DATA_W-1:0] result;
        begin
            for (integer lane=0;lane<BUS_BYTES;lane=lane+1)
                result[lane*8+:8]=keep[lane] ? data[lane*8+:8] : 8'b0;
            masked=result;
        end
    endfunction

    function automatic logic [SIZE_W-1:0] count_lanes(input logic [BUS_BYTES-1:0] keep);
        logic [SIZE_W-1:0] result;
        begin
            result=0;
            for (integer lane=0;lane<BUS_BYTES;lane=lane+1)
                result=result+SIZE_W'(keep[lane]);
            count_lanes=result;
        end
    endfunction

    logic [LEN_W-1:0] parity_length;
    logic valid_lengths;
    logic [LEN_W-1:0] candidate_length;
    always_comb begin
        parity_length=0;
        valid_lengths=1;
        candidate_length=0;
        for (integer member=0;member<MEMBERS;member=member+1) begin
            candidate_length=cfg_lengths[member*LEN_W+:LEN_W];
            if (candidate_length==0 || int'(candidate_length)>MAX_BYTES) valid_lengths=0;
            if (candidate_length>parity_length) parity_length=candidate_length;
        end
    end

    wire [SEQ_W:0] sequence_limit={1'b0,cfg_first_sequence}+(SEQ_W+1)'(MEMBERS-1);
    wire [2:0] config_status=cfg_generation!=active_generation ? CFG_STALE :
                              !valid_lengths || sequence_limit[SEQ_W] ? CFG_BAD :
                              (&active_generation) ? CFG_EXHAUSTED : CFG_OK;
    assign cfg_ready=!rst && phase==READY && (!cfg_pending || cfg_m_ready);
    assign cfg_m_valid=!rst && cfg_pending;
    wire config_edge=cfg_valid && cfg_ready;

    logic [INDEX_W-1:0] absent_total,absent_index;
    always_comb begin
        absent_total=0;
        absent_index=0;
        for (integer member=0;member<MEMBERS;member=member+1)
            if (!received[member]) begin
                absent_total=absent_total+1'b1;
                absent_index=INDEX_W'(member);
            end
    end
    wire [3:0] recovery_status=!armed || recover_generation!=active_generation ? STALE :
        absent_total==0 ? NO_LOSS : absent_total!=1 ? TOO_MANY_MISSING : !received[MEMBERS] ? NO_PARITY : OK;
    assign recover_ready=!rst && phase==READY && !config_edge && (!recovery_pending || recover_m_ready);
    assign recover_m_valid=!rst && recovery_pending;
    wire recovery_edge=recover_valid && recover_ready;

    wire member_ok=int'(frame_index)<=MEMBERS;
    wire [INDEX_W-1:0] input_index=member_ok ? frame_index : '0;
    wire [SEQ_W-1:0] wanted_sequence=first_sequence+
                              (input_index==INDEX_W'(MEMBERS) ? SEQ_W'(0) : SEQ_W'(input_index));
    wire [3:0] header_status=!armed || frame_generation!=active_generation ? STALE :
        !member_ok || frame_sequence!=wanted_sequence ? BAD_HEADER :
        received[input_index] ? DUPLICATE : OK;
    assign frame_ready=!rst && phase==READY && !config_edge && !recovery_edge &&
                       (!frame_pending || frame_m_ready);
    assign frame_m_valid=!rst && frame_pending;
    wire frame_edge=frame_valid && frame_ready;
    assign body_ready=!rst && phase==CAPTURE && !body_abort;
    wire body_edge=body_valid && body_ready;
    wire [SIZE_W-1:0] counted=SIZE_W'(bytes_received)+count_lanes(body_keep);
    wire body_shape=body_keep!=0 && (body_keep & (body_keep+BUS_BYTES'(1)))==0 &&
                    (body_last || (&body_keep)) && counted<=SIZE_W'(lengths[capture_index]) &&
                    body_last==(counted==SIZE_W'(lengths[capture_index]));
    wire [31:0] body_crc=update_crc(running_crc,body_data,body_keep);
    wire [MEMBERS:0] capture_bit=(MEMBERS+1)'(1)<<capture_index;

    wire [SIZE_W-1:0] scan_start=SIZE_W'(word_address)*SIZE_W'(BUS_BYTES);
    wire [SIZE_W-1:0] scan_next=scan_start+SIZE_W'(BUS_BYTES);
    wire end_scan=scan_next>=SIZE_W'(lengths[MEMBERS]);
    logic [DATA_W-1:0] restored_word;
    logic [BUS_BYTES-1:0] recovered_keep;
    always_comb begin
        restored_word=0;
        for (integer member=0;member<=MEMBERS;member=member+1)
            if (received[member] && scan_start<SIZE_W'(lengths[member]))
                restored_word=restored_word^frames[member][word_address];
        for (integer lane=0;lane<BUS_BYTES;lane=lane+1)
            recovered_keep[lane]=scan_start+SIZE_W'(lane)<SIZE_W'(lengths[missing_index]);
    end
    wire [DATA_W-1:0] cleaned=masked(restored_word,recovered_keep);
    wire [31:0] restored_crc=update_crc(running_crc,restored_word,recovered_keep);
    wire contradicts=bad_padding || restored_word!=cleaned ||
                     (~restored_crc)!=checksums[missing_index];
    wire [MEMBERS:0] restored_bit=(MEMBERS+1)'(1)<<missing_index;
    assign m_valid=!rst && phase==EMIT;
    assign m_data=frames[missing_index][word_address];
    assign m_keep=recovered_keep;
    assign m_first=word_address==0;
    assign m_last=scan_next>=SIZE_W'(lengths[missing_index]);
    assign m_sequence=first_sequence+SEQ_W'(missing_index);
    assign m_generation=active_generation;
    assign present=received;

    always_ff @(posedge clk) begin
        if (rst) begin
            phase<=READY;
            {armed,active_generation,cfg_pending,frame_pending,recovery_pending,
             first_sequence,received,capture_index,missing_index,capture_tag,repair_tag,
             bytes_received,word_address,bad_padding,cfg_m_status,frame_m_tag,frame_m_index,
             frame_m_status,frame_m_present,recover_m_tag,recover_m_status,recover_m_index,
             recover_m_present}<='0;
            running_crc<='1;
            for (integer member=0;member<=MEMBERS;member=member+1)
                {lengths[member],checksums[member]}<='0;
        end else begin
            if (cfg_m_ready) cfg_pending<=0;
            if (frame_m_ready) frame_pending<=0;
            if (recover_m_ready) recovery_pending<=0;
            if (config_edge) begin
                {cfg_pending,cfg_m_status}<={1'b1,config_status};
                if (config_status==CFG_OK) begin
                    {armed,first_sequence,received}<={1'b1,cfg_first_sequence,{(MEMBERS+1){1'b0}}};
                    active_generation<=active_generation+1'b1;
                    for (integer member=0;member<MEMBERS;member=member+1)
                        lengths[member]<=cfg_lengths[member*LEN_W+:LEN_W];
                    lengths[MEMBERS]<=parity_length;
                    for (integer member=0;member<=MEMBERS;member=member+1)
                        checksums[member]<=cfg_checksums[member*32+:32];
                end
            end
            if (frame_edge) begin
                if (header_status!=OK) begin
                    {frame_pending,frame_m_status,frame_m_tag,frame_m_index,frame_m_present}<=
                        {1'b1,header_status,frame_tag,frame_index,received};
                end else begin
                    {capture_index,capture_tag,word_address,bytes_received}<=
                        {frame_index,frame_tag,{PTR_W{1'b0}},{LEN_W{1'b0}}};
                    running_crc<='1;
                    phase<=CAPTURE;
                end
            end
            if (recovery_edge) begin
                if (recovery_status!=OK) begin
                    {recovery_pending,recover_m_status,recover_m_tag,recover_m_index,recover_m_present}<=
                        {1'b1,recovery_status,recover_tag,absent_total==1 ? absent_index : NONE,received};
                end else begin
                    {missing_index,repair_tag,word_address,bad_padding}<=
                        {absent_index,recover_tag,{PTR_W{1'b0}},1'b0};
                    running_crc<='1;
                    phase<=RECONSTRUCT;
                end
            end

            case (phase)
                CAPTURE: if (body_abort || (body_edge && (!body_shape || body_last))) begin
                    phase<=READY;
                    {frame_pending,frame_m_tag,frame_m_index,frame_m_present}<=
                        {1'b1,capture_tag,capture_index,received};
                    if (body_abort) frame_m_status<=ABORT;
                    else if (!body_shape) frame_m_status<=BAD_SHAPE;
                    else if ((~body_crc)!=checksums[capture_index]) frame_m_status<=CRC;
                    else begin
                        frames[capture_index][word_address]<=masked(body_data,body_keep);
                        received<=received|capture_bit;
                        frame_m_present<=received|capture_bit;
                        frame_m_status<=OK;
                    end
                end else if (body_edge) begin
                    {bytes_received,running_crc,word_address}<=
                        {LEN_W'(counted),body_crc,word_address+PTR_W'(1)};
                    frames[capture_index][word_address]<=masked(body_data,body_keep);
                end
                RECONSTRUCT: begin
                    if (recovered_keep!=0)
                        frames[missing_index][word_address]<=cleaned;
                    bad_padding<=bad_padding || restored_word!=cleaned;
                    running_crc<=restored_crc;
                    if (!end_scan)
                        word_address<=word_address+1'b1;
                    else if (contradicts) begin
                        {recovery_pending,recover_m_status,recover_m_tag,recover_m_index,recover_m_present}<=
                            {1'b1,MISMATCH,repair_tag,missing_index,received};
                        phase<=READY;
                    end else begin
                        word_address<='0;
                        phase<=EMIT;
                    end
                end
                EMIT: if (m_ready) begin
                    if (m_last) begin
                        received<=received|restored_bit;
                        {recovery_pending,recover_m_status,recover_m_tag,recover_m_index,recover_m_present}<=
                            {1'b1,OK,repair_tag,missing_index,received|restored_bit};
                        phase<=READY;
                    end else
                        word_address<=word_address+1'b1;
                end
                default: ;
            endcase
        end
    end

`ifdef FORMAL_XOR_RECOVERY
    logic started=0;
    always_ff @(posedge clk) begin
        started<=1;
        if (!started) assume(rst);
        if (started && !rst && !$past(rst)) begin
            if ($past(m_valid && !m_ready))
                assert(m_valid && $stable({m_data,m_keep,m_first,m_last,m_sequence,m_generation}));
            if ($past(frame_m_valid && !frame_m_ready))
                assert(frame_m_valid && $stable({frame_m_tag,frame_m_index,frame_m_status,frame_m_present}));
            if ($past(recover_m_valid && !recover_m_ready))
                assert(recover_m_valid && $stable({recover_m_tag,recover_m_status,recover_m_index,recover_m_present}));
            if (m_valid)
                assert(armed && !received[missing_index] && received[MEMBERS] && absent_total==1 && m_keep!=0);
            if (phase!=READY)
                assert(int'(word_address)<WORDS);
            cover(m_valid && m_last);
            cover(recover_m_valid && recover_m_status==MISMATCH);
            cover(frame_m_valid && frame_m_status==CRC);
        end
    end
`endif
endmodule

`default_nettype wire
