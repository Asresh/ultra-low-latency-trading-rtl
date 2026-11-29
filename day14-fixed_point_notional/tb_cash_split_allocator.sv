`timescale 1ns/1ps
`default_nettype none

module tb_cash_split_allocator #(
    parameter integer ROWS=8, AMOUNT_W=65, WEIGHT_W=16
);
    localparam integer BENEFICIARY_W=8,COUNT_W=$clog2(ROWS+1),DEN_W=WEIGHT_W+COUNT_W;
    logic clk=0,rst=1;
    always #5 clk=!clk;
    logic begin_valid=0,row_valid=0,abort_valid=0,m_ready=0,done_ready=0;
    logic [15:0] begin_tag,row_tag;
    logic [COUNT_W-1:0] begin_rows;
    logic signed [AMOUNT_W-1:0] begin_amount;
    logic [BENEFICIARY_W-1:0] row_beneficiary;
    logic [WEIGHT_W-1:0] row_weight;
    logic row_last;
    wire begin_ready,row_ready,abort_ready,m_valid,m_rounding_unit,m_last,done_valid;
    wire [15:0] m_tag,done_tag;
    wire [COUNT_W-1:0] m_index,done_rows,done_rounding_units;
    wire [BENEFICIARY_W-1:0] m_beneficiary;
    wire [WEIGHT_W-1:0] m_weight;
    wire signed [AMOUNT_W-1:0] m_allocation,done_total;
    wire [DEN_W-1:0] m_remainder;
    wire [2:0] done_status;

    cash_split_allocator #(.ROWS(ROWS),.AMOUNT_W(AMOUNT_W),.WEIGHT_W(WEIGHT_W),
        .BENEFICIARY_W(BENEFICIARY_W)) dut (.*);
    string tape,trace;
    integer allocations=0,transactions=0,held_count=0,cycle=0,verdicts[0:6];
    always @(posedge clk) if (!rst) cycle<=cycle+1;

    task automatic put_header(input logic [15:0] tag, input logic [COUNT_W-1:0] count,
                              input logic signed [AMOUNT_W-1:0] amount);
        begin_tag=tag;
        begin_rows=count;
        begin_amount=amount;
        begin_valid=1;
        do @(posedge clk); while (!begin_ready);
        @(negedge clk);
        begin_valid=0;
    endtask

    task automatic put_row(input logic [15:0] tag, input logic [BENEFICIARY_W-1:0] identity,
                           input logic [WEIGHT_W-1:0] weight, input logic last);
        row_tag=tag;
        row_beneficiary=identity;
        row_weight=weight;
        row_last=last;
        row_valid=1;
        do @(posedge clk); while (!row_ready);
        @(negedge clk);
        row_valid=0;
    endtask

    task automatic read_share(
        input logic [15:0] tag,input logic [COUNT_W-1:0] pos,
        input logic [BENEFICIARY_W-1:0] identity,input logic [WEIGHT_W-1:0] weight,
        input logic signed [AMOUNT_W-1:0] amount,input logic [DEN_W-1:0] rem,
        input logic [1:0] flags,input integer stall
    );
        while (!m_valid) begin
            if (done_valid) $fatal(1,"allocator dropped an expected output");
            @(negedge clk);
        end
        repeat (stall+1) begin
            if (!m_valid || {m_tag,m_index,m_beneficiary,m_weight,m_allocation,m_remainder,
                             m_rounding_unit,m_last} !== {tag,pos,identity,weight,amount,rem,flags})
                $fatal(1,"beneficiary %0d at row %0d expected %0d, received %0d (tag %h)",
                       identity,pos,amount,m_allocation,tag);
            @(negedge clk);
        end
        held_count=held_count+stall;
        m_ready=1;
        @(negedge clk);
        m_ready=0;
        allocations=allocations+1;
    endtask

    task automatic read_receipt(input logic [15:0] tag,input logic [2:0] status,
                                input logic [COUNT_W-1:0] count,input logic [COUNT_W-1:0] units,
                                input logic signed [AMOUNT_W-1:0] total,input integer stall);
        while (!done_valid) begin
            if (m_valid) $fatal(1,"unexpected allocation before receipt");
            @(negedge clk);
        end
        repeat(stall+1) begin
            if (!done_valid || {done_tag,done_status,done_rows,done_rounding_units,done_total}
                !== {tag,status,count,units,total})
                $fatal(1,"unexpected receipt %h/%0d/%0d/%0d/%0d",
                       done_tag,done_status,done_rows,done_rounding_units,done_total);
            @(negedge clk);
        end
        held_count=held_count+stall;
        done_ready=1;
        @(negedge clk);
        done_ready=0;
        transactions=transactions+1;
        verdicts[status]=verdicts[status]+1;
    endtask

    initial begin
        integer fh,rc,op;
        logic [127:0] a,b,c,d,e,f,g,h;
        if (!$value$plusargs("tape=%s",tape)) $fatal(1,"missing cash reference tape");
        if ($value$plusargs("wave=%s",trace)) begin
            $dumpfile(trace);
            $dumpvars(0,tb_cash_split_allocator);
        end
        fh=$fopen(tape,"r");
        if (!fh) $fatal(1,"cash reference tape could not open");
        for (integer i=0;i<7;i=i+1) verdicts[i]=0;
        repeat(3) @(negedge clk);
        rst=0;
        do begin
            rc=$fscanf(fh,"%h %h %h %h %h %h %h %h %h\n",op,a,b,c,d,e,f,g,h);
            if (rc==9)
                case (op)
                    0: put_header(16'(a),COUNT_W'(b),AMOUNT_W'(c));
                    1: put_row(16'(a),BENEFICIARY_W'(b),WEIGHT_W'(c),1'(d));
                    2: begin
                        abort_valid=1;
                        do @(posedge clk); while (!abort_ready);
                        @(negedge clk);
                        abort_valid=0;
                    end
                    3: read_share(16'(a),COUNT_W'(b),BENEFICIARY_W'(c),WEIGHT_W'(d),AMOUNT_W'(e),
                                  DEN_W'(f),2'(g),int'(h));
                    4: read_receipt(16'(a),3'(b),COUNT_W'(c),COUNT_W'(d),AMOUNT_W'(e),int'(f));
                    default: $fatal(1,"invalid trace command");
                endcase
        end while (rc==9);
        for (integer i=0;i<7;i=i+1)
            if (!verdicts[i]) $fatal(1,"unobserved allocation verdict %0d",i);
        if (rc!=-1 || !held_count) $fatal(1,"malformed trace or missing hold");
        $display("PASS cash split rows=%0d amount=%0d transactions=%0d shares=%0d cycles=%0d held=%0d",
                 ROWS,AMOUNT_W,transactions,allocations,cycle,held_count);
        $finish;
    end

    initial begin
        #10000000;
        $fatal(1,"cash split workload did not retire");
    end
endmodule

`default_nettype wire
