`timescale 1ns/1ps
`default_nettype none

module tb_native_drop_copy_close;
    localparam integer NAMESPACES=2,SLOTS=8,REV_W=8,ID_W=8,NS_W=2;
    localparam integer COUNT_W=$clog2(SLOTS+1),POS_W=25+COUNT_W,CASH_W=57+COUNT_W;
    localparam integer ROW_W=16+POS_W+CASH_W+COUNT_W;
    logic clk=0,rst=1;
    always #5 clk=!clk;
    logic primary_valid=0,copy_valid=0,epoch_valid=0;
    wire primary_ready,copy_ready,epoch_ready;
    logic [NS_W-1:0] input_namespace;
    logic [73:0] input_key;
    logic [88:0] input_payload;
    wire [NAMESPACES*16-1:0] partition_epochs;
    wire [NAMESPACES-1:0] partition_incidents;
    wire [NAMESPACES*4-1:0] pending_counts;
    wire partition_busy=primary_valid || copy_valid || epoch_valid || (|pending_counts);
    wire native_valid,native_ready;
    wire [NS_W-1:0] native_namespace;
    wire [3:0] native_status,native_diff;
    wire [1:0] native_source;
    wire [73:0] native_key;
    wire [88:0] native_expected,native_observed;
    drop_copy_partitions #(.NAMESPACES(NAMESPACES),.SETS(4),.WAIT_CYCLES(100),.HISTORY_CYCLES(128)) partition (
        .clk,.rst,.s_primary_valid(primary_valid),.s_primary_ready(primary_ready),
        .s_primary_namespace(input_namespace),.s_primary_key(input_key),.s_primary_payload(input_payload),
        .s_copy_valid(copy_valid),.s_copy_ready(copy_ready),.s_copy_namespace(input_namespace),
        .s_copy_key(input_key),.s_copy_payload(input_payload),
        .s_epoch_valid(epoch_valid),.s_epoch_ready(epoch_ready),.s_epoch_namespace(input_namespace),.s_new_epoch(16'd7),
        .m_valid(native_valid),.m_ready(native_ready),.m_namespace(native_namespace),.m_status(native_status),
        .m_source(native_source),.m_key(native_key),.m_expected(native_expected),.m_observed(native_observed),
        .m_diff(native_diff),.active_epochs(partition_epochs),.pending_counts,.namespace_incidents(partition_incidents)
    );

    wire booked_valid;
    wire [3:0] booked_outcome;
    wire [REV_W-1:0] ledger_revision;
    wire ledger_quiescent,projection_fault;
    wire [NAMESPACES*16-1:0] ledger_epochs;
    wire [NAMESPACES*POS_W-1:0] ledger_positions;
    wire [NAMESPACES*CASH_W-1:0] ledger_cash;
    wire [NAMESPACES*COUNT_W-1:0] ledger_open,deferred_bust_count;
    logic request_valid=0,row_valid=0,seal_valid=0,detail_ready=0,done_ready=0;
    wire request_ready,row_ready,seal_ready;
    logic [ID_W-1:0] request_id,row_id,seal_id;
    logic [REV_W-1:0] request_revision;
    logic [NS_W-1:0] row_namespace;
    logic [15:0] row_epoch;
    logic signed [POS_W-1:0] row_position;
    logic signed [CASH_W-1:0] row_cash;
    logic [COUNT_W-1:0] row_open;
    wire detail_valid,detail_last;
    wire [ID_W-1:0] detail_id;
    wire [NS_W-1:0] detail_namespace;
    wire [ROW_W-1:0] detail_native,detail_statement;
    wire signed [POS_W:0] detail_position_delta;
    wire signed [CASH_W:0] detail_cash_delta;
    wire [3:0] detail_diff;
    wire done_valid,close_authorized;
    wire [ID_W-1:0] done_id;
    wire [REV_W-1:0] done_revision;
    wire [3:0] done_status;
    wire [NAMESPACES-1:0] done_seen,done_discrepant;

    drop_copy_close_ledger #(.NAMESPACES(NAMESPACES),.SLOTS(SLOTS),.REV_W(REV_W),.ID_W(ID_W)) dut (
        .clk,.rst,.capture_enable(1'b1),.partition_busy,.partition_incidents,.partition_epochs,
        .s_valid(native_valid),.s_ready(native_ready),.s_namespace(native_namespace),.s_status(native_status),
        .s_source(native_source),.s_key(native_key),.s_expected(native_expected),.s_observed(native_observed),
        .s_diff(native_diff),.m_valid(booked_valid),.m_ready(1'b1),.m_outcome(booked_outcome),
        .ledger_epochs,.ledger_positions,.ledger_cash,.ledger_open,.deferred_bust_count,
        .ledger_revision,.ledger_quiescent,.projection_fault,
        .request_valid,.request_ready,.request_id,.request_revision,.row_valid,.row_ready,.row_id,
        .row_namespace,.row_epoch,.row_position,.row_cash,.row_open,.seal_valid,.seal_ready,.seal_id,.seal_abort(1'b0),
        .detail_valid,.detail_ready,.detail_id,.detail_namespace,.detail_native,.detail_statement,
        .detail_position_delta,.detail_cash_delta,.detail_diff,.detail_last,
        .done_valid,.done_ready,.done_id,.done_revision,.done_status,.done_seen,.done_discrepant,.close_authorized
    );

    task automatic check_booking(input integer result,revision_expected);
        while(!booked_valid) @(negedge clk);
        if(booked_outcome!==4'(result) || ledger_revision!==REV_W'(revision_expected))
            $fatal(1,"native booking mismatch %0d, rev %0d",booked_outcome,ledger_revision);
        @(negedge clk);
    endtask

    task automatic pair(input integer ns,epoch,identity,quantity,price,
                        input logic sale,bust);
        @(negedge clk);
        input_namespace=NS_W'(ns);
        input_key={16'(epoch),8'h35,16'd7,32'(identity),1'b0,bust};
        input_payload={32'd444,24'(quantity),32'(price),sale};
        primary_valid=1;
        do @(posedge clk); while(!primary_ready);
        @(negedge clk);
        primary_valid=0;
        repeat(2) @(negedge clk);
        copy_valid=1;
        do @(posedge clk); while(!copy_ready);
        @(negedge clk);
        copy_valid=0;
    endtask

    task automatic request(input integer id,rev);
        @(negedge clk);
        {request_valid,request_id,request_revision}={1'b1,ID_W'(id),REV_W'(rev)};
        @(posedge clk);
        if(!request_ready) $fatal(1,"statement request unexpectedly blocked");
        @(negedge clk);
        request_valid=0;
    endtask

    function automatic logic [ROW_W-1:0] balance(input integer epoch,position,cash,opened);
        balance={16'(epoch),POS_W'(position),CASH_W'(cash),COUNT_W'(opened)};
    endfunction

    task automatic enter_row(input integer id,ns,input logic [ROW_W-1:0] words);
        {row_valid,row_id,row_namespace,row_epoch,row_position,row_cash,row_open}={1'b1,ID_W'(id),NS_W'(ns),words};
        @(posedge clk);
        if(!row_ready) $fatal(1,"native close row unexpectedly blocked");
        @(negedge clk);
        row_valid=0;
    endtask

    task automatic seal(input integer id);
        {seal_valid,seal_id}={1'b1,ID_W'(id)};
        @(posedge clk);
        if(!seal_ready) $fatal(1,"native close seal unexpectedly blocked");
        @(negedge clk);
        seal_valid=0;
    endtask

    task automatic compare_row(input integer id,ns,input logic [ROW_W-1:0] actual,statement,
                               input integer position_delta,cash_delta,input logic [3:0] diff);
        repeat(3) begin
            if(!detail_valid || {detail_id,detail_namespace,detail_native,detail_statement,
                detail_position_delta,detail_cash_delta,detail_diff,detail_last}!==
               {ID_W'(id),NS_W'(ns),actual,statement,(POS_W+1)'(position_delta),
                (CASH_W+1)'(cash_delta),diff,(ns==1)})
                $fatal(1,"native statement row mismatch for namespace %0d",ns);
            @(negedge clk);
        end
        detail_ready=1;
        @(negedge clk);
        detail_ready=0;
    endtask

    task automatic terminal(input integer id,rev,status,seen,mismatch,input logic authorize);
        repeat(3) begin
            if(!done_valid || {done_id,done_revision,done_status,done_seen,done_discrepant}!==
               {ID_W'(id),REV_W'(rev),4'(status),NAMESPACES'(seen),NAMESPACES'(mismatch)})
                $fatal(1,"native close terminal mismatch for statement %0d",id);
            @(negedge clk);
        end
        done_ready=1;
        #1;
        if(close_authorized!==authorize)
            $fatal(1,"native close authorization mismatch for statement %0d",id);
        @(negedge clk);
        done_ready=0;
    endtask

    logic [ROW_W-1:0] buy,sell,wrong,zero;
    string wave;
    initial begin
        if($value$plusargs("wave=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(0,tb_native_drop_copy_close);
        end
        {buy,sell,wrong,zero}={balance(0,4,28,1),balance(7,-6,-114,1),balance(8,-4,-100,0),balance(0,0,0,0)};
        repeat(3) @(negedge clk);
        rst=0;
        input_namespace=1;
        epoch_valid=1;
        do @(posedge clk); while(!epoch_ready);
        @(negedge clk);
        epoch_valid=0;
        check_booking(9,1);
        pair(0,0,9,4,7,0,0);
        check_booking(0,2);
        pair(1,7,9,6,19,1,0);
        check_booking(0,3);

        request(1,3);
        enter_row(1,1,wrong);
        enter_row(1,0,buy);
        seal(1);
        compare_row(1,0,buy,buy,0,0,0);
        compare_row(1,1,sell,wrong,2,14,4'hf);
        terminal(1,3,9,3,2,0);

        request(2,3);
        enter_row(2,0,buy);
        enter_row(2,1,sell);
        seal(2);
        compare_row(2,0,buy,buy,0,0,0);
        compare_row(2,1,sell,sell,0,0,0);
        if(!done_valid || done_status!=0) $fatal(1,"exact receipt was never published");
        pair(0,0,9,4,7,0,1);
        check_booking(1,4);
        terminal(2,3,0,3,0,0);

        request(3,4);
        enter_row(3,1,sell);
        enter_row(3,0,zero);
        seal(3);
        compare_row(3,0,zero,zero,0,0,0);
        compare_row(3,1,sell,sell,0,0,0);
        terminal(3,4,0,3,0,1);

        pair(1,7,17,5,31,1,1);
        check_booking(2,5);
        if(ledger_quiescent || deferred_bust_count!==8'h10)
            $fatal(1,"a bust awaiting its original fill must block closing");
        request(4,5);
        terminal(4,5,3,0,0,0);
        pair(1,7,17,5,31,1,0);
        check_booking(3,6);
        if(!ledger_quiescent || deferred_bust_count!=0 || ledger_positions!=={POS_W'(-6),POS_W'(0)})
            $fatal(1,"suppressed fill did not retire deferred bust without affecting exposure");

        @(negedge clk);
        input_namespace=3;
        primary_valid=1;
        do @(posedge clk); while(!primary_ready);
        @(negedge clk);
        primary_valid=0;
        repeat(3) @(negedge clk);
        if(!projection_fault || ledger_quiescent)
            $fatal(1,"invalid namespace did not fence close qualification");
        request(5,6);
        terminal(5,6,3,0,0,0);
        $display("PASS native close reconciles two namespaces, fences a concurrent bust, and blocks incomplete evidence");
        $finish;
    end
    initial begin
        #40000;
        $fatal(1,"native close integration watchdog");
    end
endmodule

`default_nettype wire
