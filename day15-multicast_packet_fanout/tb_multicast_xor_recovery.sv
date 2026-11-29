`timescale 1ns/1ps
`default_nettype none

module tb_multicast_xor_recovery #(
    parameter integer MEMBERS=4,
    parameter integer BUS_BYTES=4,
    parameter integer MAX_BYTES=17,
    localparam integer SEQ_W=12,
    localparam integer GEN_W=5,
    localparam integer DATA_W=BUS_BYTES*8,
    localparam integer LEN_W=$clog2(MAX_BYTES+1),
    localparam integer INDEX_W=$clog2(MEMBERS+2),
    localparam integer CHECK_W=32*(MEMBERS+1)
);
    logic clk=0;
    always #5 clk=~clk;
    logic rst=1;

    logic cfg_valid=0,cfg_m_ready=0;
    wire cfg_ready,cfg_m_valid;
    logic [GEN_W-1:0] cfg_generation=0;
    logic [SEQ_W-1:0] cfg_first_sequence=0;
    logic [MEMBERS*LEN_W-1:0] cfg_lengths=0;
    logic [CHECK_W-1:0] cfg_checksums=0;
    wire [2:0] cfg_m_status;
    wire [GEN_W-1:0] active_generation;

    logic frame_valid=0;
    wire frame_ready;
    logic [GEN_W-1:0] frame_generation=0;
    logic [INDEX_W-1:0] frame_index=0;
    logic [SEQ_W-1:0] frame_sequence=0;
    logic [15:0] frame_tag=0;
    logic body_valid=0,body_last=0,body_abort=0;
    wire body_ready;
    logic [DATA_W-1:0] body_data=0;
    logic [BUS_BYTES-1:0] body_keep=0;

    wire frame_m_valid;
    logic frame_m_ready=0;
    wire [15:0] frame_m_tag;
    wire [INDEX_W-1:0] frame_m_index;
    wire [3:0] frame_m_status;
    wire [MEMBERS:0] frame_m_present;

    logic recover_valid=0,recover_m_ready=0;
    wire recover_ready,recover_m_valid;
    logic [GEN_W-1:0] recover_generation=0;
    logic [15:0] recover_tag=0;
    wire [15:0] recover_m_tag;
    wire [3:0] recover_m_status;
    wire [INDEX_W-1:0] recover_m_index;
    wire [MEMBERS:0] recover_m_present,present;

    wire m_valid,m_first,m_last;
    logic m_ready=0;
    wire [DATA_W-1:0] m_data;
    wire [BUS_BYTES-1:0] m_keep;
    wire [SEQ_W-1:0] m_sequence;
    wire [GEN_W-1:0] m_generation;
    multicast_xor_recovery #(.MEMBERS(MEMBERS),.BUS_BYTES(BUS_BYTES),.MAX_BYTES(MAX_BYTES),
                              .SEQ_W(SEQ_W),.GEN_W(GEN_W)) dut (.*);

    logic [255:0] op,a,b,c,d,e,f,g;
    integer fd,fields,clock_edges=0,lines=0,frames_checked=0,repairs_checked=0,recovered=0,bytes=0;
    string vectors,wave;
    always @(posedge clk) begin
        clock_edges+=1;
        if (clock_edges>200000) $fatal(1,"timed out at tape line %0d",lines);
        if (!rst && m_valid && m_ready) bytes+=$countones(m_keep);
    end

    task automatic config_manifest;
        begin
            cfg_valid=1;
            {cfg_generation,cfg_first_sequence,cfg_lengths,cfg_checksums} =
                {a[GEN_W-1:0],b[SEQ_W-1:0],c[MEMBERS*LEN_W-1:0],d[CHECK_W-1:0]};
            @(posedge clk);
            while (!cfg_ready) @(posedge clk);
            @(negedge clk);
            cfg_valid=0;
            repeat (2) begin
                @(posedge clk);
                if ({cfg_m_valid,cfg_m_status,active_generation}!==
                    {1'b1,e[2:0],f[GEN_W-1:0]})
                    $fatal(1,"manifest verdict mismatch on tape line %0d",lines);
            end
            @(negedge clk);
            cfg_m_ready=1;
            @(negedge clk);
            cfg_m_ready=0;
        end
    endtask

    task automatic send_header;
        begin
            frame_valid=1;
            {frame_tag,frame_index,frame_sequence,frame_generation} =
                {a[15:0],b[INDEX_W-1:0],c[SEQ_W-1:0],d[GEN_W-1:0]};
            @(posedge clk);
            while (!frame_ready) @(posedge clk);
            @(negedge clk);
            frame_valid=0;
        end
    endtask

    task automatic send_word;
        begin
            body_valid=1;
            {body_data,body_keep,body_last}={a[DATA_W-1:0],b[BUS_BYTES-1:0],c[0]};
            @(posedge clk);
            while (!body_ready) @(posedge clk);
            @(negedge clk);
            body_valid=0;
        end
    endtask

    task automatic check_frame;
        begin
            @(posedge clk);
            while (!frame_m_valid) @(posedge clk);
            repeat (int'(e)+1) begin
                if ({frame_m_valid,frame_m_tag,frame_m_index,frame_m_status,frame_m_present,present}!==
                    {1'b1,a[15:0],b[INDEX_W-1:0],c[3:0],d[MEMBERS:0],d[MEMBERS:0]})
                    $fatal(1,"frame verdict line %0d status %0d expected %0d",lines,frame_m_status,c);
                @(posedge clk);
            end
            @(negedge clk);
            frame_m_ready=1;
            @(negedge clk);
            frame_m_ready=0;
            frames_checked+=1;
        end
    endtask

    task automatic request_repair;
        begin
            recover_valid=1;
            {recover_tag,recover_generation}={a[15:0],b[GEN_W-1:0]};
            @(posedge clk);
            while (!recover_ready) @(posedge clk);
            @(negedge clk);
            recover_valid=0;
        end
    endtask

    task automatic check_word;
        begin
            @(posedge clk);
            while (!m_valid) @(posedge clk);
            repeat (int'(f)+1) begin
                if ({m_valid,m_sequence,m_generation,m_data,m_keep,m_last,m_first}!==
                    {1'b1,a[SEQ_W-1:0],b[GEN_W-1:0],c[DATA_W-1:0],d[BUS_BYTES-1:0],e[0],g[0]})
                    $fatal(1,"recovered sequence/bytes mismatch at line %0d expected %0d got %0d",
                        lines,a,m_sequence);
                @(posedge clk);
            end
            @(negedge clk);
            m_ready=1;
            @(negedge clk);
            m_ready=0;
            recovered+=int'(e[0]);
        end
    endtask

    task automatic check_repair;
        begin
            @(posedge clk);
            while (!recover_m_valid) begin
                if (m_valid) $fatal(1,"unverified parity published data at line %0d",lines);
                @(posedge clk);
            end
            repeat (int'(e)+1) begin
                if ({recover_m_valid,recover_m_tag,recover_m_index,recover_m_status,recover_m_present,present}!==
                    {1'b1,a[15:0],b[INDEX_W-1:0],c[3:0],d[MEMBERS:0],d[MEMBERS:0]})
                    $fatal(1,"repair verdict line %0d status=%0d expected %0d",lines,recover_m_status,c);
                @(posedge clk);
            end
            @(negedge clk);
            recover_m_ready=1;
            @(negedge clk);
            recover_m_ready=0;
            repairs_checked+=1;
        end
    endtask

    initial begin
        if (!$value$plusargs("vectors=%s",vectors)) $fatal(1,"+vectors is required");
        if ($value$plusargs("wave=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(1,tb_multicast_xor_recovery);
        end
        fd=$fopen(vectors,"r");
        if (!fd) $fatal(1,"cannot read parity tape");
        repeat (3) @(negedge clk);
        rst=0;
        while (!$feof(fd)) begin
            fields=$fscanf(fd,"%h %h %h %h %h %h %h %h\n",op,a,b,c,d,e,f,g);
            if (fields!=8) $fatal(1,"bad parity tape at line %0d",lines);
            lines+=1;
            case (op)
                0: config_manifest();
                1: send_header();
                2: send_word();
                3: check_frame();
                4: request_repair();
                5: check_word();
                6: check_repair();
                7: begin
                    body_abort=1;
                    @(negedge clk);
                    body_abort=0;
                end
                8: begin
                    rst=1;
                    @(negedge clk);
                    rst=0;
                end
                default: $fatal(1,"unknown parity tape operation %0d",op);
            endcase
        end
        $fclose(fd);
        if (!frames_checked || !repairs_checked || !recovered || !bytes) $fatal(1,"parity coverage absent");
        $display("PASS multicast XOR %0d/%0d/%0d: cycles=%0d frames=%0d repairs=%0d rebuilt=%0d bytes=%0d",
            MEMBERS,BUS_BYTES,MAX_BYTES,clock_edges,frames_checked,repairs_checked,recovered,bytes);
        $finish;
    end
endmodule

`default_nettype wire
