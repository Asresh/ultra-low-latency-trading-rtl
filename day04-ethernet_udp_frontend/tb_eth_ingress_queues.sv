`timescale 1ns/1ps

module tb_eth_ingress_queues #(
    parameter integer CLASSES = 3,
    parameter integer DEPTH = 2,
    parameter integer MAX_PAYLOAD = 31,
    parameter integer TOKEN_W = 8,
    parameter integer COUNTER_W = 8
);
    localparam integer CLASS_W = CLASSES > 1 ? $clog2(CLASSES) : 1;
    localparam integer SAMPLE_W = 504+460*CLASSES;
    bit clk = 0, rst = 1;
    always #5 clk = ~clk;
    logic s_info_valid,s_payload_valid,s_payload_first,s_payload_last;
    wire s_info_ready,s_payload_ready;
    logic [383:0] s_info;
    logic [63:0] s_payload_data;
    logic [7:0] s_payload_keep;
    wire [CLASSES-1:0] m_info_valid,m_payload_valid,m_payload_first,m_payload_last;
    logic [CLASSES-1:0] m_info_ready,m_payload_ready;
    wire [CLASSES-1:0][383:0] m_info,visible_info;
    wire [CLASSES-1:0][63:0] m_payload_data,visible_body;
    wire [CLASSES-1:0][7:0] m_payload_keep,visible_keep;
    logic meter_tick,admission_cfg_valid,class_snapshot;
    wire admission_cfg_ready,admission_cfg_error,admission_event;
    logic [CLASS_W-1:0] admission_cfg_class,class_index;
    logic [1:0] admission_cfg_mode;
    logic [TOKEN_W-1:0] admission_cfg_packet_cap,admission_cfg_byte_cap,
        admission_cfg_packet_refill,admission_cfg_byte_refill;
    wire [2:0] admission_result;
    wire [15:0] admission_generation;
    wire [383:0] admission_info;
    logic [3:0] class_stat_index;
    wire [63:0] class_stat_data;
    wire [31:0] class_snapshot_id;

    eth_ingress_queues #(.CLASSES(CLASSES),.DEPTH(DEPTH),.MAX_PAYLOAD(MAX_PAYLOAD),
        .TOKEN_W(TOKEN_W),.COUNTER_W(COUNTER_W)) dut (.*);
    for (genvar lane = 0; lane < CLASSES; lane++) begin : qualify
        assign visible_info[lane] = m_info_valid[lane] ? m_info[lane] : '0;
        assign visible_body[lane] = m_payload_valid[lane] ? m_payload_data[lane] : '0;
        assign visible_keep[lane] = m_payload_valid[lane] ? m_payload_keep[lane] : '0;
    end
    wire [SAMPLE_W-1:0] observed = {
        s_info_ready,s_payload_ready,admission_cfg_ready,admission_cfg_error,admission_event,
        admission_event ? admission_result : 3'd0,admission_event ? admission_info : 384'd0,
        admission_event ? admission_generation : 16'd0,
        m_info_valid,visible_info,m_payload_valid,visible_body,visible_keep,
        m_payload_first & m_payload_valid,m_payload_last & m_payload_valid,
        class_stat_data,class_snapshot_id
    };

    task automatic read_inputs(input integer fd,output integer columns);
        columns = $fscanf(fd,"%h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h",
            rst,s_info_valid,s_info,s_payload_valid,s_payload_data,s_payload_keep,
            s_payload_first,s_payload_last,m_info_ready,m_payload_ready,meter_tick,
            admission_cfg_valid,admission_cfg_class,admission_cfg_mode,admission_cfg_packet_cap,
            admission_cfg_byte_cap,admission_cfg_packet_refill,admission_cfg_byte_refill,
            class_snapshot,class_index,class_stat_index);
    endtask

    initial begin
        string input_path, expected_path;
        integer inputs,expected,columns,edges;
        logic [SAMPLE_W-1:0] reference;
        if (!$value$plusargs("input=%s",input_path) || !$value$plusargs("expected=%s",expected_path))
            $fatal(1,"pass +input and +expected");
        inputs = $fopen(input_path,"r");
        expected = $fopen(expected_path,"r");
        if (!inputs || !expected)
            $fatal(1,"could not open class queue vectors");
        repeat (3) @(negedge clk);
        read_inputs(inputs,columns);
        edges = 0;
        while (columns == 21) begin
            #1;
            if ($fscanf(expected,"%h",reference) != 1)
                $fatal(1,"missing class reference at edge %0d",edges);
            if (observed !== reference)
                $fatal(1,"class edge %0d found %h expected %h",edges,observed,reference);
            @(negedge clk);
            edges++;
            read_inputs(inputs,columns);
        end
        if (columns > 0 || !$feof(inputs) || $fscanf(expected,"%h",reference) > 0)
            $fatal(1,"invalid tail of class vectors");
        $fclose(inputs);
        $fclose(expected);
        $display("PASS class ingress cycle oracle: %0d classes, depth %0d, %0d edges",CLASSES,DEPTH,edges);
        $finish;
    end
endmodule
