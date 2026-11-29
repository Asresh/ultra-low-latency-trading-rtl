`timescale 1ns/1ps
`default_nettype none

module tb_quote_consensus_selector #(
    parameter integer INSTRUMENTS=4,
    parameter integer VENUES=4,
    localparam integer PRICE_W=10,
    localparam integer QTY_W=7,
    localparam integer TIME_W=6,
    localparam integer SEQ_W=6,
    localparam integer TAG_W=16,
    localparam integer WEIGHT_W=5,
    localparam integer INST_W=$clog2(INSTRUMENTS+1),
    localparam integer VENUE_W=$clog2(VENUES+1),
    localparam integer MID_W=PRICE_W+1,
    localparam integer SUM_W=WEIGHT_W+VENUE_W,
    localparam integer CMD_W=3+INST_W+VENUE_W+SEQ_W+2*(PRICE_W+QTY_W)+TAG_W,
    localparam integer QUERY_W=INST_W+TAG_W+16+TIME_W+PRICE_W+MID_W+VENUES+
                                VENUES*WEIGHT_W+VENUE_W+SUM_W,
    localparam integer DRIVE_W=5+TIME_W+CMD_W+QUERY_W,
    localparam integer RESULT_W=TAG_W+16+TIME_W+3+5*VENUES+VENUE_W+2*SUM_W+4*MID_W
);
    logic clk=0;
    always #5 clk=~clk;
    logic rst=1;
    logic [TIME_W-1:0] now_tick;
    logic cmd_valid;
    wire cmd_ready;
    logic [2:0] cmd_op;
    logic [INST_W-1:0] cmd_instrument;
    logic [VENUE_W-1:0] cmd_venue;
    logic [SEQ_W-1:0] cmd_sequence;
    logic [PRICE_W-1:0] cmd_bid_price,cmd_ask_price;
    logic [QTY_W-1:0] cmd_bid_qty,cmd_ask_qty;
    logic [TAG_W-1:0] cmd_tag;
    wire ack_valid;
    logic ack_ready;
    wire [3:0] ack_code;
    wire [TAG_W-1:0] ack_tag;
    logic query_valid;
    wire query_ready;
    logic [INST_W-1:0] query_instrument;
    logic [TAG_W-1:0] query_tag;
    logic [15:0] query_policy;
    logic [TIME_W-1:0] query_max_age;
    logic [PRICE_W-1:0] query_max_spread;
    logic [MID_W-1:0] query_deviation;
    logic [VENUES-1:0] query_venues;
    logic [VENUES*WEIGHT_W-1:0] query_weights;
    logic [VENUE_W-1:0] query_min_venues;
    logic [SUM_W-1:0] query_min_weight;
    wire result_valid;
    logic result_ready;
    wire [TAG_W-1:0] result_tag;
    wire [15:0] result_policy;
    wire [TIME_W-1:0] result_tick;
    wire [2:0] result_status;
    wire [VENUES-1:0] result_candidates,result_stale,result_one_sided,result_wide,result_inliers;
    wire [VENUE_W-1:0] result_inlier_count;
    wire [SUM_W-1:0] result_weight,result_inlier_weight;
    wire [MID_W-1:0] result_lower,result_median,result_upper,result_reference;

    quote_consensus_selector #(.INSTRUMENTS(INSTRUMENTS),.VENUES(VENUES),.PRICE_W(PRICE_W),
        .QTY_W(QTY_W),.TIME_W(TIME_W),.SEQ_W(SEQ_W),.TAG_W(TAG_W),.WEIGHT_W(WEIGHT_W)) dut (.*);

    wire [3:0] controls={cmd_ready,ack_valid,query_ready,result_valid};
    wire [TAG_W+3:0] acknowledgement={ack_tag,ack_code};
    wire [RESULT_W-1:0] result_word={result_tag,result_policy,result_tick,result_status,
        result_candidates,result_stale,result_one_sided,result_wide,result_inliers,
        result_inlier_count,result_weight,result_inlier_weight,
        result_lower,result_median,result_upper,result_reference};

    integer fd,fields,loops=0,commands=0,results=0,held=0;
    logic [DRIVE_W-1:0] drive;
    logic [3:0] wanted_controls;
    logic [TAG_W+3:0] wanted_ack;
    logic [RESULT_W-1:0] wanted_result;
    string fixture,wave;

    initial begin
        if (!$value$plusargs("fixture=%s",fixture))
            $fatal(1,"missing +fixture");
        if ($value$plusargs("wave=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(1,tb_quote_consensus_selector);
        end
        fd=$fopen(fixture,"r");
        if (!fd) $fatal(1,"unable to open %s",fixture);
        while (!$feof(fd)) begin
            fields=$fscanf(fd,"%h %h %h %h\n",drive,wanted_controls,wanted_ack,wanted_result);
            if (fields==4) begin
                @(negedge clk);
                {rst,now_tick,cmd_valid,ack_ready,cmd_op,cmd_instrument,cmd_venue,cmd_sequence,
                 cmd_bid_price,cmd_ask_price,cmd_bid_qty,cmd_ask_qty,cmd_tag,query_valid,result_ready,
                 query_instrument,query_tag,query_policy,query_max_age,query_max_spread,query_deviation,
                 query_venues,query_weights,query_min_venues,query_min_weight}=drive;
                #1;
                if (!rst) begin
                    if (controls!==wanted_controls)
                        $fatal(1,"edge %0d control bit mismatch %h != %h",loops,controls,wanted_controls);
                    if (ack_valid && acknowledgement!==wanted_ack)
                        $fatal(1,"edge %0d native acknowledgement mismatch %h != %h",
                            loops,acknowledgement,wanted_ack);
                    if (result_valid && result_word!==wanted_result)
                        $fatal(1,"edge %0d tag=%0d status=%0d median=%0d eligible=%h inliers=%h: %h != %h",
                            loops,result_tag,result_status,result_median,result_candidates,result_inliers,
                            result_word,wanted_result);
                    commands+=int'(ack_valid && ack_ready);
                    results+=int'(result_valid && result_ready);
                    held+=int'(result_valid && !result_ready);
                end
                loops+=1;
                @(posedge clk);
            end else if (!$feof(fd))
                $fatal(1,"malformed tape at edge %0d",loops);
        end
        $fclose(fd);
        if (!commands || !results || !held)
            $fatal(1,"fixture did not cover queued consensus");
        $display("PASS midpoint consensus %0d/%0d: cycles=%0d native_acks=%0d snapshots=%0d holds=%0d",
            INSTRUMENTS,VENUES,loops,commands,results,held);
        $finish;
    end
endmodule

`default_nettype wire
