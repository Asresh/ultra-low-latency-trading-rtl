`timescale 1ns/1ps
`default_nettype none
`include "cash_carry_codes.svh"

// Keep cumulative rounding exact without storing an unbounded cumulative total.
module cash_carry_quantizer #(
    parameter integer ACCOUNTS = 8,
    parameter integer RAW_W = 64,
    parameter integer FRACTION_BITS = 8,
    parameter integer EPOCH_W = 16,
    parameter integer SEQ_W = 32,
    parameter integer TAG_W = 16,
    localparam integer ACCOUNT_W = $clog2(ACCOUNTS+1),
    localparam integer TAKE_W = ACCOUNTS > 1 ? $clog2(ACCOUNTS) : 1,
    localparam integer RES_W = FRACTION_BITS+1,
    localparam integer DELTA_W = RAW_W-FRACTION_BITS+1
) (
    input wire clk,
    input wire rst,
    input wire s_valid,
    output wire s_ready,
    input wire [2:0] s_op,
    input wire [ACCOUNT_W-1:0] s_account,
    input wire [EPOCH_W-1:0] s_epoch,
    input wire [SEQ_W-1:0] s_sequence,
    input wire [TAG_W-1:0] s_tag,
    input wire signed [RAW_W-1:0] s_raw,
    input wire signed [RES_W-1:0] s_seed_residual,
    input wire s_seed_parity,
    output wire m_valid,
    input wire m_ready,
    output logic [2:0] m_op,
    output logic [3:0] m_status,
    output logic [ACCOUNT_W-1:0] m_account,
    output logic [TAG_W-1:0] m_tag,
    output logic [EPOCH_W-1:0] m_epoch,
    output logic [SEQ_W-1:0] m_next_sequence,
    output logic m_active,
    output logic m_exhausted,
    output logic m_parity,
    output logic signed [RES_W-1:0] m_residual,
    output logic signed [DELTA_W-1:0] m_delta
);
    localparam integer SUM_W = RAW_W+1;
    localparam logic [FRACTION_BITS-1:0] HALF = (FRACTION_BITS)'(1) << (FRACTION_BITS-1);
    localparam logic signed [RES_W-1:0] HALF_SIGNED = $signed({1'b0,HALF});

    logic [EPOCH_W-1:0] epoch [0:ACCOUNTS-1];
    logic [SEQ_W-1:0] next_sequence [0:ACCOUNTS-1];
    logic signed [RES_W-1:0] residual [0:ACCOUNTS-1];
    logic [ACCOUNTS-1:0] active, exhausted, parity;
    logic held;
    wire [TAKE_W-1:0] index = TAKE_W'(s_account);
    wire known = s_account < ACCOUNT_W'(ACCOUNTS);
    wire [EPOCH_W-1:0] old_epoch = known ? epoch[index] : '0;
    wire [SEQ_W-1:0] old_next = known ? next_sequence[index] : '0;
    wire signed [RES_W-1:0] old_residual = known ? residual[index] : '0;
    wire old_active = known && active[index];
    wire old_exhausted = known && exhausted[index];
    wire old_parity = known && parity[index];
    wire open_or_restore = s_op == `CARRY_OPEN || s_op == `CARRY_RESTORE;
    wire restore_legal = s_seed_residual >= -HALF_SIGNED && s_seed_residual <= HALF_SIGNED &&
        (!s_seed_parity || (s_seed_residual != -HALF_SIGNED && s_seed_residual != HALF_SIGNED));

    // Signed floor division by a power of two has a nonnegative remainder
    // encoded by the low bits. Resolve halfway cases using cumulative parity.
    wire signed [SUM_W-1:0] adjusted = SUM_W'(s_raw) + SUM_W'(old_residual);
    wire [FRACTION_BITS-1:0] remainder = adjusted[FRACTION_BITS-1:0];
    wire signed [DELTA_W-1:0] floor_delta = DELTA_W'(adjusted >>> FRACTION_BITS);
    wire beyond_half = remainder[FRACTION_BITS-1] && remainder != HALF;
    wire round_up = beyond_half || (remainder == HALF && (old_parity ^ floor_delta[0]));
    wire signed [DELTA_W-1:0] rounded_delta = floor_delta + $signed(DELTA_W'(round_up));
    wire signed [RES_W-1:0] rounded_residual =
        RES_W'($signed({2'b00,remainder}) - $signed({1'b0,round_up,{FRACTION_BITS{1'b0}}}));

    logic [3:0] status;
    logic result_active,result_exhausted,result_parity;
    logic [EPOCH_W-1:0] result_epoch;
    logic [SEQ_W-1:0] result_sequence;
    logic signed [RES_W-1:0] result_residual;
    logic signed [DELTA_W-1:0] result_delta;
    wire accept = s_valid && s_ready;
    wire update = accept && status == `CARRY_OK && s_op != `CARRY_READ;

    initial begin
        if (ACCOUNTS < 1 || ACCOUNTS > 256 || FRACTION_BITS < 1 || FRACTION_BITS >= RAW_W ||
            EPOCH_W < 1 || SEQ_W < 1 || TAG_W < 1)
            $fatal(1,"unsupported cash carry geometry");
    end
    assign s_ready = !rst && (!held || m_ready);
    assign m_valid = !rst && held;

    always @* begin
        status = `CARRY_OK;
        if (!known)
            status = `CARRY_ACCOUNT;
        else if (s_op > `CARRY_RESTORE)
            status = `CARRY_OP;
        else if ((s_op != `CARRY_POST && s_raw != 0) ||
                 (s_op != `CARRY_RESTORE && (s_seed_residual != 0 || s_seed_parity)) ||
                 (s_op == `CARRY_READ && s_sequence != 0))
            status = `CARRY_FIELDS;
        else if (open_or_restore) begin
            if (old_active)
                status = `CARRY_BUSY;
            else if (s_epoch <= old_epoch)
                status = `CARRY_EPOCH;
            else if (s_op == `CARRY_RESTORE && !restore_legal)
                status = `CARRY_CHECKPOINT;
        end else if (s_epoch == 0 || s_epoch != old_epoch) begin
            status = `CARRY_EPOCH;
        end else if (s_op != `CARRY_READ) begin
            if (!old_active)
                status = `CARRY_INACTIVE;
            else if (s_op == `CARRY_POST && old_exhausted)
                status = `CARRY_EXHAUSTED;
            else if (s_sequence != old_next)
                status = `CARRY_SEQUENCE;
        end

        {result_epoch,result_sequence,result_active,result_exhausted,result_parity,result_residual} =
            {old_epoch,old_next,old_active,old_exhausted,old_parity,old_residual};
        result_delta = '0;
        if (status == `CARRY_OK) begin
            case (s_op)
                `CARRY_OPEN,`CARRY_RESTORE: begin
                    {result_epoch,result_sequence,result_active,result_exhausted} =
                        {s_epoch,s_sequence,1'b1,1'b0};
                    {result_parity,result_residual} = s_op == `CARRY_RESTORE ?
                        {s_seed_parity,s_seed_residual} : '0;
                end
                `CARRY_POST: begin
                    result_delta = rounded_delta;
                    result_residual = rounded_residual;
                    result_parity = old_parity ^ rounded_delta[0];
                    result_exhausted = &old_next;
                    if (!result_exhausted)
                        result_sequence = old_next+1'b1;
                end
                `CARRY_SEAL: result_active = 0;
                default: begin end
            endcase
        end
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            {held,active,exhausted,parity} <= '0;
            {m_op,m_status,m_account,m_tag,m_epoch,m_next_sequence,
             m_active,m_exhausted,m_parity,m_residual,m_delta} <= '0;
            for (integer account = 0; account < ACCOUNTS; account++) begin
                {epoch[account],next_sequence[account],residual[account]} <= '0;
            end
        end else if (s_ready) begin
            held <= s_valid;
            if (accept) begin
                {m_op,m_status,m_account,m_tag,m_epoch,m_next_sequence,
                 m_active,m_exhausted,m_parity,m_residual,m_delta} <=
                    {s_op,status,s_account,s_tag,result_epoch,result_sequence,
                     result_active,result_exhausted,result_parity,result_residual,result_delta};
            end
            if (update) begin
                {epoch[index],next_sequence[index],active[index],exhausted[index],parity[index],residual[index]} <=
                    {result_epoch,result_sequence,result_active,result_exhausted,result_parity,result_residual};
            end
        end
    end
`ifdef FORMAL_CASH_CARRY
    // The bounded witness stores the entire sum and rounds its magnitude.
    // The production datapath never keeps these unbounded-account quantities.
    localparam integer TOTAL_W = RAW_W+8;
    localparam integer REPLY_W = 3+4+ACCOUNT_W+TAG_W+EPOCH_W+SEQ_W+3+RES_W+DELTA_W;
    wire [REPLY_W-1:0] reply = {m_op,m_status,m_account,m_tag,m_epoch,m_next_sequence,
        m_active,m_exhausted,m_parity,m_residual,m_delta};
    logic started = 0;

    function automatic logic signed [TOTAL_W-1:0] nearest_signed(
        input logic signed [TOTAL_W-1:0] amount
    );
        logic [TOTAL_W-1:0] magnitude, whole, rounded;
        logic [FRACTION_BITS-1:0] tail;
        begin
            magnitude = amount < 0 ? -amount : amount;
            whole = magnitude >> FRACTION_BITS;
            tail = magnitude[FRACTION_BITS-1:0];
            rounded = whole + TOTAL_W'(tail > HALF || (tail == HALF && whole[0]));
            nearest_signed = amount < 0 ? -$signed(rounded) : $signed(rounded);
        end
    endfunction

    always @(posedge clk) begin
        started <= 1;
        if (!started)
            assume(rst);
        if (rst)
            assert(!m_valid && !s_ready);
        if (started && !rst && $past(!rst)) begin
            if ($past(m_valid && !m_ready))
                assert(m_valid && reply == $past(reply));
            if (accept && s_op == `CARRY_POST && old_exhausted)
                assert(!update);
        end
    end

    for (genvar account = 0; account < ACCOUNTS; account++) begin : shadow
        localparam logic [TAKE_W-1:0] KEY = TAKE_W'(account);
        logic signed [TOTAL_W-1:0] cash, paid;
        wire signed [TOTAL_W-1:0] enlarged = cash+TOTAL_W'(s_raw);
        wire signed [TOTAL_W-1:0] rounded = nearest_signed(enlarged);
        wire signed [TOTAL_W-1:0] after_residual = enlarged-(rounded <<< FRACTION_BITS);
        wire signed [TOTAL_W-1:0] seeded = $signed(TOTAL_W'(s_seed_parity));
        always @(posedge clk) begin
            if (rst) begin
                cash <= '0;
                paid <= '0;
            end else if (update && index == KEY) begin
                case (s_op)
                    `CARRY_OPEN: begin
                        cash <= '0;
                        paid <= '0;
                    end
                    `CARRY_RESTORE: begin
                        cash <= (seeded <<< FRACTION_BITS)+TOTAL_W'(s_seed_residual);
                        paid <= seeded;
                    end
                    `CARRY_POST: begin
                        assert(TOTAL_W'(result_delta) == rounded-paid);
                        assert(TOTAL_W'(result_residual) == after_residual);
                        assert(result_parity == rounded[0]);
                        cash <= enlarged;
                        paid <= rounded;
                    end
                    default: begin end
                endcase
            end

            if (started && !rst && $past(!rst)) begin
                assert(paid == nearest_signed(cash));
                assert(residual[account] >= -HALF_SIGNED && residual[account] <= HALF_SIGNED);
                assert(TOTAL_W'(residual[account]) == cash-(paid <<< FRACTION_BITS));
                assert(parity[account] == paid[0]);
                if (residual[account] == -HALF_SIGNED || residual[account] == HALF_SIGNED)
                    assert(!parity[account]);
                if (!$past(update && index == KEY))
                    assert({epoch[account],next_sequence[account],active[account],exhausted[account],
                            parity[account],residual[account]} ==
                           $past({epoch[account],next_sequence[account],active[account],exhausted[account],
                                  parity[account],residual[account]}));
            end
        end
    end
`endif
endmodule

`default_nettype wire
