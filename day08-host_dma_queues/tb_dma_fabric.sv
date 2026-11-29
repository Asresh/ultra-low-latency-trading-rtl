`timescale 1ns/1ps

module tb_dma_fabric #(parameter integer BANKS = 3);
    bit clk = 0;
    always #5 clk = ~clk;
    logic reset = 1;
    logic [BANKS-1:0] bank_arvalid, bank_awvalid, bank_rready, bank_bready, bank_wvalid, bank_wlast;
    wire [BANKS-1:0] bank_arready, bank_rvalid, bank_awready, bank_wready, bank_bvalid;
    logic [BANKS-1:0][63:0] bank_araddr, bank_awaddr, bank_wdata;
    logic [BANKS-1:0][7:0] bank_arlen, bank_awlen, bank_wstrb;
    logic arready, rvalid, rlast, awready, wready, bvalid;
    wire arvalid, rready, awvalid, wvalid, wlast, bready, read_quarantined, write_quarantined;
    wire [63:0] araddr, awaddr, wdata;
    wire [7:0] arlen, awlen, wstrb;

    dma_axi_bank_mux #(.BANKS(BANKS)) dut (.*);

    localparam integer SAMPLE_W = 5*BANKS+3*(64+8+1)+5;
    wire [SAMPLE_W-1:0] actual = {
        bank_arready,bank_rvalid,bank_awready,bank_wready,bank_bvalid,
        arvalid, arvalid ? araddr : 64'd0, arvalid ? arlen : 8'd0,rready,
        awvalid, awvalid ? awaddr : 64'd0, awvalid ? awlen : 8'd0,
        wvalid, wvalid ? wdata : 64'd0, wvalid ? wstrb : 8'd0,wlast,
        bready,read_quarantined,write_quarantined
    };
    initial begin
        string input_path, expected_path;
        integer inputs, expected, fields, edge_count;
        logic [SAMPLE_W-1:0] reference;
        if (!$value$plusargs("input=%s",input_path) || !$value$plusargs("expected=%s",expected_path))
            $fatal(1,"pass +input and +expected");
        inputs = $fopen(input_path,"r");
        expected = $fopen(expected_path,"r");
        if (!inputs || !expected)
            $fatal(1,"failed to open vectors");
        repeat (3) @(negedge clk);
        edge_count = 0;
        fields = $fscanf(inputs,"%h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h",
                         reset,bank_arvalid,bank_araddr,bank_arlen,bank_rready,
                         bank_awvalid,bank_awaddr,bank_awlen,bank_wvalid,bank_wdata,bank_wstrb,bank_wlast,
                         bank_bready,arready,awready,wready,rvalid,rlast,bvalid);
        while (fields == 19) begin
            #1;
            if ($fscanf(expected,"%h",reference) != 1)
                $fatal(1,"missing expected pins at edge %0d",edge_count);
            if (actual !== reference)
                $fatal(1,"fabric edge %0d expected %h, got %h",edge_count,reference,actual);
            @(negedge clk);
            edge_count++;
            fields = $fscanf(inputs,"%h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h",
                             reset,bank_arvalid,bank_araddr,bank_arlen,bank_rready,
                             bank_awvalid,bank_awaddr,bank_awlen,bank_wvalid,bank_wdata,bank_wstrb,bank_wlast,
                             bank_bready,arready,awready,wready,rvalid,rlast,bvalid);
        end
        if (fields > 0 || !$feof(inputs) || $fscanf(expected,"%h",reference) > 0)
            $fatal(1,"unexpected data at end of fabric vectors");
        $fclose(inputs);
        $fclose(expected);
        $display("PASS banked AXI fabric cycle oracle: %0d banks, %0d edges",BANKS,edge_count);
        $finish;
    end
endmodule
