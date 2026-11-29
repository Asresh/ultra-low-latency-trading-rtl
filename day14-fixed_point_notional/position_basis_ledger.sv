`timescale 1ns/1ps
`default_nettype none
`include "position_basis_fields.svh"

// Raw integer average-cost accounting with a carried pro-rata remainder.
module position_basis_ledger #(
    parameter integer BOOKS=4,
    parameter integer PRICE_W=32,
    parameter integer QTY_W=32,
    parameter integer POS_W=32,
    parameter integer PNL_W=PRICE_W+POS_W+4,
    parameter integer EPOCH_W=16,
    parameter integer SEQ_W=32,
    parameter integer TAG_W=16,
    localparam integer BOOK_W=$clog2(BOOKS+1),
    localparam integer BASIS_W=PRICE_W+POS_W,
    localparam integer STATE_W=`PB_STATE_W(POS_W,BASIS_W,PNL_W)
) (
    input wire clk, rst,
    input wire s_valid,
    output wire s_ready,
    input wire [2:0] s_op,
    input wire [BOOK_W-1:0] s_book,
    input wire [EPOCH_W-1:0] s_epoch,
    input wire [SEQ_W-1:0] s_sequence,
    input wire [TAG_W-1:0] s_tag,
    input wire [PRICE_W-1:0] s_price,
    input wire [QTY_W-1:0] s_quantity,
    input wire s_sell,
    input wire signed [PNL_W-1:0] s_fee,
    input wire [2:0] s_native_status,
    input wire [STATE_W-1:0] s_seed,

    output wire m_valid,
    input wire m_ready,
    output logic [2:0] m_op, m_native_status,
    output logic [3:0] m_status,
    output logic [BOOK_W-1:0] m_book,
    output logic [EPOCH_W-1:0] m_epoch,
    output logic [SEQ_W-1:0] m_next_sequence,
    output logic [TAG_W-1:0] m_tag,
    output logic m_active, m_exhausted,
    output logic [STATE_W-1:0] m_state,
    output logic [BASIS_W-1:0] m_released, m_opened,
    output logic signed [BASIS_W:0] m_realized_delta, m_unrealized,
    output logic signed [PNL_W-1:0] m_net
);
    localparam integer INDEX_W=BOOKS>1 ? $clog2(BOOKS) : 1;
    localparam integer DIV_W=BASIS_W+POS_W+1;
    localparam integer CALC_W=(PNL_W>BASIS_W+1 ? PNL_W : BASIS_W+1)+2;
    typedef enum logic [2:0] {IDLE, CLASSIFY, SEND_DIVIDE, WAIT_DIVIDE, COMMIT} phase_t;

    typedef struct packed {
        logic short_side;
        logic [POS_W-1:0] held;
        logic [BASIS_W-1:0] basis;
        logic [POS_W-1:0] anchor_qty;
        logic [BASIS_W-1:0] anchor_cost;
        logic [POS_W-1:0] remainder;
        logic signed [PNL_W-1:0] realized, fees;
    } basis_t;

    basis_t positions [0:BOOKS-1];
    logic [EPOCH_W-1:0] epochs [0:BOOKS-1];
    logic [SEQ_W-1:0] cursors [0:BOOKS-1];
    logic [BOOKS-1:0] active, exhausted;
    logic pending;
    phase_t phase;

    wire known=int'(s_book)<BOOKS;
    wire [INDEX_W-1:0] slot=known ? INDEX_W'(s_book) : '0;
    wire [EPOCH_W-1:0] old_epoch=known ? epochs[slot] : '0;
    wire [SEQ_W-1:0] old_sequence=known ? cursors[slot] : '0;
    wire old_active=known && active[slot];
    wire old_exhausted=known && exhausted[slot];
    basis_t old_state, seed, direct_state;
    assign old_state=known ? positions[slot] : '0;
    assign seed=s_seed;

    wire seeded_flat=seed.held==0;
    wire [DIV_W-1:0] seed_left=DIV_W'(seed.anchor_qty-seed.held)*DIV_W'(seed.anchor_cost);
    wire [DIV_W-1:0] seed_right=
        DIV_W'(seed.anchor_cost-seed.basis)*DIV_W'(seed.anchor_qty)+DIV_W'(seed.remainder);
    localparam logic [PRICE_W-1:0] MAX_PRICE='1;
    wire [BASIS_W-1:0] anchor_max=BASIS_W'(seed.anchor_qty)*BASIS_W'(MAX_PRICE);
    wire [BASIS_W-1:0] held_max=BASIS_W'(seed.held)*BASIS_W'(MAX_PRICE);
    wire signed [CALC_W-1:0] seed_net=
        CALC_W'($signed(seed.realized))-CALC_W'($signed(seed.fees));
    wire checkpoint_ok=representable(seed_net) &&
        (seeded_flat ? {seed.short_side,seed.basis,seed.anchor_qty,seed.anchor_cost,seed.remainder}=='0 :
         seed.held<=seed.anchor_qty && seed.basis>=BASIS_W'(seed.held) &&
         seed.anchor_cost>=BASIS_W'(seed.anchor_qty) && seed.anchor_cost<=anchor_max &&
         seed.basis<=held_max && seed.basis<=seed.anchor_cost &&
         seed.remainder<seed.anchor_qty && seed_left==seed_right);

    logic [3:0] input_status;
    wire entry=s_op==`PB_OPEN || s_op==`PB_RESTORE;
    wire read_view=s_op==`PB_READ || s_op==`PB_MARK;
    wire fill=s_op==`PB_FILL;

    assign s_ready=!rst && phase==IDLE && (!pending || m_ready);
    assign m_valid=!rst && pending;
    wire input_fire=s_valid && s_ready;
    wire launch=input_fire && fill && input_status==`PB_OK;

    function automatic logic representable(input logic signed [CALC_W-1:0] wide);
        representable=wide==CALC_W'($signed(PNL_W'(wide)));
    endfunction

    function automatic logic signed [BASIS_W:0] difference(
        input logic short_side,
        input logic [BASIS_W-1:0] value, cost
    );
        difference=short_side ? $signed({1'b0,cost})-$signed({1'b0,value}) :
                                 $signed({1'b0,value})-$signed({1'b0,cost});
    endfunction

    always @* begin
        input_status=`PB_OK;
        if (!known)
            input_status=`PB_BAD_SLOT;
        else if (s_op>`PB_RESTORE)
            input_status=`PB_BAD_OP;
        else if (fill && s_native_status!=0)
            input_status=`PB_UPSTREAM;
        else if ((s_op!=`PB_RESTORE && s_seed!='0) ||
                 (!fill && {s_sell,s_quantity,s_fee,s_native_status}!='0) ||
                 (!fill && s_op!=`PB_MARK && s_price!=0) ||
                 (read_view && s_sequence!=0) ||
                 (fill && (s_price==0 || s_quantity==0)))
            input_status=`PB_BAD_FIELDS;
        else if (entry) begin
            if (old_active)
                input_status=`PB_BUSY;
            else if (s_epoch<=old_epoch)
                input_status=`PB_EPOCH;
            else if (s_op==`PB_RESTORE && !checkpoint_ok)
                input_status=`PB_CHECKPOINT;
        end else if (s_epoch==0 || s_epoch!=old_epoch)
            input_status=`PB_EPOCH;
        else if (!read_view) begin
            if (!old_active)
                input_status=`PB_INACTIVE;
            else if (fill && old_exhausted)
                input_status=`PB_EXHAUSTED;
            else if (s_sequence!=old_sequence)
                input_status=`PB_SEQUENCE;
        end
    end
    assign direct_state=input_status==`PB_OK && entry ?
                       (s_op==`PB_RESTORE ? seed : '0) : old_state;
    wire [BASIS_W-1:0] mark_value=BASIS_W'(s_price)*BASIS_W'(old_state.held);
    wire signed [PNL_W-1:0] direct_net=$signed(direct_state.realized)-$signed(direct_state.fees);

    logic [BOOK_W-1:0] booked_book;
    logic [SEQ_W-1:0] booked_sequence;
    logic [EPOCH_W-1:0] booked_epoch;
    logic [TAG_W-1:0] booked_tag;
    logic [PRICE_W-1:0] booked_price;
    logic [POS_W-1:0] booked_quantity;
    logic booked_sell;
    logic signed [PNL_W-1:0] booked_fee;
    basis_t captured, changed;

    wire closing=captured.held!=0 && booked_sell!=captured.short_side;
    wire [POS_W-1:0] closing_qty=!closing ? '0 :
        (captured.held<booked_quantity ? captured.held : booked_quantity);
    wire divides=closing_qty!=0 && closing_qty<captured.held;
    wire [POS_W-1:0] opening_qty=booked_quantity-closing_qty;
    wire [POS_W:0] held_after={1'b0,captured.held}- (POS_W+1)'(closing_qty)+(POS_W+1)'(opening_qty);
    wire [BASIS_W-1:0] closing_value=BASIS_W'(booked_price)*BASIS_W'(closing_qty);
    wire [BASIS_W-1:0] opening_value=BASIS_W'(booked_price)*BASIS_W'(opening_qty);
    wire [DIV_W-1:0] division_input=
        DIV_W'(captured.anchor_cost)*DIV_W'(closing_qty)+DIV_W'(captured.remainder);

    wire divide_ready, quotient_valid;
    wire [DIV_W-1:0] quotient;
    wire [POS_W-1:0] remainder;
    logic [BASIS_W-1:0] release_basis;
    logic [POS_W-1:0] release_remainder;
    cash_variable_divider #(.NUM_W(DIV_W),.DEN_W(POS_W)) allocator (
        .clk,.rst,.s_valid(phase==SEND_DIVIDE),.s_ready(divide_ready),
        .s_number(division_input),.s_divisor(captured.anchor_qty),
        .m_valid(quotient_valid),.m_ready(phase==WAIT_DIVIDE),.m_whole(quotient),.m_remainder(remainder)
    );

    wire signed [BASIS_W:0] trade_gain=difference(captured.short_side,closing_value,release_basis);
    wire signed [CALC_W-1:0] next_realized=CALC_W'($signed(captured.realized))+CALC_W'(trade_gain);
    wire signed [CALC_W-1:0] next_fees=CALC_W'($signed(captured.fees))+CALC_W'(booked_fee);
    wire signed [CALC_W-1:0] next_net=next_realized-next_fees;
    wire [BASIS_W:0] next_basis={1'b0,captured.basis}-(BASIS_W+1)'(release_basis)+(BASIS_W+1)'(opening_value);
    wire position_ok=!held_after[POS_W] && !next_basis[BASIS_W] && release_basis<=captured.basis;
    wire money_ok=representable(next_realized) && representable(next_fees) && representable(next_net);
    wire [3:0] fill_status=!position_ok ? `PB_POSITION : !money_ok ? `PB_PNL : `PB_OK;

    always @* begin
        changed=captured;
        changed.held=held_after[POS_W-1:0];
        changed.basis=next_basis[BASIS_W-1:0];
        changed.realized=PNL_W'(next_realized);
        changed.fees=PNL_W'(next_fees);
        changed.remainder=release_remainder;
        if (held_after==0)
            {changed.short_side,changed.anchor_qty,changed.anchor_cost,changed.remainder}='0;
        else if (opening_qty!=0) begin
            changed.short_side=booked_sell;
            changed.anchor_qty=changed.held;
            changed.anchor_cost=changed.basis;
            changed.remainder=0;
        end
    end

    for (genvar book=0;book<BOOKS;book++) begin : g_position
        wire direct_write=input_fire && !fill && input_status==`PB_OK &&
                          s_book==BOOK_W'(book) && (entry || s_op==`PB_SEAL);
        wire filled=phase==COMMIT && booked_book==BOOK_W'(book) && fill_status==`PB_OK;
        always_ff @(posedge clk) begin
            if (rst) begin
                positions[book]<='0;
                epochs[book]<='0;
                cursors[book]<='0;
                active[book]<=0;
                exhausted[book]<=0;
            end else if (direct_write) begin
                if (entry) begin
                    positions[book]<=direct_state;
                    epochs[book]<=s_epoch;
                    cursors[book]<=s_sequence;
                    exhausted[book]<=0;
                end
                active[book]<=entry;
            end else if (filled) begin
                positions[book]<=changed;
                exhausted[book]<=&booked_sequence;
                if (!(&booked_sequence))
                    cursors[book]<=booked_sequence+1'b1;
            end
        end

`ifdef FORMAL_POSITION
        basis_t actual;
        assign actual=positions[book];
        wire [DIV_W-1:0] numerator=
            DIV_W'(actual.anchor_qty-actual.held)*DIV_W'(actual.anchor_cost);
        wire [DIV_W-1:0] accounted=
            DIV_W'(actual.anchor_cost-actual.basis)*DIV_W'(actual.anchor_qty)+DIV_W'(actual.remainder);
        logic started=0;
        always @(posedge clk) begin
            started<=1;
            if (!started)
                assume(rst);
            if (started && !rst && !$past(rst)) begin
                assert(actual.held<=actual.anchor_qty && actual.basis<=actual.anchor_cost);
                assert(numerator==accounted);
                if (actual.held!=0)
                    assert(actual.remainder<actual.anchor_qty && actual.basis>=BASIS_W'(actual.held));
                else
                    assert({actual.short_side,actual.basis,actual.anchor_qty,
                            actual.anchor_cost,actual.remainder}=='0);
                if (!$past(direct_write || filled))
                    assert($stable({positions[book],epochs[book],cursors[book],active[book],exhausted[book]}));
            end
        end
`endif
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            phase<=IDLE;
            pending<=0;
            {booked_book,booked_sequence,booked_epoch,booked_tag,booked_price,
             booked_quantity,booked_sell,booked_fee,captured,release_basis,release_remainder}<='0;
            {m_op,m_native_status,m_status,m_book,m_epoch,m_next_sequence,m_tag,m_active,m_exhausted,
             m_state,m_released,m_opened,m_realized_delta,m_unrealized,m_net}<='0;
        end else begin
            if (m_ready)
                pending<=0;
            case (phase)
                IDLE: if (input_fire) begin
                    if (launch) begin
                        booked_book<=s_book;
                        booked_sequence<=s_sequence;
                        booked_epoch<=s_epoch;
                        booked_tag<=s_tag;
                        booked_price<=s_price;
                        booked_quantity<=POS_W'(s_quantity);
                        booked_sell<=s_sell;
                        booked_fee<=s_fee;
                        captured<=old_state;
                        phase<=CLASSIFY;
                    end else begin
                        pending<=1;
                        m_op<=s_op;
                        m_native_status<=s_native_status;
                        m_status<=input_status;
                        m_book<=s_book;
                        m_tag<=s_tag;
                        m_epoch<=entry && input_status==`PB_OK ? s_epoch : old_epoch;
                        m_next_sequence<=entry && input_status==`PB_OK ? s_sequence : old_sequence;
                        m_active<=input_status==`PB_OK && (entry || s_op==`PB_SEAL) ? entry : old_active;
                        m_exhausted<=old_exhausted && !(entry && input_status==`PB_OK);
                        m_state<=direct_state;
                        {m_released,m_opened,m_realized_delta}<='0;
                        m_net<=direct_net;
                        m_unrealized<=input_status==`PB_OK && s_op==`PB_MARK ?
                                      difference(old_state.short_side,mark_value,old_state.basis) : '0;
                    end
                end
                CLASSIFY: begin
                    if (divides)
                        phase<=SEND_DIVIDE;
                    else begin
                        release_basis<=closing ? captured.basis : '0;
                        release_remainder<=0;
                        phase<=COMMIT;
                    end
                end
                SEND_DIVIDE: if (divide_ready)
                    phase<=WAIT_DIVIDE;
                WAIT_DIVIDE: if (quotient_valid) begin
                    release_basis<=BASIS_W'(quotient);
                    release_remainder<=remainder;
                    phase<=COMMIT;
                end
                COMMIT: begin
                    phase<=IDLE;
                    pending<=1;
                    m_op<=`PB_FILL;
                    m_native_status<=0;
                    m_status<=fill_status;
                    m_book<=booked_book;
                    m_epoch<=booked_epoch;
                    m_next_sequence<=booked_sequence+SEQ_W'(fill_status==`PB_OK && !(&booked_sequence));
                    m_tag<=booked_tag;
                    m_active<=1;
                    m_exhausted<=fill_status==`PB_OK && (&booked_sequence);
                    m_unrealized<=0;
                    if (fill_status==`PB_OK) begin
                        m_state<=changed;
                        m_released<=release_basis;
                        m_opened<=opening_value;
                        m_realized_delta<=trade_gain;
                        m_net<=PNL_W'(next_net);
                    end else begin
                        m_state<=captured;
                        {m_released,m_opened,m_realized_delta}<='0;
                        m_net<=PNL_W'($signed(captured.realized)-$signed(captured.fees));
                    end
                end
                default: phase<=IDLE;
            endcase
        end
    end

    wire unused_high_quotient=|quotient[DIV_W-1:BASIS_W];
    initial begin
        if (BOOKS<1 || PRICE_W<1 || QTY_W<1 || QTY_W>POS_W ||
            PNL_W<2 || EPOCH_W<1 || SEQ_W<1 || TAG_W<1)
            $fatal(1,"unsupported position ledger geometry");
    end

`ifdef FORMAL_POSITION
    logic initialized=0;
    always @(posedge clk) begin
        initialized<=1;
        if (!initialized)
            assume(rst);
        if (initialized && !rst && !$past(rst)) begin
            if ($past(m_valid && !m_ready)) begin
                assert(m_valid);
                assert($stable({m_op,m_native_status,m_status,m_book,m_epoch,m_next_sequence,
                                m_tag,m_active,m_exhausted,m_state,m_released,m_opened,
                                m_realized_delta,m_unrealized,m_net}));
            end
            if (phase==WAIT_DIVIDE && quotient_valid)
                assert(!unused_high_quotient);
            if (phase==COMMIT && fill_status==`PB_OK)
                assert(next_basis+release_basis==captured.basis+opening_value);
            cover(phase==COMMIT && divides && release_remainder!=0 && fill_status==`PB_OK);
            cover(phase==COMMIT && closing && opening_qty!=0 && fill_status==`PB_OK);
            cover(m_valid && m_status==`PB_PNL);
            cover(input_fire && s_op==`PB_RESTORE && input_status==`PB_OK);
        end
    end
`endif
endmodule

`default_nettype wire
