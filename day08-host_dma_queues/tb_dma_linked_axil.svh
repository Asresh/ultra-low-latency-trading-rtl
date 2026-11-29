// Independent wire fixtures observe the actual banked DMA + memory bus.
localparam logic [31:0] LINK_SEED = 32'hfffffffc;
bit link_case_active = 0;
integer link_mode, link_index, link_reads, link_writes, expected_reads, expected_writes;
logic [63:0] expected_araddr [0:23], expected_awaddr [0:23];
logic [7:0] expected_arlen [0:23], expected_awlen [0:23];
logic [63:0] linked_bytes [0:7];
logic [63:0] check_address [0:7], check_data [0:7];
wire [31:0] linked_peer_cq = dut.inspect_cq_tail[1];
logic [63:0] linked_read_address = 0;
wire native_bus_ar_fire = arvalid && arready;

always @(posedge clk) if (!reset && link_case_active) begin
    if (arvalid && arready && araddr < 'h5000) begin
        if (link_reads >= expected_reads ||
            {araddr,arlen} !== {expected_araddr[link_reads],expected_arlen[link_reads]})
            $fatal(1,"chain %0d unexpected AR #%0d addr=%h len=%0d expected=%h/%0d",
                   link_index,link_reads,araddr,arlen,expected_araddr[link_reads],expected_arlen[link_reads]);
        linked_read_address <= araddr;
        link_reads++;
    end
    if (awvalid && awready && awaddr < 'h5000) begin
        if (link_writes >= expected_writes ||
            {awaddr,awlen} !== {expected_awaddr[link_writes],expected_awlen[link_writes]})
            $fatal(1,"chain %0d unexpected AW #%0d addr=%h len=%0d expected=%h/%0d",
                   link_index,link_writes,awaddr,awlen,expected_awaddr[link_writes],expected_awlen[link_writes]);
        link_writes++;
    end
    if (packet_valid && link_mode != 1)
        $fatal(1,"chain %0d exposed an unplanned packet",link_index);
    if (capture_valid[0] && link_mode != 2)
        $fatal(1,"chain %0d exposed an unplanned capture",link_index);
end

task automatic peer_fence_while_held;
    logic [153:0] first_beat;
    first_beat = {packet_data,packet_keep,packet_first,packet_last,packet_tag,packet_cookie};
    memory.store_word('h5100,{`DMA_FENCE,8'b0,16'h9090,32'b0});
    memory.store_word('h5108,0);
    memory.store_word('h5110,64'h88);
    memory.store_word('h5118,0);
    write_word('h130,1);
    write_word('h138,1);
    wait (dut.inspect_cq_tail[1] == 1);
    @(negedge clk);
    if (!packet_valid || packet_bank != 0 ||
        {packet_data,packet_keep,packet_first,packet_last,packet_tag,packet_cookie} !== first_beat ||
        memory.word('h5300) !== {8'h00,`DMA_FENCE,16'h9090,32'b0})
        $fatal(1,"bank 1 peer could not finish behind held linked gather");
endtask

task automatic read_gather(input integer length,input logic [15:0] tag,
                           input logic [63:0] cookie,input bit hold);
    logic [7:0] keep;
    wait (packet_valid);
    @(negedge clk);
    if (hold) begin
        phase=2;
        peer_fence_while_held();
        block_write_response=1;
    end
    repeat (6) @(negedge clk);
    packet_ready=1;
    for (integer offset=0; offset<length; offset+=8) begin
        do @(posedge clk); while (!packet_valid);
        keep = length-offset >= 8 ? 8'hff : 8'((1 << (length-offset))-1);
        if ({packet_bank,packet_data,packet_keep,packet_first,packet_last,packet_tag,packet_cookie} !==
            {BANK_W'(0),linked_bytes[offset/8],keep,(offset==0),(length-offset<=8),tag,cookie})
            $fatal(1,"linked gather bytes differ at %0d",offset);
        @(negedge clk);
    end
    packet_ready=0;
endtask

task automatic send_scatter(input integer length,input logic [15:0] tag);
    wait (capture_valid[0]);
    @(negedge clk);
    repeat (5) begin
        if (!capture_valid[0] || capture_length[0] != 32'(length) || capture_tag[0] != tag ||
            link_writes != 0)
            $fatal(1,"linked scatter changed or wrote before accepting capture");
        @(negedge clk);
    end
    capture_ready[0]=1;
    @(negedge clk);
    capture_ready[0]=0;
    for (integer offset=0; offset<length; offset+=8) begin
        s_packet_valid[0]=1;
        s_packet_first[0]=offset==0;
        s_packet_last[0]=length-offset<=8;
        s_packet_data[0]=linked_bytes[offset/8];
        s_packet_keep[0]=length-offset>=8 ? 8'hff : 8'((1 << (length-offset))-1);
        do @(posedge clk); while (!s_packet_ready[0]);
        @(negedge clk);
        s_packet_valid[0]=0;
        repeat (offset%3) @(negedge clk);
    end
endtask

task automatic run_linked(input string path);
    integer fd, n, checked, scan, op, result, count, length, store_words, check_words, hold;
    logic [15:0] tag;
    logic [31:0] cursor,crc;
    logic [63:0] cookie,location,data,ring_slot;
    fd=$fopen(path,"r");
    if (!fd) $fatal(1,"cannot open linked fixture");
    scan=$fscanf(fd,"%d\n",n);
    if (scan!=1 || n<20) $fatal(1,"missing linked fixture descriptors");
    stage_bank(0,'h100,'h300,'h800,LINK_SEED);
    write_word('h18,'h4200);
    write_word('h2c,1);
    stage_bank('h100,'h5100,'h5300,'h5800,0);
    write_word('h12c,1);
    packet_ready=0;
    checked=0;
    for (integer test=0;test<n;test++) begin
        memory.clear_memory(8'ha6);
        scan=$fscanf(fd,"%d %d %d %h %h %h %d %d %d %d %d %d %d %h %h %d\n",
                      link_index,op,result,tag,cookie,crc,count,link_mode,length,store_words,
                      expected_reads,expected_writes,check_words,inject_read_error,inject_bad_last,hold);
        if (scan!=16 || link_index!=test || expected_reads>24 || expected_writes>24 || check_words>8)
            $fatal(1,"malformed linked vector row %0d",test);
        for (integer i=0;i<store_words;i++) begin
            scan=$fscanf(fd,"%h %h\n",location,data);
            if (scan!=2) $fatal(1,"short linked preload");
            memory.store_word(location,data);
        end
        for (integer i=0;i<expected_reads;i++) begin
            scan=$fscanf(fd,"%h %h\n",location,data);
            if (scan!=2) $fatal(1,"short expected AR list");
            expected_araddr[i]=location;
            expected_arlen[i]=data[7:0];
        end
        for (integer i=0;i<expected_writes;i++) begin
            scan=$fscanf(fd,"%h %h\n",location,data);
            if (scan!=2) $fatal(1,"short expected AW list");
            expected_awaddr[i]=location;
            expected_awlen[i]=data[7:0];
        end
        for (integer i=0;i<check_words;i++) begin
            scan=$fscanf(fd,"%h %h\n",location,data);
            if (scan!=2) $fatal(1,"short expected memory list");
            check_address[i]=location;
            check_data[i]=data;
        end
        for (integer i=0;i<length;i+=8) begin
            scan=$fscanf(fd,"%h\n",data);
            if (scan!=1) $fatal(1,"short linked packet");
            linked_bytes[i/8]=data;
        end
        link_reads=0;
        link_writes=0;
        link_case_active=1;
        cursor=LINK_SEED+32'(test);
        ring_slot=64'h300+(64'(cursor[2:0])<<5);
        if (hold) phase=1;
        write_word('h30,cursor+1'b1);
        write_word('h38,1);
        if (link_mode==1)
            read_gather(length,tag,cookie,hold==1);
        else if (link_mode==2)
            send_scatter(length,tag);

        if (inject_bad_last!='1) begin
            wait (fatal_code[0]==1);
            repeat (8) @(negedge clk);
            if (native_cq0!=cursor || dut.inspect_sq_head[0]!=cursor || link_writes!=0)
                $fatal(1,"malformed linked RLAST incorrectly committed");
        end else begin
            if (hold) begin
                phase=3;
                wait (memory.write_response_wait);
                repeat (8) @(negedge clk);
                if (native_cq0!=cursor || dut.inspect_sq_head[0]!=cursor || bvalid)
                    $fatal(1,"linked result committed before its CQ B");
                phase=4;
                block_write_response=0;
            end
            wait (native_cq0==cursor+1'b1);
            @(negedge clk);
            if (memory.word(ring_slot) !== {8'(result),8'(op),tag,32'(count)} ||
                memory.word(ring_slot+8) !== cookie || memory.word(ring_slot+16) !== {crc,32'b0} ||
                memory.word(ring_slot+24)==0)
                $fatal(1,"linked CQ %0d did not match descriptor identity, bytes or checksum",test);
            for (integer i=0;i<check_words;i++)
                if (memory.word(check_address[i]) !== check_data[i])
                    $fatal(1,"linked scatter modified wrong bytes at address %h",check_address[i]);
            write_word('h34,cursor+1'b1);
            write_word('h38,1);
        end
        if (link_reads!=expected_reads || link_writes!=expected_writes)
            $fatal(1,"linked fixture %0d observed %0d/%0d AR/AW, expected %0d/%0d",
                   test,link_reads,link_writes,expected_reads,expected_writes);
        link_case_active=0;
        checked++;
    end
    $fclose(fd);
    if (checked!=n || fatal_code[0]!=1 || !inspect_alive_peer())
        $fatal(1,"linked fixture did not reach its expected terminal state");
    reset_bus();
    if (fatal_code != 0 || dut.inspect_enabled != 0 || packet_valid || (|capture_valid))
        $fatal(1,"reset retained a failed linked plan or queue publication");
    $display("PASS linked DMA: %0d native descriptors, peer bank progress, exact AXI traces and CQ B",checked);
endtask

function automatic logic inspect_alive_peer();
    return dut.inspect_enabled[1] && dut.inspect_cq_tail[1]==1 && fatal_code[1]==0;
endfunction
