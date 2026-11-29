`timescale 1ns/1ps
`default_nettype none

// One atomic port/group/session policy image, with independently retained debt.
module transactional_rate_limiter #(
    parameter integer GROUPS=2,
    parameter integer SESSIONS=4,
    parameter integer TICK_W=40,
    parameter integer TOKEN_W=16,
    parameter integer EPOCH_W=8,
    parameter integer TXN_W=8,
    parameter integer DATA_W=64,
    localparam integer ROWS=1+GROUPS+SESSIONS,
    localparam integer ROW_W=$clog2(ROWS+1),
    localparam integer GROUP_W=$clog2(GROUPS+1),
    localparam integer SESSION_W=$clog2(SESSIONS+1)
) (
    input wire clk,
    input wire rst,
    input wire [TICK_W-1:0] now_tick,
    output logic time_fault,
    output logic [EPOCH_W-1:0] active_epoch,
    output logic transaction_open,
    output logic transaction_poisoned,

    input wire ctl_valid,
    output wire ctl_ready,
    input wire [1:0] ctl_op,
    input wire [EPOCH_W-1:0] ctl_epoch,
    input wire [TXN_W-1:0] ctl_token,
    input wire [15:0] ctl_tag,
    input wire [ROW_W-1:0] ctl_row,
    input wire ctl_enable,
    input wire [GROUP_W-1:0] ctl_group,
    input wire ctl_critical,
    input wire [TOKEN_W-1:0] ctl_cap, ctl_rate, ctl_floor,
    output wire ctl_m_valid,
    input wire ctl_m_ready,
    output logic [3:0] ctl_m_status,
    output logic [EPOCH_W-1:0] ctl_m_epoch,
    output logic [TXN_W-1:0] ctl_m_token,
    output logic [15:0] ctl_m_tag,
    output logic [ROW_W-1:0] ctl_m_row,

    input wire s_valid,
    output wire s_ready,
    input wire [SESSION_W-1:0] s_session,
    input wire [TOKEN_W-1:0] s_cost,
    input wire [15:0] s_tag,
    input wire [DATA_W-1:0] s_data,
    output wire a_valid,
    input wire a_ready,
    output logic [2:0] a_status,
    output logic [2:0] a_mask,
    output logic [SESSION_W-1:0] a_session,
    output logic [GROUP_W-1:0] a_group,
    output logic [EPOCH_W-1:0] a_epoch,
    output logic [TICK_W-1:0] a_tick,
    output logic [15:0] a_tag,
    output logic [3*TOKEN_W-1:0] a_debt_before, a_debt_after,
    output wire tx_valid,
    input wire tx_ready,
    output wire [DATA_W-1:0] tx_data,
    output wire [15:0] tx_tag,
    output wire [EPOCH_W-1:0] tx_epoch
);
    localparam logic [1:0] BEGIN_TX=0, STAGE=1, COMMIT=2, ABORT=3;
    localparam logic [3:0] OK=0, STALE=1, IN_USE=2, BAD_ROW=3, BAD_FIELDS=4,
                           POISON=5, TOPOLOGY=6, LIVE_DEBT=7, EXHAUSTED=8, BAD_TIME=9;
    localparam logic [2:0] PASS=0, LIMITED=1, DISABLED=2, INVALID=3, TIME_FAULT=4;
    localparam logic [TOKEN_W-1:0] CEILING={TOKEN_W{1'b1}};
    typedef struct packed {
        logic enabled;
        logic [GROUP_W-1:0] parent;
        logic critical;
        logic [TOKEN_W-1:0] cap, rate, floor;
    } profile_t;

    profile_t profile [0:ROWS-1], shadow [0:ROWS-1];
    logic [ROWS-1:0] dirty;
    logic [TOKEN_W-1:0] debt [0:ROWS-1];
    logic [TICK_W-1:0] anchor [0:ROWS-1];
    wire [ROWS-1:0][TOKEN_W-1:0] decayed;
    wire [ROWS-1:0] effective_enabled, active_enabled, active_critical;
    wire [ROWS-1:0][GROUP_W-1:0] effective_parent, active_parent;
    wire [ROWS-1:0][TOKEN_W-1:0] active_cap, active_floor;

    logic [TXN_W-1:0] transaction;
    logic previous_valid;
    logic [TICK_W-1:0] previous_tick;
    wire backwards=previous_valid && now_tick<previous_tick;
    wire invalid_time=time_fault || backwards;

    logic ctl_reply;
    logic [3:0] ctl_result;
    logic [ROW_W-1:0] result_row;
    logic topology_ok, migration_ok;
    logic [ROW_W-1:0] topology_row, migration_row;
    wire ctl_take=ctl_valid && ctl_ready;
    wire owner=transaction_open && ctl_token==transaction && ctl_epoch==active_epoch;
    wire row_ok=ctl_row<ROW_W'(ROWS);
    wire session_row=ctl_row>ROW_W'(GROUPS);
    wire stage_shape=ctl_enable ?
        (ctl_cap!=0 && ctl_rate<=ctl_cap && ctl_floor<=ctl_cap &&
         (session_row ? ctl_group<GROUP_W'(GROUPS) && ctl_floor==0 : ctl_group==0 && !ctl_critical)) :
        {ctl_cap,ctl_rate,ctl_floor,ctl_group,ctl_critical}==0;
    wire empty_command={ctl_row,ctl_enable,ctl_group,ctl_critical,ctl_cap,ctl_rate,ctl_floor}==0;
    wire open_transaction=ctl_take && ctl_op==BEGIN_TX && ctl_result==OK;
    wire install=ctl_take && ctl_op==COMMIT && ctl_result==OK;
    wire close_transaction=ctl_take && owner && empty_command && (ctl_op==COMMIT || ctl_op==ABORT);
    wire fence=ctl_take && ctl_op==COMMIT && owner && empty_command;

    initial begin
        if (GROUPS<1 || SESSIONS<1 || TICK_W<2 || TOKEN_W<1 || EPOCH_W<1 || TXN_W<1 || DATA_W<1)
            $fatal(1,"unsupported transaction limiter geometry");
    end

    for (genvar row=0;row<ROWS;row++) begin : rate_at_edge
        profile_t current, proposed;
        wire chronological;
        wire unused_proposal = ^{proposed.critical,proposed.cap,proposed.rate,proposed.floor};
        wire [TOKEN_W-1:0] complement;
        assign current=profile[row];
        assign proposed=dirty[row] ? shadow[row] : current;
        assign effective_enabled[row]=proposed.enabled;
        assign effective_parent[row]=proposed.parent;
        assign active_enabled[row]=current.enabled;
        assign active_parent[row]=current.parent;
        assign active_critical[row]=current.critical;
        assign active_cap[row]=current.cap;
        assign active_floor[row]=current.floor;

        // Extending the absolute ticks by one bit makes the full unsigned
        // native span representable by the existing refill primitive.
        rate_refill #(.TICK_W(TICK_W+1),.TOKEN_W(TOKEN_W)) refill_debt (
            .tick({1'b0,now_tick}),.anchor({1'b0,anchor[row]}),
            .balance(CEILING-debt[row]),.capacity(CEILING),.rate(current.rate),
            .chronological,.available(complement)
        );
        assign decayed[row]=current.enabled && chronological ? CEILING-complement : debt[row];
    end

    always @* begin
        topology_ok=1;
        migration_ok=1;
        {topology_row,migration_row}='0;
        for (integer row=1+GROUPS;row<ROWS;row++) begin
            if (effective_enabled[row]) begin
                if (topology_ok && (!effective_enabled[0] ||
                    effective_parent[row]>=GROUP_W'(GROUPS) ||
                    !effective_enabled[1+int'(effective_parent[row])])) begin
                    topology_ok=0;
                    topology_row=ROW_W'(row);
                end
                if (migration_ok && effective_parent[row]!=active_parent[row] && decayed[row]!=0) begin
                    migration_ok=0;
                    migration_row=ROW_W'(row);
                end
            end
        end
    end

    always @* begin
        ctl_result=OK;
        result_row=0;
        if (ctl_op==BEGIN_TX) begin
            if (!empty_command || ctl_token!=0)
                ctl_result=BAD_FIELDS;
            else if (ctl_epoch!=active_epoch)
                ctl_result=STALE;
            else if (transaction_open)
                ctl_result=IN_USE;
            else if ((&transaction) || (&active_epoch))
                ctl_result=EXHAUSTED;
            else if (invalid_time)
                ctl_result=BAD_TIME;
        end else if (!owner) begin
            ctl_result=STALE;
        end else if (ctl_op==STAGE) begin
            result_row=ctl_row;
            if (transaction_poisoned)
                ctl_result=POISON;
            else if (invalid_time)
                ctl_result=BAD_TIME;
            else if (!row_ok)
                ctl_result=BAD_ROW;
            else if (!stage_shape)
                ctl_result=BAD_FIELDS;
        end else if (!empty_command) begin
            ctl_result=BAD_FIELDS;
        end else if (ctl_op==COMMIT) begin
            if (transaction_poisoned)
                ctl_result=POISON;
            else if (invalid_time)
                ctl_result=BAD_TIME;
            else if (&active_epoch)
                ctl_result=EXHAUSTED;
            else if (!topology_ok) begin
                ctl_result=TOPOLOGY;
                result_row=topology_row;
            end else if (!migration_ok) begin
                ctl_result=LIVE_DEBT;
                result_row=migration_row;
            end
        end
    end

    assign ctl_m_valid=!rst && ctl_reply;
    assign ctl_ready=!rst && (!ctl_reply || ctl_m_ready);

    logic data_slot,audit_done,tx_done;
    logic [DATA_W-1:0] payload;
    wire forward=a_status==PASS;
    wire retire=data_slot && (audit_done || a_ready) && (!forward || tx_done || tx_ready);
    assign s_ready=!rst && !fence && (!data_slot || retire);
    wire take=s_valid && s_ready;
    assign a_valid=!rst && data_slot && !audit_done;
    assign tx_valid=!rst && data_slot && forward && !tx_done;
    assign {tx_data,tx_tag,tx_epoch}={payload,a_tag,a_epoch};

    wire session_ok=s_session<SESSION_W'(SESSIONS);
    wire [ROW_W-1:0] pick_session=session_ok ? ROW_W'(1+GROUPS)+ROW_W'(s_session) : '0;
    wire [GROUP_W-1:0] pick_group=active_parent[pick_session];
    wire [ROW_W-1:0] path [0:2];
    assign path[0]=0;
    assign path[1]=ROW_W'(1)+ROW_W'(pick_group);
    assign path[2]=pick_session;
    wire [2:0] path_enabled,path_low;
    wire [2:0][TOKEN_W-1:0] before_debit,after_debit;
    wire critical=active_critical[pick_session];
    wire [2:0] data_status=!session_ok || s_cost==0 ? INVALID :
                           invalid_time ? TIME_FAULT : path_enabled!=3'b111 ? DISABLED :
                           path_low!=0 ? LIMITED : PASS;
    wire [2:0] data_mask=data_status==DISABLED ? ~path_enabled : data_status==LIMITED ? path_low : '0;
    wire consume=take && data_status==PASS;

    for (genvar scope=0;scope<3;scope++) begin : offer_layers
        localparam integer REQUIRED_W=TOKEN_W+2;
        wire [ROW_W-1:0] row=path[scope];
        wire [REQUIRED_W-1:0] required=REQUIRED_W'(decayed[row])+REQUIRED_W'(s_cost)+
            (critical ? REQUIRED_W'(0) : REQUIRED_W'(active_floor[row]));
        assign path_enabled[scope]=active_enabled[row];
        assign path_low[scope]=required>REQUIRED_W'(active_cap[row]);
        assign before_debit[scope]=session_ok ? (invalid_time ? debt[row] : decayed[row]) : TOKEN_W'(0);
        assign after_debit[scope]=data_status==PASS ? before_debit[scope]+s_cost : before_debit[scope];
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            {time_fault,previous_valid,previous_tick,active_epoch,transaction,transaction_open,
             transaction_poisoned,dirty,ctl_reply,ctl_m_status,ctl_m_epoch,ctl_m_token,ctl_m_tag,ctl_m_row} <= '0;
            for (integer row=0;row<ROWS;row++) begin
                profile[row] <= '0;
                debt[row] <= 0;
                anchor[row] <= 0;
            end
        end else begin
            previous_valid <= 1;
            if (!backwards)
                previous_tick <= now_tick;
            if (backwards)
                time_fault <= 1;
            if (ctl_ready)
                ctl_reply <= ctl_valid;
            if (ctl_take) begin
                ctl_m_status <= ctl_result;
                ctl_m_epoch <= install ? active_epoch+1'b1 : active_epoch;
                ctl_m_token <= open_transaction ? transaction+1'b1 : transaction;
                ctl_m_tag <= ctl_tag;
                ctl_m_row <= result_row;
                if (open_transaction) begin
                    transaction <= transaction+1'b1;
                    transaction_open <= 1;
                    {transaction_poisoned,dirty} <= '0;
                end else if (close_transaction) begin
                    {transaction_open,transaction_poisoned,dirty} <= '0;
                end else if (ctl_op==STAGE && owner) begin
                    if (ctl_result==OK) begin
                        shadow[ctl_row] <= {ctl_enable,
                            ctl_enable ? ctl_group : active_parent[ctl_row],
                            ctl_critical,ctl_cap,ctl_rate,ctl_floor};
                        dirty[ctl_row] <= 1;
                    end else if (ctl_result==BAD_ROW || ctl_result==BAD_FIELDS) begin
                        transaction_poisoned <= 1;
                    end
                end
            end
            if (install) begin
                active_epoch <= active_epoch+1'b1;
                for (integer row=0;row<ROWS;row++)
                    if (dirty[row]) begin
                        profile[row] <= shadow[row];
                        debt[row] <= decayed[row];
                        anchor[row] <= now_tick;
                    end
            end else if (consume) begin
                for (integer scope=0;scope<3;scope++) begin
                    debt[path[scope]] <= after_debit[scope];
                    anchor[path[scope]] <= now_tick;
                end
            end
        end
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            {data_slot,audit_done,tx_done,payload,a_status,a_mask,a_session,a_group,a_epoch,
             a_tick,a_tag,a_debt_before,a_debt_after} <= '0;
        end else if (take) begin
            data_slot <= 1;
            {audit_done,tx_done} <= 0;
            {payload,a_status,a_mask,a_session,a_group,a_epoch,a_tick,a_tag,a_debt_before,a_debt_after} <=
                {s_data,data_status,data_mask,s_session,pick_group,active_epoch,now_tick,s_tag,before_debit,after_debit};
        end else if (retire) begin
            {data_slot,audit_done,tx_done} <= 0;
        end else begin
            if (a_valid && a_ready)
                audit_done <= 1;
            if (tx_valid && tx_ready)
                tx_done <= 1;
        end
    end
`ifdef FORMAL_ATOMIC_PROFILES
    logic initialized=0;
    always @(posedge clk) begin
        initialized <= 1;
        if (!initialized)
            assume (rst);
        if (rst)
            assert (!s_ready && !ctl_ready && !a_valid && !tx_valid && !ctl_m_valid);
        if (initialized && !rst && $past(!rst)) begin
            if ($past(ctl_m_valid && !ctl_m_ready))
                assert (ctl_m_valid && $stable({ctl_m_status,ctl_m_epoch,ctl_m_token,ctl_m_tag,ctl_m_row}));
            if ($past(a_valid && !a_ready))
                assert (a_valid && $stable({a_status,a_mask,a_session,a_group,a_epoch,a_tick,a_tag,
                                            a_debt_before,a_debt_after}));
            if ($past(tx_valid && !tx_ready))
                assert (tx_valid && $stable({tx_data,tx_tag,tx_epoch}));
            assert (!(consume && fence));
            if (consume)
                assert (path_enabled==3'b111 && path_low==0 && !invalid_time);
            if (install)
                assert (owner && !transaction_poisoned && topology_ok && migration_ok && !invalid_time);
            if ($past(install))
                assert (active_epoch==$past(active_epoch)+1'b1 && !transaction_open);
            else
                assert ($stable(active_epoch));
            if ($past(open_transaction))
                assert (transaction==$past(transaction)+1'b1 && transaction_open && dirty==0);
            if ($past(time_fault || backwards))
                assert (time_fault && !consume && !install);
            if ($past(ctl_take && ctl_op==STAGE && owner &&
                       (ctl_result==BAD_ROW || ctl_result==BAD_FIELDS)))
                assert (transaction_poisoned && $stable(dirty));
        end
    end
    for (genvar row=0;row<ROWS;row++) begin : formal_debt
        wire debit_row=consume && (path[0]==ROW_W'(row) || path[1]==ROW_W'(row) || path[2]==ROW_W'(row));
        wire changed_row=install && dirty[row];
        always @(posedge clk) if (initialized && !rst && $past(!rst)) begin
            if ($past(changed_row)) begin
                assert (profile[row]==$past(shadow[row]));
                assert (debt[row]==$past(decayed[row]) && anchor[row]==$past(now_tick));
            end else begin
                assert ($stable(profile[row]));
                if ($past(debit_row))
                    assert (debt[row]==$past(decayed[row]+s_cost) && anchor[row]==$past(now_tick));
                else
                    assert ($stable({debt[row],anchor[row]}));
            end
        end
    end
`endif
endmodule

`default_nettype wire
