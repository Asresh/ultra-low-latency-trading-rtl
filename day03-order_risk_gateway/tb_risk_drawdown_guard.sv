`timescale 1ns/1ps
`default_nettype none

module tb_risk_drawdown_guard #(
    parameter integer ACCOUNTS=3,
    localparam integer MARK_W=11,
    localparam integer TICK_W=8,
    localparam integer SEQ_W=5,
    localparam integer GEN_W=4,
    localparam integer KEY_W=$clog2(ACCOUNTS+1),
    localparam integer DRIVE_W=5+TICK_W+2+2*KEY_W+32+2*GEN_W+3*TICK_W+3*MARK_W+2*SEQ_W,
    localparam integer CFG_RSP_W=16+4+4+KEY_W+GEN_W+1+3*MARK_W+2*TICK_W+SEQ_W,
    localparam integer MARK_RSP_W=16+4+KEY_W+GEN_W+TICK_W+SEQ_W+3*MARK_W
);
    reg clk=0;
    always #5 clk=~clk;
    reg rst=1;
    reg [TICK_W-1:0] now_tick;
    wire halt_request,clock_fault;
    wire [ACCOUNTS-1:0] active_accounts,trip_accounts;
    reg cfg_valid;
    wire cfg_ready;
    reg [1:0] cfg_op;
    reg [KEY_W-1:0] cfg_account;
    reg [15:0] cfg_tag;
    reg [GEN_W-1:0] cfg_generation;
    reg [MARK_W-1:0] cfg_loss_limit;
    reg [TICK_W-1:0] cfg_age_limit,cfg_initial_tick;
    reg [SEQ_W-1:0] cfg_initial_sequence;
    reg signed [MARK_W-1:0] cfg_initial_mark;
    wire cfg_m_valid;
    reg cfg_m_ready;
    wire [15:0] cfg_m_tag;
    wire [3:0] cfg_m_status,cfg_m_trip_reason;
    wire [KEY_W-1:0] cfg_m_account;
    wire [GEN_W-1:0] cfg_m_generation;
    wire cfg_m_active;
    wire [MARK_W-1:0] cfg_m_loss_limit;
    wire [TICK_W-1:0] cfg_m_age_limit,cfg_m_tick;
    wire [SEQ_W-1:0] cfg_m_sequence;
    wire signed [MARK_W-1:0] cfg_m_peak,cfg_m_mark;

    reg mark_valid;
    wire mark_ready;
    reg [KEY_W-1:0] mark_account;
    reg [15:0] mark_tag;
    reg [GEN_W-1:0] mark_generation;
    reg [TICK_W-1:0] mark_tick;
    reg [SEQ_W-1:0] mark_sequence;
    reg signed [MARK_W-1:0] mark_value;
    wire mark_m_valid;
    reg mark_m_ready;
    wire [15:0] mark_m_tag;
    wire [3:0] mark_m_status;
    wire [KEY_W-1:0] mark_m_account;
    wire [GEN_W-1:0] mark_m_generation;
    wire [TICK_W-1:0] mark_m_tick;
    wire [SEQ_W-1:0] mark_m_sequence;
    wire signed [MARK_W-1:0] mark_m_peak,mark_m_mark;
    wire [MARK_W-1:0] mark_m_drawdown;

    risk_drawdown_guard #(.ACCOUNTS(ACCOUNTS),.MARK_W(MARK_W),.TICK_W(TICK_W),
        .SEQ_W(SEQ_W),.GEN_W(GEN_W)) dut (.*);

    wire [5+2*ACCOUNTS:0] controls={cfg_ready,cfg_m_valid,mark_ready,mark_m_valid,halt_request,
                                   active_accounts,trip_accounts,clock_fault};
    wire [CFG_RSP_W-1:0] cfg_receipt={cfg_m_tag,cfg_m_status,cfg_m_trip_reason,cfg_m_account,
        cfg_m_generation,cfg_m_active,cfg_m_loss_limit,cfg_m_age_limit,cfg_m_tick,
        cfg_m_sequence,cfg_m_peak,cfg_m_mark};
    wire [MARK_RSP_W-1:0] mark_receipt={mark_m_tag,mark_m_status,mark_m_account,mark_m_generation,
        mark_m_tick,mark_m_sequence,mark_m_peak,mark_m_mark,mark_m_drawdown};

    reg [DRIVE_W-1:0] drive;
    reg [5+2*ACCOUNTS:0] wanted_controls;
    reg [CFG_RSP_W-1:0] wanted_cfg;
    reg [MARK_RSP_W-1:0] wanted_mark;
    string vector_file,wave;
    integer fd,fields,edges=0,configs=0,marks=0,halted_edges=0;
    initial begin
        if (!$value$plusargs("vectors=%s",vector_file))
            $fatal(1,"+vectors is required");
        if ($value$plusargs("wave=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(1,tb_risk_drawdown_guard);
        end
        fd=$fopen(vector_file,"r");
        if (!fd) $fatal(1,"cannot open %s",vector_file);
        while (!$feof(fd)) begin
            fields=$fscanf(fd,"%h %h %h %h\n",drive,wanted_controls,wanted_cfg,wanted_mark);
            if (fields==4) begin
                @(negedge clk);
                {rst,now_tick,cfg_valid,cfg_m_ready,cfg_op,cfg_account,cfg_tag,cfg_generation,
                 cfg_loss_limit,cfg_age_limit,cfg_initial_tick,cfg_initial_sequence,cfg_initial_mark,
                 mark_valid,mark_m_ready,mark_account,mark_tag,mark_generation,mark_tick,
                 mark_sequence,mark_value}=drive;
                #1;
                if (!rst) begin
                    if (controls!==wanted_controls)
                        $fatal(1,"edge %0d tick %0d guard mismatch %h != %h",edges,now_tick,controls,wanted_controls);
                    if (cfg_m_valid && cfg_receipt!==wanted_cfg)
                        $fatal(1,"edge %0d control status=%0d reason=%0d: %h != %h",
                            edges,cfg_m_status,cfg_m_trip_reason,cfg_receipt,wanted_cfg);
                    if (mark_m_valid && mark_receipt!==wanted_mark)
                        $fatal(1,"edge %0d mark status=%0d drawdown=%0d: %h != %h",
                            edges,mark_m_status,mark_m_drawdown,mark_receipt,wanted_mark);
                    configs+=int'(cfg_m_valid && cfg_m_ready);
                    marks+=int'(mark_m_valid && mark_m_ready);
                    halted_edges+=int'(halt_request);
                end
                edges+=1;
                @(posedge clk);
            end else if (!$feof(fd))
                $fatal(1,"bad drawdown fixture at edge %0d",edges);
        end
        $fclose(fd);
        if (!configs || !marks || !halted_edges)
            $fatal(1,"drawdown channels failed coverage");
        $display("PASS drawdown accounts=%0d clocks=%0d control=%0d marks=%0d halted=%0d",
            ACCOUNTS,edges,configs,marks,halted_edges);
        $finish;
    end
endmodule

`default_nettype wire
