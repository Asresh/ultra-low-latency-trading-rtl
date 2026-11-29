`timescale 1ns/1ps

module tb_eth_ipv6_udp_rx;
    localparam integer LIMIT = 1024, WORDS = 65536;
    bit clk = 0, rst = 1;
    always #5 clk = ~clk;

    logic mac_valid = 0;
    wire mac_ready;
    logic [74:0] mac_beat = 0;
    wire info_valid, payload_valid, payload_first, payload_last;
    wire [639:0] info_data;
    wire [63:0] payload_data;
    wire [7:0] payload_keep;
    wire [7:0] reason = info_data[639:632];
    wire [15:0] extensions = info_data[47:32];
    wire [1:0] vlan_depth = info_data[1:0];
    wire mac_last = mac_beat[72];
    wire mac_first = mac_beat[73];
    logic [63:0] timestamp = 64'hfffffffffffffff0;
    integer ticks = 0;
    bit checking = 0, manual_info = 0, manual_payload = 0;
    logic [31:0] prng = 32'h9d5a4fef;
    wire info_ready = checking ? ticks > 68 && prng[1:0] != 0 : manual_info;
    wire payload_ready = checking ? ticks > 88 && prng[5:3] > 1 : manual_payload;

    eth_ipv6_udp_rx #(.MAX_FRAME(512),.MAX_EXT_BYTES(64)) dut (.*);

    integer expected_status [0:LIMIT-1];
    logic [639:0] expected_info [0:LIMIT-1];
    logic [63:0] expected_tick [0:LIMIT-1];
    integer start_beat [0:LIMIT-1], input_count [0:LIMIT-1];
    integer start_output [0:LIMIT-1], payload_length [0:LIMIT-1];
    logic [74:0] stimulus [0:WORDS-1];
    logic [63:0] expected_words [0:WORDS-1];
    integer frames, sent = 0, reported = 0, data_frame = -1, data_offset = 0;
    integer info_stalls = 0, mac_stalls = 0, payload_stalls = 0, data_count = 0;
    bit stalled_info = 0, stalled_payload = 0;
    logic [639:0] held_info;
    logic [73:0] held_payload;
    wire [73:0] offered_payload = {payload_first,payload_last,payload_keep,payload_data};
    string tape_path, wav_path;

    always @(posedge clk)
        if (rst) begin
            timestamp <= 64'hfffffffffffffff0;
            ticks <= 0;
            prng <= 32'h9d5a4fef;
        end else begin
            timestamp <= timestamp+1'b1;
            ticks <= ticks+1;
            prng <= {prng[30:0],prng[31]^prng[21]^prng[1]^prng[0]};
        end

    always @(posedge clk)
        if (rst || !checking) begin
            stalled_info = 0;
            stalled_payload = 0;
        end else begin
            if (mac_valid && !mac_ready)
                mac_stalls++;
            if (stalled_info && (!info_valid || info_data !== held_info))
                $fatal(1,"held IPv6 report changed");
            if (stalled_payload && (!payload_valid || offered_payload !== held_payload))
                $fatal(1,"held IPv6 payload changed");
            stalled_info = info_valid && !info_ready;
            stalled_payload = payload_valid && !payload_ready;
            held_info = info_data;
            held_payload = offered_payload;
            if (stalled_info) info_stalls++;
            if (stalled_payload) payload_stalls++;
            if (info_valid) begin
                if (reported >= frames || data_frame >= 0 || payload_valid)
                    $fatal(1,"out-of-order or unsolicited report");
                if (info_data[639:632] !== 8'(expected_status[reported]) ||
                    info_data[575:512] !== expected_tick[reported])
                    $fatal(1,"case %0d status/time: wanted %0d/%h got %0d/%h",
                           reported,expected_status[reported],expected_tick[reported],
                           reason,info_data[575:512]);
                if (reason == 0 && info_data !==
                    {expected_info[reported][639:576],expected_tick[reported],expected_info[reported][511:0]})
                    $fatal(1,"case %0d metadata mismatch: wanted %h got %h",
                           reported,expected_info[reported],info_data);
                if (info_ready) begin
                    if (payload_length[reported] != 0) begin
                        data_frame = reported;
                        data_offset = 0;
                    end
                    reported++;
                end
            end
            if (payload_valid) begin
                if (data_frame < 0)
                    $fatal(1,"payload without an accepted OK report");
                check_payload();
                if (payload_ready) begin
                    data_offset += 8;
                    if (payload_last) begin
                        data_frame = -1;
                        data_count++;
                    end
                end
            end
        end

    task automatic check_payload;
        integer left;
        logic [7:0] required_keep;
        logic [63:0] required_word;
        left = payload_length[data_frame] - data_offset;
        required_keep = left >= 8 ? 8'hff : 8'((1 << left)-1);
        required_word = expected_words[start_output[data_frame]+data_offset/8];
        if (payload_keep !== required_keep || payload_data !== required_word ||
            payload_first !== (data_offset == 0) || payload_last !== (left <= 8))
            $fatal(1,"case %0d payload mismatch at %0d: %h/%h expected %h/%h",
                   data_frame,data_offset,payload_data,payload_keep,required_word,required_keep);
    endtask

    task automatic load_vectors;
        integer fd, count, input_used, output_used;
        logic [2:0] flags;
        logic [7:0] keep;
        logic [63:0] word;
        fd = $fopen(tape_path,"r");
        if (!fd) $fatal(1,"failed to open vector tape");
        count = $fscanf(fd,"%d\n",frames);
        if (count != 1 || frames > LIMIT || frames < 5)
            $fatal(1,"bad input frame count %0d",frames);
        input_used = 0;
        output_used = 0;
        for (integer frame=0; frame<frames; frame++) begin
            count = $fscanf(fd,"%d %d %h %d\n",input_count[frame],expected_status[frame],
                           expected_info[frame],payload_length[frame]);
            if (count != 4 || input_used + input_count[frame] > WORDS ||
                output_used + (payload_length[frame]+7)/8 > WORDS)
                $fatal(1,"wrong descriptor %0d",frame);
            start_beat[frame] = input_used;
            start_output[frame] = output_used;
            for (integer i=0; i<input_count[frame]; i++) begin
                count = $fscanf(fd,"%h %h %h\n",flags,keep,word);
                if (count != 3) $fatal(1,"short input frame %0d",frame);
                stimulus[input_used++] = {flags,keep,word};
            end
            for (integer i=0; i<payload_length[frame]; i+=8) begin
                count = $fscanf(fd,"%h\n",word);
                if (count != 1) $fatal(1,"short expected output %0d",frame);
                expected_words[output_used++] = word;
            end
        end
        $fclose(fd);
    endtask

    task automatic send_frame(input integer index,input integer count);
        for (integer beat=0; beat<count; beat++) begin
            mac_beat = stimulus[start_beat[index]+beat];
            mac_valid = 1;
            do @(posedge clk); while (!mac_ready);
            if (beat == 0)
                expected_tick[index] = timestamp;
            @(negedge clk);
        end
        mac_valid = 0;
    endtask

    task automatic pulse_reset;
        @(negedge clk);
        rst = 1;
        mac_valid = 0;
        repeat (3) @(negedge clk);
        if (mac_ready || info_valid || payload_valid)
            $fatal(1,"reset exposed packet or accepted input");
        rst = 0;
    endtask

    task automatic reset_probe;
        send_frame(0,input_count[0]);
        send_frame(1,2);
        wait (info_valid);
        repeat (4) @(negedge clk);
        pulse_reset();
        repeat (12) @(negedge clk);
        if (!mac_ready || info_valid || payload_valid)
            $fatal(1,"reset leaked a held report or partial input");
        send_frame(1,input_count[1]);
        manual_info = 1;
        wait (payload_valid);
        repeat (4) @(negedge clk);
        if (!payload_first || payload_data !== expected_words[start_output[1]])
            $fatal(1,"first post-reset packet corrupted");
        pulse_reset();
        repeat (12) @(negedge clk);
        if (!mac_ready || info_valid || payload_valid)
            $fatal(1,"reset leaked an application payload");
    endtask

    initial begin
        if (!$value$plusargs("vectors=%s",tape_path))
            $fatal(1,"supply +vectors=<fixture>");
        if ($value$plusargs("waves=%s",wav_path)) begin
            $dumpfile(wav_path);
            $dumpvars(0,tb_eth_ipv6_udp_rx);
        end
        load_vectors();
        pulse_reset();
        checking = 1;
        for (integer index=0; index<frames; index++) begin
            send_frame(index,input_count[index]);
            sent++;
        end
        while (reported != frames || data_frame >= 0) @(negedge clk);
        repeat (15) @(negedge clk);
        if (!info_stalls || !payload_stalls || !mac_stalls || !data_count)
            $fatal(1,"backpressure queues were inadequately exercised");
        checking = 0;
        reset_probe();
        $display("PASS IPv6 UDP MAC: %0d reports, %0d application packets, held cycles MAC=%0d INFO=%0d DATA=%0d",
                 reported,data_count,mac_stalls,info_stalls,payload_stalls);
        $finish;
    end

    initial begin
        #2000000;
        $fatal(1,"IPv6 RX test timed out");
    end
endmodule
