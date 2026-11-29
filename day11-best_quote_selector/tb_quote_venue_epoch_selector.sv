`timescale 1ns/1ps
`default_nettype none

module tb_quote_venue_epoch_selector #(
    parameter integer INSTRUMENTS=4,
    parameter integer VENUES=4,
    localparam integer PRICE_W=10,
    localparam integer QTY_W=7,
    localparam integer TIME_W=6,
    localparam integer SEQ_W=5,
    localparam integer TAG_W=16,
    localparam integer EPOCH_W=3,
    localparam integer INST_W=$clog2(INSTRUMENTS+1),
    localparam integer VENUE_W=$clog2(VENUES+1),
    localparam integer HEALTH_W=VENUES+VENUES*EPOCH_W,
    localparam integer COMMAND_W=3+VENUE_W+INST_W+TAG_W+EPOCH_W+SEQ_W+1+2*(PRICE_W+QTY_W)+32,
    localparam integer DRIVE_W=5+2*TIME_W+COMMAND_W+INST_W+TAG_W,
    localparam integer ACK_W=TAG_W+4+VENUE_W+EPOCH_W+SEQ_W+INST_W,
    localparam integer SIDE_W=1+VENUE_W+PRICE_W+QTY_W+TIME_W+SEQ_W,
    localparam integer RESULT_W=TAG_W+4+3+TIME_W+2*VENUES+2*SIDE_W+PRICE_W+1+HEALTH_W
);
    logic clk=0;
    always #5 clk=~clk;
    logic rst=1;

    logic [TIME_W-1:0] now_tick;
    logic cmd_valid;
    wire cmd_ready;
    logic [2:0] cmd_op;
    logic [VENUE_W-1:0] cmd_venue;
    logic [INST_W-1:0] cmd_instrument;
    logic [TAG_W-1:0] cmd_tag;
    logic [EPOCH_W-1:0] cmd_epoch;
    logic [SEQ_W-1:0] cmd_sequence;
    logic cmd_present;
    logic [PRICE_W-1:0] cmd_bid_price,cmd_ask_price;
    logic [QTY_W-1:0] cmd_bid_qty,cmd_ask_qty;
    logic [31:0] cmd_crc;
    wire ack_valid;
    logic ack_ready;
    wire [TAG_W-1:0] ack_tag;
    wire [3:0] ack_code;
    wire [VENUE_W-1:0] ack_venue;
    wire [EPOCH_W-1:0] ack_epoch;
    wire [SEQ_W-1:0] ack_expected;
    wire [INST_W-1:0] ack_rows;
    wire [VENUES-1:0] venue_healthy;
    wire [VENUES*EPOCH_W-1:0] venue_epochs;

    logic query_valid;
    wire query_ready;
    logic [INST_W-1:0] query_instrument;
    logic [TIME_W-1:0] query_max_age;
    logic [TAG_W-1:0] query_tag;
    wire result_valid;
    logic result_ready;
    wire [TAG_W-1:0] result_tag;
    wire [3:0] result_code;
    wire [2:0] result_state;
    wire [TIME_W-1:0] result_tick;
    wire [VENUES-1:0] result_active,result_stale;
    wire result_bid_valid,result_ask_valid;
    wire [VENUE_W-1:0] result_bid_venue,result_ask_venue;
    wire [PRICE_W-1:0] result_bid_price,result_ask_price;
    wire [QTY_W-1:0] result_bid_qty,result_ask_qty;
    wire [TIME_W-1:0] result_bid_age,result_ask_age;
    wire [SEQ_W-1:0] result_bid_sequence,result_ask_sequence;
    wire signed [PRICE_W:0] result_spread;
    wire [VENUES-1:0] result_venue_healthy;
    wire [VENUES*EPOCH_W-1:0] result_venue_epochs;

    quote_venue_epoch_selector #(.INSTRUMENTS(INSTRUMENTS),.VENUES(VENUES),.PRICE_W(PRICE_W),
        .QTY_W(QTY_W),.TIME_W(TIME_W),.SEQ_W(SEQ_W),.TAG_W(TAG_W),.EPOCH_W(EPOCH_W)) dut (.*);

    wire [3+HEALTH_W:0] control={cmd_ready,ack_valid,query_ready,result_valid,venue_healthy,venue_epochs};
    wire [ACK_W-1:0] ack_word={ack_tag,ack_code,ack_venue,ack_epoch,ack_expected,ack_rows};
    wire [RESULT_W-1:0] result_word={
        result_tag,result_code,result_state,result_tick,result_active,result_stale,
        result_bid_valid,result_bid_venue,result_bid_price,result_bid_qty,result_bid_age,result_bid_sequence,
        result_ask_valid,result_ask_venue,result_ask_price,result_ask_qty,result_ask_age,result_ask_sequence,
        result_spread,result_venue_healthy,result_venue_epochs
    };

    integer file_handle,fields,cycles=0,commands=0,acks=0,queries=0,results=0;
    logic [DRIVE_W-1:0] drive;
    logic [3+HEALTH_W:0] expected_control;
    logic [ACK_W-1:0] expected_ack;
    logic [RESULT_W-1:0] expected_result;
    string vectors,wave;

    initial begin
        if (!$value$plusargs("vectors=%s",vectors))
            $fatal(1,"+vectors is required");
        if ($value$plusargs("wave=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(1,tb_quote_venue_epoch_selector);
        end
        file_handle=$fopen(vectors,"r");
        if (file_handle==0)
            $fatal(1,"cannot open venue test vectors: %s",vectors);
        while (!$feof(file_handle)) begin
            fields=$fscanf(file_handle,"%h %h %h %h\n",drive,expected_control,expected_ack,expected_result);
            if (fields==4) begin
                @(negedge clk);
                {rst,now_tick,cmd_valid,ack_ready,cmd_op,cmd_venue,cmd_instrument,cmd_tag,
                 cmd_epoch,cmd_sequence,cmd_present,cmd_bid_price,cmd_ask_price,cmd_bid_qty,
                 cmd_ask_qty,cmd_crc,query_valid,result_ready,query_instrument,query_max_age,query_tag}=drive;
                #1;
                if (!rst) begin
                    if (control!==expected_control)
                        $fatal(1,"cycle=%0d control actual=%h expected=%h command=%0d:%0d result=%b",
                            cycles,control,expected_control,cmd_op,cmd_tag,result_valid);
                    if (ack_valid && ack_word!==expected_ack)
                        $fatal(1,"cycle=%0d ack tag=%0d status=%0d epoch=%0d expect seq=%0d rows=%0d: %h != %h",
                            cycles,ack_tag,ack_code,ack_epoch,ack_expected,ack_rows,ack_word,expected_ack);
                    if (result_valid && result_word!==expected_result)
                        $fatal(1,"cycle=%0d query tag=%0d bid=%0d ask=%0d active=%h stale=%h: %h != %h",
                            cycles,result_tag,result_bid_price,result_ask_price,result_active,result_stale,
                            result_word,expected_result);
                    commands=commands+int'(cmd_ready && cmd_valid);
                    acks=acks+int'(ack_valid && ack_ready);
                    queries=queries+int'(query_ready && query_valid);
                    results=results+int'(result_valid && result_ready);
                end
                cycles=cycles+1;
                @(posedge clk);
            end else if (!$feof(file_handle))
                $fatal(1,"malformed vectors after %0d cycles",cycles);
        end
        $fclose(file_handle);
        if (commands<10 || acks<10 || queries<10 || results<10)
            $fatal(1,"insufficient checked native handshakes");
        $display("PASS venue epochs %0d/%0d: cycles=%0d commands=%0d acks=%0d queries=%0d results=%0d",
            INSTRUMENTS,VENUES,cycles,commands,acks,queries,results);
        $finish;
    end
endmodule

`default_nettype wire
