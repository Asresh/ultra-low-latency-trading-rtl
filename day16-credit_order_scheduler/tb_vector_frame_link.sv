`timescale 1ns/1ps
`default_nettype none

module tb_vector_frame_link #(
    parameter integer BUS_BYTES=4,
    parameter integer MAX_BYTES=21,
    localparam integer DATA_W=BUS_BYTES*8,
    localparam integer BYTE_W=9,
    localparam integer SLOT_W=2,
    localparam integer GEN_W=9,
    localparam integer RUN_W=3,
    localparam integer DESC_W=4,
    localparam integer EPOCH_W=3,
    localparam integer POINTER_W=16
);
    logic clk=0;
    always #5 clk=~clk;
    logic rst=1;

    logic in_valid=0;
    wire in_ready;
    logic [SLOT_W-1:0] in_slot=0;
    logic [DESC_W-1:0] in_descriptors=0;
    logic [BYTE_W-1:0] in_bytes=0;
    logic [15:0] in_tag=0;
    logic [POINTER_W-1:0] in_pointer=0;

    wire g_valid,g_ready;
    wire [2:0] g_status;
    wire [SLOT_W-1:0] g_slot;
    wire [RUN_W-1:0] g_run;
    wire [GEN_W-1:0] g_generation;
    wire [DESC_W-1:0] g_descriptors;
    wire [BYTE_W-1:0] g_bytes;
    wire [15:0] g_tag;
    wire [POINTER_W-1:0] g_pointer;

    wire q_valid;
    logic q_ready=0;
    wire [SLOT_W-1:0] q_slot;
    wire [RUN_W-1:0] q_run;
    wire [GEN_W-1:0] q_generation;
    wire [EPOCH_W-1:0] q_epoch;
    wire [BYTE_W-1:0] q_bytes;
    wire [POINTER_W-1:0] q_pointer;

    logic b_valid=0,b_last=0,b_failed=0;
    wire b_ready;
    logic [SLOT_W-1:0] b_slot=0;
    logic [RUN_W-1:0] b_run=0;
    logic [GEN_W-1:0] b_generation=0;
    logic [EPOCH_W-1:0] b_epoch=0;
    logic [DATA_W-1:0] b_data=0;
    logic [BUS_BYTES-1:0] b_keep=0;

    wire m_valid,m_last;
    logic m_ready=0;
    wire [DATA_W-1:0] m_data;
    wire [BUS_BYTES-1:0] m_keep;
    wire [15:0] m_tag;

    wire r_valid,r_ready,r_path;
    wire [SLOT_W-1:0] r_slot;
    wire [RUN_W-1:0] r_run;
    wire [GEN_W-1:0] r_generation;
    wire [EPOCH_W-1:0] r_epoch;
    wire [1:0] r_mask;
    wire [DESC_W-1:0] r_descriptor_total;
    wire [BYTE_W-1:0] r_byte_total;
    wire [15:0] r_tag;
    wire a_valid,a_ready,a_closed;
    wire [SLOT_W-1:0] a_slot;
    wire [RUN_W-1:0] a_run;
    wire [GEN_W-1:0] a_generation;
    wire [2:0] a_status;
    wire [DESC_W-1:0] a_released_descriptors;
    wire [BYTE_W-1:0] a_released_bytes;
    wire [15:0] a_tag;
    wire [DESC_W-1:0] owned_descriptors;
    wire [BYTE_W-1:0] owned_bytes;

    wire log_valid;
    logic log_ready=0;
    wire [15:0] log_tag;
    wire [3:0] log_result;
    wire [BYTE_W-1:0] log_captured,log_sent;
    wire [31:0] unsolicited_beats;
    wire fenced;
    logic corrupt_ack=0;

    vector_credit_gate #(.LANES(1),.SLOTS(3),.DESC_W(DESC_W),.BYTE_W(BYTE_W),
        .GEN_W(GEN_W),.RUN_W(RUN_W),.DATA_W(POINTER_W),
        .PORT_DESCRIPTORS(4'd15),.PORT_BYTES(9'd255),
        .LANE_DESCRIPTORS(4'd15),.LANE_BYTES(9'd255)) credit (
        .clk,.rst,.s_valid(in_valid),.s_ready(in_ready),.s_slot(in_slot),.s_lane(1'b0),.s_run(3'd2),
        .s_descriptors(in_descriptors),.s_bytes(in_bytes),.s_tag(in_tag),.s_payload(in_pointer),
        .g_valid,.g_ready,.g_status,.g_slot,.g_lane(),.g_run,.g_generation,.g_descriptors,.g_bytes,
        .g_tag,.g_payload(g_pointer),.g_blocked(),
        .r_valid,.r_ready,.r_slot,.r_run,.r_generation,.r_mask,.r_descriptor_total,.r_byte_total,.r_tag,
        .a_valid,.a_ready,.a_slot,.a_run,.a_generation,.a_status,.a_tag,.a_released_descriptors,.a_released_bytes,
        .a_closed,.used_port_descriptors(owned_descriptors),.used_port_bytes(owned_bytes)
    );

    vector_frame_transport_array #(.PATHS(1),.SLOT_W(SLOT_W),.RUN_W(RUN_W),.GEN_W(GEN_W),
        .EPOCH_W(EPOCH_W),.DESC_W(DESC_W),.BYTE_W(BYTE_W),.POINTER_W(POINTER_W),
        .BUS_BYTES(BUS_BYTES),.MAX_BYTES(MAX_BYTES),.IDLE_LIMIT(8)) adapter (
        .s_valid(g_valid && g_status==0),.s_ready(g_ready),.s_slots(g_slot),.s_runs(g_run),
        .s_generations(g_generation),.s_epochs(3'd4),.s_descriptors(g_descriptors),.s_bytes(g_bytes),
        .s_tags(g_tag),.s_pointers(g_pointer),.q_slots(q_slot),.q_runs(q_run),
        .q_generations(q_generation),.q_epochs(q_epoch),.q_pointers(q_pointer),
        .b_slots(b_slot),.b_runs(b_run),.b_generations(b_generation),.b_epochs(b_epoch),.m_tags(m_tag),
        .a_epoch(corrupt_ack ? 3'd5 : 3'd4),.a_path(1'b0),
        .log_tags(log_tag),.log_results(log_result),.*
    );

    integer file_handle,fields,cycles=0,groups=0,transfers=0,total_bytes=0,late=0,returns=0;
    integer case_returns,case_output;
    logic [31:0] length,descriptor_count,pointer_id,wanted_status,wanted_capture;
    logic [31:0] receive_words,send_words,hold_cycles,fault_expected;
    logic [DATA_W-1:0] word;
    logic [BUS_BYTES-1:0] mask;
    logic last,failed,prior;
    string vectors,wave;

    always @(posedge clk) begin
        cycles=cycles+1;
        if (cycles>250000)
            $fatal(1,"adapter timeout group %0d",groups);
        if (!rst && g_valid && g_ready && g_status!=0)
            $fatal(1,"unexpected native booking failure %0d",g_status);
        if (!rst && r_valid && r_ready) begin
            returns=returns+1;
            case_returns=case_returns+1;
            if (r_path!=0 || r_epoch!=4 || r_tag!=in_tag || r_slot!=in_slot || r_run!=2)
                $fatal(1,"native return lost its reservation provenance");
            if ((r_mask[0] && r_descriptor_total!=in_descriptors) ||
                (r_mask[1] && r_byte_total!=in_bytes))
                $fatal(1,"native cumulative credit differs from booking");
        end
        if (!rst && m_valid && m_ready) begin
            case_output=case_output+1;
            total_bytes=total_bytes+$countones(m_keep);
        end
    end

    task automatic drive_input;
        begin
            if ($fscanf(file_handle,"%h %h %h %h %h\n",word,mask,last,failed,prior)!=5)
                $fatal(1,"missing reader beat");
            b_valid=1;
            b_data=word;
            b_keep=mask;
            b_last=last;
            b_failed=failed;
            b_slot=q_slot;
            b_run=q_run;
            b_generation=prior ? q_generation-1'b1 : q_generation;
            b_epoch=q_epoch;
            late+=int'(prior);
            @(posedge clk);
            if (!b_ready) $fatal(1,"unexpected read stream stall");
            @(negedge clk);
            b_valid=0;
            q_ready=0;
        end
    endtask

    task automatic check_wire_packet;
        logic [DESC_W-1:0] previous_descriptors;
        begin
            @(posedge clk);
            while (!m_valid) @(posedge clk);
            // Hold the actual wire frame until the native descriptor return
            // has happened. Byte ownership must survive that earlier refund.
            previous_descriptors=owned_descriptors;
            while (owned_descriptors!=0) begin
                if (!m_valid || owned_bytes!=in_bytes)
                    $fatal(1,"wire data or buffer budget disappeared during descriptor return");
                @(posedge clk);
            end
            if (previous_descriptors!=in_descriptors || owned_bytes!=in_bytes)
                $fatal(1,"expected descriptor retirement before byte retirement");
            for (integer beat=0;beat<int'(send_words);beat=beat+1) begin
                if ($fscanf(file_handle,"%h %h %h\n",word,mask,last)!=3)
                    $fatal(1,"missing wire expectation");
                repeat (int'(hold_cycles)+1) begin
                    if ({m_valid,m_data,m_keep,m_last,m_tag}!==
                        {1'b1,word,mask,last,in_tag} || owned_bytes!=in_bytes)
                        $fatal(1,"group %0d wire beat %0d differs or lost its byte reservation",groups,beat);
                    @(posedge clk);
                end
                @(negedge clk);
                m_ready=1;
                @(posedge clk);
                if ({m_valid,m_data,m_keep,m_last,m_tag}!=={1'b1,word,mask,last,in_tag})
                    $fatal(1,"wire beat changed on final handshake");
                @(negedge clk);
                m_ready=0;
                if (!last) @(posedge clk);
            end
        end
    endtask

    task automatic exercise;
        integer required_returns;
        begin
            groups=groups+1;
            case_returns=0;
            case_output=0;
            in_valid=1;
            in_slot=SLOT_W'(groups%3);
            in_bytes=BYTE_W'(length);
            in_descriptors=DESC_W'(descriptor_count);
            in_pointer=POINTER_W'(pointer_id);
            in_tag=16'(groups);
            corrupt_ack=fault_expected[0];
            @(posedge clk);
            while (!in_ready) @(posedge clk);
            @(negedge clk);
            in_valid=0;
            if (wanted_status!=2) begin
                @(posedge clk);
                while (!q_valid) @(posedge clk);
                repeat (int'(hold_cycles)+2) begin
                    if ({q_valid,q_slot,q_run,q_epoch,q_bytes,q_pointer}!==
                        {1'b1,in_slot,3'd2,3'd4,in_bytes,in_pointer})
                        $fatal(1,"private fetch command identity changed under request stall");
                    @(posedge clk);
                end
                @(negedge clk);
                q_ready=1;
                if (receive_words==0) begin
                    @(negedge clk);
                    q_ready=0;
                end
                for (integer beat=0;beat<int'(receive_words);beat=beat+1)
                    drive_input();
            end
            if (send_words!=0)
                check_wire_packet();
            @(posedge clk);
            while (!log_valid) begin
                if (send_words==0 && m_valid)
                    $fatal(1,"invalid short or malformed record reached the wire");
                @(posedge clk);
            end
            required_returns=send_words==0 || fault_expected!=0 ? 1 : 2;
            repeat (int'(hold_cycles)+2) begin
                if ({log_valid,log_tag,log_result,log_captured,log_sent,fenced}!==
                    {1'b1,in_tag,wanted_status[3:0],wanted_capture[BYTE_W-1:0],
                     send_words!=0 ? in_bytes : BYTE_W'(0),fault_expected[0]})
                    $fatal(1,"group %0d log status=%0d captured=%0d sent=%0d expected=%0d/%0d",
                        groups,log_result,log_captured,log_sent,wanted_status,wanted_capture);
                if (case_output!=int'(send_words) || case_returns!=required_returns ||
                    owned_descriptors!=0 || owned_bytes!=(fault_expected!=0 ? in_bytes : BYTE_W'(0)))
                    $fatal(1,"group %0d resource or wire count mismatch %0d %0d %0d %0d",
                        groups,case_output,case_returns,owned_descriptors,owned_bytes);
                if (unsolicited_beats!==32'(late))
                    $fatal(1,"old fetch response was not counted exactly once");
                @(posedge clk);
            end
            @(negedge clk);
            log_ready=1;
            @(posedge clk);
            @(negedge clk);
            log_ready=0;
            transfers=transfers+case_output;
            if (fault_expected!=0 && g_ready)
                $fatal(1,"fenced route can no longer take another booking");
        end
    endtask

    initial begin
        if (!$value$plusargs("vectors=%s",vectors))
            $fatal(1,"+vectors is required");
        if ($value$plusargs("wave=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(1,tb_vector_frame_link);
        end
        file_handle=$fopen(vectors,"r");
        if (!file_handle) $fatal(1,"unable to open %s",vectors);
        repeat (3) @(negedge clk);
        rst=0;
        while (!$feof(file_handle)) begin
            fields=$fscanf(file_handle,"%h %h %h %h %h %h %h %h %h\n",
                length,descriptor_count,pointer_id,wanted_status,wanted_capture,receive_words,
                send_words,hold_cycles,fault_expected);
            if (fields==9)
                exercise();
            else if (!$feof(file_handle))
                $fatal(1,"invalid packet header after %0d tests",groups);
        end
        $fclose(file_handle);
        $display("PASS frame adapter %0d/%0d: cycles=%0d frames=%0d transfers=%0d bytes=%0d returns=%0d unsolicited=%0d",
            BUS_BYTES,MAX_BYTES,cycles,groups,transfers,total_bytes,returns,late);
        $finish;
    end
endmodule

`default_nettype wire
