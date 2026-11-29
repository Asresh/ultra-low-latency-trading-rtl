`timescale 1ns/1ps
`default_nettype none

module tb_auction_reserve_cutover #(
    parameter integer BANKS = 2,
    parameter integer A_PRICES = 9,
    parameter integer A_SLOTS = 8,
    parameter integer R_PRICES = 8,
    parameter integer R_SLOTS = 6,
    parameter integer QTY_W = 10,
    parameter integer OWNER_W = 4,
    parameter integer EPOCH_W = 4,
    parameter integer TAG_W = 12,
    parameter integer SEQ_W = 5,
    parameter integer DEPTH = 3
);
    localparam integer BANK_W = $clog2(BANKS+1);
    localparam integer AP = $clog2(A_PRICES+1), AI = $clog2(A_SLOTS+1), AS = QTY_W+AI;
    localparam integer RP = $clog2(R_PRICES+1), RI = $clog2(R_SLOTS+1), RS = QTY_W+RI;
    localparam integer A_CMD = 7+EPOCH_W+TAG_W+AI+OWNER_W+3*AP+QTY_W;
    localparam integer A_OUT = 13+EPOCH_W+TAG_W+5*AI+2*OWNER_W+AP+3*AS;
    localparam integer R_CMD = 8+RI+RP+3*QTY_W+OWNER_W;
    localparam integer R_OUT = 11+RI+RP+5*QTY_W+OWNER_W+2*RS+RI;
    localparam integer HOST_OUT = BANK_W+TAG_W+2*SEQ_W+RI+R_OUT;
    localparam integer ROW_W = 1+RI+RP+QTY_W+OWNER_W;
    localparam integer CLOCK_W = 32;
    localparam integer A_KIND_LSB = A_OUT-4;
    localparam integer A_FIRST_LSB = A_OUT-9-EPOCH_W-TAG_W-AI;

    logic clk=0;
    always #5 clk=~clk;
    logic rst;
    logic start_valid, done_ready;
    wire start_ready, done_valid;
    logic [BANK_W-1:0] start_bank;
    logic [EPOCH_W-1:0] start_epoch;
    logic [TAG_W-1:0] start_tag;
    logic [31:0] start_wait_cycles;
    wire [BANKS-1:0] frozen_banks, quarantined_banks;
    wire [3:0] done_status, done_native_reason;
    wire [BANK_W-1:0] done_bank;
    wire [EPOCH_W-1:0] done_epoch;
    wire [TAG_W-1:0] done_tag;
    wire [SEQ_W-1:0] done_auction_command, done_auction_sequence, done_reserve_sequence;
    wire [AP-1:0] done_clearing_price;
    wire [AS-1:0] done_paired_quantity;
    wire [AI-1:0] done_trades, done_expires;
    wire [RI-1:0] done_carries, done_previous_orders;
    wire done_committed, audit_valid;
    logic [RI-1:0] audit_index;
    wire [ROW_W-1:0] audit_data;
    wire [2:0] phase;

    logic auction_in_valid, auction_ready;
    wire auction_in_ready, auction_valid;
    logic [BANK_W-1:0] auction_in_bank;
    wire [BANK_W-1:0] auction_bank;
    logic [A_CMD-1:0] auction_in_data;
    wire [A_OUT-1:0] auction_result;
    wire [3:0] auction_kind = auction_result[A_KIND_LSB+:4];
    wire [SEQ_W-1:0] auction_command, auction_sequence;
    wire auction_scheduled;
    wire [1:0] auction_wrapper;

    logic ctl_valid;
    wire ctl_ready, ctl_report_valid;
    logic [BANKS-1:0] ctl_mask;
    logic [BANKS*EPOCH_W-1:0] ctl_epochs;
    logic [CLOCK_W-1:0] ctl_cutoff;
    wire [CLOCK_W-1:0] clock_tick;
    logic [TAG_W-1:0] ctl_tag;
    wire [1:0] ctl_report_status;
    wire [BANKS-1:0] schedule_due;

    logic host_valid, host_result_ready, held_offer, held_accepted;
    wire host_offer = host_valid && !(held_offer && held_accepted);
    wire host_ready, host_result_valid;
    logic [BANK_W-1:0] host_bank;
    logic [TAG_W-1:0] host_tag;
    logic [R_CMD-1:0] host_command;
    wire [HOST_OUT-1:0] host_result;
    wire native_valid, native_ready, native_result_valid, native_result_ready;
    wire [BANK_W-1:0] native_bank, native_result_bank;
    wire [TAG_W-1:0] native_tag, native_result_tag;
    wire [R_CMD-1:0] native_command;
    wire [RI-1:0] native_result_order;
    wire [SEQ_W-1:0] native_result_command, native_result_sequence;
    wire [R_OUT-1:0] native_result;
    wire [RI-1:0] native_maker = native_result[R_OUT-7-:RI];

    int auction_fault, native_fault;
    wire corrupt_carry = auction_fault == 1 && auction_scheduled &&
                         auction_kind == 4'd9 && auction_bank == start_bank;
    wire bad_done = auction_fault == 2 && auction_scheduled &&
                    auction_kind == 4'd11 && auction_bank == start_bank;
    wire duplicate_residual = auction_fault == 3 && auction_scheduled && auction_bank == start_bank &&
                              auction_kind == 4'd9 &&
                              auction_result[A_FIRST_LSB+:AI] == AI'(1);
    wire [A_OUT-1:0] observed_auction = auction_result ^
                                       (bad_done ? A_OUT'(1) : '0) ^
                                       (duplicate_residual ? (A_OUT'(1) << A_FIRST_LSB) : '0);
    wire [SEQ_W-1:0] observed_seq = corrupt_carry ? auction_sequence + 1'b1 : auction_sequence;
    wire corrupt_reply = phase == 4 && native_result_bank == done_bank &&
                         ((native_fault == 1 && bridge.operation == 3) ||
                          (native_fault == 2 && bridge.operation == 0));
    wire [TAG_W-1:0] observed_native_tag = corrupt_reply ? native_result_tag ^ TAG_W'(1) : native_result_tag;

    banked_call_auction #(
        .BANKS(BANKS),.PRICES(A_PRICES),.SLOTS(A_SLOTS),.QTY_W(QTY_W),.OWNER_W(OWNER_W),
        .EPOCH_W(EPOCH_W),.TAG_W(TAG_W),.SEQ_W(SEQ_W),.CLOCK_W(CLOCK_W),
        .CMD_DEPTH(DEPTH),.EVENT_DEPTH(DEPTH)
    ) auction (
        .clk,.rst,.s_valid(auction_in_valid),.s_ready(auction_in_ready),.s_bank(auction_in_bank),
        .s_command(auction_in_data),.m_valid(auction_valid),.m_ready(auction_ready),.m_bank(auction_bank),
        .m_command_sequence(auction_command),.m_event_sequence(auction_sequence),
        .m_scheduled(auction_scheduled),.m_wrapper_status(auction_wrapper),.m_result(auction_result),
        .ctl_valid,.ctl_ready,.ctl_op(2'd0),.ctl_mask,.ctl_epochs,.ctl_cutoff,.ctl_tag,
        .ctl_report_valid,.ctl_report_ready(1'b1),.ctl_report_op(),.ctl_report_status,
        .ctl_report_mask(),.ctl_report_tag(),.ctl_report_detail(),.ctl_report_armed(),
        .ctl_report_cutoffs(),.clock_tick,.schedule_armed(),.schedule_due,.schedule_queued()
    );

    reserve_matching_engine #(
        .BANKS(BANKS),.PRICE_LEVELS(R_PRICES),.ORDER_SLOTS(R_SLOTS),.QTY_W(QTY_W),.OWNER_W(OWNER_W),
        .TAG_W(TAG_W),.SEQ_W(SEQ_W),.CMD_DEPTH(DEPTH),.EVENT_DEPTH(DEPTH)
    ) reserve (
        .clk,.rst,.s_valid(native_valid),.s_ready(native_ready),.s_bank(native_bank),.s_tag(native_tag),
        .s_command(native_command),.m_valid(native_result_valid),.m_ready(native_result_ready),
        .m_bank(native_result_bank),.m_tag(native_result_tag),.m_command_sequence(native_result_command),
        .m_event_sequence(native_result_sequence),.m_order_id(native_result_order),.m_result(native_result)
    );

    auction_reserve_cutover #(
        .BANKS(BANKS),.AUCTION_PRICES(A_PRICES),.AUCTION_SLOTS(A_SLOTS),.RESERVE_PRICES(R_PRICES),
        .RESERVE_SLOTS(R_SLOTS),.QTY_W(QTY_W),.OWNER_W(OWNER_W),
        .EPOCH_W(EPOCH_W),.TAG_W(TAG_W),.SEQ_W(SEQ_W)
    ) bridge (
        .clk,.rst,.start_valid,.start_ready,.start_bank,.start_epoch,.start_tag,.start_wait_cycles,
        .frozen_banks,.quarantined_banks,.auction_transfer(auction_valid && auction_ready),
        .auction_bank,.auction_command,.auction_sequence(observed_seq),.auction_scheduled,
        .auction_wrapper,.auction_result(observed_auction),
        .host_valid(host_offer),.host_ready,.host_bank,.host_tag,.host_command,
        .host_result_valid,.host_result_ready,.host_result,
        .native_valid,.native_ready,.native_bank,.native_tag,.native_command,
        .native_result_valid,.native_result_ready,.native_result_bank,.native_result_tag(observed_native_tag),
        .native_result_command,.native_result_sequence,.native_result_order,.native_result,
        .done_valid,.done_ready,.done_status,.done_bank,.done_epoch,.done_tag,.done_auction_command,
        .done_auction_sequence,.done_reserve_sequence,.done_clearing_price,.done_paired_quantity,
        .done_trades,.done_expires,.done_carries,.done_previous_orders,.done_native_reason,
        .done_committed,.audit_index,.audit_valid,.audit_data,.phase
    );

    int trace, ncycles, steps, reserves, native_events, auctions, completions, holds;
    logic [9:0] outcome_coverage;
    logic [BANK_W+TAG_W+R_CMD-1:0] held_command;
    logic native_held;
    always @(posedge clk) begin
        ncycles <= ncycles + 1;
        if (ncycles > 220000)
            $fatal(1,"timeout at step %0d phase %0d op %0d", steps,phase,bridge.operation);
        if (rst || !held_offer)
            held_accepted <= 0;
        else if (host_offer && host_ready)
            held_accepted <= 1;
        if (!rst) begin
            if (native_held && (!native_valid || held_command !== {native_bank,native_tag,native_command}))
                $fatal(1,"native command changed under backpressure");
            native_held <= native_valid && !native_ready;
            held_command <= {native_bank,native_tag,native_command};
            if (native_valid && native_ready) begin
                $fdisplay(trace,"C %h %h %h",native_bank,native_tag,native_command);
                reserves <= reserves + 1;
            end
            if (native_result_valid && native_result_ready) begin
                $fdisplay(trace,"R %h %h %h %h %h %h",native_result_bank,native_result_tag,
                          native_result_command,native_result_sequence,native_result_order,native_result);
                native_events <= native_events + 1;
            end
        end else
            native_held <= 0;
    end

    localparam integer COHORT_WORD = 2*SEQ_W+3+A_OUT;
    localparam integer MAX_CLOSE_WORDS = 2*A_SLOTS+2;
    logic [COHORT_WORD-1:0] cohort [0:BANKS-1][0:MAX_CLOSE_WORDS-1];
    integer cohort_write [0:BANKS-1], cohort_read [0:BANKS-1];
    integer cohort_remaining, acting_bank;
    int vectors, columns, kind, wait_count;
    reg [255:0] x [0:7];
    string vectors_name, trace_name, wave;
    localparam integer DONE_W = 4+BANK_W+EPOCH_W+TAG_W+3*SEQ_W+AP+AS+2*AI+2*RI+4+1;
    wire [DONE_W-1:0] result_word = {
        done_status,done_bank,done_epoch,done_tag,done_auction_command,done_auction_sequence,
        done_reserve_sequence,done_clearing_price,done_paired_quantity,done_trades,done_expires,
        done_carries,done_previous_orders,done_native_reason,done_committed
    };
    initial begin
        if (!$value$plusargs("vectors=%s",vectors_name) || !$value$plusargs("trace=%s",trace_name))
            $fatal(1,"need vectors and trace paths");
        vectors = $fopen(vectors_name,"r");
        trace = $fopen(trace_name,"w");
        if (vectors == 0 || trace == 0) $fatal(1,"could not open vectors or trace");
        if ($value$plusargs("wave=%s",wave)) begin
            $dumpfile(wave);
            $dumpvars(0,tb_auction_reserve_cutover);
        end
        rst=1;
        {auction_in_valid,auction_ready,host_valid,host_result_ready,ctl_valid,start_valid,done_ready}=0;
        {ncycles,steps,reserves,native_events,auctions,completions,holds,outcome_coverage}=0;
        {auction_fault,native_fault,audit_index,held_offer,held_accepted}=0;
        cohort_remaining=0;
        for (int lane=0; lane<BANKS; lane++) begin
            cohort_write[lane]=0;
            cohort_read[lane]=0;
        end
        @(negedge clk);
        while (!$feof(vectors)) begin
            columns=$fscanf(vectors,"%d %h %h %h %h %h %h %h %h\n", kind,
                            x[0],x[1],x[2],x[3],x[4],x[5],x[6],x[7]);
            if (columns != 9) $fatal(1,"malformed row after %0d",steps);
            steps++;
            case (kind)
                0: begin
                    rst=1;
                    {auction_fault,native_fault}=0;
                    host_valid=0;
                    held_offer=0;
                    $fdisplay(trace,"X");
                    repeat (3) @(negedge clk);
                    rst=0;
                end
                1: begin
                    start_bank=BANK_W'(x[0]);
                    start_epoch=EPOCH_W'(x[1]);
                    start_tag=TAG_W'(x[2]);
                    start_wait_cycles=32'(x[3]);
                    start_valid=1;
                    do @(posedge clk); while (!start_ready);
                    @(negedge clk);
                    start_valid=0;
                end
                2: begin
                    auction_in_bank=BANK_W'(x[0]);
                    auction_in_data=A_CMD'(x[1]);
                    auction_in_valid=1;
                    do @(posedge clk); while (!auction_in_ready);
                    @(negedge clk);
                    auction_in_valid=0;
                end
                3: begin
                    while (!auction_valid) @(negedge clk);
                    wait_count=int'(x[6]);
                    repeat (wait_count+1) begin
                        if (!auction_valid ||
                            {auction_bank,auction_command,auction_sequence,auction_scheduled,
                             auction_wrapper,auction_result} !==
                            {BANK_W'(x[0]),SEQ_W'(x[1]),SEQ_W'(x[2]),x[3][0],2'(x[4]),A_OUT'(x[5])})
                            $fatal(1,"auction result mismatch step %0d kind %h data %h expected %h",
                                   steps,auction_result[A_KIND_LSB+:4],auction_result,x[5]);
                        if (wait_count > 0) begin
                            wait_count--;
                            holds++;
                            @(negedge clk);
                        end
                    end
                    auction_ready=1;
                    auctions++;
                    @(negedge clk);
                    auction_ready=0;
                end
                4: begin
                    ctl_mask=BANKS'(x[0]);
                    ctl_epochs=(BANKS*EPOCH_W)'(x[1]);
                    ctl_cutoff=clock_tick+CLOCK_W'(x[2]);
                    ctl_tag=TAG_W'(x[3]);
                    ctl_valid=1;
                    do @(posedge clk); while (!ctl_ready);
                    @(negedge clk);
                    ctl_valid=0;
                    if (!ctl_report_valid || ctl_report_status !== 2'(x[4]))
                        $fatal(1,"scheduled close ARM did not return expected status at step %0d",steps);
                    @(negedge clk);
                end
                5, 13: begin
                    host_bank=BANK_W'(x[0]);
                    host_tag=TAG_W'(x[1]);
                    host_command=R_CMD'(x[2]);
                    host_valid=1;
                    held_offer=kind == 13;
                    if (kind == 5) begin
                        do @(posedge clk); while (!host_ready);
                        @(negedge clk);
                        host_valid=0;
                    end
                end
                6: begin
                    while (!host_result_valid) @(negedge clk);
                    wait_count=int'(x[1]);
                    repeat (wait_count+1) begin
                        if (!host_result_valid || host_result !== HOST_OUT'(x[0]))
                            $fatal(1,"host result mismatch step %0d: actual %h expected %h",steps,host_result,x[0]);
                        if (wait_count > 0) begin
                            wait_count--;
                            holds++;
                            @(negedge clk);
                        end
                    end
                    host_result_ready=1;
                    @(negedge clk);
                    host_result_ready=0;
                end
                7: begin
                    while (!done_valid) @(negedge clk);
                    wait_count=int'(x[1]);
                    repeat (wait_count+1) begin
                        if (!done_valid || result_word !== DONE_W'(x[0]) ||
                            frozen_banks !== BANKS'(x[2]) || quarantined_banks !== BANKS'(x[3]))
                            $fatal(1,"completion mismatch step %0d status %0d native %0d actual %h expected %h",
                                   steps,done_status,done_native_reason,result_word,x[0]);
                        if (wait_count > 0) begin
                            wait_count--;
                            holds++;
                            @(negedge clk);
                        end
                    end
                    outcome_coverage[done_status]=1;
                    completions++;
                    done_ready=1;
                    @(negedge clk);
                    done_ready=0;
                end
                8: begin
                    audit_index=RI'(x[0]);
                    #1;
                    if (audit_valid !== x[1][0] || audit_data !== ROW_W'(x[2]))
                        $fatal(1,"audit row mismatch at index %0d step %0d",audit_index,steps);
                    @(negedge clk);
                end
                9: begin
                    while (phase != 3'(x[0])) @(negedge clk);
                    repeat (int'(x[1])) begin
                        @(negedge clk);
                        if (phase != 3'(x[0]) || frozen_banks !== BANKS'(x[2]) ||
                            (host_valid && host_ready))
                            $fatal(1,"fence released early at step %0d phase %0d",steps,phase);
                    end
                end
                10: begin
                    auction_fault=int'(x[0]);
                    native_fault=int'(x[1]);
                end
                11: repeat (int'(x[0])) @(negedge clk);
                12: begin
                    if (ncycles > 220000) $fatal(1,"missing progress");
                    if ((outcome_coverage & 10'(x[0])) != 10'(x[0]))
                        $fatal(1,"missing outcome coverage actual %h",outcome_coverage);
                end
                14: begin
                    if (!host_valid) $fatal(1,"missing held host request");
                    while (!held_accepted) @(negedge clk);
                    host_valid=0;
                    held_offer=0;
                end
                15: begin
                    acting_bank=int'(x[0]);
                    if (acting_bank >= BANKS || cohort_write[acting_bank] >= MAX_CLOSE_WORDS)
                        $fatal(1,"cohort expectation outside fixture capacity");
                    cohort[acting_bank][cohort_write[acting_bank]]={
                        SEQ_W'(x[1]),SEQ_W'(x[2]),x[3][0],2'(x[4]),A_OUT'(x[5])
                    };
                    cohort_write[acting_bank]++;
                    cohort_remaining++;
                end
                16: begin
                    while (cohort_remaining > 0) begin
                        while (!auction_valid) @(negedge clk);
                        acting_bank=int'(auction_bank);
                        if (acting_bank >= BANKS || cohort_read[acting_bank] >= cohort_write[acting_bank] ||
                            {auction_command,auction_sequence,auction_scheduled,auction_wrapper,auction_result} !==
                            cohort[acting_bank][cohort_read[acting_bank]])
                            $fatal(1,"cohort response %h failed exact audit in bank %0d",auction_result,acting_bank);
                        cohort_read[acting_bank]++;
                        cohort_remaining--;
                        auctions++;
                        auction_ready=1;
                        @(negedge clk);
                        auction_ready=0;
                    end
                    for (int lane=0; lane<BANKS; lane++) begin
                        cohort_write[lane]=0;
                        cohort_read[lane]=0;
                    end
                end
                default: $fatal(1,"unknown vector kind %0d",kind);
            endcase
        end
        $fclose(vectors);
        $fclose(trace);
        $display("PASS native cutover: %0d cycles, %0d auction events, %0d native commands, %0d native events, %0d completions, %0d held reads",
                 ncycles,auctions,reserves,native_events,completions,holds);
        $finish;
    end
endmodule

`default_nettype wire
