`timescale 1ns/1ps

module tb_dma_banked #(
    parameter integer BANKS = 3,
    parameter integer RING_LOG = 3,
    parameter integer MAX_BURST = 4
);
    localparam integer BANK_W = BANKS > 1 ? $clog2(BANKS) : 1;
    localparam integer SLOTS = 1 << RING_LOG;
    localparam integer BULK = BANKS-1;
    bit clk = 0, reset = 1;
    always #5 clk = ~clk;

    logic cfg_valid = 0, cfg_enable = 0;
    logic [BANK_W-1:0] cfg_bank = 0;
    logic [63:0] cfg_submission_base = 0, cfg_completion_base = 0;
    logic [63:0] cfg_payload_low = 0, cfg_payload_high = 0;
    logic [31:0] cfg_seed = 0, cfg_irq_delay = 0;
    logic [7:0] cfg_irq_batch = 1;
    wire cfg_ready, cfg_ack, cfg_ok;

    logic host_valid = 0;
    logic [BANK_W-1:0] host_bank = 0;
    logic [31:0] host_submit_tail = 0, host_complete_head = 0;
    wire host_ready, host_ack, host_ok;
    wire [BANKS-1:0] inspect_enabled, irq, busy;
    wire [BANKS-1:0][31:0] inspect_sq_head, inspect_sq_tail, inspect_cq_head, inspect_cq_tail;
    wire [BANKS-1:0][7:0] inspect_irq_backlog;
    logic [BANKS-1:0] irq_ack = '0;

    logic packet_ready = 0;
    wire packet_valid, packet_first, packet_last;
    wire [63:0] packet_data, packet_cookie;
    wire [7:0] packet_keep;
    wire [15:0] packet_tag;
    wire [BANK_W-1:0] packet_bank;
    wire [BANKS-1:0] capture_valid, capture_abort, s_packet_ready;
    wire [BANKS-1:0][15:0] capture_tag;
    wire [BANKS-1:0][31:0] capture_length;
    logic [BANKS-1:0] capture_ready = '0, s_packet_valid = '0;
    logic [BANKS-1:0] s_packet_first = '0, s_packet_last = '0;
    logic [BANKS-1:0][63:0] s_packet_data = '0;
    logic [BANKS-1:0][7:0] s_packet_keep = '0;

    wire arvalid, arready, rvalid, rready, rlast;
    wire [63:0] araddr, rdata, awaddr, wdata;
    wire [7:0] arlen, awlen, wstrb;
    wire [2:0] arsize, awsize;
    wire [1:0] arburst, awburst, rresp, bresp;
    wire awvalid, awready, wvalid, wready, wlast, bready;
    wire memory_bvalid;
    bit unsolicited_b = 0;
    wire bvalid = memory_bvalid || unsolicited_b;
    logic block_read_address = 0, block_write_address = 0, block_write_response = 0;
    logic [63:0] inject_read_error = '1, inject_write_error = '1, inject_bad_last = '1;
    wire [BANKS-1:0][1:0] fatal_code;
    wire axi_read_quarantined, axi_write_quarantined;
    wire [BANKS-1:0][63:0] cycles, pull_bytes, push_bytes;
    wire [BANKS-1:0][31:0] completed, rejected;

    banked_host_dma #(.BANKS(BANKS),.RING_LOG(RING_LOG),.MAX_BURST(MAX_BURST),
        .MAX_PACKET_BYTES(96),.MAX_SEGMENTS(3),.CAPTURE_TIMEOUT(24)) dut (.*);
    tb_dma_memory #(.MAX_BURST(MAX_BURST),.SEED(32'h47c3d8fd)) memory (.bvalid(memory_bvalid),.*);

    integer capture_meta = 0, capture_phase = 0, overlaps_seen = 0;
    integer observed_packet_file = 0, packets_seen = 0, packet_bytes = 0;
    string capture_path;
    logic [31:0] last_tail [0:BANKS-1];
    logic [31:0] issued [0:BANKS-1];
    localparam integer PACKET_WIDTH = 2+64+8+16+BANK_W+64;
    logic [PACKET_WIDTH-1:0] held_packet;
    bit stalled_packet = 0;
    wire [PACKET_WIDTH-1:0] packet_pins =
        {packet_first,packet_last,packet_data,packet_keep,packet_tag,packet_bank,packet_cookie};
    wire capture_zero = capture_valid[0];
    wire [31:0] cq_zero = inspect_cq_tail[0];
    wire [31:0] cq_bulk = inspect_cq_tail[BULK];

    function automatic logic [63:0] sq_base(input integer bank_id);
        sq_base = 64'h100 + 64'(bank_id)*64'h2000;
    endfunction
    function automatic logic [63:0] cq_base(input integer bank_id);
        cq_base = 64'h300 + 64'(bank_id)*64'h2000;
    endfunction
    function automatic logic [63:0] payload_base(input integer bank_id);
        payload_base = 64'h800 + 64'(bank_id)*64'h2000;
    endfunction
    function automatic logic [31:0] base_seed(input integer bank_id);
        base_seed = 32'hfffffffd + 32'(bank_id);
    endfunction
    function automatic logic [63:0] slot(input logic [63:0] base,input logic [31:0] cursor);
        slot = base + (64'(cursor & (SLOTS-1)) << 5);
    endfunction
    function automatic logic [7:0] sample(input integer salt,offset);
        sample = 8'(73*salt + 29*offset + 3*offset*offset);
    endfunction

    always @(posedge clk) begin
        if (reset) begin
            stalled_packet = 0;
            for (integer i = 0; i < BANKS; i++)
                last_tail[i] = 0;
        end else begin
            if (stalled_packet && (!packet_valid || packet_pins !== held_packet))
                $fatal(1,"egress changed an offered packet beat");
            stalled_packet = packet_valid && !packet_ready;
            held_packet = packet_pins;
            if (packet_valid && packet_ready) begin
                if (observed_packet_file)
                    $fdisplay(observed_packet_file,"%d 0x%04h 0x%016h 0x%016h 0x%02h %b %b",
                              packet_bank,packet_tag,packet_cookie,packet_data,packet_keep,packet_first,packet_last);
                for (integer i = 0; i < 8; i++)
                    if (packet_keep[i])
                        packet_bytes++;
                if (packet_last)
                    packets_seen++;
            end
            if (rvalid && rready && ((wvalid && wready) || memory.write_response_wait))
                overlaps_seen++;
            for (integer i = 0; i < BANKS; i++) begin
                if (inspect_enabled[i] && inspect_sq_head[i] !== inspect_cq_tail[i])
                    $fatal(1,"bank %0d retired only one native cursor",i);
                if (!cfg_ack && inspect_enabled[i] && inspect_cq_tail[i] !== last_tail[i] &&
                    inspect_cq_tail[i] !== last_tail[i]+1'b1 &&
                    inspect_cq_tail[i] !== base_seed(i))
                    $fatal(1,"bank %0d skipped a retirement",i);
                last_tail[i] = inspect_cq_tail[i];
            end
        end
    end

    task automatic apply_reset;
        @(negedge clk);
        reset = 1;
        capture_ready = '0;
        s_packet_valid = '0;
        packet_ready = 0;
        block_read_address = 0;
        block_write_address = 0;
        block_write_response = 0;
        unsolicited_b = 0;
        inject_read_error = '1;
        inject_write_error = '1;
        inject_bad_last = '1;
        memory.clear_memory(8'ha6);
        repeat (4) @(negedge clk);
        reset = 0;
    endtask

    task automatic configure(input integer bank_id,input bit enabled,
                             input logic [63:0] sq,cq,low,high,input bit wanted);
        @(negedge clk);
        cfg_valid = 1;
        cfg_bank = BANK_W'(bank_id);
        cfg_enable = enabled;
        cfg_seed = base_seed(bank_id);
        cfg_submission_base = sq;
        cfg_completion_base = cq;
        cfg_payload_low = low;
        cfg_payload_high = high;
        do @(posedge clk); while (!cfg_ready);
        @(negedge clk);
        cfg_valid = 0;
        // Overlap rejection can respond immediately. Local results add an edge.
        while (!cfg_ack) @(negedge clk);
        if (cfg_ok !== wanted)
            $fatal(1,"configuration result for bank %0d, expected %b got %b",bank_id,wanted,cfg_ok);
        if (wanted)
            issued[bank_id] = base_seed(bank_id);
    endtask

    task automatic enable_all;
        for (integer id = 0; id < BANKS; id++)
            configure(id,1,sq_base(id),cq_base(id),payload_base(id),payload_base(id)+64'h1200,1);
    endtask

    task automatic doorbell(input integer bank_id,input logic [31:0] tail,head,input bit wanted);
        @(negedge clk);
        host_valid = 1;
        host_bank = BANK_W'(bank_id);
        host_submit_tail = tail;
        host_complete_head = head;
        do @(posedge clk); while (!host_ready);
        @(negedge clk);
        host_valid = 0;
        if (!host_ack || host_ok !== wanted)
            $fatal(1,"doorbell result for bank %0d, expected %b got %b",bank_id,wanted,host_ok);
    endtask

    task automatic prepare(input integer bank_id,input logic [7:0] op,flags,
                           input logic [15:0] tag,input logic [31:0] length,
                           input logic [63:0] address,cookie,input logic [31:0] crc,reserved);
        logic [63:0] location;
        location = slot(sq_base(bank_id),issued[bank_id]);
        memory.store_word(location,{op,flags,tag,length});
        memory.store_word(location+8,address);
        memory.store_word(location+16,cookie);
        memory.store_word(location+24,{reserved,crc});
        issued[bank_id]++;
    endtask

    task automatic publish(input integer bank_id);
        doorbell(bank_id,issued[bank_id],inspect_cq_head[bank_id],1);
    endtask

    task automatic fill(input logic [63:0] address,input integer length,salt);
        for (integer offset = 0; offset < length; offset++)
            memory.memory[int'(address)+offset] = sample(salt,offset);
    endtask

    task automatic send_capture(input integer bank_id,length,salt,input logic [15:0] tag);
        logic [63:0] data;
        logic [7:0] keep;
        if (!capture_valid[bank_id] || capture_tag[bank_id] !== tag || capture_length[bank_id] !== 32'(length))
            $fatal(1,"wrong capture offer in bank %0d",bank_id);
        @(negedge clk);
        capture_ready[bank_id] = 1;
        @(negedge clk);
        capture_ready[bank_id] = 0;
        for (integer pos = 0; pos < length; pos += 8) begin
            data = '0;
            keep = '0;
            for (integer lane = 0; lane < 8; lane++) begin
                if (pos+lane < length) begin
                    data[8*lane+:8] = sample(salt,pos+lane);
                    keep[lane] = 1;
                end
            end
            s_packet_valid[bank_id] = 1;
            s_packet_data[bank_id] = data;
            s_packet_keep[bank_id] = keep;
            s_packet_first[bank_id] = pos == 0;
            s_packet_last[bank_id] = pos+8 >= length;
            do @(posedge clk); while (!s_packet_ready[bank_id]);
            @(negedge clk);
            s_packet_valid[bank_id] = 0;
        end
    endtask

    task automatic await_retire(input integer bank_id,input logic [31:0] tail);
        while (inspect_cq_tail[bank_id] !== tail) @(negedge clk);
        if (fatal_code[bank_id])
            $fatal(1,"unexpected fault in bank %0d",bank_id);
    endtask

    task automatic save_state(input string stage);
        integer sq_file,cq_file;
        capture_phase++;
        if (capture_meta) begin
            for (integer id = 0; id < BANKS; id++) begin
                string prefix;
                prefix = $sformatf("%s/%s-%0d",capture_path,stage,id);
                sq_file = $fopen({prefix,".sq.bin"},"wb");
                cq_file = $fopen({prefix,".cq.bin"},"wb");
                if (!sq_file || !cq_file)
                    $fatal(1,"failed to open bank capture files");
                for (integer index = 0; index < SLOTS*32; index++) begin
                    $fwrite(sq_file,"%c",memory.memory[int'(sq_base(id))+index]);
                    $fwrite(cq_file,"%c",memory.memory[int'(cq_base(id))+index]);
                end
                $fclose(sq_file);
                $fclose(cq_file);
                $fdisplay(capture_meta,"%s %0d %0d %08h %08h %08h %08h %0d",stage,id,SLOTS,
                          inspect_sq_head[id],inspect_sq_tail[id],inspect_cq_head[id],
                          inspect_cq_tail[id],fatal_code[id]);
            end
        end
    endtask

    task automatic concurrent_capture;
        integer original_reads;
        apply_reset();
        enable_all();
        // A peer's old intervals remain protected even while its engine is idle.
        configure(1,1,sq_base(1),cq_base(1),payload_base(0),payload_base(0)+64'h200,0);
        if ((1 << BANK_W) > BANKS) begin
            configure(BANKS,1,64'h100,64'h300,64'h800,64'h1800,0);
            doorbell(BANKS,0,0,0);
        end
        save_state("initial");
        fill(payload_base(1)+64'h7f8,25,9);
        fill(payload_base(BULK)+64'h8d0,17,4);
        fill(payload_base(BULK)+64'h950,11,7);
        prepare(0,2,4,16'h0100,13,payload_base(0)+64'h7f8,64'h08000001,0,0);
        prepare(0,3,0,16'h0101,0,0,64'h08000002,0,0);
        publish(0);
        if (BANKS > 2) begin
            prepare(1,1,0,16'h0200,25,payload_base(1)+64'h7f8,64'h08010001,0,0);
            publish(1);
        end
        while (!capture_valid[0]) @(negedge clk);
        configure(BULK,1,sq_base(BULK),cq_base(BULK),payload_base(BULK),payload_base(BULK)+64'h1200,1);
        prepare(BULK,4,0,16'h0300,17,payload_base(BULK)+64'h8d0,64'h08ff0001,0,0);
        prepare(BULK,3,0,16'h0301,0,0,64'h08ff0002,0,0);
        publish(BULK);
        await_retire(BULK,base_seed(BULK)+2);
        if (!capture_valid[0] || inspect_cq_tail[0] !== base_seed(0))
            $fatal(1,"bank 0 credit changed without any capture input");
        if (BANKS > 2 && (!packet_valid || packet_bank != 1 || inspect_cq_tail[1] !== base_seed(1)))
            $fatal(1,"peer work did not retire behind a held bank 1 packet");
        save_state("blocked");
        send_capture(0,13,6,16'h0100);
        await_retire(0,base_seed(0)+2);
        for (integer offset = 0; offset < 14; offset++)
            if (memory.memory[int'(payload_base(0))+32'h7f8+offset] !==
                (offset < 13 ? sample(6,offset) : 8'ha6))
                $fatal(1,"bank 0 unaligned tail write corrupted its aperture");

        prepare(BULK,1,0,16'h0302,11,payload_base(BULK)+64'h950,64'h08ff0003,0,0);
        publish(BULK);
        while (!dut.core.output_valid[BULK]) @(negedge clk);
        if (BANKS > 2 && packet_bank != 1)
            $fatal(1,"egress owner changed after peer reached the arbiter");
        packet_ready = 1;
        if (BANKS > 2)
            await_retire(1,base_seed(1)+1);
        await_retire(BULK,base_seed(BULK)+3);

        // A write-B hold owns only the physical write direction.
        prepare(0,3,0,16'h0102,0,0,64'h08000003,0,0);
        block_write_response = 1;
        publish(0);
        while (!memory.write_response_wait) @(negedge clk);
        original_reads = memory.r_count;
        prepare(BULK,4,0,16'h0303,17,payload_base(BULK)+64'h8d0,64'h08ff0004,0,0);
        publish(BULK);
        while (memory.r_count < original_reads+7) @(negedge clk);
        if (inspect_cq_tail[0] !== base_seed(0)+2 || inspect_cq_tail[BULK] !== base_seed(BULK)+3 ||
            !memory.write_response_wait || !overlaps_seen)
            $fatal(1,"write response stall either blocked read channel or moved a completion tail");
        save_state("write_hold");
        repeat (6) @(negedge clk);
        block_write_response = 0;
        await_retire(0,base_seed(0)+3);
        await_retire(BULK,base_seed(BULK)+4);
        save_state("retired");
        if (irq[0] !== 1 || irq[BULK] !== 1 || push_bytes[0] !== 13 ||
            pull_bytes[BULK] !== 11 || (BANKS > 2 && pull_bytes[1] !== 25))
            $fatal(1,"banked retirement counters differ");
        for (integer id = 0; id < BANKS; id++)
            doorbell(id,issued[id],inspect_cq_tail[id],1);
        save_state("released");
        $display("PASS banked DMA: %0d banks, %0d output packets, %0d bytes, %0d duplex beat overlaps",
                 BANKS,packets_seen,packet_bytes,overlaps_seen);
        configure(BULK,0,sq_base(BULK),cq_base(BULK),payload_base(BULK),payload_base(BULK)+64'h1200,1);
        configure(0,1,sq_base(0),cq_base(0),payload_base(BULK),payload_base(BULK)+64'h1200,1);
    endtask

    task automatic capture_abort_isolation;
        logic [63:0] completion;
        apply_reset();
        enable_all();
        prepare(0,2,0,16'h0600,8,payload_base(0),14,0,0);
        prepare(BULK,2,0,16'h0601,16,payload_base(BULK),15,0,0);
        publish(0);
        publish(BULK);
        while (!capture_valid[0] || !capture_valid[BULK]) @(negedge clk);
        capture_ready[0] = 1;
        @(negedge clk);
        capture_ready[0] = 0;
        send_capture(BULK,16,2,16'h0601);
        while (!capture_abort[0]) @(negedge clk);
        if (capture_abort[BULK])
            $fatal(1,"peer capture abort was incorrectly routed");
        await_retire(0,base_seed(0)+1);
        await_retire(BULK,base_seed(BULK)+1);
        completion = memory.word(slot(cq_base(0),base_seed(0)));
        if (completion !== 64'h0802060000000000 || push_bytes[0] != 0 || push_bytes[BULK] != 16)
            $fatal(1,"capture watchdog changed peer outcome");
    endtask

    task automatic fault_paths;
        integer prior_requests;
        apply_reset();
        enable_all();
        inject_write_error = slot(cq_base(0),base_seed(0));
        prepare(0,3,0,16'h0400,0,0,7,0,0);
        publish(0);
        while (fatal_code[0] != 2) @(negedge clk);
        if (inspect_cq_tail[0] !== base_seed(0) || axi_write_quarantined)
            $fatal(1,"failed CQ B published retirement or quarantined peer writes");
        doorbell(0,issued[0]+1,base_seed(0),0);
        configure(0,0,sq_base(0),cq_base(0),payload_base(0),payload_base(0)+64'h1200,0);
        prepare(BULK,3,0,16'h0401,0,0,9,0,0);
        publish(BULK);
        await_retire(BULK,base_seed(BULK)+1);

        // A corrupt read response poisons the ID-zero read direction, but
        // an already-issued legal write keeps its own B association.
        apply_reset();
        enable_all();
        block_write_response = 1;
        prepare(BULK,3,0,16'h0500,0,0,10,0,0);
        publish(BULK);
        while (!memory.write_response_wait) @(negedge clk);
        inject_bad_last = slot(sq_base(0),base_seed(0));
        prepare(0,3,0,16'h0501,0,0,11,0,0);
        publish(0);
        while (!axi_read_quarantined || fatal_code[0] != 1) @(negedge clk);
        prior_requests = memory.ar_count;
        prepare(BULK,3,0,16'h0502,0,0,12,0,0);
        publish(BULK);
        block_write_response = 0;
        await_retire(BULK,base_seed(BULK)+1);
        repeat (24) @(negedge clk);
        if (memory.ar_count != prior_requests || arvalid || rready || axi_write_quarantined ||
            inspect_cq_tail[0] !== base_seed(0))
            $fatal(1,"read quarantine leaked a response or stopped a legitimate write");

        apply_reset();
        enable_all();
        unsolicited_b = 1;
        @(negedge clk);
        unsolicited_b = 0;
        if (!axi_write_quarantined || axi_read_quarantined)
            $fatal(1,"unexpected B did not quarantine only the write direction");
        prepare(BULK,3,0,16'h0503,0,0,13,0,0);
        publish(BULK);
        repeat (35) @(negedge clk);
        if (!memory.ar_count || memory.aw_count || inspect_cq_tail[BULK] !== base_seed(BULK))
            $fatal(1,"unexpected B did not allow reading while fencing CQ write");
        $display("PASS banked DMA faults: isolated CQ B failure, split read/write quarantine, reset recovery");
    endtask

`include "tb_dma_cq_notify.svh"

    initial begin : test
        string wave;
        if ($value$plusargs("waves=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(1,tb_dma_banked);
            $dumpvars(1,tb_dma_banked.dut.core.memory_fabric);
        end
        if ($test$plusargs("notifications")) begin
            notification_fixture();
            $finish;
        end
        if ($value$plusargs("capture=%s",capture_path)) begin
            capture_meta = $fopen({capture_path,"/cursors.txt"},"w");
            observed_packet_file = $fopen({capture_path,"/packets.txt"},"w");
            if (!capture_meta || !observed_packet_file)
                $fatal(1,"failed to open integration capture");
        end
        concurrent_capture();
        if (capture_meta)
            $fclose(capture_meta);
        if (observed_packet_file)
            $fclose(observed_packet_file);
        observed_packet_file = 0;
        capture_meta = 0;
        if (!$test$plusargs("example-only")) begin
            capture_abort_isolation();
            fault_paths();
        end
        $finish;
    end
    initial begin
        #250000;
        $fatal(1,"banked DMA integration timeout");
    end
endmodule
