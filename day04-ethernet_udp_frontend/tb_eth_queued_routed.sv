`timescale 1ns/1ps

module tb_eth_queued_routed;
    localparam integer CLASSES = 3;
    localparam integer FRAME_W = 8*256;
    bit clk = 0, rst = 1;
    always #5 clk = ~clk;

    logic mac_rx_valid = 0;
    wire mac_rx_ready;
    logic [74:0] mac_rx_beat;
    logic rule_write_valid = 0, rule_commit_valid = 0;
    wire rule_write_ready, rule_commit_ready;
    logic [2:0] rule_write_index;
    logic [255:0] rule_write_data;
    wire [7:0] rule_epoch;
    wire [CLASSES-1:0] rx_info_valid,rx_payload_valid,rx_payload_first,rx_payload_last;
    logic [CLASSES-1:0] rx_info_ready = '0,rx_payload_ready = '0;
    wire [CLASSES-1:0][383:0] rx_info_data;
    wire [CLASSES-1:0][63:0] rx_payload_data;
    wire [CLASSES-1:0][7:0] rx_payload_keep;
    logic meter_tick = 0, admission_cfg_valid = 0, class_snapshot = 0;
    wire admission_cfg_ready,admission_cfg_error,admission_event;
    logic [1:0] admission_cfg_class,admission_cfg_mode,class_index;
    logic [15:0] admission_cfg_packet_cap,admission_cfg_byte_cap;
    logic [15:0] admission_cfg_packet_refill,admission_cfg_byte_refill;
    wire [2:0] admission_result;
    wire [15:0] admission_generation;
    wire [383:0] admission_info;
    logic [3:0] class_stat_index;
    wire [63:0] class_stat_data;
    wire [31:0] class_snapshot_id;
    wire [15:0] observed_id = admission_info[31:16];
    wire [7:0] observed_class = admission_info[375:368];

    eth_queued_routed_frontend #(
        .CLASSES(CLASSES),.CLASS_DEPTH(2),.MAX_FRAME(256),.MAX_PAYLOAD(96),.ROUTE_ROWS(3)
    ) dut (
        .mac_tx_valid(),.mac_tx_ready(1'b1),.mac_tx_beat(),.mac_tx_source(),
        .tx_desc_valid(2'b00),.tx_desc_ready(),.tx_desc_data(640'd0),.tx_allow_multicast(2'b00),
        .tx_require_current_epoch(2'b00),.tx_payload_valid(2'b00),.tx_payload_ready(),
        .tx_payload_data(128'd0),.tx_payload_keep(16'd0),.tx_payload_first(2'b00),.tx_payload_last(2'b00),
        .tx_status_valid(),.tx_status_ready(1'b1),.tx_status_data(),.tx_status_next_hop(),
        .tx_status_route_row(),.tx_status_epoch(),
        .cfg_valid(1'b0),.cfg_ready(),.cfg_row(2'd0),.cfg_enabled(1'b0),.cfg_tagged(1'b0),
        .cfg_vid(12'd0),.cfg_network(32'd0),.cfg_prefix(6'd0),.cfg_reject(1'b0),.cfg_gateway(32'd0),
        .cfg_error(),.commit_valid(1'b0),.commit_ready(),.active_epoch(),
        .status_snapshot(1'b0),.status_index(5'd0),.status_read_data(),.status_snapshot_id(),.*
    );
    wire [1:0] bulk_occupancy = dut.ingress.occupancy[0];
    wire [15:0] packet_credits = dut.ingress.queue[1].packets_available;
    wire [15:0] byte_credits = dut.ingress.queue[1].bytes_available;

    integer admissions = 0, expected_admissions = 0;
    integer events_file, meta_file, body_file;
    logic [2:0] last_admission;
    logic [CLASSES-1:0] held_info = '0, held_body = '0;
    logic [CLASSES-1:0][383:0] info_before;
    logic [CLASSES-1:0][73:0] body_before;
    integer info_seen [0:CLASSES-1], body_seen [0:CLASSES-1];
    always @(posedge clk) begin
        if (!rst) begin
            if (admission_event) begin
                admissions++;
                last_admission = admission_result;
                $fdisplay(events_file,"%0d %096h %04h",admission_result,admission_info,admission_generation);
            end
            for (integer lane = 0; lane < CLASSES; lane++) begin
                if (held_info[lane] && (!rx_info_valid[lane] || rx_info_data[lane] !== info_before[lane]))
                    $fatal(1,"class %0d revised held metadata",lane);
                if (held_body[lane] && (!rx_payload_valid[lane] ||
                    {rx_payload_first[lane],rx_payload_last[lane],rx_payload_keep[lane],rx_payload_data[lane]} !==
                    body_before[lane]))
                    $fatal(1,"class %0d revised held payload",lane);
                held_info[lane] = rx_info_valid[lane] && !rx_info_ready[lane];
                held_body[lane] = rx_payload_valid[lane] && !rx_payload_ready[lane];
                info_before[lane] = rx_info_data[lane];
                body_before[lane] = {rx_payload_first[lane],rx_payload_last[lane],rx_payload_keep[lane],rx_payload_data[lane]};
                if (rx_info_valid[lane] && rx_info_ready[lane]) begin
                    info_seen[lane]++;
                    $fdisplay(meta_file,"%0d %096h",lane,rx_info_data[lane]);
                end
                if (rx_payload_valid[lane] && rx_payload_ready[lane]) begin
                    body_seen[lane]++;
                    $fdisplay(body_file,"%0d %016h %02h %b %b",lane,rx_payload_data[lane],rx_payload_keep[lane],
                              rx_payload_first[lane],rx_payload_last[lane]);
                end
            end
        end
    end

    task automatic send_frame(input logic [FRAME_W-1:0] raw,input integer size,input bit bad);
        logic [63:0] data;
        logic [7:0] keep;
        bit last;
        for (integer position = 0; position < size; position += 8) begin
            @(negedge clk);
            data = raw[position*8+:64];
            keep = size-position >= 8 ? 8'hff : 8'((1 << (size-position))-1);
            last = size-position <= 8;
            mac_rx_beat = {bad && last,position == 0,last,keep,data};
            mac_rx_valid = 1;
            do @(posedge clk); while (!mac_rx_ready);
        end
        @(negedge clk);
        mac_rx_valid = 0;
    endtask

    task automatic setup_rule(input integer index,input logic [255:0] word);
        @(negedge clk);
        rule_write_index = 3'(index);
        rule_write_data = word;
        rule_write_valid = 1;
        do @(posedge clk); while (!rule_write_ready);
        @(negedge clk);
        rule_write_valid = 0;
    endtask

    task automatic set_admission(input integer index,mode,input logic [64:0] limits);
        @(negedge clk);
        admission_cfg_class = 2'(index);
        admission_cfg_mode = 2'(mode);
        {admission_cfg_packet_cap,admission_cfg_byte_cap,
         admission_cfg_packet_refill,admission_cfg_byte_refill} = limits[63:0];
        admission_cfg_valid = 1;
        do @(posedge clk); while (!admission_cfg_ready);
        @(negedge clk);
        admission_cfg_valid = 0;
        if (admission_cfg_error !== limits[64])
            $fatal(1,"unexpected policy configuration outcome");
    endtask

    task automatic expect_event(input integer code);
        expected_admissions++;
        while (admissions < expected_admissions) @(negedge clk);
        if (admissions != expected_admissions || int'(last_admission) != code)
            $fatal(1,"wired admission %0d mismatch got %0d expected %0d",
                   expected_admissions,last_admission,code);
    endtask

    task automatic expect_output(input integer lane,frames,beats);
        do @(negedge clk); while (info_seen[lane] < frames || body_seen[lane] < beats);
        if (info_seen[lane] != frames || body_seen[lane] != beats)
            $fatal(1,"unexpected output counts for class %0d",lane);
    endtask

    initial begin : scenario
        string folder, wave;
        integer vectors, fields, op, a, b;
        logic [FRAME_W-1:0] value;
        if (!$value$plusargs("vectors=%s",folder))
            $fatal(1,"supply vectors directory");
        if ($value$plusargs("waves=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(1,tb_eth_queued_routed);
            $dumpvars(1,tb_eth_queued_routed.dut.ingress);
        end
        vectors = $fopen({folder,"/actions.txt"},"r");
        events_file = $fopen({folder,"/events.txt"},"w");
        meta_file = $fopen({folder,"/metadata.txt"},"w");
        body_file = $fopen({folder,"/payload.txt"},"w");
        if (!vectors || !events_file || !meta_file || !body_file)
            $fatal(1,"could not open native fixture streams");
        for (integer lane = 0; lane < CLASSES; lane++) begin
            info_seen[lane] = 0;
            body_seen[lane] = 0;
        end
        repeat (4) @(negedge clk);
        rst = 0;
        fields = $fscanf(vectors,"%d %d %d %h",op,a,b,value);
        while (fields == 4) begin
            case (op)
                1: setup_rule(a,value[255:0]);
                2: begin
                    @(negedge clk);
                    rule_commit_valid = 1;
                    do @(posedge clk); while (!rule_commit_ready);
                    @(negedge clk);
                    rule_commit_valid = 0;
                end
                3: set_admission(a,b,value[64:0]);
                4: send_frame(value,a,b != 0);
                5: expect_event(a);
                6: begin
                    @(negedge clk);
                    {rx_info_ready,rx_payload_ready} = {3'(a),3'(b)};
                end
                7: begin
                    @(negedge clk);
                    class_snapshot = 1;
                    @(negedge clk);
                    class_snapshot = 0;
                end
                8: begin
                    {class_index,class_stat_index} = {2'(a),4'(b)};
                    #1;
                    if (class_stat_data !== value[63:0])
                        $fatal(1,"snapshot class %0d index %0d expected %0d got %0d",
                               a,b,value[63:0],class_stat_data);
                end
                9: expect_output(a,b,integer'(value));
                10: begin
                    @(negedge clk);
                    meter_tick = 1;
                    repeat (a) @(negedge clk);
                    meter_tick = 0;
                end
                11: repeat (a) @(negedge clk);
                12: begin
                    while (!dut.ingress.in_body) @(negedge clk);
                    if (dut.ingress.body_remaining <= 16)
                        $fatal(1,"configuration test requires an in-progress multibeat frame");
                    set_admission(a,b,value[64:0]);
                end
                default: $fatal(1,"unknown queued routed stimulus action");
            endcase
            fields = $fscanf(vectors,"%d %d %d %h",op,a,b,value);
        end
        if (fields > 0 || !$feof(vectors))
            $fatal(1,"unrecognized native fixture input");
        repeat (8) @(negedge clk);
        if (admissions != expected_admissions || |rx_info_valid || |rx_payload_valid)
            $fatal(1,"unconsumed native metadata or payload");
        $fclose(vectors);
        $fclose(events_file);
        $fclose(meta_file);
        $fclose(body_file);
        $display("PASS queued routed integration: %0d admission events and %0d snapshots",
                 admissions,class_snapshot_id);
        $finish;
    end
    initial begin #600000; $fatal(1,"queued routed integration timeout"); end
endmodule
