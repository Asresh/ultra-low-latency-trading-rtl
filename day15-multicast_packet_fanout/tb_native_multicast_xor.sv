`timescale 1ns/1ps
`default_nettype none

module tb_native_multicast_xor;
    localparam integer FRAME_W=16+3+8+64;
    logic clk=0,rst=1;
    always #5 clk=~clk;
    logic cfg_valid=0,frame_valid=0,body_valid=0,body_last=0,recover_valid=0;
    wire cfg_ready,frame_ready,body_ready,recover_ready;
    wire [2:0] active_generation,cfg_m_status;
    logic [2:0] frame_index=0;
    logic [7:0] frame_sequence=0;
    logic [15:0] body_data=0;
    logic [1:0] body_keep=0;
    wire frame_m_valid,recover_m_valid;
    wire [3:0] frame_m_status,recover_m_status;
    wire fix_valid,fix_ready,fix_first,fix_last;
    wire [15:0] fix_data;
    wire [1:0] fix_keep;
    wire [7:0] fix_sequence;

    multicast_xor_recovery #(.MEMBERS(3),.BUS_BYTES(2),.MAX_BYTES(8),.SEQ_W(8),.GEN_W(3)) fec (
        .clk,.rst,.cfg_valid,.cfg_ready,.cfg_generation(3'd0),.cfg_first_sequence(8'd5),
        .cfg_lengths({4'd2,4'd5,4'd3}),.cfg_checksums(128'h62911c4c_023928be_72d31ad5_503a6e6c),
        .cfg_m_ready(1'b1),.cfg_m_status,.active_generation,
        .frame_valid,.frame_ready,.frame_generation(active_generation),.frame_index,.frame_sequence,
        .frame_tag(16'd0),.body_valid,.body_ready,.body_data,.body_keep,.body_last,.body_abort(1'b0),
        .frame_m_valid,.frame_m_ready(1'b1),.frame_m_status,
        .recover_valid,.recover_ready,.recover_generation(active_generation),.recover_tag(16'h1221),
        .recover_m_valid,.recover_m_ready(1'b1),.recover_m_status,
        .m_valid(fix_valid),.m_ready(fix_ready),.m_first(fix_first),.m_last(fix_last),
        .m_data(fix_data),.m_keep(fix_keep),.m_sequence(fix_sequence)
    );

    wire assembled,assemble_ready;
    wire [7:0] assembled_sequence;
    wire [FRAME_W-1:0] assembled_frame;
    multicast_receive_assembler #(.MAX_BEATS(4),.DATA_BYTES(2),.SEQUENCE_W(8),
        .EPOCH_W(4),.SESSION_W(4)) assembler (
        .clk,.rst,.s_valid(fix_valid),.s_ready(fix_ready),.s_first(fix_first),.s_last(fix_last),
        .s_gap(1'b0),.s_epoch(4'd9),.s_session(4'd3),.s_sequence(fix_sequence),.s_resume(8'd0),
        .s_tag(16'(fix_sequence)),.s_keep(fix_keep),.s_data(fix_data),
        .l_valid(assembled),.l_ready(assemble_ready),
        .l_sequence(assembled_sequence),.l_frame(assembled_frame)
    );

    logic bind_valid=0,live_valid=0,deliver_ready=0;
    wire bind_ready,live_ready,deliver,report_valid,nack_valid,gap_present;
    logic [7:0] live_sequence=0;
    logic [FRAME_W-1:0] live_frame='0;
    wire [7:0] expected_sequence,deliver_sequence,gap_first,nack_sequence;
    wire [FRAME_W-1:0] deliver_frame;
    wire [3:0] report_status;
    assign live_ready=assemble_ready && !assembled;
    multicast_repair_receiver #(.WINDOW(4),.RETRY_CYCLES(8),.MAX_BEATS(4),
        .DATA_BYTES(2),.SEQUENCE_W(8),.EPOCH_W(4),.SESSION_W(4)) receiver (
        .clk,.rst,.c_valid(bind_valid),.c_ready(bind_ready),.c_epoch(4'd9),
        .c_expected_session(4'd0),.c_new_session(4'd3),.c_start(8'd5),.ctl_ready(1'b1),
        .h_valid(1'b0),.h_epoch(4'd0),.h_next(8'd0),
        .l_valid(live_valid || assembled),.l_ready(assemble_ready),.l_epoch(4'd9),.l_session(4'd3),
        .l_sequence(assembled ? assembled_sequence : live_sequence),.l_resume(8'd0),.l_gap(1'b0),
        .l_frame(assembled ? assembled_frame : live_frame),
        .r_valid(1'b0),.r_applicable(1'b0),.r_result({(2+4+4+16+16+FRAME_W){1'b0}}),
        .report_valid,.report_ready(1'b1),.report_status,
        .n_valid(nack_valid),.n_ready(1'b1),.n_sequence(nack_sequence),
        .m_valid(deliver),.m_ready(deliver_ready),.m_sequence(deliver_sequence),.m_frame(deliver_frame),
        .expected_sequence,.gap_present,.gap_first
    );

    integer cycles=0,nacks=0,observations=0;
    always @(posedge clk) begin
        cycles+=1;
        if (cycles>500) $fatal(1,"local parity-to-sequence link timed out");
        if (!rst && report_valid && report_status!=0)
            $fatal(1,"receiver rejected an exact complete packet");
        if (!rst && nack_valid && nack_sequence==6) nacks+=1;
        if (!rst && recover_m_valid) begin
            if (recover_m_status!=0) $fatal(1,"local validated repair failed");
            observations+=1;
        end
    end

    task automatic live(input [7:0] sequence_number,input [FRAME_W-1:0] packet);
        begin
            {live_valid,live_sequence,live_frame}={1'b1,sequence_number,packet};
            @(posedge clk);
            while (!live_ready) @(posedge clk);
            @(negedge clk);
            live_valid=0;
        end
    endtask

    task automatic start_frame(input [2:0] index,input [7:0] sequence_number);
        begin
            {frame_valid,frame_index,frame_sequence}={1'b1,index,sequence_number};
            @(posedge clk);
            while (!frame_ready) @(posedge clk);
            @(negedge clk);
            frame_valid=0;
        end
    endtask

    task automatic beat(input [15:0] payload,input [1:0] keep,input bit last);
        begin
            {body_valid,body_data,body_keep,body_last}={1'b1,payload,keep,last};
            @(posedge clk);
            while (!body_ready) @(posedge clk);
            @(negedge clk);
            body_valid=0;
            if (last && (!frame_m_valid || frame_m_status!=0))
                $fatal(1,"native parity capture rejected a valid full frame");
        end
    endtask

    task automatic expect_packet(input [7:0] sequence_number,input [FRAME_W-1:0] payload);
        begin
            while (!deliver) @(negedge clk);
            repeat (3) begin
                if ({deliver,deliver_sequence,deliver_frame}!=={1'b1,sequence_number,payload})
                    $fatal(1,"native receiver skipped or changed expected packet %0d",sequence_number);
                @(negedge clk);
            end
            deliver_ready=1;
            @(negedge clk);
            deliver_ready=0;
        end
    endtask

    string wave;
    initial begin
        if ($value$plusargs("wave=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(1,tb_native_multicast_xor);
        end
        repeat (3) @(negedge clk);
        rst=0;
        {cfg_valid,bind_valid}=2'b11;
        @(posedge clk);
        if (!cfg_ready || !bind_ready) $fatal(1,"local parity and native receiver must open");
        @(negedge clk);
        {cfg_valid,bind_valid}=0;
        if (active_generation!=1 || cfg_m_status!=0) $fatal(1,"manifest did not open");
        live(5,{16'd5,3'd2,8'h07,64'h0000000000302010});
        live(7,{16'd7,3'd1,8'h03,64'h0000000000008899});
        expect_packet(5,{16'd5,3'd2,8'h07,64'h0000000000302010});

        start_frame(0,5);
        beat(16'h2010,3,0);
        beat(16'hea30,1,1);
        start_frame(2,7);
        beat(16'h8899,3,1);
        start_frame(3,5);
        beat(16'heac8,3,0);
        beat(16'h4473,3,0);
        beat(16'hfa45,1,1);
        if (expected_sequence!=6 || !gap_present || gap_first!=6 || deliver || nacks==0)
            $fatal(1,"the native receiver must still be at the deliberate gap");
        recover_valid=1;
        @(posedge clk);
        if (!recover_ready) $fatal(1,"validated parity inputs should be available");
        @(negedge clk);
        recover_valid=0;
        expect_packet(6,{16'd6,3'd3,8'h1f,64'h0000004544434241});
        expect_packet(7,{16'd7,3'd1,8'h03,64'h0000000000008899});
        if (expected_sequence!=8 || observations!=1)
            $fatal(1,"native receiver did not consume repaired bytes exactly once");
        $display("PASS native local parity closes sequence 6 before buffered sequence 7");
        $finish;
    end
endmodule

`default_nettype wire
