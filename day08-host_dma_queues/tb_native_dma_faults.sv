`timescale 1ns/1ps

module tb_native_dma_faults;
    localparam integer BANKS=2,RING_LOG=3,MAX_BURST=4,JOURNAL_DEPTH=2,SEQ_W=4,DROP_W=3;
    localparam integer BANK_W = BANKS > 1 ? $clog2(BANKS) : 1;
    localparam integer SLOTS = 1 << RING_LOG;
    localparam integer EVENT_W=282+BANK_W,DOMAINS=2*(BANKS+1),COUNT_W=$clog2(JOURNAL_DEPTH+1);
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

    wire arvalid, arready, rready;
    wire memory_rvalid,memory_rlast;
    wire [1:0] memory_rresp;
    logic unsolicited_r=0;
    wire rvalid=memory_rvalid || unsolicited_r;
    wire rlast=unsolicited_r ? 1'b1 : memory_rlast;
    wire [1:0] rresp=unsolicited_r ? 2'b11 : memory_rresp;
    wire [63:0] araddr, rdata, awaddr, wdata;
    wire [7:0] arlen, awlen, wstrb;
    wire [2:0] arsize, awsize;
    wire [1:0] arburst, awburst, bresp;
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

    logic [31:0] run_identity=32'h31;
    logic ctl_valid=0,ctl_fabric=0,ctl_write=0,report_ready=0;
    wire ctl_ready,report_valid,report_fabric,report_write,report_exhausted;
    logic [1:0] ctl_op;
    wire [1:0] report_op;
    logic [BANK_W-1:0] ctl_bank;
    wire [BANK_W-1:0] report_bank;
    logic [31:0] ctl_run;
    wire [31:0] active_run,report_run;
    logic [SEQ_W-1:0] ctl_sequence;
    wire [SEQ_W-1:0] report_sequence;
    wire [2:0] report_status;
    wire [COUNT_W-1:0] report_count;
    wire [DROP_W-1:0] report_drops;
    wire [EVENT_W-1:0] report_payload;
    wire [DOMAINS-1:0] pending_domains,overflow_domains,exhausted_domains;

    banked_host_dma_observed #(.BANKS(BANKS),.RING_LOG(RING_LOG),.MAX_BURST(MAX_BURST),
        .MAX_PACKET_BYTES(96),.MAX_SEGMENTS(3),.CAPTURE_TIMEOUT(24),
        .JOURNAL_DEPTH(JOURNAL_DEPTH),.SEQ_W(SEQ_W),.DROP_W(DROP_W)) dut (.*);
    tb_dma_memory #(.MAX_BURST(MAX_BURST),.SEED(32'h47c3d8fd)) memory (
        .bvalid(memory_bvalid),.rvalid(memory_rvalid),.rlast(memory_rlast),.rresp(memory_rresp),.*
    );
    logic [31:0] issued [0:BANKS-1];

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

    localparam integer REPORT_W=3+2+1+1+BANK_W+32+SEQ_W+COUNT_W+DROP_W+1+EVENT_W;
    wire [REPORT_W-1:0] report_bundle={report_status,report_op,report_fabric,report_write,report_bank,
        report_run,report_sequence,report_count,report_drops,report_exhausted,report_payload};
    logic [REPORT_W-1:0] previous_report;
    bit report_held=0;
    integer capture_fd=0,trace_fd=0;
    logic [63:0] bus_tick=0;
    wire [31:0] cq_zero=inspect_cq_tail[0],cq_one=inspect_cq_tail[1];
    wire [1:0] fatal_zero=fatal_code[0],fatal_one=fatal_code[1];
    wire [2:0] detail_kind=report_payload[EVENT_W-1-:3];
    always @(posedge clk) begin
        if(reset) begin
            bus_tick<=0;
            report_held=0;
        end else begin
            if(report_held && (!report_valid || report_bundle!==previous_report))
                $fatal(1,"DMA incident report changed while the host was stalled");
            report_held=report_valid && !report_ready;
            previous_report=report_bundle;
            if(trace_fd) begin
                if(run_identity==32'h31 && rvalid && rready && rresp==2'b10)
                    $fdisplay(trace_fd,"%h 0 %h",run_identity,bus_tick);
                if(run_identity==32'h31 && bvalid && bready && bresp==2'b10)
                    $fdisplay(trace_fd,"%h 3 %h",run_identity,bus_tick);
                if(run_identity==32'h32 && rvalid && rready)
                    $fdisplay(trace_fd,"%h 1 %h",run_identity,bus_tick);
                if(unsolicited_r)
                    $fdisplay(trace_fd,"%h 2 %h",run_identity,bus_tick);
                if(unsolicited_b)
                    $fdisplay(trace_fd,"%h 4 %h",run_identity,bus_tick);
            end
            bus_tick<=bus_tick+1'b1;
        end
    end

    task automatic start_run(input integer generation);
        @(negedge clk);
        reset=1;
        run_identity=32'(generation);
        unsolicited_b=0;
        unsolicited_r=0;
        inject_read_error='1;
        inject_write_error='1;
        inject_bad_last='1;
        memory.clear_memory(8'ha6);
        repeat(4) @(negedge clk);
        reset=0;
        enable_all();
    endtask

    task automatic command(input integer op,bank,run,sequence_id,input logic fabric,write_axis);
        @(negedge clk);
        {ctl_valid,ctl_op,ctl_fabric,ctl_write,ctl_bank,ctl_run,ctl_sequence}=
            {1'b1,2'(op),fabric,write_axis,BANK_W'(bank),32'(run),SEQ_W'(sequence_id)};
        @(posedge clk);
        if(!ctl_ready) $fatal(1,"fault journal did not accept the host request");
        @(negedge clk);
        ctl_valid=0;
    endtask

    task automatic receipt(input integer status,count,sequence_id,kind);
        repeat(3) begin
            if(!report_valid || {report_status,report_count,report_sequence,report_run,report_drops,report_exhausted}!==
               {3'(status),COUNT_W'(count),SEQ_W'(sequence_id),active_run,DROP_W'(0),1'b0})
                $fatal(1,"bad fault journal result status=%0d seq=%0d count=%0d",report_status,report_sequence,report_count);
            if(kind>=0 && detail_kind!==3'(kind))
                $fatal(1,"fault reason %0d differs from %0d",detail_kind,kind);
            if(kind<0 && report_payload!=0)
                $fatal(1,"invalid fault control disclosed a payload");
            @(negedge clk);
        end
        if(capture_fd && kind>=0 && report_op==0)
            $fdisplay(capture_fd,"%h %h %h %h %h %h",report_run,report_fabric,report_write,
                      report_bank,report_sequence,report_payload);
        report_ready=1;
        @(negedge clk);
        report_ready=0;
    endtask

    string wave,capture,raw;
    initial begin
        if($value$plusargs("wave=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(0,tb_native_dma_faults);
        end
        if($value$plusargs("capture=%s",capture)) begin
            capture_fd=$fopen(capture,"w");
            if(!capture_fd) $fatal(1,"cannot open capture");
        end
        if($value$plusargs("trace=%s",raw)) begin
            trace_fd=$fopen(raw,"w");
            if(!trace_fd) $fatal(1,"cannot open AXI witness trace");
        end
        start_run('h31);
        inject_read_error=slot(sq_base(1),base_seed(1));
        prepare(1,3,0,16'h30,0,0,7,0,0);
        publish(1);
        wait(inspect_cq_tail[1]==base_seed(1)+1);
        command(0,1,'h31,0,0,0);
        inject_write_error=slot(cq_base(0),base_seed(0));
        prepare(0,3,0,16'h31,0,0,8,0,0);
        publish(0);
        wait(fatal_zero==2);
        if(axi_write_quarantined || cq_zero!=base_seed(0) || pending_domains[1:0]!=2'b10)
            $fatal(1,"owned B error did not preserve the failed CQ cursors");
        prepare(1,3,0,16'h34,0,0,11,0,0);
        publish(1);
        wait(inspect_cq_tail[1]==base_seed(1)+2);
        @(negedge clk);
        receipt(0,1,1,0);
        command(0,0,'h31,0,0,1);
        receipt(0,1,1,3);
        command(1,0,'h31,2,0,1);
        receipt(5,1,1,-1);
        command(1,0,'h31,1,0,1);
        receipt(0,1,1,3);
        if(pending_domains[1]) $fatal(1,"exact evidence acknowledgment did not advance the journal");

        start_run('h32);
        inject_bad_last=slot(sq_base(1),base_seed(1));
        prepare(1,3,0,16'h32,0,0,9,0,0);
        publish(1);
        wait(axi_read_quarantined && fatal_one==1);
        command(1,1,'h31,1,0,0);
        receipt(2,0,0,-1);
        command(0,1,'h32,0,0,0);
        receipt(0,1,1,1);
        command(1,1,'h32,1,0,0);
        receipt(0,1,1,1);
        if(!axi_read_quarantined || axi_write_quarantined || cq_one!=base_seed(1))
            $fatal(1,"evidence handling changed native read quarantine");

        start_run('h33);
        prepare(0,3,0,16'h33,0,0,10,0,0);
        publish(0);
        do @(posedge clk); while(!(awvalid && awready));
        @(negedge clk);
        {unsolicited_r,unsolicited_b}=2'b11;
        @(negedge clk);
        {unsolicited_r,unsolicited_b}=2'b00;
        if(!axi_read_quarantined || !axi_write_quarantined || pending_domains[DOMAINS-1-:2]!=2'b11 ||
           pending_domains[DOMAINS-3:0]!='0)
            $fatal(1,"ambiguous AXI faults attributed to a native bank");
        command(0,0,'h33,0,1,0);
        receipt(0,1,1,2);
        command(0,0,'h33,0,1,1);
        receipt(0,1,1,4);
        if(overflow_domains!=0 || exhausted_domains!=0 || cq_zero!=base_seed(0))
            $fatal(1,"unexpected evidence loss or phantom retirement");
        if(capture_fd) $fclose(capture_fd);
        if(trace_fd) $fclose(trace_fd);
        $display("PASS native DMA AXI fault attribution and run-fenced archive checks");
        $finish;
    end
    initial begin
        #30000;
        $fatal(1,"native DMA fault capture watchdog");
    end
endmodule
