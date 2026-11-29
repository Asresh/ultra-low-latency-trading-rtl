`timescale 1ns/1ps
`default_nettype none

module tb_scheduled_quota_ledger #(
    parameter integer SESSIONS=3,
    parameter integer TICKETS=6,
    parameter integer SPAN_LOG=2,
    localparam integer COST_W=6,
    localparam integer TICK_W=8,
    localparam integer GEN_W=3,
    localparam integer POLICY_W=4,
    localparam integer SPAN=1<<SPAN_LOG,
    localparam integer LEN_W=$clog2(SPAN+1),
    localparam integer KEY_W=$clog2(SESSIONS+1),
    localparam integer SLOT_W=$clog2(TICKETS+1),
    localparam integer SUM_W=COST_W+$clog2(SPAN+TICKETS+2),
    localparam integer ADMIN_W=3+16+KEY_W+SLOT_W+GEN_W+POLICY_W+TICK_W+COST_W+LEN_W,
    localparam integer CLAIM_W=16+SLOT_W+GEN_W+KEY_W,
    localparam integer DRIVE_W=5+TICK_W+ADMIN_W+CLAIM_W,
    localparam integer ACK_W=16+4+SLOT_W+POLICY_W+GEN_W+KEY_W+TICK_W+COST_W+LEN_W+3+2+2*SUM_W,
    localparam integer CLAIM_ACK_W=16+4+SLOT_W+GEN_W+KEY_W+TICK_W+COST_W
);
    reg clk=0;
    always #5 clk=~clk;
    reg rst=1;
    reg [TICK_W-1:0] now_tick;
    wire time_fault;
    wire [POLICY_W-1:0] policy_epoch;

    reg ctl_valid;
    wire ctl_ready;
    reg [2:0] ctl_op;
    reg [15:0] ctl_tag;
    reg [KEY_W-1:0] ctl_session;
    reg [SLOT_W-1:0] ctl_slot;
    reg [GEN_W-1:0] ctl_generation;
    reg [POLICY_W-1:0] ctl_policy;
    reg [TICK_W-1:0] ctl_due;
    reg [COST_W-1:0] ctl_cost;
    reg [LEN_W-1:0] ctl_window;

    wire ctl_m_valid;
    reg ctl_m_ready;
    wire [15:0] ctl_m_tag;
    wire [3:0] ctl_m_status;
    wire [SLOT_W-1:0] ctl_m_slot;
    wire [GEN_W-1:0] ctl_m_generation;
    wire [POLICY_W-1:0] ctl_m_policy;
    wire [KEY_W-1:0] ctl_m_session;
    wire [TICK_W-1:0] ctl_m_due;
    wire [COST_W-1:0] ctl_m_cost;
    wire [LEN_W-1:0] ctl_m_window;
    wire [2:0] ctl_m_state;
    wire [1:0] ctl_m_blocked;
    wire [SUM_W-1:0] ctl_m_port_peak,ctl_m_session_peak;

    reg claim_valid;
    wire claim_ready;
    reg [15:0] claim_tag;
    reg [SLOT_W-1:0] claim_slot;
    reg [GEN_W-1:0] claim_generation;
    reg [KEY_W-1:0] claim_session;
    wire claim_fire;
    wire claim_m_valid;
    reg claim_m_ready;
    wire [15:0] claim_m_tag;
    wire [3:0] claim_m_status;
    wire [SLOT_W-1:0] claim_m_slot;
    wire [GEN_W-1:0] claim_m_generation;
    wire [KEY_W-1:0] claim_m_session;
    wire [TICK_W-1:0] claim_m_tick;
    wire [COST_W-1:0] claim_m_cost;

    scheduled_quota_ledger #(.SESSIONS(SESSIONS),.TICKETS(TICKETS),.SPAN_LOG(SPAN_LOG),
        .COST_W(COST_W),.TICK_W(TICK_W),.GEN_W(GEN_W),.POLICY_W(POLICY_W)) dut (.*);

    wire [POLICY_W+5:0] control={time_fault,policy_epoch,ctl_ready,ctl_m_valid,
                                claim_ready,claim_fire,claim_m_valid};
    wire [ACK_W-1:0] acknowledgement={
        ctl_m_tag,ctl_m_status,ctl_m_slot,ctl_m_policy,ctl_m_generation,ctl_m_session,
        ctl_m_due,ctl_m_cost,ctl_m_window,ctl_m_state,ctl_m_blocked,ctl_m_port_peak,ctl_m_session_peak
    };
    wire [CLAIM_ACK_W-1:0] claim_acknowledgement={
        claim_m_tag,claim_m_status,claim_m_slot,claim_m_generation,claim_m_session,claim_m_tick,claim_m_cost
    };

    integer descriptor,fields,cycle=0,controls=0,claims=0,launches=0;
    reg [DRIVE_W-1:0] drive;
    reg [POLICY_W+5:0] wanted_control;
    reg [ACK_W-1:0] wanted_admin;
    reg [CLAIM_ACK_W-1:0] wanted_claim;
    string vectors,wave;

    initial begin
        if (!$value$plusargs("vectors=%s",vectors))
            $fatal(1,"+vectors is required");
        if ($value$plusargs("wave=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(1,tb_scheduled_quota_ledger);
        end
        descriptor=$fopen(vectors,"r");
        if (!descriptor)
            $fatal(1,"cannot open %s",vectors);
        while (!$feof(descriptor)) begin
            fields=$fscanf(descriptor,"%h %h %h %h\n",drive,wanted_control,wanted_admin,wanted_claim);
            if (fields==4) begin
                @(negedge clk);
                {rst,now_tick,ctl_valid,ctl_m_ready,ctl_op,ctl_tag,ctl_session,ctl_slot,ctl_generation,
                 ctl_policy,ctl_due,ctl_cost,ctl_window,claim_valid,claim_m_ready,claim_tag,
                 claim_slot,claim_generation,claim_session}=drive;
                #1;
                if (!rst) begin
                    if (control!==wanted_control)
                        $fatal(1,"cycle=%0d tick=%0d control actual=%x expected=%x",
                            cycle,now_tick,control,wanted_control);
                    if (ctl_m_valid && acknowledgement!==wanted_admin)
                        $fatal(1,"cycle=%0d admin tag=%0d status=%0d state=%0d peaks=%0d/%0d actual=%x expected=%x",
                            cycle,ctl_m_tag,ctl_m_status,ctl_m_state,ctl_m_port_peak,ctl_m_session_peak,
                            acknowledgement,wanted_admin);
                    if (claim_m_valid && claim_acknowledgement!==wanted_claim)
                        $fatal(1,"cycle=%0d claim tag=%0d status=%0d actual=%x expected=%x",
                            cycle,claim_m_tag,claim_m_status,claim_acknowledgement,wanted_claim);
                    controls=controls+int'(ctl_m_valid && ctl_m_ready);
                    claims=claims+int'(claim_m_valid && claim_m_ready);
                    launches=launches+int'(claim_fire);
                end
                cycle=cycle+1;
                @(posedge clk);
            end else if (!$feof(descriptor))
                $fatal(1,"malformed entry at cycle %0d",cycle);
        end
        $fclose(descriptor);
        if (!controls || !claims || !launches)
            $fatal(1,"no meaningful quota activity verified");
        $display("PASS quota calendar %0d/%0d/%0d: clocks=%0d admin=%0d claims=%0d exact_handoffs=%0d",
            SESSIONS,TICKETS,SPAN,cycle,controls,claims,launches);
        $finish;
    end
endmodule

`default_nettype wire
