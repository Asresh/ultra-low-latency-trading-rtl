`timescale 1ns/1ps
`include "dma_protocol.svh"

module tb_dma_axil #(
    parameter bit LINKED=0
);
    localparam integer BANKS = 3, RING_LOG = 3, BANK_W = 2, MAX_BURST = 4;
    localparam logic [1:0] OKAY = 0, SLVERR = 2, DECERR = 3;
    bit clk = 0, reset = 1;
    always #5 clk = ~clk;

    logic axil_awvalid = 0, axil_wvalid = 0, axil_bready = 0;
    logic axil_arvalid = 0, axil_rready = 0;
    logic [16:0] axil_awaddr = 0, axil_araddr = 0;
    logic [31:0] axil_wdata = 0;
    logic [3:0] axil_wstrb = 0;
    logic [2:0] axil_awprot = 0, axil_arprot = 0;
    wire axil_awready, axil_wready, axil_bvalid, axil_arready, axil_rvalid;
    wire [31:0] axil_rdata;
    wire [1:0] axil_bresp, axil_rresp;

    wire [BANKS-1:0] irq, busy, capture_valid, capture_abort, s_packet_ready;
    wire [BANKS-1:0][1:0] fatal_code;
    wire [BANKS-1:0][15:0] capture_tag;
    wire [BANKS-1:0][31:0] capture_length;
    wire axi_read_quarantined, axi_write_quarantined;
    wire packet_valid, packet_first, packet_last;
    wire [63:0] packet_data, packet_cookie;
    wire [7:0] packet_keep;
    wire [15:0] packet_tag;
    wire [BANK_W-1:0] packet_bank;
    logic packet_ready = 1'b1;
    logic [BANKS-1:0] capture_ready = '0, s_packet_valid = '0, s_packet_first = '0, s_packet_last = '0;
    logic [BANKS-1:0][63:0] s_packet_data = '0;
    logic [BANKS-1:0][7:0] s_packet_keep = '0;

    wire arvalid, arready, rvalid, rready, rlast, awvalid, awready, wvalid, wready, wlast, bvalid, bready;
    wire [63:0] araddr, rdata, awaddr, wdata;
    wire [7:0] arlen, awlen, wstrb;
    wire [2:0] arsize, awsize;
    wire [1:0] arburst, awburst, rresp, bresp;
    logic block_write_response = 0;
    wire block_read_address = 1'b0, block_write_address = 1'b0;
    logic [63:0] inject_read_error = '1, inject_write_error = '1, inject_bad_last = '1;

    logic note_ready = 0;
    wire note_valid;
    wire [BANK_W-1:0] note_bank;
    wire [15:0] note_epoch, note_vector, note_age;
    wire [2:0] note_reason;
    wire [31:0] note_head, note_first, note_tail;
    wire [RING_LOG:0] note_count, note_unreturned, note_threshold;
    wire [BANKS-1:0][15:0] current_epoch;
    wire [BANKS-1:0] epoch_exhausted,cursor_fault;

    banked_host_dma_axil #(.BANKS(BANKS),.RING_LOG(RING_LOG),.MAX_BURST(MAX_BURST),
        .MAX_PACKET_BYTES(64),.MAX_SEGMENTS(LINKED ? 3 : 2),.CAPTURE_TIMEOUT(16),
        .ENABLE_LINKED_SEGMENTS(LINKED)) dut (.*);
    tb_dma_memory #(.MAX_BURST(MAX_BURST),.SEED(32'h47c3d8fd)) memory (.*);

    wire [31:0] native_cq0 = dut.inspect_cq_tail[0];
    wire [31:0] native_sq0 = dut.inspect_sq_tail[0];
    wire [15:0] epoch0 = current_epoch[0];
    integer cfg_transfers, host_transfers, policy_transfers, ack_transfers;
    integer phase = 0;
    string vcd_path, vector_path, link_path;
    `include "tb_dma_linked_axil.svh"


    always @(posedge clk) begin
        if (reset) begin
            cfg_transfers = 0;
            host_transfers = 0;
            policy_transfers = 0;
            ack_transfers = 0;
        end else begin
            if (dut.cfg_valid && dut.cfg_ready) cfg_transfers++;
            if (dut.host_valid && dut.host_ready) host_transfers++;
            if (dut.note_cfg_valid && dut.note_cfg_ready) policy_transfers++;
            if (|dut.irq_ack) ack_transfers++;
        end
    end

    task automatic put_address(input logic [16:0] address);
        axil_awaddr = address;
        axil_awvalid = 1;
        do @(posedge clk); while (!axil_awready);
        @(negedge clk);
        axil_awvalid = 0;
        axil_awaddr = ~address;
    endtask

    task automatic put_payload(input logic [31:0] payload,input logic [3:0] strobe);
        axil_wdata = payload;
        axil_wstrb = strobe;
        axil_wvalid = 1;
        do @(posedge clk); while (!axil_wready);
        @(negedge clk);
        axil_wvalid = 0;
        axil_wdata = ~payload;
        axil_wstrb = ~strobe;
    endtask

    task automatic issue_write(input logic [16:0] address,input logic [31:0] payload,
                               input logic [3:0] strobe,input integer separation);
        @(negedge clk);
        if (separation > 0) begin
            put_address(address);
            repeat (separation) @(negedge clk);
            if (axil_awready || !axil_wready || axil_bvalid)
                $fatal(1,"AW acceptance failed to isolate pending address");
            put_payload(payload,strobe);
        end else if (separation < 0) begin
            put_payload(payload,strobe);
            repeat (-separation) @(negedge clk);
            if (!axil_awready || axil_wready || axil_bvalid)
                $fatal(1,"W acceptance failed to isolate pending data");
            put_address(address);
        end else begin
            fork
                put_address(address);
                put_payload(payload,strobe);
            join
        end
        while (!axil_bvalid) @(negedge clk);
    endtask

    task automatic finish_write(input logic [16:0] address,input logic [1:0] response,input integer hold_cycles);
        repeat (hold_cycles+1) begin
            if (!axil_bvalid || axil_bresp !== response || axil_awready || axil_wready)
                $fatal(1,"B response at %h expected %h got %h/%b",address,response,axil_bresp,axil_bvalid);
            @(negedge clk);
        end
        axil_bready = 1;
        @(negedge clk);
        axil_bready = 0;
        if (axil_bvalid)
            $fatal(1,"duplicate write response");
    endtask

    task automatic write_access(input logic [16:0] address,input logic [31:0] payload,
        input logic [3:0] strobe,input logic [1:0] response,input integer separation,input integer hold_cycles);
        issue_write(address,payload,strobe,separation);
        finish_write(address,response,hold_cycles);
    endtask

    task automatic write_word(input logic [16:0] address,input logic [31:0] payload);
        write_access(address,payload,4'hf,OKAY,0,0);
    endtask

    task automatic issue_read(input logic [16:0] address);
        @(negedge clk);
        axil_araddr = address;
        axil_arvalid = 1;
        do @(posedge clk); while (!axil_arready);
        @(negedge clk);
        axil_araddr = ~address;
        axil_arvalid = 0;
    endtask

    task automatic expect_read(input logic [16:0] address,input logic [31:0] value,
                               input logic [1:0] response,input integer hold_cycles);
        repeat (hold_cycles+1) begin
            if (!axil_rvalid || axil_rresp !== response || axil_rdata !== value || axil_arready)
                $fatal(1,"R at %h expected %h/%h got %h/%h/%b",address,value,response,
                       axil_rdata,axil_rresp,axil_rvalid);
            @(negedge clk);
        end
        axil_rready = 1;
        @(negedge clk);
        axil_rready = 0;
        if (axil_rvalid)
            $fatal(1,"duplicate read response");
    endtask

    task automatic read_word(input logic [16:0] address,input logic [31:0] value);
        issue_read(address);
        expect_read(address,value,OKAY,0);
    endtask

    task automatic stage_bank(input logic [16:0] page,input logic [31:0] sq,cq,low,seed);
        write_word(page,sq);
        write_word(page+'h08,cq);
        write_word(page+'h10,low);
        write_word(page+'h18,low+'h400);
        write_word(page+'h20,seed);
        write_word(page+'h24,1);
    endtask

    task automatic reset_bus;
        @(negedge clk);
        reset = 1;
        repeat (3) @(negedge clk);
        if (axil_awready || axil_wready || axil_bvalid || axil_arready || axil_rvalid)
            $fatal(1,"external bus exposed transactions during reset");
        reset = 0;
    endtask

    task automatic run_native;
        memory.clear_memory(8'ha6);
        read_word(17'h10000,32'h444d4138);
        read_word(17'h10004,32'h10103003);
        read_word('h94,0);
        stage_bank(0,'h100,'h300,'h800,'1);
        stage_bank('h100,'h100,'h2300,'h2800,19);
        write_access('h2c,1,4'b1110,SLVERR,2,0);
        if (cfg_transfers != 0)
            $fatal(1,"partial command reached CONFIG");
        issue_write('h2c,1,4'hf,-5);
        read_word('h54,1);
        read_word('h30,'1);
        finish_write('h2c,OKAY,5);

        write_access('h12c,1,4'hf,SLVERR,0,2);
        read_word('h154,0);
        write_word('h100,'h2100);
        write_word('h12c,1);
        read_word('h154,1);
        if (cfg_transfers != 3 || dut.inspect_enabled !== 3'b011)
            $fatal(1,"configuration isolation or retry state is wrong");

        write_word('h3c,32'h34560001);
        write_word('h40,1);
        write_access('h4c,1,4'hf,SLVERR,0,0);
        write_word('h44,1);
        write_word('h4c,1);
        if (policy_transfers != 2)
            $fatal(1,"notification policy transfer count is wrong");

        // A FENCE retires without touching payload. Last CQ write beat reaches
        // memory while B is held, so MMIO snapshots must still see the old CQ.
        phase = 1;
        memory.store_word('h1e0,{`DMA_FENCE,8'b0,16'h1234,32'b0});
        memory.store_word('h1e8,0);
        memory.store_word('h1f0,64'habbaba);
        memory.store_word('h1f8,0);
        block_write_response = 1;
        write_word('h30,0);
        write_access('h38,0,4'hf,SLVERR,-5,2);
        write_access('h38,1,4'hf,OKAY,-8,5);
        if (host_transfers != 1 || native_sq0 != 0)
            $fatal(1,"old revision reached queue or current revision did not");
        wait (memory.write_response_wait);
        phase = 2;
        write_word('h50,1);
        read_word('h94,1);
        read_word('h58,1);
        read_word('h60,'1);
        read_word('h64,0);
        read_word('h68,'1);
        read_word('h6c,'1);
        read_word('h70,1);
        read_word('h74,0);
        read_word('h194,0);
        if (note_valid || bvalid)
            $fatal(1,"CQ was published before B");

        issue_read('h6c);
        phase = 3;
        block_write_response = 0;
        wait (note_valid);
        if (native_cq0 !== 0 || note_bank !== 0 || note_vector !== 16'h3456 ||
            note_epoch !== 1 || note_first !== '1 || note_tail !== 0 || note_count !== 1 ||
            note_reason !== 3'b001 || note_unreturned !== 1)
            $fatal(1,"real commit was not observed consistently by notification");
        write_word('h50,1);
        expect_read('h6c,'1,OKAY,2);
        read_word('h60,0);
        read_word('h6c,0);
        read_word('h74,1);
        read_word('h68,'1);
        // Over-release must reject without changing the published CQ head.
        write_word('h34,1);
        write_access('h38,1,4'hf,SLVERR,0,0);
        write_word('h34,0);
        write_word('h38,1);
        write_word('h50,1);
        read_word('h68,0);

        phase = 4;
        write_access('h98,0,4'hf,SLVERR,0,0);
        write_word('h98,1);
        if (ack_transfers != 1)
            $fatal(1,"legacy interrupt ack was not a single revision-checked pulse");
        write_word('h20,5);
        write_word('h2c,0);
        read_word('h54,2);
        read_word('h30,5);
        read_word('h34,5);
        read_word('h58,1);
        if (current_epoch[0] != 2 || !note_valid || note_epoch != 1)
            $fatal(1,"native reconfiguration modified the historical held note");
        write_access('h38,1,4'hf,SLVERR,0,0);
        write_word('h50,1);
        read_word('h58,2);
        read_word('h70,2);
        @(negedge clk);
        note_ready = 1;
        @(negedge clk);
        if (note_valid)
            $fatal(1,"old report survived handshake");

        // Reset must abandon an orphan half and a held independent read/write.
        @(negedge clk);
        put_payload('hfeedface,4'hf);
        issue_read('h58);
        reset_bus();
        read_word('h54,0);
        read_word('h94,0);
        read_word('h58,0);
        write_word('h00,'h100);
        issue_write('h20,17,4'hf,1);
        reset_bus();
        read_word('h00,0);
        read_word('h20,0);
        if (note_valid || axil_bvalid || cfg_transfers != 0 || host_transfers != 0)
            $fatal(1,"reset retained an outstanding response or action");
    endtask

    task automatic run_vectors;
        integer fd, scanned, operation, separation, stall, num;
        logic [16:0] address;
        logic [31:0] value;
        logic [3:0] strobe;
        logic [1:0] response;
        fd = $fopen(vector_path,"r");
        if (!fd) $fatal(1,"could not open MMIO oracle vectors");
        num = 0;
        while (!$feof(fd)) begin
            scanned = $fscanf(fd,"%d %h %h %h %h %d %d\n",
                             operation,address,value,strobe,response,separation,stall);
            if (scanned != 7) $fatal(1,"bad oracle row %0d",num);
            case (operation)
                0: write_access(address,value,strobe,response,separation,stall);
                1: begin
                    issue_read(address);
                    expect_read(address,value,response,stall);
                end
                2: reset_bus();
                default: $fatal(1,"bad operation in oracle");
            endcase
            num++;
        end
        $fclose(fd);
        if (num < 100 || cfg_transfers || host_transfers || policy_transfers)
            $fatal(1,"insufficient vector coverage or unintended native action");
        $display("PASS AXI-Lite DMA model comparison (%0d operations)",num);
    endtask

    initial begin
        if ($value$plusargs("waves=%s",vcd_path)) begin
            $dumpfile(vcd_path);
            $dumpvars(0,tb_dma_axil);
        end
        reset_bus();
        if ($value$plusargs("linked=%s",link_path)) begin
            if (!LINKED)
                $fatal(1,"linked fixture requires the opt-in hardware");
            run_linked(link_path);
        end else if ($value$plusargs("vectors=%s",vector_path))
            run_vectors();
        else begin
            run_native();
            $display("PASS AXI-Lite DMA native control, snapshots and CQ publication");
        end
        $finish;
    end

    initial begin
        #200000;
        $fatal(1,"AXI-Lite bench timeout");
    end
endmodule
