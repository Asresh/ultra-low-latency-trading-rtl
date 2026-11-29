`timescale 1ns/1ps
`default_nettype none

// Normalize unaligned byte lanes, validate a complete packet, then apply a
// descriptor's strip, prefix and overwrite edits during width conversion.
module spliced_packet_gearbox #(
    parameter integer IN_BYTES=8,
    parameter integer OUT_BYTES=5,
    parameter integer MAX_FRAME=128,
    parameter integer MAX_PREFIX=8,
    parameter bit CHECK_FCS=0,
    parameter integer PATCH_OPS=1,
    parameter bit CHECK_PROGRAM=0,
    localparam integer PREFIX_W=$clog2(MAX_PREFIX+1),
    localparam integer CRC_EDIT_W=(CHECK_FCS || CHECK_PROGRAM) ? 2 : 1,
    localparam integer PATCH_LANES=4*PATCH_OPS,
    localparam integer PATCH_MASK_W=CHECK_PROGRAM ? 2*PATCH_LANES : PATCH_LANES,
    localparam integer PATCH_DATA_W=8*PATCH_MASK_W
) (
    input wire clk,
    input wire rst,
    input wire edit_valid,
    output wire edit_ready,
    input wire [15:0] edit_tag,
    input wire [15:0] edit_length,
    input wire [15:0] edit_trim_head, edit_trim_tail,
    input wire [PREFIX_W-1:0] edit_prefix_length,
    input wire [8*MAX_PREFIX-1:0] edit_prefix,
    input wire [16*PATCH_OPS-1:0] edit_patch_offset,
    input wire [PATCH_MASK_W-1:0] edit_patch_keep,
    input wire [PATCH_DATA_W-1:0] edit_patch_bytes,
    input wire [CRC_EDIT_W-1:0] edit_crc,

    input wire s_valid,
    output wire s_ready,
    input wire [8*IN_BYTES-1:0] s_data,
    input wire [IN_BYTES-1:0] s_keep,
    input wire s_first,s_last,

    output wire m_valid,
    input wire m_ready,
    output logic [8*OUT_BYTES-1:0] m_data,
    output logic [OUT_BYTES-1:0] m_keep,
    output wire m_first,m_last,
    output wire [15:0] m_tag,

    output wire report_valid,
    input wire report_ready,
    output logic [15:0] report_tag,report_input_bytes,report_output_bytes,
    output logic [2:0] report_status
);
    localparam logic [2:0] OK=0, FRAMING=1, LENGTH=2, TOO_LONG=3, BAD_EDIT=4, BAD_PATCH=5,
                           BAD_FCS=6, BAD_PRECONDITION=7;
    localparam logic [31:0] CRC_SEED=32'hffffffff;
    localparam logic [31:0] IEEE_POLYNOMIAL=32'hedb88320, CASTAGNOLI_POLYNOMIAL=32'h82f63b78;
    localparam logic [31:0] IEEE_RESIDUE=32'hdebb20e3, CASTAGNOLI_RESIDUE=32'hb798b438;
    localparam integer FCS_BYTES=4;
    localparam integer EDIT_COUNT_W=(PREFIX_W>16 ? PREFIX_W : 16)+2;
    localparam logic [15:0] MAX_PACKET_BYTES=16'hffff;
    logic [7:0] mem [0:2*MAX_FRAME-1];
    logic [1:0] committed, with_crc, with_crc32c, approved;
    logic writer, reader, verdict_bank;
    logic [15:0] bank_tag [0:1], keep_from [0:1], body_length [0:1], total_length [0:1];
    logic [PREFIX_W-1:0] prefix_length [0:1];
    logic [8*MAX_PREFIX-1:0] prefix_bytes [0:1];
    logic [16*PATCH_OPS-1:0] patch_from [0:1];
    logic [PATCH_LANES-1:0] patch_mask [0:1], compare_mask [0:1];
    logic [8*PATCH_LANES-1:0] patch_value [0:1], compare_value [0:1];
    wire [PATCH_LANES-1:0] declared_writes=edit_patch_keep[0+:PATCH_LANES];
    wire [PATCH_LANES-1:0] declared_checks=CHECK_PROGRAM ? PATCH_LANES'(edit_patch_keep>>PATCH_LANES) : '0;
    wire [8*PATCH_LANES-1:0] declared_expected=CHECK_PROGRAM ?
                                (8*PATCH_LANES)'(edit_patch_bytes>>(8*PATCH_LANES)) : '0;
    logic comparison_failed,comparison_now;
    logic collecting, have_first, pending_report;
    logic [15:0] declared, measured, input_payload_length;
    logic [2:0] sticky;
    logic [15:0] send_at;
    logic [31:0] crc_state, crc_after, fcs_state, fcs_after;
    logic [15:0] first_lane, lanes;
    logic [IN_BYTES-1:0] normalized_keep;
    logic framing_ok;
    logic [2:0] beat_fault;
    logic invalid_patch;
    wire [16:0] trim_count={1'b0,edit_trim_head}+{1'b0,edit_trim_tail};
    wire short_fcs=CHECK_FCS && edit_length<16'(FCS_BYTES);
    wire [15:0] payload_count=short_fcs ? '0 : edit_length-16'(CHECK_FCS ? FCS_BYTES : 0);
    wire [16:0] kept_count={1'b0,payload_count}-trim_count;
    wire [EDIT_COUNT_W-1:0] body_count=EDIT_COUNT_W'(kept_count)+EDIT_COUNT_W'(edit_prefix_length);
    wire [EDIT_COUNT_W-1:0] wire_count=body_count+(edit_crc[0] ? EDIT_COUNT_W'(FCS_BYTES) : '0);
    wire invalid_edit=(short_fcs || (!CHECK_FCS && edit_length==0) || trim_count>{1'b0,payload_count} ||
                       int'(edit_prefix_length)>MAX_PREFIX || wire_count==0 ||
                       wire_count>EDIT_COUNT_W'(MAX_PACKET_BYTES));
    wire [16:0] measured_after={1'b0,measured}+{1'b0,lanes};
    wire [15:0] observed=measured_after[16] ? 16'hffff : measured_after[15:0];
    wire capture_descriptor=edit_valid && edit_ready;
    wire capture_beat=s_valid && s_ready;
    wire retire_beat=m_valid && m_ready;
    wire accept_report=report_valid && report_ready;
    wire [31:0] expected_residue=with_crc32c[writer] ? CASTAGNOLI_RESIDUE : IEEE_RESIDUE;
    wire [2:0] finish=beat_fault!=OK ? beat_fault :
        measured_after!={1'b0,declared} ? LENGTH :
        CHECK_FCS && fcs_after!=expected_residue ? BAD_FCS :
        CHECK_PROGRAM && comparison_now ? BAD_PRECONDITION : OK;

    assign report_valid=!rst && pending_report;
    assign edit_ready=!rst && !collecting && !committed[writer] && (!pending_report || report_ready);
    assign s_ready=!rst && collecting;
    assign m_valid=!rst && committed[reader] && (!(CHECK_FCS || CHECK_PROGRAM) || approved[reader]);
    assign m_tag=m_valid ? bank_tag[reader] : '0;
    assign m_first=m_valid && send_at==0;
    assign m_last=m_valid && {1'b0,send_at}+17'(OUT_BYTES)>={1'b0,total_length[reader]};

    always @* begin : get_width
        first_lane=0;
        lanes=0;
        for(integer i=0;i<IN_BYTES;i=i+1)
            if(s_keep[i]) begin
                if(lanes==0) first_lane=16'(i);
                lanes=lanes+1'b1;
            end
        normalized_keep=s_keep>>first_lane;
        framing_ok=s_first==!have_first && lanes!=0 &&
                   (normalized_keep & (normalized_keep+1'b1))==0 &&
                   (!have_first || first_lane==0) &&
                   (s_last || first_lane+lanes==16'(IN_BYTES));
        beat_fault=sticky;
        if(sticky==OK) begin
            if(!framing_ok)
                beat_fault=FRAMING;
            else if(int'(measured_after)>MAX_FRAME || measured_after[16])
                beat_fault=TOO_LONG;
        end
    end

    always @* begin : validate_program
        integer at,other;
        invalid_patch=0;
        at=0;
        other=0;
        for(integer byte_index=0;byte_index<PATCH_LANES;byte_index=byte_index+1) begin
            at=int'(edit_patch_offset[16*(byte_index/4)+:16])+byte_index%4;
            if((declared_writes[byte_index] || declared_checks[byte_index]) && at>=int'(kept_count))
                invalid_patch=1;
            if(CHECK_PROGRAM)
                for(integer prior=0;prior<byte_index;prior=prior+1) begin
                    other=int'(edit_patch_offset[16*(prior/4)+:16])+prior%4;
                    if(at==other && ((declared_writes[byte_index] && declared_writes[prior]) ||
                       (declared_checks[byte_index] && declared_checks[prior] &&
                        declared_expected[8*byte_index+:8]!=declared_expected[8*prior+:8])))
                        invalid_patch=1;
                end
        end
    end

    // Predicates observe the source position before any trim, prefix or
    // replacement. Each enabled in-range byte is checked exactly once.
    always @* begin : verify_program
        integer original_at,byte_at;
        comparison_now=comparison_failed;
        original_at=0;
        byte_at=0;
        if(CHECK_PROGRAM && capture_beat && beat_fault==OK)
            for(integer check_byte=0;check_byte<PATCH_LANES;check_byte=check_byte+1) begin
                original_at=int'(keep_from[writer])+int'(patch_from[writer][16*(check_byte/4)+:16])+check_byte%4;
                if(compare_mask[writer][check_byte])
                    for(integer lane=0;lane<IN_BYTES;lane=lane+1) begin
                        byte_at=int'(measured)+lane-int'(first_lane);
                        if(s_keep[lane] && byte_at==original_at &&
                           s_data[8*lane+:8]!=compare_value[writer][8*check_byte+:8])
                            comparison_now=1;
                    end
            end
    end

    // A final output beat can contain both edited data and CRC bytes.
    function automatic logic [31:0] update_crc(
        input logic [31:0] base,
        input logic [7:0] byte_value,
        input logic use_crc32c
    );
        logic [31:0] crc;
        crc=base ^ {24'd0,byte_value};
        for(integer bit_index=0;bit_index<8;bit_index=bit_index+1)
            crc=(crc>>1) ^ (crc[0] ? (use_crc32c ? CASTAGNOLI_POLYNOMIAL : IEEE_POLYNOMIAL) : '0);
        update_crc=crc;
    endfunction

    // Folding all accepted wire bytes, including the received trailer,
    // leaves a polynomial-specific residue for a correct LE trailer.
    always @* begin : verify_fcs
        fcs_after=fcs_state;
        if(CHECK_FCS && capture_beat && beat_fault==OK)
            for(integer lane=0;lane<IN_BYTES;lane=lane+1)
                if(s_keep[lane])
                    fcs_after=update_crc(fcs_after,s_data[8*lane+:8],with_crc32c[writer]);
    end

    always @* begin : emit
        integer at,source_at,patch_lane,trailer_at;
        logic [7:0] selected;
        m_data='0;
        m_keep='0;
        crc_after=crc_state;
        at=0;
        source_at=0;
        patch_lane=0;
        trailer_at=0;
        selected='0;
        for(integer lane=0;lane<OUT_BYTES;lane=lane+1) begin
            at=int'(send_at)+lane;
            if(m_valid && at<int'(total_length[reader])) begin
                m_keep[lane]=1;
                if(at<int'(body_length[reader])) begin
                    if(at<int'(prefix_length[reader])) begin
                        selected=prefix_bytes[reader][8*at+:8];
                    end else begin
                        source_at=at-int'(prefix_length[reader]);
                        selected=mem[(reader ? MAX_FRAME : 0)+int'(keep_from[reader])+source_at];
                        for(integer op=0;op<PATCH_OPS;op=op+1) begin
                            patch_lane=source_at-int'(patch_from[reader][op*16+:16]);
                            if(patch_lane>=0 && patch_lane<4 && patch_mask[reader][4*op+patch_lane])
                                selected=patch_value[reader][8*(4*op+patch_lane)+:8];
                        end
                    end
                    if(with_crc[reader])
                        crc_after=update_crc(crc_after,selected,with_crc32c[reader]);
                    m_data[8*lane+:8]=selected;
                end else begin
                    trailer_at=at-int'(body_length[reader]);
                    m_data[8*lane+:8]=8'((~crc_after)>>(8*trailer_at));
                end
            end
        end
    end

    always_ff @(posedge clk)
        if(capture_beat && beat_fault==OK)
            for(integer lane=0;lane<IN_BYTES;lane=lane+1)
                if(s_keep[lane] && (!CHECK_FCS ||
                   int'(measured)+lane-int'(first_lane)<int'(input_payload_length)))
                    mem[(writer ? MAX_FRAME : 0)+int'(measured)+lane-int'(first_lane)]
                        <=s_data[8*lane+:8];

    always_ff @(posedge clk) begin
        if(rst) begin
            {writer,reader,committed,with_crc,collecting,have_first,pending_report} <= '0;
            {declared,measured,sticky,send_at,input_payload_length} <= '0;
            {with_crc32c,approved,verdict_bank,comparison_failed} <= '0;
            fcs_state <= CRC_SEED;
            {report_tag,report_input_bytes,report_output_bytes,report_status} <= '0;
            crc_state <= CRC_SEED;
        end else begin
            if(report_ready)
                pending_report<=0;
            if((CHECK_FCS || CHECK_PROGRAM) && accept_report && report_status==OK)
                approved[verdict_bank]<=1;
            if(capture_descriptor) begin
                collecting<=1;
                have_first<=0;
                declared<=edit_length;
                input_payload_length<=payload_count;
                measured<='0;
                comparison_failed<=0;
                fcs_state<=CRC_SEED;
                sticky<=int'(edit_length)>MAX_FRAME ? TOO_LONG :
                        invalid_edit ? BAD_EDIT : invalid_patch ? BAD_PATCH : OK;
                bank_tag[writer]<=edit_tag;
                keep_from[writer]<=edit_trim_head;
                prefix_length[writer]<=edit_prefix_length;
                prefix_bytes[writer]<=edit_prefix;
                body_length[writer]<=body_count[15:0];
                total_length[writer]<=wire_count[15:0];
                patch_from[writer]<=edit_patch_offset;
                patch_mask[writer]<=declared_writes;
                patch_value[writer]<=edit_patch_bytes[0+:8*PATCH_LANES];
                compare_mask[writer]<=declared_checks;
                compare_value[writer]<=declared_expected;
                with_crc[writer]<=edit_crc[0];
                with_crc32c[writer]<=(CHECK_FCS || CHECK_PROGRAM) && edit_crc[CRC_EDIT_W-1];
            end
            if(capture_beat) begin
                have_first<=1;
                measured<=observed;
                sticky<=beat_fault;
                if(CHECK_PROGRAM)
                    comparison_failed<=comparison_now;
                if(CHECK_FCS)
                    fcs_state<=fcs_after;
                if(s_last) begin
                    collecting<=0;
                    pending_report<=1;
                    report_tag<=bank_tag[writer];
                    report_input_bytes<=observed;
                    report_output_bytes<=finish==OK ? total_length[writer] : 16'd0;
                    report_status<=finish;
                    if(finish==OK) begin
                        committed[writer]<=1;
                        verdict_bank<=writer;
                        writer<=!writer;
                    end
                end
            end
            if(retire_beat) begin
                crc_state<=crc_after;
                if(m_last) begin
                    committed[reader]<=0;
                    approved[reader]<=0;
                    reader<=!reader;
                    send_at<='0;
                    crc_state<=CRC_SEED;
                end else begin
                    send_at<=send_at+16'(OUT_BYTES);
                end
            end
        end
    end
`ifdef FORMAL_SPLICE
    logic sampled=0;
    always_ff @(posedge clk) begin
        sampled<=1;
        if(!sampled) assume(rst);
        if(sampled && !rst && !$past(rst)) begin
            if($past(m_valid && !m_ready))
                assert(m_valid && $stable({m_data,m_keep,m_first,m_last,m_tag}));
            if($past(report_valid && !report_ready))
                assert(report_valid && $stable({report_tag,report_input_bytes,report_output_bytes,report_status}));
            if(m_valid) begin
                assert(total_length[reader]>send_at);
                assert(body_length[reader]<=total_length[reader]);
                assert(m_keep!=0 && (m_keep & (m_keep+1'b1))==0);
                assert(m_last || (&m_keep));
            end
            if(capture_beat && beat_fault==OK)
                assert(int'(measured_after)<=MAX_FRAME && !measured_after[16] && !committed[writer]);
            if(collecting)
                assert(!pending_report);
            cover(m_valid && with_crc[reader] && send_at<body_length[reader] &&
                  {1'b0,send_at}+17'(OUT_BYTES)>{1'b0,body_length[reader]});
            cover(report_valid && report_status==BAD_PATCH);
            cover((&committed) && m_valid && !m_ready);
        end
    end
`endif

`ifdef FORMAL_FCS
    always_ff @(posedge clk) begin
        if(sampled && !rst && !$past(rst)) begin
            assert((approved & ~committed)==0);
            if(m_valid)
                assert(approved[reader] && committed[reader]);
            if(report_valid && report_status==OK)
                assert(committed[verdict_bank] && !approved[verdict_bank]);
            if($past(accept_report && report_status==OK))
                assert(approved[$past(verdict_bank)]);
            if($past(capture_beat && s_last && finish==BAD_FCS)) begin
                assert(report_valid && report_status==BAD_FCS && report_output_bytes==0);
                assert(!committed[$past(writer)]);
            end
            cover(report_valid && report_status==BAD_FCS);
            cover(report_valid && report_status==OK && !report_ready && !m_valid);
            cover(m_valid && report_valid && report_status==OK && !report_ready && verdict_bank!=reader);
        end
    end
`endif

`ifdef FORMAL_PROGRAM
    always_ff @(posedge clk) begin
        if(sampled && !rst && !$past(rst)) begin
            assert((approved & ~committed)==0);
            if(m_valid)
                assert(approved[reader] && committed[reader]);
            if(report_valid && report_status==OK)
                assert(committed[verdict_bank] && !approved[verdict_bank]);
            if($past(accept_report && report_status==OK))
                assert(approved[$past(verdict_bank)]);
            if($past(capture_descriptor))
                assert(!comparison_failed);
            if($past(capture_beat && s_last && finish==BAD_PRECONDITION)) begin
                assert(report_valid && report_status==BAD_PRECONDITION && report_output_bytes==0);
                assert(!committed[$past(writer)]);
            end
            if($past(capture_beat && s_last && finish==OK)) begin
                assert(!comparison_failed && committed[$past(writer)] && !approved[$past(writer)]);
            end
            if(capture_beat && s_last && finish==OK)
                assert(!comparison_now && beat_fault==OK && measured_after=={1'b0,declared});
            cover(report_valid && report_status==BAD_PRECONDITION);
            cover(report_valid && report_status==BAD_PRECONDITION && m_valid && !m_ready);
            cover(report_valid && report_status==OK && !report_ready && !m_valid &&
                  $countones(patch_mask[verdict_bank])>1 && $countones(compare_mask[verdict_bank])>1);
        end
    end
`endif
endmodule

`default_nettype wire
