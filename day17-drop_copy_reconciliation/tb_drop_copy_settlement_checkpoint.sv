`timescale 1ns/1ps
`default_nettype none
`include "reconcile_defs.svh"

module tb_drop_copy_settlement_checkpoint;
    localparam integer NAMESPACES=2,SLOTS=4,COUNT_W=3,POS_W=28,CASH_W=60,REV_W=4;
    logic clk=0,rst=1;
    always #5 clk=!clk;

    logic s_valid=0,m_ready=0;
    wire s_ready,m_valid;
    logic [1:0] s_namespace;
    logic [3:0] s_status,s_diff=0;
    logic [1:0] s_source;
    logic [73:0] s_key;
    logic [88:0] s_expected,s_observed;
    wire [3:0] m_outcome;
    wire [1:0] m_namespace,m_state;
    wire [73:0] m_key;
    wire [15:0] m_epoch;
    wire signed [POS_W-1:0] m_position;
    wire signed [CASH_W-1:0] m_cash;
    wire [COUNT_W-1:0] m_open,occupied_count;
    wire [NAMESPACES*POS_W-1:0] position;
    wire [NAMESPACES*CASH_W-1:0] cash;
    wire [NAMESPACES*COUNT_W-1:0] open_count;
    wire [NAMESPACES*16-1:0] active_epochs;

    logic admin_valid=0,admin_restore,load_valid=0,load_epoch,load_last,abort_valid=0;
    logic dump_ready=0,done_ready=0;
    wire admin_ready,load_ready,abort_ready,dump_valid,dump_epoch,dump_last,done_valid;
    logic [15:0] admin_tag,load_tag;
    logic [REV_W-1:0] admin_expected_revision;
    wire [REV_W-1:0] done_revision,revision;
    logic [31:0] admin_crc;
    wire [31:0] done_crc;
    logic [146:0] load_word;
    wire [146:0] dump_word;
    wire [15:0] dump_tag,done_tag;
    wire [2:0] done_status,done_words;

    drop_copy_settlement_checkpoint #(.NAMESPACES(NAMESPACES),.SLOTS(SLOTS),.REV_W(REV_W)) dut (.*);

    logic [146:0] expected [0:5],captured [0:5];
    logic [31:0] reference_crc;
    string fixture,capture,wave;
    integer output_file;

    task automatic diagnostic(
        input logic [1:0] ns,input logic [3:0] status,input logic [73:0] key,input logic [88:0] body
    );
        {s_namespace,s_status,s_key,s_expected,s_observed}={ns,status,key,body,body};
        s_source=status==`DC_RESTART ? 2'd3 : 2'd0;
        s_valid=1;
        do @(posedge clk); while (!s_ready);
        @(negedge clk);
        s_valid=0;
    endtask

    task automatic reap_diagnostic(input logic [3:0] expected_outcome);
        while (!m_valid) @(negedge clk);
        if (m_outcome!==expected_outcome) $fatal(1,"wrong native settlement verdict %h",m_outcome);
        m_ready=1;
        @(negedge clk);
        m_ready=0;
    endtask

    function automatic logic [73:0] key(
        input logic [15:0] epoch,input logic [31:0] identity,input logic bust
    );
        key={epoch,8'd5,16'd71,identity,1'b0,bust};
    endfunction

    task automatic admin(
        input logic restore,input logic [15:0] tx,
        input logic [REV_W-1:0] wanted,input logic [31:0] checksum
    );
        {admin_restore,admin_tag,admin_expected_revision,admin_crc}={restore,tx,wanted,checksum};
        admin_valid=1;
        do @(posedge clk); while (!admin_ready);
        @(negedge clk);
        admin_valid=0;
    endtask

    task automatic read_done(
        input logic [15:0] tx,input logic [2:0] status,
        input logic [REV_W-1:0] rev,input logic [2:0] words,input logic inspect_crc
    );
        while (!done_valid) @(negedge clk);
        repeat(3) begin
            if (!done_valid || {done_tag,done_status,done_revision,done_words}!=={tx,status,rev,words} ||
                (inspect_crc && done_crc!==reference_crc))
                $fatal(1,"checkpoint receipt wanted %0d/%0d/%0d, got %0d/%0d/%0d",
                       status,rev,words,done_status,done_revision,done_words);
            @(negedge clk);
        end
        done_ready=1;
        @(negedge clk);
        done_ready=0;
    endtask

    task automatic upload(input logic [15:0] tx,input integer ordinal,input logic [146:0] word);
        {load_tag,load_epoch,load_word,load_last}={tx,ordinal<2,word,ordinal==5};
        load_valid=1;
        do @(posedge clk); while(!load_ready);
        @(negedge clk);
        load_valid=0;
    endtask

    always @(posedge clk)
        if (dump_valid && s_ready) $fatal(1,"live diagnostics crossed a held export fence");

    initial begin
        integer fp;
        if (!$value$plusargs("fixture=%s",fixture) || !$value$plusargs("capture=%s",capture))
            $fatal(1,"checkpoint fixture and capture paths are required");
        if ($value$plusargs("wave=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(0,tb_drop_copy_settlement_checkpoint);
        end
        fp=$fopen(fixture,"r");
        output_file=$fopen(capture,"w");
        if (!fp || !output_file || $fscanf(fp,"%h",reference_crc)!=1)
            $fatal(1,"checkpoint files unavailable");
        for (integer i=0;i<6;i=i+1)
            if ($fscanf(fp,"%h",expected[i])!=1) $fatal(1,"incomplete checkpoint oracle");
        $fclose(fp);

        repeat(3) @(negedge clk);
        rst=0;
        diagnostic(0,`DC_MATCH,key(0,15,0),{32'd22,24'd4,32'd7,1'b0});
        reap_diagnostic(0);
        diagnostic(1,`DC_MATCH,key(0,14,0),{32'd23,24'd3,32'd17,1'b1});
        reap_diagnostic(0);
        diagnostic(0,`DC_MATCH,key(0,16,1),{32'd24,24'd6,32'd19,1'b1});
        reap_diagnostic(2);
        diagnostic(0,`DC_RESTART,{16'd2,58'd0},0);
        admin(0,1,4,0);
        repeat(4) begin
            @(negedge clk);
            if (dump_valid || s_ready || !m_valid) $fatal(1,"export bypassed an old held diagnosis");
        end
        reap_diagnostic(9);
        while (!dump_valid) @(negedge clk);
        for (integer i=0;i<6;i=i+1) begin
            repeat(2) begin
                if (!dump_valid || {dump_tag,dump_epoch,dump_word,dump_last} !==
                    {16'd1,i<2,expected[i],i==5})
                    $fatal(1,"exported checkpoint differs at index %0d data %h",i,dump_word);
                @(negedge clk);
            end
            captured[i]=dump_word;
            dump_ready=1;
            @(negedge clk);
            dump_ready=0;
        end
        $fdisplay(output_file,"%08h",done_crc);
        for (integer i=0;i<6;i=i+1) $fdisplay(output_file,"%037h",captured[i]);
        $fclose(output_file);
        read_done(1,0,4,6,1);

        admin(1,2,3,reference_crc);
        read_done(2,2,4,0,0);
        admin(1,3,4,reference_crc^32'd1);
        for (integer i=0;i<6;i=i+1) upload(3,i,captured[i]);
        read_done(3,4,4,6,1);
        admin(1,4,4,reference_crc);
        for (integer i=0;i<4;i=i+1) upload(4,i,captured[i]);
        upload(4,4,captured[2]);
        read_done(4,3,4,4,0);

        admin(1,5,4,reference_crc);
        for (integer i=0;i<6;i=i+1) begin
            if (i==2) begin
                diagnostic(0,`DC_MATCH,key(2,15,1),{32'd22,24'd4,32'd7,1'b0});
                reap_diagnostic(1);
            end
            upload(5,i,captured[i]);
        end
        read_done(5,2,5,6,1);
        if (position[POS_W-1:0]!=0 || revision!=5) $fatal(1,"stale restore overwrote live bust");

        diagnostic(0,`DC_MATCH,key(2,15,0),{32'd22,24'd4,32'd7,1'b0});
        admin(1,6,6,reference_crc);
        for (integer i=0;i<6;i=i+1) upload(6,i,captured[i]);
        repeat(4) begin
            @(negedge clk);
            if (!m_valid || m_outcome!=4 || done_valid || s_ready || position[POS_W-1:0]!=0)
                $fatal(1,"restore published over a held native diagnosis");
        end
        reap_diagnostic(4);
        read_done(6,0,7,6,1);
        if (position[POS_W-1:0]!=4 || $signed(position[2*POS_W-1:POS_W])!=-3 ||
            cash[CASH_W-1:0]!=28 || $signed(cash[2*CASH_W-1:CASH_W])!=-51 ||
            active_epochs!={16'd0,16'd2} || occupancy_count_mismatch())
            $fatal(1,"restored checkpoint state disagrees with the native image");
        diagnostic(0,`DC_MATCH,key(2,15,0),{32'd22,24'd4,32'd7,1'b0});
        reap_diagnostic(4);
        diagnostic(0,`DC_MATCH,key(2,16,0),{32'd24,24'd6,32'd19,1'b1});
        reap_diagnostic(3);

        admin(1,7,9,reference_crc);
        abort_valid=1;
        @(negedge clk);
        abort_valid=0;
        read_done(7,5,9,0,0);
        admin(1,7,9,reference_crc);
        read_done(7,1,9,0,0);
        for (integer i=0;i<8;i=i+1) begin
            diagnostic(0,`DC_MATCH,key(2,15,0),{32'd22,24'd4,32'd7,1'b0});
            reap_diagnostic(4);
        end
        admin(1,8,15,reference_crc);
        read_done(8,6,15,0,0);
        if (position[POS_W-1:0]!=4 || occupancy_count_mismatch())
            $fatal(1,"bad import caused a lasting state change");
        $display("PASS native checkpoint exact export/restore, late revision, CRC, duplicate and exhaustion");
        $finish;
    end

    function automatic logic occupancy_count_mismatch();
        occupancy_count_mismatch=occupied_count!=3 || open_count!={3'd1,3'd1};
    endfunction

    initial begin
        #50000;
        $fatal(1,"checkpoint fixture timed out");
    end
endmodule

`default_nettype wire
