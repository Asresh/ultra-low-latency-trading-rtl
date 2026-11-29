`timescale 1ns/1ps
`default_nettype none

module tb_eth_dual_udp_ingress;
    localparam integer LIMIT=256;
    bit clk=0,rst=1;
    always #5 clk=!clk;
    logic [63:0] timestamp=0;
    always @(posedge clk)
        timestamp <= rst ? 0 : timestamp+1'b1;
    logic mac_valid=0,info_ready=0,payload_ready=0,cfg_valid=0,commit_valid=0;
    logic [74:0] mac_beat=0;
    logic [2:0] cfg_row=0;
    logic [383:0] cfg_rule=0;
    wire mac_ready,cfg_ready,commit_ready,cfg_error,info_valid,info_ipv6,info_rule_hit;
    wire [31:0] ipv4_frames,ipv6_frames,other_frames,malformed_prefixes;
    wire [7:0] info_reason;
    wire [2:0] info_rule,active_epoch,info_epoch;
    wire [3:0] info_queue;
    wire [31:0] info_hash;
    wire [63:0] info_tick;
    wire [15:0] info_length;
    wire [639:0] info_native;
    wire payload_valid,payload_first,payload_last;
    wire [63:0] payload_data;
    wire [7:0] payload_keep;
    eth_dual_udp_ingress #(.MAX_FRAME(512),.MAX_EXT_BYTES(64),.EPOCH_W(3)) dut (.*);

    logic want_ipv6 [0:LIMIT-1], want_hit [0:LIMIT-1];
    logic [7:0] want_reason [0:LIMIT-1];
    logic [2:0] want_rule [0:LIMIT-1], want_epoch [0:LIMIT-1];
    logic [3:0] want_queue [0:LIMIT-1];
    logic [31:0] want_hash [0:LIMIT-1];
    logic [63:0] want_tick [0:LIMIT-1];
    logic [639:0] want_native [0:LIMIT-1], native_mask [0:LIMIT-1];
    integer wire_length [0:LIMIT-1], output_length [0:LIMIT-1];
    logic [63:0] expected_body [0:LIMIT-1][0:7];
    integer sent=0, consumed=0, sent4=0,sent6=0,phase=0;
    bit payload_allowed=0, info_held=0, payload_held=0;
    logic [775:0] previous_info;
    logic [73:0] previous_payload;
    wire [775:0] pinned_info={info_ipv6,info_reason,info_rule_hit,info_rule,info_queue,
                       info_hash,info_epoch,info_tick,info_length,info_native,4'b0};
    wire [73:0] pinned_payload={payload_data,payload_keep,payload_first,payload_last};
    wire denied_payload_drained = (|(dut.data_valid & dut.data_ready)) && info_reason != 0;
    string fixture,wave_path;

    always @(posedge clk) begin
        if (rst) begin
            info_held=0;
            payload_held=0;
        end else begin
            if (info_held && (!info_valid || pinned_info !== previous_info))
                $fatal(1,"a commit or arrival overwrote the stalled decision");
            if (payload_held && (!payload_valid || pinned_payload !== previous_payload))
                $fatal(1,"application payload changed while held");
            if (payload_valid && (!payload_allowed || info_valid))
                $fatal(1,"policy disclosed a denied or unreported payload");
            info_held=info_valid && !info_ready;
            payload_held=payload_valid && !payload_ready;
            previous_info=pinned_info;
            previous_payload=pinned_payload;
        end
    end

    task automatic write_rule(input integer fd);
        integer scanned,row;
        logic [383:0] value;
        logic invalid;
        scanned=$fscanf(fd,"%d %h %d\n",row,value,invalid);
        if (scanned!=3) $fatal(1,"bad policy row vector");
        @(negedge clk);
        {cfg_valid,cfg_row,cfg_rule}={1'b1,3'(row),value};
        @(posedge clk);
        if (!cfg_ready) $fatal(1,"policy write was not accepted");
        @(negedge clk);
        cfg_valid=0;
        if (cfg_error !== invalid)
            $fatal(1,"policy write disposition mismatch");
    endtask

    task automatic publish(input integer fd);
        integer scanned;
        logic [2:0] epoch;
        logic invalid;
        scanned=$fscanf(fd,"%d %d\n",epoch,invalid);
        if (scanned!=2) $fatal(1,"bad commit vector");
        @(negedge clk);
        commit_valid=1;
        @(posedge clk);
        if (!commit_ready) $fatal(1,"policy commit was not accepted");
        @(negedge clk);
        commit_valid=0;
        if ({active_epoch,cfg_error} !== {epoch,invalid})
            $fatal(1,"policy commit mismatch epoch=%0d/%0d error=%b/%b",active_epoch,epoch,cfg_error,invalid);
    endtask

    task automatic send_frame(input integer fd);
        integer scanned,index,beats;
        logic [2:0] flags;
        logic [7:0] keep;
        logic [63:0] data;
        scanned=$fscanf(fd,"%d %d",index,beats);
        if (scanned!=2 || index!=sent || index>=LIMIT)
            $fatal(1,"bad frame sequence");
        scanned=$fscanf(fd,"%d %d %d %d %d %h %d %d %h %h %d\n",
                        want_ipv6[index],want_reason[index],want_hit[index],want_rule[index],
                        want_queue[index],want_hash[index],want_epoch[index],wire_length[index],
                        want_native[index],native_mask[index],output_length[index]);
        if (scanned!=11) $fatal(1,"missing expected frame fields");
        @(negedge clk);
        for (integer i=0;i<beats;i++) begin
            scanned=$fscanf(fd,"%h %h %h\n",flags,keep,data);
            if (scanned!=3) $fatal(1,"short MAC input");
            mac_valid=1;
            mac_beat={flags,keep,data};
            do @(posedge clk); while (!mac_ready);
            if (i==0)
                want_tick[index]=timestamp;
            @(negedge clk);
        end
        mac_valid=0;
        for (integer i=0;i<output_length[index];i+=8) begin
            scanned=$fscanf(fd,"%h\n",data);
            if (scanned!=1) $fatal(1,"missing expected application byte word");
            expected_body[index][i/8]=data;
        end
        sent++;
        if (want_ipv6[index]) sent6++;
        else sent4++;
    endtask

    task automatic receive(input integer fd);
        integer scanned,index,length;
        logic [7:0] keep;
        scanned=$fscanf(fd,"%d\n",index);
        if (scanned!=1 || index!=consumed || index>=sent)
            $fatal(1,"bad report sequence %0d",index);
        wait(info_valid);
        @(negedge clk);
        repeat (2+index%3) @(negedge clk);
        if ({info_ipv6,info_reason,info_rule_hit,info_rule,info_queue,info_hash,info_epoch,info_tick} !==
            {want_ipv6[index],want_reason[index],want_hit[index],want_rule[index],want_queue[index],
             want_hash[index],want_epoch[index],want_tick[index]})
            $fatal(1,"frame %0d result mismatch family/reason/row/queue/hash/epoch/tick=%0d/%0d/%0d/%0d/%h/%0d/%0d",
                   index,info_ipv6,info_reason,info_rule,info_queue,info_hash,info_epoch,info_tick);
        if ((info_native & native_mask[index]) !== (want_native[index] & native_mask[index]) ||
            (wire_length[index]>=0 && info_length !== 16'(wire_length[index])))
            $fatal(1,"frame %0d changed native metadata",index);
        info_ready=1;
        @(negedge clk);
        info_ready=0;
        length=output_length[index];
        payload_allowed=length!=0;
        for (integer offset=0;offset<length;offset+=8) begin
            wait(payload_valid);
            @(negedge clk);
            for (integer n=0;n<1+(index+offset)%4;n++) @(negedge clk);
            keep=length-offset>=8 ? 8'hff : 8'((1<<(length-offset))-1);
            if ({payload_data,payload_keep,payload_first,payload_last} !==
                {expected_body[index][offset/8],keep,(offset==0),(length-offset<=8)})
                $fatal(1,"frame %0d output byte mismatch at offset %0d",index,offset);
            payload_ready=1;
            @(negedge clk);
            payload_ready=0;
        end
        payload_allowed=0;
        consumed++;
    endtask

    initial begin
        integer fd,scanned;
        string opcode;
        if (!$value$plusargs("vectors=%s",fixture))
            $fatal(1,"pass test fixture path");
        if ($value$plusargs("wave=%s",wave_path)) begin
            $dumpfile(wave_path);
            $dumpvars(0,tb_eth_dual_udp_ingress);
        end
        fd=$fopen(fixture,"r");
        if (!fd) $fatal(1,"could not open fixture");
        repeat(4) @(negedge clk);
        rst=0;
        while (!$feof(fd)) begin
            scanned=$fscanf(fd,"%s",opcode);
            if (scanned!=1) $fatal(1,"short control record");
            case (opcode)
                "P": write_rule(fd);
                "C": publish(fd);
                "F": send_frame(fd);
                "R": receive(fd);
                "H": begin
                    wait(info_valid);
                    @(negedge clk);
                    phase=1;
                end
                "Q": begin
                    repeat(32) @(negedge clk);
                    if (sent!=consumed || ipv4_frames!=32'(sent4) || ipv6_frames!=32'(sent6) ||
                        info_valid || payload_valid || other_frames || malformed_prefixes)
                        $fatal(1,"unexpected frame, missing retirement or count mismatch");
                    $display("PASS dual-stack native ingress: %0d independent pin reports (%0d IPv4, %0d IPv6)",
                             consumed,sent4,sent6);
                end
                "Z": begin
                    if (!info_valid || info_ready)
                        $fatal(1,"no report held at reset");
                    rst=1;
                    repeat(3) @(negedge clk);
                    if (mac_ready || info_valid || payload_valid || active_epoch!=0 ||
                        ipv4_frames!=0 || ipv6_frames!=0)
                        $fatal(1,"reset leaked an old decision");
                    rst=0;
                    repeat(20) @(negedge clk);
                    if (!mac_ready || info_valid || payload_valid)
                        $fatal(1,"old packet reappeared after reset");
                    $fclose(fd);
                    $finish;
                end
                default: $fatal(1,"unknown fixture command %s",opcode);
            endcase
        end
    end
    initial begin #1000000; $fatal(1,"dual-stack ingress timeout"); end
endmodule
`default_nettype wire
