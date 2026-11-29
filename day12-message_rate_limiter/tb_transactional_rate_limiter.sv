`timescale 1ns/1ps
`default_nettype none

module tb_transactional_rate_limiter #(
    parameter integer TOKEN_W=8,
    parameter integer EPOCH_W=4,
    parameter integer TXN_W=6
);
    localparam integer GROUPS=2,SESSIONS=3,TICK_W=16,ROW_W=3;
    bit clk=0,rst=1;
    always #5 clk=!clk;
    logic [15:0] now_tick=0;
    wire time_fault,transaction_open,transaction_poisoned;
    wire [EPOCH_W-1:0] active_epoch;
    logic ctl_valid=0,ctl_enable=0,ctl_critical=0,ctl_m_ready=0;
    logic [1:0] ctl_op=0,ctl_group=0;
    logic [EPOCH_W-1:0] ctl_epoch=0;
    logic [TXN_W-1:0] ctl_token=0;
    logic [15:0] ctl_tag=0;
    logic [ROW_W-1:0] ctl_row=0;
    logic [TOKEN_W-1:0] ctl_cap=0,ctl_rate=0,ctl_floor=0;
    wire ctl_ready,ctl_m_valid;
    wire [3:0] ctl_m_status;
    wire [EPOCH_W-1:0] ctl_m_epoch;
    wire [TXN_W-1:0] ctl_m_token;
    wire [15:0] ctl_m_tag;
    wire [ROW_W-1:0] ctl_m_row;
    logic s_valid=0,a_ready=0,tx_ready=0;
    logic [1:0] s_session=0;
    logic [TOKEN_W-1:0] s_cost=0;
    logic [15:0] s_tag=0;
    logic [63:0] s_data=0;
    wire s_ready,a_valid,tx_valid;
    wire [2:0] a_status,a_mask;
    wire [1:0] a_session,a_group;
    wire [EPOCH_W-1:0] a_epoch,tx_epoch;
    wire [TICK_W-1:0] a_tick;
    wire [15:0] a_tag,tx_tag;
    wire [3*TOKEN_W-1:0] a_debt_before,a_debt_after;
    wire [63:0] tx_data;

    transactional_rate_limiter #(.GROUPS(GROUPS),.SESSIONS(SESSIONS),.TICK_W(TICK_W),.TOKEN_W(TOKEN_W),
        .EPOCH_W(EPOCH_W),.TXN_W(TXN_W)) dut (.*);

    logic want_ctl_ready,want_s_ready,want_open,want_poison,want_fault,want_ctl,want_a,want_tx;
    logic [EPOCH_W-1:0] want_epoch,want_ctl_epoch,want_a_epoch,want_tx_epoch;
    logic [TXN_W-1:0] want_ctl_token;
    logic [3:0] want_ctl_status;
    logic [15:0] want_ctl_tag,want_a_tag,want_tx_tag;
    logic [ROW_W-1:0] want_ctl_row;
    logic [2:0] want_a_status,want_a_mask;
    logic [1:0] want_a_session,want_a_group;
    logic [TICK_W-1:0] want_a_tick;
    logic [3*TOKEN_W-1:0] want_before,want_after;
    logic [63:0] want_data;
    logic [9:0] control_seen=0;
    logic [4:0] statuses=0;
    wire [TOKEN_W-1:0] port_debt_before=a_debt_before[TOKEN_W-1:0];
    wire [TOKEN_W-1:0] port_debt_after=a_debt_after[TOKEN_W-1:0];
    integer rows=0,tx_outputs=0,held=0,cutoff=0,old_epoch_tx=0;
    string vectors,wave;

    initial begin
        integer fd,n;
        if (!$value$plusargs("vectors=%s",vectors)) $fatal(1,"supply vector file");
        if ($value$plusargs("wave=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(0,tb_transactional_rate_limiter);
        end
        fd=$fopen(vectors,"r");
        if (!fd) $fatal(1,"could not open vector tape");
        while (!$feof(fd)) begin
            @(negedge clk);
            n=$fscanf(fd,{"%h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h ",
                "%h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h %h\n"},
                rst,now_tick,ctl_valid,ctl_op,ctl_epoch,ctl_token,ctl_tag,ctl_row,ctl_enable,ctl_group,ctl_critical,
                ctl_cap,ctl_rate,ctl_floor,ctl_m_ready,s_valid,s_session,s_cost,s_tag,s_data,a_ready,tx_ready,
                want_ctl_ready,want_s_ready,want_epoch,want_open,want_poison,want_fault,
                want_ctl,want_ctl_status,want_ctl_epoch,want_ctl_token,want_ctl_tag,want_ctl_row,
                want_a,want_a_status,want_a_mask,want_a_session,want_a_group,want_a_epoch,want_a_tick,
                want_a_tag,want_before,want_after,want_tx,want_data,want_tx_tag,want_tx_epoch);
            if (n!=48) $fatal(1,"invalid vector at row %0d fields=%0d",rows,n);
            #1;
            if (rst) begin
                if (ctl_ready || s_ready || ctl_m_valid || a_valid || tx_valid)
                    $fatal(1,"reset allowed a visible transfer");
            end else begin
                if ({ctl_ready,s_ready,active_epoch,transaction_open,transaction_poisoned,time_fault,
                     ctl_m_valid,a_valid,tx_valid} !== {want_ctl_ready,want_s_ready,want_epoch,want_open,
                     want_poison,want_fault,want_ctl,want_a,want_tx})
                    $fatal(1,"row %0d slots, epochs or ready differ ready ctl/data %b%b/%b%b",
                           rows,ctl_ready,s_ready,want_ctl_ready,want_s_ready);
                if (ctl_m_valid) begin
                    if ({ctl_m_status,ctl_m_epoch,ctl_m_token,ctl_m_tag,ctl_m_row} !==
                        {want_ctl_status,want_ctl_epoch,want_ctl_token,want_ctl_tag,want_ctl_row})
                        $fatal(1,"row %0d control response status %0d/%0d",rows,ctl_m_status,want_ctl_status);
                    control_seen[ctl_m_status]=1;
                end
                if (a_valid) begin
                    if ({a_status,a_mask,a_session,a_group,a_epoch,a_tick,a_tag,a_debt_before,a_debt_after} !==
                        {want_a_status,want_a_mask,want_a_session,want_a_group,want_a_epoch,want_a_tick,
                         want_a_tag,want_before,want_after})
                        $fatal(1,"row %0d audit mismatch status %0d/%0d debt %h/%h expected %h/%h",
                               rows,a_status,want_a_status,a_debt_before,a_debt_after,want_before,want_after);
                    statuses[a_status]=1;
                end
                if (tx_valid) begin
                    if ({tx_data,tx_tag,tx_epoch} !== {want_data,want_tx_tag,want_tx_epoch})
                        $fatal(1,"row %0d transmit payload or pinned epoch changed",rows);
                    if (tx_ready) tx_outputs++;
                    if (tx_epoch!=active_epoch) old_epoch_tx++;
                end
                if ((tx_valid && !tx_ready) || (a_valid && !a_ready) || (ctl_m_valid && !ctl_m_ready))
                    held++;
                if (ctl_valid && ctl_ready && ctl_op==2 && s_valid && !s_ready)
                    cutoff++;
            end
            rows++;
        end
        $fclose(fd);
        if (control_seen!==10'h3ff || statuses!==5'h1f || tx_outputs<3 ||
            !cutoff || !old_epoch_tx || held<3)
            $fatal(1,"insufficient cases ctl=%h data=%h tx=%0d commit=%0d old=%0d holds=%0d",
                   control_seen,statuses,tx_outputs,cutoff,old_epoch_tx,held);
        $display("PASS transactional hierarchy: %0d edges, %0d egress words, %0d held cycles, %0d commit fences",
                 rows,tx_outputs,held,cutoff);
        $finish;
    end
endmodule
`default_nettype wire
