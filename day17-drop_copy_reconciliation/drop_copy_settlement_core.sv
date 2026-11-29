`timescale 1ns/1ps
`default_nettype none
`include "reconcile_defs.svh"

// Convert definitive, paired drop-copy fills and busts into namespace
// balances. Lifecycle identity ignores evidence epoch so replay across a
// restart cannot apply an old execution again while its record is retained.
module drop_copy_settlement_core #(
    parameter integer NAMESPACES=3,
    parameter integer SLOTS=12,
    localparam integer NS_W=$clog2(NAMESPACES+1),
    localparam integer COUNT_W=$clog2(SLOTS+1),
    localparam integer POS_W=25+COUNT_W,
    localparam integer CASH_W=57+COUNT_W
) (
    input wire clk,
    input wire rst,
    input wire s_valid,
    output wire s_ready,
    input wire [NS_W-1:0] s_namespace,
    input wire [3:0] s_status,
    input wire [1:0] s_source,
    input wire [`DC_KEY_W-1:0] s_key,
    input wire [`DC_PAYLOAD_W-1:0] s_expected,s_observed,
    input wire [3:0] s_diff,

    output wire m_valid,
    input wire m_ready,
    output logic [3:0] m_outcome,
    output logic [NS_W-1:0] m_namespace,
    output logic [`DC_KEY_W-1:0] m_key,
    output logic [15:0] m_epoch,
    output logic [1:0] m_state,
    output logic signed [POS_W-1:0] m_position,
    output logic signed [CASH_W-1:0] m_cash,
    output logic [COUNT_W-1:0] m_open,
    output wire [NAMESPACES*POS_W-1:0] position,
    output wire [NAMESPACES*CASH_W-1:0] cash,
    output wire [NAMESPACES*COUNT_W-1:0] open_count,
    output wire [NAMESPACES*COUNT_W-1:0] deferred_bust_count,
    output wire [NAMESPACES*16-1:0] active_epochs,
    output wire [COUNT_W-1:0] occupied_count,
    input wire [COUNT_W-1:0] checkpoint_index,
    input wire checkpoint_epoch,
    input wire checkpoint_load,
    input wire [146:0] checkpoint_input,
    output wire [146:0] checkpoint_output,
    output wire checkpoint_ok
);
    localparam integer INDEX_W=SLOTS>1 ? $clog2(SLOTS) : 1;
    localparam integer NS_INDEX_W=NAMESPACES>1 ? $clog2(NAMESPACES) : 1;
    localparam logic [1:0] FREE=0,LIVE=1,BUST_FIRST=2,CLOSED=3;
    localparam logic [3:0] FILL=0,BUST=1,STAGED_BUST=2,SUPPRESSED_FILL=3,DUPLICATE=4,
                           CONFLICT=5,FULL=6,STALE=7,BAD=8,NEW_EPOCH=9;
    if (SLOTS<NAMESPACES || NAMESPACES<1) begin : g_bad_geometry
        initial $fatal(1, "each namespace needs at least one lifecycle row");
    end
    logic pending;
    logic [1:0] lifecycle [0:SLOTS-1];
    logic [55:0] slot_id [0:SLOTS-1];
    logic [`DC_PAYLOAD_W-1:0] fingerprint [0:SLOTS-1];
    logic [15:0] epochs [0:NAMESPACES-1];
    logic signed [POS_W-1:0] positions [0:NAMESPACES-1];
    logic signed [CASH_W-1:0] balances [0:NAMESPACES-1];
    logic [COUNT_W-1:0] outstanding [0:NAMESPACES-1];

    wire epoch_report=s_status==`DC_RESTART;
    wire native_match=s_status==`DC_MATCH;
    wire relevant=epoch_report || native_match;
    wire checkpoint_slot_ok=int'(checkpoint_index)<SLOTS;
    wire checkpoint_ns_ok=int'(checkpoint_index)<NAMESPACES;
    wire [INDEX_W-1:0] checkpoint_slot=checkpoint_slot_ok ? INDEX_W'(checkpoint_index) : '0;
    wire [NS_INDEX_W-1:0] checkpoint_owner=NS_INDEX_W'(int'(checkpoint_index)%NAMESPACES);
    wire [1:0] checkpoint_state=checkpoint_input[146:145];
    wire [55:0] checkpoint_id=checkpoint_input[144:89];
    wire [88:0] checkpoint_fingerprint=checkpoint_input[88:0];
    logic checkpoint_duplicate;
    always @* begin
        checkpoint_duplicate=0;
        for (integer slot=0;slot<SLOTS;slot=slot+1)
            if (lifecycle[slot]!=FREE && slot%NAMESPACES==int'(checkpoint_owner) &&
                slot_id[slot]==checkpoint_id)
                checkpoint_duplicate=1;
    end
    assign checkpoint_ok=checkpoint_epoch ? checkpoint_ns_ok && checkpoint_input[146:16]=='0 :
        checkpoint_slot_ok && lifecycle[checkpoint_slot]==FREE &&
        (checkpoint_state==FREE ? checkpoint_input[144:0]=='0 :
          checkpoint_id[31:0]!=0 && checkpoint_fingerprint[56:33]!=0 && !checkpoint_duplicate);
    assign checkpoint_output=checkpoint_epoch ? 147'(epochs[checkpoint_owner]) :
        (lifecycle[checkpoint_slot]==FREE ? '0 :
         {lifecycle[checkpoint_slot],slot_id[checkpoint_slot],fingerprint[checkpoint_slot]});

    wire legal_namespace=int'(s_namespace)<NAMESPACES;
    wire [NS_INDEX_W-1:0] target=legal_namespace ? NS_INDEX_W'(s_namespace) : '0;
    wire [15:0] observed_epoch=s_key[73:58];
    wire [55:0] identity=s_key[57:2];
    wire [1:0] event_kind=s_key[1:0];
    wire bust=event_kind==1;
    wire [23:0] quantity=s_observed[56:33];
    wire [31:0] price=s_observed[32:1];
    wire side=s_observed[0];
    wire match_shape = s_source<2 && s_diff==0 && s_expected==s_observed &&
                       s_key[33:2]!=0 && event_kind<2 && quantity!=0;
    wire epoch_shape = s_source==3 && s_key[57:0]=='0 &&
                       s_diff==0 && s_expected=='0 && s_observed=='0;

    assign m_valid=!rst && pending;
    assign s_ready=!rst && !checkpoint_load && (!relevant || !pending || m_ready);
    wire take=s_valid && s_ready && relevant;

    logic located,available;
    logic [INDEX_W-1:0] match_at,free_at;
    logic [COUNT_W-1:0] occupied;
    always @* begin
        located=0;
        available=0;
        match_at='0;
        free_at='0;
        occupied='0;
        for (integer slot=0;slot<SLOTS;slot=slot+1) begin
            if (lifecycle[slot]==FREE) begin
                if (!available && slot % NAMESPACES==int'(target)) begin
                    available=1;
                    free_at=INDEX_W'(slot);
                end
            end else begin
                occupied=occupied+1'b1;
                if (!located && slot_id[slot]==identity && slot % NAMESPACES==int'(target)) begin
                    located=1;
                    match_at=INDEX_W'(slot);
                end
            end
        end
    end
    assign occupied_count=occupied;

    wire [1:0] old_state=located ? lifecycle[match_at] : FREE;
    wire disagreement=located && fingerprint[match_at]!=s_observed;
    logic [3:0] result;
    logic [1:0] result_state;
    always @* begin
        result_state=old_state;
        if (!legal_namespace || (epoch_report ? !epoch_shape : !match_shape))
            result=BAD;
        else if (epoch_report)
            result=observed_epoch>epochs[target] ? NEW_EPOCH : STALE;
        else if (observed_epoch!=epochs[target])
            result=STALE;
        else if (disagreement)
            result=CONFLICT;
        else if (!located) begin
            if (!available)
                result=FULL;
            else begin
                result=bust ? STAGED_BUST : FILL;
                result_state=bust ? BUST_FIRST : LIVE;
            end
        end else if (bust && old_state==LIVE) begin
            result=BUST;
            result_state=CLOSED;
        end else if (!bust && old_state==BUST_FIRST) begin
            result=SUPPRESSED_FILL;
            result_state=CLOSED;
        end else
            result=DUPLICATE;
        if (!legal_namespace || epoch_report)
            result_state=FREE;
    end

    wire delta = result==FILL || result==BUST;
    wire subtract = side ^ (result==BUST);
    wire [23:0] effective_qty=checkpoint_load ? checkpoint_fingerprint[56:33] : quantity;
    wire [31:0] effective_price=checkpoint_load ? checkpoint_fingerprint[32:1] : price;
    wire [55:0] gross=effective_qty*effective_price;
    wire signed [POS_W-1:0] pos_delta = $signed(POS_W'(effective_qty));
    wire signed [CASH_W-1:0] cash_delta = $signed(CASH_W'(gross));
    wire signed [POS_W-1:0] changed_position =
        positions[target]+(delta ? (subtract ? -pos_delta : pos_delta) : POS_W'(0));
    wire signed [CASH_W-1:0] changed_cash =
        balances[target]+(delta ? (subtract ? -cash_delta : cash_delta) : CASH_W'(0));
    wire [COUNT_W-1:0] changed_open =
        outstanding[target]+COUNT_W'(result==FILL)-COUNT_W'(result==BUST);

    for (genvar ns=0;ns<NAMESPACES;ns=ns+1) begin : g_reads
        logic [COUNT_W-1:0] deferred;
        always @* begin
            deferred='0;
            for (integer slot=ns;slot<SLOTS;slot=slot+NAMESPACES)
                deferred=deferred+COUNT_W'(lifecycle[slot]==BUST_FIRST);
        end
        assign position[ns*POS_W+:POS_W]=positions[ns];
        assign cash[ns*CASH_W+:CASH_W]=balances[ns];
        assign open_count[ns*COUNT_W+:COUNT_W]=outstanding[ns];
        assign deferred_bust_count[ns*COUNT_W+:COUNT_W]=deferred;
        assign active_epochs[ns*16+:16]=epochs[ns];
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            {pending,m_outcome,m_namespace,m_key,m_epoch,m_state,m_position,m_cash,m_open} <= '0;
            for (integer ns=0;ns<NAMESPACES;ns=ns+1)
                {epochs[ns],positions[ns],balances[ns],outstanding[ns]} <= '0;
            for (integer slot=0;slot<SLOTS;slot=slot+1)
                {lifecycle[slot],slot_id[slot],fingerprint[slot]} <= '0;
        end else begin
            if (m_ready)
                pending <= 0;
            if (checkpoint_load && checkpoint_ok) begin
                if (checkpoint_epoch)
                    epochs[checkpoint_owner] <= checkpoint_input[15:0];
                else begin
                    {lifecycle[checkpoint_slot],slot_id[checkpoint_slot],fingerprint[checkpoint_slot]} <=
                        {checkpoint_state,checkpoint_id,checkpoint_fingerprint};
                    if (checkpoint_state==LIVE) begin
                        positions[checkpoint_owner] <= positions[checkpoint_owner]+
                            (checkpoint_fingerprint[0] ? -pos_delta : pos_delta);
                        balances[checkpoint_owner] <= balances[checkpoint_owner]+
                            (checkpoint_fingerprint[0] ? -cash_delta : cash_delta);
                        outstanding[checkpoint_owner] <= outstanding[checkpoint_owner]+1'b1;
                    end
                end
            end else if (take) begin
                pending <= 1;
                {m_outcome,m_namespace,m_key,m_state} <= {result,s_namespace,s_key,result_state};
                m_epoch <= legal_namespace ? (result==NEW_EPOCH ? observed_epoch : epochs[target]) : '0;
                {m_position,m_cash,m_open} <= legal_namespace ?
                    {changed_position,changed_cash,changed_open} : '0;
                if (result==NEW_EPOCH)
                    epochs[target] <= observed_epoch;
                if (delta)
                    {positions[target],balances[target],outstanding[target]} <=
                        {changed_position,changed_cash,changed_open};
                if (result==FILL || result==STAGED_BUST)
                    {lifecycle[free_at],slot_id[free_at],fingerprint[free_at]} <=
                        {result_state,identity,s_observed};
                if (result==BUST || result==SUPPRESSED_FILL)
                    lifecycle[match_at] <= CLOSED;
            end
        end
    end

`ifdef FORMAL_SETTLEMENT
    logic initialized=0;
    always_ff @(posedge clk) begin
        initialized <= 1;
        if (!initialized) assume(rst);
        if (initialized && !rst && !$past(rst)) begin
            if ($past(m_valid && !m_ready))
                assert(m_valid && $stable({m_outcome,m_namespace,m_key,m_state,m_epoch,m_position,m_cash,m_open}));
            assert(occupied_count<=COUNT_W'(SLOTS));
            assert(occupied_count >= $past(occupied_count));
            for(integer ns=0;ns<NAMESPACES;ns=ns+1)
                assert(epochs[ns]>=$past(epochs[ns]));
            if (!$past(take && delta) && !$past(checkpoint_load))
                assert($stable({position,cash,open_count}));
            if (take && delta)
                assert(native_match && legal_namespace && match_shape && observed_epoch==epochs[target]);
            cover(m_valid && m_outcome==SUPPRESSED_FILL);
            cover(m_valid && m_outcome==CONFLICT);
            cover(m_valid && m_outcome==FILL && m_position<0);
        end
    end
`endif
endmodule

`default_nettype wire
