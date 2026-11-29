`timescale 1ns/1ps
`default_nettype none

module tb_market_handover_native #(
    parameter integer BANKS=2, LEVELS=5, SLOTS=5, QTY_W=6, SEQ_W=5, EPOCH_W=3,
    parameter integer GEN_W=4, RUN_W=8, TAIL_DEPTH=5, MAX_IDLE_TICKS=4
);
    localparam integer BANK_W=$clog2(BANKS+1), PRICE_W=$clog2(LEVELS+1), ID_W=$clog2(SLOTS+1);
    localparam integer ROW_W=2+PRICE_W+QTY_W, DELTA_W=5+SEQ_W+2*ID_W+PRICE_W+QTY_W;
    localparam integer COUNT_W=$clog2(TAIL_DEPTH+1), START_W=32+BANK_W+RUN_W+EPOCH_W+GEN_W;
    localparam integer NATIVE_W=BANK_W+4+SEQ_W+2*ID_W+1+PRICE_W+QTY_W;
    localparam integer RESULT_W=6+START_W+SEQ_W+ID_W+ROW_W+DELTA_W+COUNT_W+96;

    logic clk=0,rst=1;
    always #5 clk=!clk;
    logic tick=0, s_valid=0;
    wire s_ready, r_valid;
    wire [3:0] r_status;
    logic [BANK_W-1:0] s_instrument;
    logic [3:0] s_op;
    logic [SEQ_W-1:0] s_seq;
    logic [ID_W-1:0] s_id,s_new_id;
    logic s_side;
    logic [PRICE_W-1:0] s_price;
    logic [QTY_W-1:0] s_qty;
    wire [BANKS-1:0] book_live;
    wire [BANKS*EPOCH_W-1:0] book_epochs;
    wire [BANKS*SEQ_W-1:0] book_next;
    wire [BANKS*SLOTS*ROW_W-1:0] book_rows;
    wire native_commit;
    wire [EPOCH_W-1:0] native_epoch;

    market_state_quote_engine_core #(
        .BANKS(BANKS),.LEVELS(LEVELS),.SLOTS(SLOTS),.QTY_W(QTY_W),
        .SEQ_W(SEQ_W),.EPOCH_W(EPOCH_W),.MAX_IDLE_TICKS(MAX_IDLE_TICKS)
    ) native (
        .clk,.rst,.tick,.s_valid,.s_ready,.s_instrument,.s_op,.s_seq,.s_id,.s_new_id,.s_side,.s_price,.s_qty,
        .s_stat_index(4'd0),.s_tag(16'd0),.r_valid,.r_ready(1'b1),.r_status,.r_instrument(),
        .r_op(),.r_seq(),.r_id(),.r_tag(),.r_mode(),.r_next_seq(),.r_epoch(),.r_present(),.r_side(),
        .r_price(),.r_qty(),.r_count(),.r_stat(),.r_bid_present(),.r_ask_present(),
        .r_bid(),.r_ask(),.r_bid_qty(),.r_ask_qty(),.r_bid_count(),.r_ask_count(),.q_ready(1'b1),
        .q_valid(),.q_current(),.q_instrument(),.q_active(),.q_epoch(),.q_revision(),.q_bid(),.q_ask(),
        .q_size(),.q_reason(),.o_eligible(),.o_up_pressure(),.o_down_pressure(),
        .o_live(book_live),.o_epoch(book_epochs),.o_feed_commit(native_commit),.o_feed_epoch(native_epoch),
        .o_level_flow(),.o_book_next(book_next),.o_book_rows(book_rows)
    );

    logic [RUN_W-1:0] run_identity=RUN_W'('h51);
    logic begin_valid=0,seal_valid=0,m_ready=1;
    logic [31:0] begin_identity,seal_identity;
    logic [BANK_W-1:0] begin_bank;
    logic [RUN_W-1:0] begin_run;
    logic [EPOCH_W-1:0] begin_epoch;
    logic [GEN_W-1:0] begin_generation;
    logic seal_abort;
    logic [1:0] fault=0;
    wire begin_ready,seal_ready,m_valid;
    wire [1:0] m_kind;
    wire [3:0] m_status;
    wire [31:0] m_identity,m_base_crc,m_tail_crc,m_cut_crc,foreign_seals;
    wire [BANK_W-1:0] m_bank;
    wire [RUN_W-1:0] m_run;
    wire [EPOCH_W-1:0] m_epoch;
    wire [GEN_W-1:0] m_generation;
    wire [SEQ_W-1:0] m_sequence;
    wire [ID_W-1:0] m_index;
    wire [ROW_W-1:0] m_row;
    wire [DELTA_W-1:0] m_delta;
    wire [COUNT_W-1:0] m_delta_count;
    wire [BANKS*GEN_W-1:0] generations;
    wire [BANKS-1:0] available_books;

    market_handover #(
        .BANKS(BANKS),.LEVELS(LEVELS),.SLOTS(SLOTS),.QTY_W(QTY_W),.SEQ_W(SEQ_W),.EPOCH_W(EPOCH_W),
        .GEN_W(GEN_W),.RUN_W(RUN_W),.TAIL_DEPTH(TAIL_DEPTH)
    ) dut (
        .run_identity,.x_valid(native_commit && fault!=2),
        .x_bank(s_instrument),.x_epoch(native_epoch),.x_sequence(s_seq ^ SEQ_W'(fault==1)),
        .x_op(s_op),.x_id(s_id),.x_new_id(s_new_id),.x_side(s_side),.x_price(s_price),.x_quantity(s_qty),.*
    );

    wire [17+EPOCH_W:0] controls =
        {rst,tick,s_valid,s_ready,begin_valid,begin_ready,seal_valid,seal_ready,m_valid,m_ready,
         fault,native_commit,native_epoch,r_valid,(r_valid ? r_status : 4'd0)};
    wire [NATIVE_W-1:0] request =
        {s_instrument,s_op,s_seq,s_id,s_new_id,s_side,s_price,s_qty};
    wire [START_W-1:0] begin_word =
        {begin_identity,begin_bank,begin_run,begin_epoch,begin_generation};
    wire [32:0] seal_word={seal_identity,seal_abort};
    wire [RESULT_W-1:0] result =
        {m_kind,m_status,m_identity,m_bank,m_run,m_epoch,m_generation,m_sequence,m_index,m_row,
         m_delta,m_delta_count,m_base_crc,m_tail_crc,m_cut_crc};
    wire [SEQ_W-1:0] bank_zero_cursor=book_next[0+:SEQ_W];

    integer cycles=0, completed=0, source,trace,action,fields;
    logic [31:0] command_flags;
    logic [NATIVE_W-1:0] command_word;
    logic [START_W-1:0] open_word;
    logic [32:0] decide_word;
    string directory,waves;

    always @(posedge clk) begin
        if (cycles>20000)
            $fatal(1,"watched handover timed out at %0d completions",completed);
        $fdisplay(trace,"%0d %h %h %h %h %h %h %h %h %h %h %h",
            cycles,controls,s_valid?request:'0,begin_valid?begin_word:'0,seal_valid?seal_word:'0,
            m_valid?result:'0,available_books,rst?'0:generations,rst?32'd0:foreign_seals,run_identity,rst?'0:book_rows,rst?'0:book_next);
        cycles<=cycles+1;
        if (!rst && m_valid && m_ready && m_kind==3)
            completed<=completed+1;
        if (!rst && ((s_valid && !s_ready) || (begin_valid && !begin_ready) || (seal_valid && !seal_ready)))
            $fatal(1,"fixture requested a handshake on a closed port at cycle %0d",cycles);
    end

    task automatic step;
        @(posedge clk);
        @(negedge clk);
    endtask

    initial begin
        if (!$value$plusargs("out=%s",directory))
            $fatal(1,"specify +out=DIR");
        if ($value$plusargs("wave=%s",waves)) begin
            $dumpfile(waves);
            $dumpvars(1,tb_market_handover_native);
            $dumpvars(1,tb_market_handover_native.dut);
        end
        source=$fopen({directory,"/stimulus.txt"},"r");
        trace=$fopen({directory,"/observed.txt"},"w");
        if (!source || !trace)
            $fatal(1,"fixture files cannot be opened");
        repeat (3) step();
        rst=0;
        while (!$feof(source)) begin
            fields=$fscanf(source,"%d %h %h %h %h",action,command_flags,command_word,open_word,decide_word);
            if (fields==5) begin
                case (action)
                    0: begin
                        {fault,tick,seal_valid,begin_valid,s_valid}=command_flags[5:0];
                        {s_instrument,s_op,s_seq,s_id,s_new_id,s_side,s_price,s_qty}=command_word;
                        {begin_identity,begin_bank,begin_run,begin_epoch,begin_generation}=open_word;
                        {seal_identity,seal_abort}=decide_word;
                        step();
                        {fault,tick,seal_valid,begin_valid,s_valid}='0;
                    end
                    1: repeat (int'(command_flags)) step();
                    2: m_ready=|command_flags;
                    3: while (completed<int'(command_flags)) step();
                    4: begin
                        rst=1;
                        repeat (2) step();
                        run_identity=run_identity+1'b1;
                        rst=0;
                    end
                    5: while (!m_valid) step();
                    default: $fatal(1,"unknown fixture operation");
                endcase
            end else if (!$feof(source)) begin
                $fatal(1,"invalid stimulus row");
            end
        end
        repeat (3) step();
        $fclose(source);
        $fclose(trace);
        $display("Native handover captured %0d clocks and %0d completions",cycles,completed);
        $finish;
    end
endmodule

`default_nettype wire
