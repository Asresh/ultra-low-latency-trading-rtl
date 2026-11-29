`timescale 1ns/1ps
`default_nettype none

module tb_drop_copy_close_statement #(parameter integer NAMESPACES=3,SLOTS=12);
    localparam integer REV_W=12,ID_W=12,NS_W=$clog2(NAMESPACES+1),COUNT_W=$clog2(SLOTS+1);
    localparam integer POS_W=25+COUNT_W,CASH_W=57+COUNT_W,ROW_W=16+POS_W+CASH_W+COUNT_W;
    localparam integer META_W=POS_W+CASH_W+7;
    localparam integer DETAIL_W=ID_W+NS_W+2*ROW_W+META_W;
    localparam integer DONE_W=ID_W+REV_W+4+2*NAMESPACES;
    logic clk=0,rst=1;
    always #2 clk=!clk;
    logic [REV_W-1:0] ledger_revision=0;
    logic ledger_quiescent=0;
    logic [NAMESPACES*16-1:0] ledger_epochs=0;
    logic [NAMESPACES*POS_W-1:0] ledger_positions=0;
    logic [NAMESPACES*CASH_W-1:0] ledger_cash=0;
    logic [NAMESPACES*COUNT_W-1:0] ledger_open=0;

    logic request_valid=0,row_valid=0,seal_valid=0;
    wire request_ready,row_ready,seal_ready;
    logic [ID_W-1:0] request_id,row_id,seal_id;
    logic [REV_W-1:0] request_revision;
    logic [NS_W-1:0] row_namespace;
    logic [15:0] row_epoch;
    logic signed [POS_W-1:0] row_position;
    logic signed [CASH_W-1:0] row_cash;
    logic [COUNT_W-1:0] row_open;
    logic seal_abort;

    wire detail_valid,detail_last;
    logic detail_ready=0;
    wire [ID_W-1:0] detail_id;
    wire [NS_W-1:0] detail_namespace;
    wire [ROW_W-1:0] detail_native,detail_statement;
    wire signed [POS_W:0] detail_position_delta;
    wire signed [CASH_W:0] detail_cash_delta;
    wire [3:0] detail_diff;
    wire [DETAIL_W-1:0] detail_word={detail_id,detail_namespace,detail_native,detail_statement,
                                    detail_position_delta,detail_cash_delta,detail_diff,detail_last};
    wire done_valid,close_authorized;
    logic done_ready=0;
    wire [ID_W-1:0] done_id;
    wire [REV_W-1:0] done_revision;
    wire [3:0] done_status;
    wire [NAMESPACES-1:0] done_seen,done_discrepant;
    wire [DONE_W-1:0] done_word={done_id,done_revision,done_status,done_seen,done_discrepant};
    drop_copy_close_statement #(.NAMESPACES(NAMESPACES),.SLOTS(SLOTS),.REV_W(REV_W),.ID_W(ID_W)) dut (.*);

    logic detail_held=0,done_held=0;
    logic [DETAIL_W-1:0] previous_detail;
    logic [DONE_W-1:0] previous_done;
    logic [9:0] outcome_mask=0;
    integer detail_count=0,decision_count=0,close_count=0,withheld_count=0;
    always @(posedge clk) begin
        if(rst) begin
            detail_held=0;
            done_held=0;
        end else begin
            if((detail_held && (!detail_valid || detail_word!==previous_detail)) ||
               (done_held && (!done_valid || done_word!==previous_done)))
                $fatal(1,"stalled close detail or receipt changed");
            if((detail_valid && done_valid) || (close_authorized && !(done_valid && done_ready && done_status==0)))
                $fatal(1,"simultaneous result phases or stray close authorization");
            detail_held=detail_valid && !detail_ready;
            done_held=done_valid && !done_ready;
            previous_detail=detail_word;
            previous_done=done_word;
            if(detail_valid && detail_ready)
                detail_count++;
            if(done_valid && done_ready) begin
                outcome_mask[done_status]=1;
                decision_count++;
                close_count+=int'(close_authorized);
                withheld_count+=int'(done_status==0 && !close_authorized);
            end
        end
    end

    localparam integer OPERAND_W=NAMESPACES*CASH_W+2*ROW_W+META_W;
    logic [OPERAND_W-1:0] a,b,c,d,e,f;
    integer fd,fields,operation,step=0;
    string tape;
    initial begin
        if(!$value$plusargs("tape=%s",tape))
            $fatal(1,"missing close statement tape");
        fd=$fopen(tape,"r");
        if(!fd) $fatal(1,"cannot open close statement tape");
        repeat(2) @(negedge clk);
        do begin
            fields=$fscanf(fd,"%h %h %h %h %h %h %h\n",operation,a,b,c,d,e,f);
            if(fields==7) begin
                step++;
                case(operation)
                    0: begin
                        rst=1;
                        @(negedge clk);
                        rst=0;
                    end
                    1: begin
                        {ledger_revision,ledger_quiescent}={REV_W'(a),1'(b)};
                        {ledger_epochs,ledger_positions,ledger_cash,ledger_open}=
                            {(NAMESPACES*16)'(c),(NAMESPACES*POS_W)'(d),
                             (NAMESPACES*CASH_W)'(e),(NAMESPACES*COUNT_W)'(f)};
                        @(negedge clk);
                    end
                    2: begin
                        {request_valid,request_id,request_revision}={1'b1,ID_W'(a),REV_W'(b)};
                        @(posedge clk);
                        if(!request_ready) $fatal(1,"request not accepted at step %0d",step);
                        @(negedge clk);
                        request_valid=0;
                    end
                    3: begin
                        {row_valid,row_id,row_namespace}={1'b1,ID_W'(a),NS_W'(b)};
                        {row_epoch,row_position,row_cash,row_open}=ROW_W'(c);
                        @(posedge clk);
                        if(!row_ready) $fatal(1,"row not accepted at step %0d",step);
                        @(negedge clk);
                        row_valid=0;
                    end
                    4: begin
                        {seal_valid,seal_id,seal_abort}={1'b1,ID_W'(a),1'(b)};
                        @(posedge clk);
                        if(!seal_ready || row_ready) $fatal(1,"seal arbitration failed at step %0d",step);
                        @(negedge clk);
                        seal_valid=0;
                    end
                    5: begin
                        repeat(int'(f)) @(negedge clk);
                        if(!detail_valid || detail_word!==
                           {ID_W'(a),NS_W'(b),ROW_W'(c),ROW_W'(d),META_W'(e)})
                            $fatal(1,"detail mismatch at step %0d, namespace %0d diff %x",step,detail_namespace,detail_diff);
                        detail_ready=1;
                        @(negedge clk);
                        detail_ready=0;
                    end
                    6: begin
                        repeat(step%4) @(negedge clk);
                        if(!done_valid || done_word!=={ID_W'(a),REV_W'(b),4'(c),NAMESPACES'(d),NAMESPACES'(e)})
                            $fatal(1,"close decision mismatch at step %0d, decision %0d expected %0d",step,done_status,c);
                        done_ready=1;
                        #1;
                        if(close_authorized!==1'(f))
                            $fatal(1,"unsafe or missing close authorization at step %0d",step);
                        @(negedge clk);
                        done_ready=0;
                    end
                    default: $fatal(1,"invalid tape operation %0d",operation);
                endcase
            end
        end while(fields==7);
        if(fields!=-1 || outcome_mask!='1 || close_count==0 || withheld_count==0)
            $fatal(1,"incomplete close scenario coverage %h",outcome_mask);
        $display("PASS close statement %0d namespaces / %0d slots, %0d decisions, %0d details, %0d authorizations, %0d invalidated receipts",
                 NAMESPACES,SLOTS,decision_count,detail_count,close_count,withheld_count);
        $finish;
    end
    initial begin
        #100000;
        $fatal(1,"close statement differential watchdog");
    end
endmodule

`default_nettype wire
