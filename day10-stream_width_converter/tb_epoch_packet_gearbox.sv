`timescale 1ns/1ps
`default_nettype none

module tb_epoch_packet_gearbox #(
    parameter integer IN_BYTES=3,
    parameter integer OUT_BYTES=5,
    parameter integer MAX_FRAME=47,
    parameter integer SLOT_W=1,
    parameter integer SOURCE_HALF=3,
    parameter integer DEST_HALF=7
);
    localparam integer EPOCH_W=2,LIMIT=200;
    localparam integer INPUT_WORDS=(MAX_FRAME+IN_BYTES)/IN_BYTES+1;
    localparam integer OUTPUT_WORDS=(MAX_FRAME+OUT_BYTES-1)/OUT_BYTES;
    bit source_clk=0,dest_clk=0,power_reset=0,source_flush=0,dest_flush=0;
    bit dest_running=1;
    always #SOURCE_HALF source_clk=!source_clk;
    always #DEST_HALF if (dest_running) dest_clk=!dest_clk;

    logic s_valid=0,s_last=0,dest_epoch_ready=0;
    logic [8*IN_BYTES-1:0] s_data=0;
    logic [IN_BYTES-1:0] s_keep=0;
    logic [15:0] s_tag=0;
    wire s_ready,source_up,dest_up,epoch_exhausted,dest_epoch_valid,source_fault,dest_fault;
    wire [EPOCH_W-1:0] source_epoch,dest_epoch,m_epoch;
    wire [(1<<SLOT_W)-1:0] source_free_slots;
    wire report_valid,m_valid,m_first,m_last;
    wire [15:0] report_tag,report_bytes,m_tag;
    wire [2:0] report_status;
    wire [OUT_BYTES-1:0] m_keep;
    wire [8*OUT_BYTES-1:0] m_data;

    bit checking=0,stream_live=0,manual_ready=0,manual_report=1;
    logic [31:0] dst_random=32'h3c90f6ab,src_random=32'hb39a403d;
    always @(negedge dest_clk)
        dst_random<={dst_random[30:0],dst_random[31]^dst_random[20]^dst_random[1]^dst_random[0]};
    always @(negedge source_clk)
        src_random<={src_random[30:0],src_random[31]^src_random[19]^src_random[1]^src_random[0]};
    wire m_ready=checking ? stream_live && dst_random[2:0]>2 : manual_ready;
    wire report_ready=checking ? src_random[2:0]>1 : manual_report;
    epoch_packet_gearbox #(.IN_BYTES(IN_BYTES),.OUT_BYTES(OUT_BYTES),.MAX_FRAME(MAX_FRAME),
        .SLOT_W(SLOT_W),.EPOCH_W(EPOCH_W)) dut (.*);

    integer input_count[0:LIMIT-1],output_count[0:LIMIT-1];
    logic [15:0] expected_tag[0:LIMIT-1],expected_size[0:LIMIT-1];
    logic [2:0] expected_status[0:LIMIT-1];
    logic [8*IN_BYTES-1:0] input_data[0:LIMIT-1][0:INPUT_WORDS-1];
    logic [IN_BYTES-1:0] input_keep[0:LIMIT-1][0:INPUT_WORDS-1];
    logic input_last[0:LIMIT-1][0:INPUT_WORDS-1];
    logic [15:0] input_tag[0:LIMIT-1][0:INPUT_WORDS-1];
    logic [8*OUT_BYTES-1:0] expected_data[0:LIMIT-1][0:OUTPUT_WORDS-1];
    logic [OUT_BYTES-1:0] expected_keep[0:LIMIT-1][0:OUTPUT_WORDS-1];
    integer frames, source_reports=0, destination_packets=0, expected_packets=0;
    integer dest_case=0,dest_word=0,phase=0,full_edges=0,tx_stalls=0,report_stalls=0;
    integer published_frames=0,opened_frames=0;
    bit credit_due=0;
    string vectors, wave_path;
    logic source_held=0, dest_held=0;
    logic [34:0] old_report;
    localparam integer PINS_W=9*OUT_BYTES+16+2+EPOCH_W;
    logic [PINS_W-1:0] old_packet;
    wire [PINS_W-1:0] offered_packet={m_data,m_keep,m_tag,m_first,m_last,m_epoch};
    wire [34:0] offered_report={report_tag,report_bytes,report_status};

    always @(posedge source_clk or posedge dut.source_reset)
        if (dut.source_reset)
            published_frames <= 0;
        else if (dut.seal)
            published_frames <= published_frames+1;

    always @(posedge dest_clk or posedge dut.dest_reset) begin
        if (dut.dest_reset) begin
            opened_frames <= 0;
            credit_due <= 0;
        end else begin
            if (m_valid && m_first) begin
                if (opened_frames>=published_frames)
                    $fatal(1,"destination offered a frame without its published slot");
                if (m_ready)
                    opened_frames <= opened_frames+1;
            end
            if (m_valid && m_ready && m_last)
                credit_due <= 1;
            if (dut.credit_write_valid && dut.credit_write_ready && !dut.credit_input[$bits(dut.credit_input)-1]) begin
                if (!credit_due)
                    $fatal(1,"returned credit without an accepted final beat");
                credit_due <= 0;
            end
        end
    end

    always @(posedge source_clk) begin
        if (source_fault || dest_fault)
            $fatal(1,"unexpected ownership fault");
        if (!source_up)
            source_held=0;
        else begin
            if (source_held && (!report_valid || offered_report !== old_report))
                $fatal(1,"source diagnostic changed while held");
            source_held=report_valid && !report_ready;
            old_report=offered_report;
            if (checking) begin
                if (!source_free_slots) full_edges++;
                if (source_held) report_stalls++;
                if (report_valid && report_ready) begin
                    if (source_reports>=frames || offered_report !==
                        {expected_tag[source_reports],expected_size[source_reports],expected_status[source_reports]})
                        $fatal(1,"source diagnostic %0d differs from byte oracle",source_reports);
                    source_reports++;
                end
            end
        end
    end

    always @(posedge dest_clk) begin
        if (!dest_up)
            dest_held=0;
        else begin
            if (dest_held && (!m_valid || offered_packet !== old_packet))
                $fatal(1,"output changed while a committed frame was held");
            dest_held=m_valid && !m_ready;
            old_packet=offered_packet;
            if (checking && m_valid) begin
                while (dest_case<frames && !output_count[dest_case]) dest_case++;
                if (dest_case>=frames)
                    $fatal(1,"unexpected destination frame");
                check_word(dest_case,dest_word,1);
                if (m_ready) begin
                    dest_word++;
                    if (m_last) begin
                        destination_packets++;
                        dest_case++;
                        dest_word=0;
                    end
                end else tx_stalls++;
            end
        end
    end

    task automatic check_word(input integer which,index,input logic [EPOCH_W-1:0] epoch);
        if ({m_data,m_keep,m_first,m_last,m_tag,m_epoch} !==
            {expected_data[which][index],expected_keep[which][index],(index==0),
             (index+1==output_count[which]),expected_tag[which],epoch})
            $fatal(1,"native frame %0d word %0d epoch %0d payload or boundary differs",which,index,epoch);
    endtask

    task automatic read_fixture;
        integer fd,n,in_words,out_words;
        logic [8*IN_BYTES-1:0] source;
        logic [8*OUT_BYTES-1:0] destination;
        logic [IN_BYTES-1:0] keep_src;
        logic [OUT_BYTES-1:0] keep_dst;
        logic last;
        logic [15:0] tag;
        fd=$fopen(vectors,"r");
        if (!fd) $fatal(1,"could not open packet vector tape");
        n=$fscanf(fd,"%d\n",frames);
        if (n!=1 || frames<30 || frames>LIMIT)
            $fatal(1,"invalid packet count");
        for (integer i=0;i<frames;i++) begin
            n=$fscanf(fd,"%d %d %h %d %d\n",in_words,out_words,expected_tag[i],expected_size[i],expected_status[i]);
            if (n!=5 || in_words>INPUT_WORDS || out_words>OUTPUT_WORDS)
                $fatal(1,"invalid packet vectors");
            input_count[i]=in_words;
            output_count[i]=out_words;
            if (out_words) expected_packets++;
            for (integer b=0;b<in_words;b++) begin
                n=$fscanf(fd,"%h %h %d %h\n",source,keep_src,last,tag);
                if (n!=4) $fatal(1,"short native ingress vector");
                {input_data[i][b],input_keep[i][b],input_last[i][b],input_tag[i][b]}={source,keep_src,last,tag};
            end
            for (integer b=0;b<out_words;b++) begin
                n=$fscanf(fd,"%h %h\n",destination,keep_dst);
                if (n!=2) $fatal(1,"short native egress vector");
                {expected_data[i][b],expected_keep[i][b]}={destination,keep_dst};
            end
        end
        $fclose(fd);
    endtask

    task automatic send_frame(input integer index,count);
        @(negedge source_clk);
        for (integer word=0;word<count;word++) begin
            {s_valid,s_data,s_keep,s_last,s_tag}=
                {1'b1,input_data[index][word],input_keep[index][word],input_last[index][word],input_tag[index][word]};
            do @(posedge source_clk); while (!s_ready);
            @(negedge source_clk);
        end
        s_valid=0;
    endtask

    task automatic next_epoch(input logic [EPOCH_W-1:0] wanted);
        wait(dest_epoch_valid);
        @(negedge dest_clk);
        repeat (5) begin
            if (!dest_epoch_valid || dest_epoch!=wanted || source_up || s_ready || dest_up || m_valid)
                $fatal(1,"new data exposed before the generation notice");
            @(negedge dest_clk);
        end
        dest_epoch_ready=1;
        @(negedge dest_clk);
        dest_epoch_ready=0;
        wait(source_up);
        @(negedge source_clk);
        if (!dest_up || source_epoch!=wanted || dest_epoch!=wanted)
            $fatal(1,"wrong epoch established at the endpoints");
    endtask

    task automatic pop_frame(input integer index,input logic [EPOCH_W-1:0] epoch);
        for (integer word=0;word<output_count[index];word++) begin
            wait(m_valid);
            @(negedge dest_clk);
            check_word(index,word,epoch);
            manual_ready=1;
            @(negedge dest_clk);
            manual_ready=0;
        end
    endtask

    task automatic quiet_stream;
        repeat (20) begin
            @(negedge dest_clk);
            if (m_valid || dest_epoch_valid)
                $fatal(1,"a stale slot or marker escaped reset");
        end
        wait(&source_free_slots);
    endtask

    task automatic dest_soft_reset;
        dest_flush=1;
        #2;
        if (source_up || s_ready || dest_up || m_valid || report_valid)
            $fatal(1,"destination flush did not immediately fence both sides");
        dest_flush=0;
    endtask

    initial begin
        if (!$value$plusargs("vectors=%s",vectors)) $fatal(1,"pass fixture tape");
        if ($value$plusargs("wave=%s",wave_path)) begin
            $dumpfile(wave_path);
            $dumpvars(0,tb_epoch_packet_gearbox);
        end
        read_fixture();
        #1 power_reset=1;
        #32 power_reset=0;
        next_epoch(1);
        phase=1;
        checking=1;
        fork
            begin
                for (integer index=0;index<frames;index++)
                    send_frame(index,input_count[index]);
            end
            begin
                repeat(140) @(negedge dest_clk);
                stream_live=1;
            end
        join
        wait(source_reports==frames && destination_packets==expected_packets);
        quiet_stream();
        if (published_frames!=expected_packets || opened_frames!=expected_packets)
            $fatal(1,"frame reservation/publish totals differ from native output");
        checking=0;

        phase=2;
        send_frame(0,input_count[0]);
        wait(m_valid);
        @(negedge dest_clk);
        check_word(0,0,1);
        manual_ready=1;
        @(negedge dest_clk);
        manual_ready=0;
        check_word(0,1,1);
        send_frame(1,input_count[1]);
        send_frame(2,1);  // Abandon a partial source packet at the same flush.
        dest_soft_reset();
        next_epoch(2);
        send_frame(1,input_count[1]);  // Old tag, new immutable slot.
        pop_frame(1,2);
        quiet_stream();

        phase=3;
        manual_report=0;
        send_frame(0,input_count[0]);
        wait(m_valid && report_valid);
        @(negedge dest_clk);
        dest_running=0;
        source_flush=1;
        #2;
        if (m_valid || report_valid || s_ready)
            $fatal(1,"stopped peer retained an offer through flush");
        source_flush=0;
        repeat(15) @(negedge source_clk);
        if (source_up || s_ready || dest_up || dest_epoch_valid)
            $fatal(1,"source reused slots without its stopped peer");
        dest_running=1;
        manual_report=1;
        next_epoch(3);
        send_frame(2,input_count[2]);
        pop_frame(2,3);
        quiet_stream();

        phase=4;
        dest_soft_reset();
        wait(epoch_exhausted);
        repeat(14) @(negedge dest_clk);
        if (source_epoch!=3 || source_up || dest_up || dest_epoch_valid || m_valid || s_ready)
            $fatal(1,"soft flush reissued an exhausted epoch");
        power_reset=1;
        #31 power_reset=0;
        next_epoch(1);
        send_frame(1,input_count[1]);
        pop_frame(1,1);
        quiet_stream();

        phase=5;
        dest_soft_reset();
        wait(dest_epoch_valid);
        @(negedge dest_clk);
        if (dest_epoch!=2 || source_up)
            $fatal(1,"unexpected unacknowledged epoch attempt");
        source_flush=1;
        #2 source_flush=0;
        next_epoch(3);
        send_frame(0,input_count[0]);
        pop_frame(0,3);
        quiet_stream();

        if (!full_edges || !tx_stalls || !report_stalls || epoch_exhausted)
            $fatal(1,"phase coverage incomplete: full=%0d sink stall=%0d report stall=%0d",
                   full_edges,tx_stalls,report_stalls);
        $display("PASS packet epochs: %0d audited source frames, %0d checked packets, %0d full source edges, dual reset recovery",
                 source_reports,destination_packets,full_edges);
        $finish;
    end
    initial begin #2000000; $fatal(1,"packet epoch timeout"); end
endmodule
`default_nettype wire
