`timescale 1ns/1ps
`default_nettype none
`include "position_basis_fields.svh"

module tb_position_basis #(
    parameter integer BOOKS=3, PRICE_W=9, QTY_W=6, POS_W=6, PNL_W=17,
    parameter integer EPOCH_W=5, SEQ_W=7, TAG_W=11, USE_LINK=0, PRICE_FRAC=8
);
    localparam integer BOOK_W=$clog2(BOOKS+1), BASIS_W=PRICE_W+POS_W;
    localparam integer STATE_W=`PB_STATE_W(POS_W,BASIS_W,PNL_W);
    localparam integer INPUT_W=3+BOOK_W+EPOCH_W+SEQ_W+TAG_W+PRICE_W+QTY_W+1+PNL_W+3+16+2+1+64+STATE_W;
    localparam integer OUTPUT_W=3+3+4+BOOK_W+EPOCH_W+SEQ_W+TAG_W+2+STATE_W+4*BASIS_W+2+PNL_W;

    logic clk=0, rst=1;
    always #5 clk=!clk;
    logic s_valid=0, m_ready=1, corrupt_link=0;
    wire s_ready, m_valid;
    logic [2:0] s_op, s_native_status;
    logic [BOOK_W-1:0] s_book;
    logic [EPOCH_W-1:0] s_epoch;
    logic [SEQ_W-1:0] s_sequence;
    logic [TAG_W-1:0] s_tag;
    logic [PRICE_W-1:0] s_price;
    logic [QTY_W-1:0] s_quantity;
    logic s_sell;
    logic signed [PNL_W-1:0] s_fee;
    logic [15:0] s_fee_bps;
    logic [1:0] s_round;
    logic s_limit_en;
    logic [63:0] s_limit;
    logic [STATE_W-1:0] s_seed;

    wire [2:0] m_op, m_native_status;
    wire [3:0] m_status;
    wire [BOOK_W-1:0] m_book;
    wire [EPOCH_W-1:0] m_epoch;
    wire [SEQ_W-1:0] m_next_sequence;
    wire [TAG_W-1:0] m_tag;
    wire m_active, m_exhausted;
    wire [STATE_W-1:0] m_state;
    wire [BASIS_W-1:0] m_released, m_opened;
    wire signed [BASIS_W:0] m_realized_delta,m_unrealized;
    wire signed [PNL_W-1:0] m_net;
    wire [1:0] waiting_trades;
    wire [2:0] position_phase;

    if (USE_LINK) begin : g_link
        position_settlement_link #(
            .BOOKS(BOOKS),.PRICE_FRAC(PRICE_FRAC),.POS_W(POS_W),.PNL_W(PNL_W),
            .EPOCH_W(EPOCH_W),.SEQ_W(SEQ_W)
        ) dut (.*);
        always @(corrupt_link)
            if (corrupt_link)
                force dut.native_ticket=16'hffff;
            else
                release dut.native_ticket;
        assign position_phase=dut.ledger.phase;
        always @(posedge clk)
            if (!rst && waiting_trades!==dut.native_outstanding)
                $fatal(1,"native lanes and association FIFO lost ownership alignment");
    end else begin : g_direct
        position_basis_ledger #(
            .BOOKS(BOOKS),.PRICE_W(PRICE_W),.QTY_W(QTY_W),.POS_W(POS_W),.PNL_W(PNL_W),
            .EPOCH_W(EPOCH_W),.SEQ_W(SEQ_W),.TAG_W(TAG_W)
        ) dut (.*);
        assign waiting_trades='0;
        assign position_phase=dut.phase;
    end

    wire held_short=m_state[STATE_W-1];
    wire [POS_W-1:0] held_qty=m_state[STATE_W-2-:POS_W];
    wire [BASIS_W-1:0] held_basis=m_state[STATE_W-2-POS_W-:BASIS_W];
    wire [POS_W-1:0] allocation_remainder=m_state[2*PNL_W+:POS_W];
    wire [OUTPUT_W-1:0] observed={
        m_op,m_native_status,m_status,m_book,m_epoch,m_next_sequence,m_tag,m_active,m_exhausted,
        m_state,m_released,m_opened,m_realized_delta,m_unrealized,m_net
    };

    logic [OUTPUT_W-1:0] expected_offer;
    logic [OUTPUT_W-1:0] scoreboard [0:4095];
    integer observed_count=0, offered_count=0, held_cycles=0, resets=0, lost=0, cycle=0;
    integer two_waiting=0, read_index=0, write_index=0, captured=0;
    bit previously_held=0;

    always @(posedge clk) begin
        cycle=cycle+1;
        if (cycle>2000000)
            $fatal(1,"watchdog at cycle %0d, received %0d of %0d",cycle,observed_count,offered_count);
        if (rst) begin
            if (s_ready || m_valid)
                $fatal(1,"reset exposed ready or a stale reply");
            lost=lost+write_index-read_index;
            read_index=write_index;
            previously_held=0;
        end else begin
            if (previously_held && !m_valid)
                $fatal(1,"held accounting reply disappeared");
            previously_held=m_valid && !m_ready;
            if (waiting_trades==2)
                two_waiting=two_waiting+1;
            if (m_valid) begin
                if (read_index==write_index || observed!==scoreboard[read_index%4096])
                    $fatal(1,"wrong reply at clock %0d receipt %0d: expected %h got %h",
                           cycle,observed_count,scoreboard[read_index%4096],observed);
                if (m_ready) begin
                    if (captured)
                        $fdisplay(captured,"%h",observed);
                    read_index=read_index+1;
                    observed_count=observed_count+1;
                end else begin
                    held_cycles=held_cycles+1;
                end
            end
            if (s_valid && s_ready) begin
                if (write_index-read_index==4096)
                    $fatal(1,"receipt scoreboard overflow");
                scoreboard[write_index%4096]=expected_offer;
                write_index=write_index+1;
                offered_count=offered_count+1;
            end
        end
    end

    task automatic clock_step;
        @(posedge clk);
        @(negedge clk);
    endtask

    string vectors,waves,capture;
    integer source, fields, count, action;
    logic [INPUT_W-1:0] request_word;
    logic [OUTPUT_W-1:0] gold;
    initial begin
        if (!$value$plusargs("vectors=%s",vectors))
            $fatal(1,"specify +vectors=FILE");
        if ($value$plusargs("wave=%s",waves)) begin
            $dumpfile(waves);
            $dumpvars(1,tb_position_basis);
        end
        if ($value$plusargs("capture=%s",capture)) begin
            captured=$fopen(capture,"w");
            if (!captured)
                $fatal(1,"cannot open capture path");
        end
        source=$fopen(vectors,"r");
        if (!source)
            $fatal(1,"cannot open vectors");
        repeat (3) clock_step();
        rst=0;
        while (!$feof(source)) begin
            fields=$fscanf(source,"%h %h %h",action,request_word,gold);
            if (fields==3) begin
                case (action)
                    0: begin
                        {s_op,s_book,s_epoch,s_sequence,s_tag,s_price,s_quantity,s_sell,s_fee,s_native_status,
                         s_fee_bps,s_round,s_limit_en,s_limit,s_seed}=request_word;
                        expected_offer=gold;
                        s_valid=1;
                        do @(posedge clk); while (!s_ready);
                        @(negedge clk);
                        s_valid=0;
                    end
                    1: repeat (int'(request_word)) clock_step();
                    2: m_ready=|request_word;
                    3: while (observed_count<int'(request_word)) clock_step();
                    4,5,8: begin
                        if ((action==4 && read_index!=write_index) ||
                            (action==5 && (read_index+1!=write_index || m_valid)) ||
                            (action==8 && (read_index+2!=write_index || m_valid || waiting_trades!=2)))
                            $fatal(1,"unexpected ownership at reset boundary");
                        rst=1;
                        repeat (2) clock_step();
                        rst=0;
                        resets=resets+1;
                    end
                    6: if (waiting_trades!==2'(request_word))
                           $fatal(1,"native lane association did not reach two outstanding fills");
                    7: corrupt_link=|request_word;
                    default: $fatal(1,"unknown vector action %0d",action);
                endcase
            end else if (!$feof(source)) begin
                $fatal(1,"corrupt vector stimulus");
            end
        end
        repeat (3) clock_step();
        $fclose(source);
        if (captured)
            $fclose(captured);
        if (write_index!=read_index || (USE_LINK && two_waiting==0))
            $fatal(1,"incomplete accounting trace");
        $display("PASS position basis: %0d clocks, %0d receipts, %0d held cycles, %0d two-inflight clocks, %0d resets, %0d interrupted",
                 cycle,observed_count,held_cycles,two_waiting,resets,lost);
        $finish;
    end
endmodule

`default_nettype wire
