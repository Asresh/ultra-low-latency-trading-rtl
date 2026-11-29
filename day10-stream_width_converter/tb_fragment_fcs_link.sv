`timescale 1ns/1ps
`default_nettype none

module tb_fragment_fcs_link #(parameter bit PATCH_PROGRAM=0);
    logic clk=0,rst=1;
    always #2 clk=!clk;
    localparam logic [103:0] CANONICAL=104'hcbf43926393837363534333231;
    logic [1:0] valid=0;
    wire [1:0] ready,fragment_reports;
    wire [7:0] verdicts;
    logic [7:0] sequences=0;
    logic [31:0] offsets=0;
    logic [5:0] keeps=0;
    logic [47:0] fragments=0;
    wire mv,mr,mf,ml;
    wire [31:0] md;
    wire [3:0] mk,seq;
    wire [15:0] length;
    fragment_lane_reassembler #(
        .LANES(2),.FLOWS(1),.WINDOW(2),.MAX_FRAME(24),.IN_BYTES(3),.OUT_BYTES(4),.SEQ_W(4),.RUN_W(3)
    ) bond (
        .clk,.rst,.run_identity(3'd1),.s_valid(valid),.s_ready(ready),.s_flows(2'b0),
        .s_runs({2{3'd1}}),.s_sequences(sequences),.s_totals({2{16'd13}}),.s_offsets(offsets),
        .s_keeps(keeps),.s_data(fragments),
        .report_valid(fragment_reports),.report_ready(2'b11),.report_status(verdicts),
        .report_flows(),.report_runs(),.report_sequences(),.report_covered(),
        .drop_valid(1'b0),.drop_ready(),.drop_flow(1'b0),.drop_run(3'b0),.drop_sequence(4'b0),
        .d_valid(),.d_ready(1'b1),.d_status(),.d_flow(),.d_run(),.d_sequence(),.d_discarded(),
        .m_valid(mv),.m_ready(mr),.m_data(md),.m_keep(mk),.m_first(mf),.m_last(ml),
        .m_flow(),.m_run(),.m_sequence(seq),.m_length(length),.expected_sequences(),
        .exhausted_flows(),.occupied_contexts(),.complete_contexts()
    );

    logic descriptor_loaded=0,sink_ready=0;
    wire edit_ready,frame_ready,out_valid,out_first,out_last,audit_valid;
    wire [39:0] out_data;
    wire [4:0] out_keep;
    wire [15:0] out_tag,audit_tag,audit_in,audit_out;
    wire [2:0] audit_status;
    wire edit_valid=mv && mf && !descriptor_loaded;
    assign mr=descriptor_loaded && frame_ready;
    if(PATCH_PROGRAM) begin : checked_program
        patch_program_gearbox #(.IN_BYTES(4),.OUT_BYTES(5),.MAX_FRAME(24),.MAX_PREFIX(1),.PATCH_OPS(2),.INPUT_FCS(1)) checked (
            .clk,.rst,.edit_valid,.edit_ready,.edit_tag({12'b0,seq}),.edit_length(length),
            .edit_trim_head(16'd1),.edit_trim_tail(16'd1),.edit_prefix_length(1'b1),.edit_prefix(8'h58),
            .edit_patch_offsets({16'd3,16'd0}),.edit_write_mask(8'h82),.edit_expect_mask(8'h83),
            .edit_replacements(64'h5a00000000004200),.edit_expect_bytes(64'h3800000000003332),
            .edit_crc(1'b1),.edit_crc32c(1'b0),
            .s_valid(mv && descriptor_loaded),.s_ready(frame_ready),.s_data(md),.s_keep(mk),.s_first(mf),.s_last(ml),
            .m_valid(out_valid),.m_ready(sink_ready),.m_data(out_data),.m_keep(out_keep),
            .m_first(out_first),.m_last(out_last),.m_tag(out_tag),.report_valid(audit_valid),.report_ready(1'b1),
            .report_status(audit_status),.report_tag(audit_tag),.report_input_bytes(audit_in),.report_output_bytes(audit_out)
        );
    end else begin : single_edit
        fcs_packet_gearbox #(.IN_BYTES(4),.OUT_BYTES(5),.MAX_FRAME(24),.MAX_PREFIX(1)) checked (
            .clk,.rst,.edit_valid,.edit_ready,.edit_tag({12'b0,seq}),.edit_length(length),
            .edit_trim_head(16'd1),.edit_trim_tail(16'd1),.edit_prefix_length(1'b1),.edit_prefix(8'h58),
            .edit_patch_offset(16'b0),.edit_patch_keep(4'b0),.edit_patch_bytes(32'b0),
            .edit_crc(1'b1),.edit_crc32c(1'b0),
            .s_valid(mv && descriptor_loaded),.s_ready(frame_ready),.s_data(md),.s_keep(mk),.s_first(mf),.s_last(ml),
            .m_valid(out_valid),.m_ready(sink_ready),.m_data(out_data),.m_keep(out_keep),
            .m_first(out_first),.m_last(out_last),.m_tag(out_tag),.report_valid(audit_valid),.report_ready(1'b1),
            .report_status(audit_status),.report_tag(audit_tag),.report_input_bytes(audit_in),.report_output_bytes(audit_out)
        );
    end

    integer fragment_acks=0,audits=0,beats=0;
    always @(posedge clk) begin
        if(rst) begin
            descriptor_loaded<=0;
        end else begin
            if(edit_valid && edit_ready)
                descriptor_loaded<=1;
            if(mv && mr && ml)
                descriptor_loaded<=0;
            for(integer lane=0;lane<2;lane=lane+1)
                if(fragment_reports[lane]) begin
                    if(verdicts[lane*4+:4]>1)
                        $fatal(1,"well-formed native fragment rejected");
                    fragment_acks++;
                end
            if(audit_valid) begin
                if(audit_in!=13 || (audits==0 ? {audit_tag,audit_status,audit_out}!=={16'd0,3'd0,16'd12} :
                       {audit_tag,audit_status,audit_out}!=={16'd1,3'd6,16'd0}))
                    $fatal(1,"native FCS outcome mismatch");
                audits++;
            end
            if(out_valid && sink_ready) begin
                if(out_tag!=0)
                    $fatal(1,"corrupt assembled packet passed FCS");
                case(beats)
                    0: if({out_first,out_last,out_keep,out_data}!=={1'b1,1'b0,5'h1f,(PATCH_PROGRAM ? 40'h3534423258 : 40'h3534333258)})
                        $fatal(1,"edited leading bytes mismatch");
                    1: if({out_first,out_last,out_keep,out_data}!=={1'b0,1'b0,5'h1f,(PATCH_PROGRAM ? 40'hbf2f5a3736 : 40'h613f383736)})
                        $fatal(1,"edited middle bytes or CRC mismatch");
                    2: if({out_first,out_last,out_keep,out_data}!=={1'b0,1'b1,5'h03,(PATCH_PROGRAM ? 40'h0000003686 : 40'h0000005544)})
                        $fatal(1,"edited CRC trailer mismatch");
                    default: $fatal(1,"unexpected native output");
                endcase
                beats++;
            end
        end
    end

    task automatic piece(input integer lane,which,at,count);
        logic [103:0] bytes;
        bytes=which==0 ? CANONICAL : CANONICAL ^ 104'h00010000000000000000000000;
        @(negedge clk);
        sequences[4*lane+:4]=4'(which);
        offsets[16*lane+:16]=16'(at);
        keeps[3*lane+:3]=3'((1<<count)-1);
        fragments[24*lane+:24]=24'(bytes>>(8*at));
        valid[lane]=1;
        do @(posedge clk); while(!ready[lane]);
        @(negedge clk);
        valid[lane]=0;
    endtask

    initial begin
        repeat(2) @(negedge clk);
        rst=0;
        piece(1,1,6,3);
        piece(0,1,12,1);
        piece(1,1,0,3);
        piece(0,1,9,3);
        piece(1,1,3,3);
        if(mv) $fatal(1,"complete younger packet bypassed missing head");
        piece(0,0,9,3);
        piece(1,0,3,3);
        piece(0,0,0,3);
        piece(1,0,12,1);
        piece(0,0,6,3);
        wait(audits==2);
        repeat(4) @(negedge clk);
        sink_ready=1;
        repeat(10) @(negedge clk);
        if(beats!=3 || fragment_acks!=10 || audits!=2 || out_valid)
            $fatal(1,"native cascade did not drain as expected");
        $display("PASS bonded fragments through native FCS, edit and reappend (checked patch program=%0d)",PATCH_PROGRAM);
        $finish;
    end

    initial begin #4000; $fatal(1,"fragment/FCS integration timeout"); end
endmodule

`default_nettype wire
