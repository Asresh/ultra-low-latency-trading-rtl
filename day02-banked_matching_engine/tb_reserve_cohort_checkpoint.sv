`timescale 1ns/1ps
`default_nettype none

module tb_reserve_cohort_checkpoint #(
    parameter integer BANKS=3, PRICE_LEVELS=8, ORDER_SLOTS=4,
    parameter integer QTY_W=8, OWNER_W=4, TAG_W=12, SEQ_W=5,
    parameter integer CMD_DEPTH=2, EVENT_DEPTH=2, REV_W=8
);
    localparam integer ID_W=16;
    localparam integer B=$clog2(BANKS+1), P=$clog2(PRICE_LEVELS+1), C=$clog2(ORDER_SLOTS+1);
    localparam integer TOTAL=$clog2(BANKS*ORDER_SLOTS+1), SUM_W=QTY_W+C;
    localparam integer COMMAND_W=8+C+P+3*QTY_W+OWNER_W;
    localparam integer RESULT_W=11+2*C+P+5*QTY_W+OWNER_W+2*SUM_W;
    localparam integer ROW_W=C+1+P+3*QTY_W+OWNER_W;
    localparam integer REPLY_W=B+TAG_W+2*SEQ_W+C+RESULT_W;
    localparam integer FRAME_W=2+B+C+REV_W+ROW_W+32;
    localparam integer DONE_W=ID_W+BANKS+1+4+4+B+TOTAL+32;

    logic clk=0,rst=1;
    always #5 clk=~clk;
    logic s_valid=0,m_ready=0;
    wire s_ready,m_valid;
    logic [B-1:0] s_bank;
    logic [TAG_W-1:0] s_tag;
    logic [COMMAND_W-1:0] s_command;
    wire [B-1:0] m_bank;
    wire [TAG_W-1:0] m_tag;
    wire [SEQ_W-1:0] m_command_sequence,m_event_sequence;
    wire [C-1:0] m_order_id;
    wire [RESULT_W-1:0] m_result;
    logic start_valid=0,start_restore;
    wire start_ready;
    logic [ID_W-1:0] start_id;
    logic [BANKS-1:0] start_mask;
    logic [BANKS*REV_W-1:0] start_revisions;
    wire [BANKS-1:0] frozen,prepared_banks;
    wire [BANKS*REV_W-1:0] revisions;

    logic image_valid=0,export_ready=0;
    wire image_ready,export_valid;
    logic [ID_W-1:0] image_id;
    wire [ID_W-1:0] export_id;
    logic [1:0] image_kind;
    wire [1:0] export_kind;
    logic [B-1:0] image_bank;
    wire [B-1:0] export_bank;
    logic [C-1:0] image_index;
    wire [C-1:0] export_index;
    logic [REV_W-1:0] image_revision;
    wire [REV_W-1:0] export_revision;
    logic [ROW_W-1:0] image_row;
    wire [ROW_W-1:0] export_row;
    logic [31:0] image_crc;
    wire [31:0] export_crc;
    wire restore_waiting,decision_ready,atomic_publish;
    logic decision_valid=0,decision_publish;
    logic [ID_W-1:0] decision_id;
    wire done_valid,done_restore;
    logic done_ready=0;
    wire [ID_W-1:0] done_id;
    wire [BANKS-1:0] done_mask;
    wire [3:0] done_status,done_native_reason,phase;
    wire [B-1:0] done_bank;
    wire [TOTAL-1:0] done_rows;
    wire [31:0] done_crc,foreign_records,foreign_decisions;
    reserve_cohort_checkpoint #(
        .BANKS(BANKS),.PRICE_LEVELS(PRICE_LEVELS),.ORDER_SLOTS(ORDER_SLOTS),.QTY_W(QTY_W),
        .OWNER_W(OWNER_W),.TAG_W(TAG_W),.SEQ_W(SEQ_W),.CMD_DEPTH(CMD_DEPTH),.EVENT_DEPTH(EVENT_DEPTH),
        .ID_W(ID_W),.REV_W(REV_W)
    ) dut (.*);

    wire [REPLY_W-1:0] ordinary_bus={m_bank,m_tag,m_command_sequence,m_event_sequence,m_order_id,m_result};
    wire [FRAME_W-1:0] export_frame={export_kind,export_bank,export_index,export_revision,export_row,export_crc};
    wire [DONE_W-1:0] done_bus={done_id,done_mask,done_restore,done_status,done_native_reason,
                               done_bank,done_rows,done_crc};
    wire [BANKS*C-1:0] live_orders;
    for (genvar lane=0; lane<BANKS; lane++) begin : active_probe
        assign live_orders[lane*C+:C]=dut.native_book.banks[lane].book.live_count;
    end
    localparam integer ARCHIVE_CEILING=BANKS*(ORDER_SLOTS+1)+1;
    logic [FRAME_W-1:0] archive [0:ARCHIVE_CEILING-1];
    integer archive_count=0,cycles=0,steps=0,results=0,captured=0,restored=0,holds=0,verdicts=0;
    logic [8:0] coverage='0;
    always @(posedge clk) begin
        cycles <= cycles+1;
        if (cycles>400000) $fatal(1,"timeout at step %0d phase %0d",steps,phase);
        if (!rst && s_valid && s_ready && int'(s_bank)<BANKS && frozen[s_bank])
            $fatal(1,"ordinary order crossed a frozen bank");
        if (atomic_publish) begin
            restored <= restored+1;
            if (!restore_waiting || (prepared_banks & done_mask)!=done_mask || frozen!=done_mask)
                $fatal(1,"cohort changed before all selected stages were ready");
        end
    end

    task automatic upload(input logic [ID_W-1:0] id,input logic [FRAME_W-1:0] frame);
        begin
            image_id=id;
            {image_kind,image_bank,image_index,image_revision,image_row,image_crc}=frame;
            image_valid=1;
            do @(posedge clk); while (!image_ready);
            @(negedge clk);
            image_valid=0;
        end
    endtask

    string vector_file, trace_file, wave;
    integer tape,trace,count,action,stall;
    logic [511:0] x[0:5];
    logic [TAG_W-1:0] mismatched_tag;
    logic [RESULT_W-1:0] nonterminal_reply;

    initial begin
        if (!$value$plusargs("vectors=%s",vector_file) || !$value$plusargs("trace=%s",trace_file))
            $fatal(1,"missing vectors or trace filename");
        if ($value$plusargs("wave=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(0,tb_reserve_cohort_checkpoint);
        end
        tape=$fopen(vector_file,"r");
        trace=$fopen(trace_file,"w");
        if (tape==0 || trace==0) $fatal(1,"cannot open fixture");
        @(negedge clk);
        while (!$feof(tape)) begin
            count=$fscanf(tape,"%d %h %h %h %h %h %h\n",action,x[0],x[1],x[2],x[3],x[4],x[5]);
            if (count!=7) $fatal(1,"malformed step %0d",steps);
            steps++;
            case (action)
                0: begin
                    rst=1;
                    $fdisplay(trace,"X");
                    repeat (3) @(negedge clk);
                    rst=0;
                end
                1: begin
                    {s_bank,s_tag,s_command}={B'(x[0]),TAG_W'(x[1]),COMMAND_W'(x[2])};
                    s_valid=1;
                    do @(posedge clk); while (!s_ready);
                    @(negedge clk);
                    s_valid=0;
                end
                2: begin
                    while (!m_valid) @(negedge clk);
                    stall=int'(x[1]);
                    repeat (stall+1) begin
                        if (!m_valid || ordinary_bus!==REPLY_W'(x[0]))
                            $fatal(1,"ordinary receipt %h differs from %h at step %0d",ordinary_bus,x[0],steps);
                        if (stall>0) begin
                            holds++;
                            stall--;
                            @(negedge clk);
                        end
                    end
                    m_ready=1;
                    results++;
                    @(negedge clk);
                    m_ready=0;
                end
                3: begin
                    {start_id,start_restore,start_mask,start_revisions}={
                        ID_W'(x[0]),x[1][0],BANKS'(x[2]),(BANKS*REV_W)'(x[3])
                    };
                    start_valid=1;
                    do @(posedge clk); while (!start_ready);
                    @(negedge clk);
                    start_valid=0;
                end
                4: begin
                    while (!export_valid) @(negedge clk);
                    stall=int'(x[2]);
                    repeat (stall+1) begin
                        if (!export_valid || {export_id,export_frame}!=={ID_W'(x[0]),FRAME_W'(x[1])})
                            $fatal(1,"incorrect export at step %0d kind %0d actual %h expected %h",
                                   steps,export_kind,export_frame,x[1]);
                        if (stall>0) begin
                            holds++;
                            stall--;
                            @(negedge clk);
                        end
                    end
                    if (archive_count>=ARCHIVE_CEILING) $fatal(1,"export archive overflow");
                    archive[archive_count]=export_frame;
                    archive_count++;
                    $fdisplay(trace,"E %h %h %h %h %h %h %h",export_id,export_kind,export_bank,
                              export_index,export_revision,export_row,export_crc);
                    export_ready=1;
                    captured++;
                    @(negedge clk);
                    export_ready=0;
                end
                5: upload(ID_W'(x[0]),FRAME_W'(x[1]));
                6: begin
                    decision_id=ID_W'(x[0]);
                    decision_publish=x[1][0];
                    decision_valid=1;
                    do @(posedge clk); while (!decision_ready);
                    if (atomic_publish!==x[2][0]) $fatal(1,"wrong simultaneous publish at decision");
                    @(negedge clk);
                    if (x[2][0] && (live_orders!==(BANKS*C)'(x[3]) || revisions!==(BANKS*REV_W)'(x[4])))
                        $fatal(1,"all books did not change on the publish edge");
                    decision_valid=0;
                end
                7: begin
                    while (!done_valid) @(negedge clk);
                    stall=int'(x[1]);
                    repeat (stall+1) begin
                        if (!done_valid || done_bus!==DONE_W'(x[0]) || frozen!==BANKS'(x[2]) ||
                            foreign_records!==32'(x[3]) || foreign_decisions!==32'(x[4]))
                            $fatal(1,"wrong verdict at step %0d status %0d bank %0d actual %h expected %h",
                                   steps,done_status,done_bank,done_bus,x[0]);
                        if (stall>0) begin
                            holds++;
                            stall--;
                            @(negedge clk);
                        end
                    end
                    done_ready=1;
                    verdicts++;
                    coverage[done_status]=1;
                    @(negedge clk);
                    done_ready=0;
                end
                8: begin
                    while (phase!=4'(x[0])) @(negedge clk);
                    repeat (int'(x[1])) begin
                        @(negedge clk);
                        if (phase!=4'(x[0]) || frozen!==BANKS'(x[2]))
                            $fatal(1,"unexpected early progress or wrong freeze mask at step %0d",steps);
                    end
                end
                9: begin
                    if (revisions!==(BANKS*REV_W)'(x[0]) || live_orders!==(BANKS*C)'(x[1]))
                        $fatal(1,"state changed at step %0d revisions=%h counts=%h",steps,revisions,live_orders);
                    @(negedge clk);
                end
                10: archive_count=0;
                11: for (integer i=0;i<archive_count;i++) upload(ID_W'(x[0]),archive[i]);
                12: begin
                    while (!(phase==4 && dut.operation==1 && dut.work_bank==B'(x[0]) &&
                             dut.native_result_valid && m_bank==B'(x[0]))) @(negedge clk);
                    mismatched_tag=m_tag^TAG_W'(1);
                    force dut.m_tag=mismatched_tag;
                    @(negedge clk);
                    release dut.m_tag;
                end
                13: if (coverage!=9'h1ff || restored==0) $fatal(1,"coverage missing %h",coverage);
                14: begin
                    while (!(phase==4 && dut.operation==2'(x[1]) && dut.work_bank==B'(x[0]) &&
                             dut.native_result_valid && m_bank==B'(x[0]))) @(negedge clk);
                    nonterminal_reply=m_result ^ (RESULT_W'(1) << (RESULT_W-5));
                    force dut.m_result=nonterminal_reply;
                    @(negedge clk);
                    release dut.m_result;
                end
                default: $fatal(1,"unknown input action %0d",action);
            endcase
        end
        $fclose(tape);
        $fclose(trace);
        $display("PASS cohort checkpoint: %0d cycles, %0d ordinary receipts, %0d export records, %0d publishes, %0d verdicts, %0d held cycles",
                 cycles,results,captured,restored,verdicts,holds);
        $finish;
    end
endmodule

`default_nettype wire
