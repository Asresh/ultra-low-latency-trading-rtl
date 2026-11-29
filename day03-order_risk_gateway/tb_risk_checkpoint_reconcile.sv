`timescale 1ns/1ps
`default_nettype none

// The same three command fences used in a deployment surround the unmodified
// portfolio gateway. Order audit and ordinary control receipts stay visible.
module tb_risk_checkpoint_reconcile #(
    parameter integer ACCOUNTS = 3,
    parameter integer INSTRUMENTS = 3,
    parameter integer SLOTS = 5,
    parameter integer PRICE_W = 8,
    parameter integer QTY_W = 8,
    parameter integer GEN_W = 4,
    parameter integer EVENT_W = 5
);
    localparam integer TAG_W = 16, ID_W = 16;
    localparam integer A = ACCOUNTS > 1 ? $clog2(ACCOUNTS) : 1;
    localparam integer I = INSTRUMENTS > 1 ? $clog2(INSTRUMENTS) : 1;
    localparam integer S = SLOTS > 1 ? $clog2(SLOTS) : 1;
    localparam integer C = $clog2(SLOTS+1), K = $clog2(ACCOUNTS+1), N = $clog2(ACCOUNTS+2);
    localparam integer AMOUNT = PRICE_W+QTY_W;
    localparam integer T = AMOUNT + $clog2(SLOTS + 2*ACCOUNTS*INSTRUMENTS + 1);
    localparam integer V = 4*T + 2*C + 3;
    localparam integer CTL = 2+1+A+3+2*T+C+32;
    localparam integer REQ = 3+TAG_W+A+I+1+S+GEN_W+EVENT_W+PRICE_W+QTY_W;
    localparam integer CFG = A+I+2+2*PRICE_W+QTY_W+AMOUNT+C;
    localparam integer NATIVE = 3+TAG_W+A+I+1+S+GEN_W+EVENT_W+5+1+QTY_W+PRICE_W+3*AMOUNT+C;

    logic clk = 0;
    always #5 clk = !clk;
    logic rst;
    logic begin_valid, row_valid, report_ready, done_ready;
    wire begin_ready, row_ready, report_valid, done_valid, admit_live;
    logic [ID_W-1:0] begin_id, row_id;
    logic [31:0] begin_epoch;
    logic [K-1:0] row_scope;
    logic row_last;
    logic [V-1:0] row_view;
    wire [2:0] phase, report_native_status, done_status;
    wire [ID_W-1:0] report_id, done_id;
    wire [K-1:0] report_scope;
    wire [31:0] report_epoch, done_expected_epoch, done_observed_epoch, foreign_rows;
    wire [V-1:0] report_expected, report_actual;
    wire [7:0] report_fields, done_fields;
    wire [N-1:0] done_compared, done_differences;

    logic order_in_valid, config_in_valid, ctl_s_valid, order_ready, ctl_m_ready;
    wire order_in_ready, config_in_ready, ctl_s_ready, ctl_m_valid, order_valid;
    wire order_ingress_empty, policy_ingress_empty;
    logic [REQ-1:0] order_in;
    logic [CFG-1:0] config_in;
    logic [CTL-1:0] ctl_s_data;
    wire [REQ-1:0] order_data;
    wire [CFG-1:0] config_data;
    wire order_cmd_valid, order_cmd_ready, config_cmd_valid, config_cmd_ready;
    wire native_valid, native_ready, native_m_valid, native_m_ready;
    wire [CTL-1:0] native_data;
    wire [2:0] native_status, native_mask, order_reason;
    wire [31:0] native_epoch, order_epoch;
    wire [V-1:0] native_view;
    wire [T-1:0] gross, turnover, cap_gross, cap_usage, order_ag, order_at, order_fg, order_ft;
    wire [C-1:0] orders, cap_count, order_ao, order_fo;
    wire [NATIVE-1:0] order_receipt;
    wire halted;
    assign native_view = {gross, turnover, orders, native_mask, cap_gross, cap_count, cap_usage};
    int fault_type, fault_scope;
    wire inject = phase == 4 && int'(report_scope) == fault_scope;
    wire [2:0] injected_status = inject && fault_type == 1 ? 3'd3 : native_status;
    wire [31:0] injected_epoch = inject && fault_type == 2 ? native_epoch ^ 32'd1 : native_epoch;
    wire [V-1:0] injected_view =
        inject && fault_type == 3 ? native_view ^ (V'(1) << (V-T)) : native_view;

    risk_checkpoint_gate #(.WIDTH(REQ)) order_gate (
        .clk, .rst, .admit(admit_live), .s_valid(order_in_valid), .s_ready(order_in_ready),
        .s_data(order_in), .m_valid(order_cmd_valid), .m_ready(order_cmd_ready),
        .m_data(order_data), .empty(order_ingress_empty)
    );

    risk_checkpoint_gate #(.WIDTH(CFG)) policy_gate (
        .clk, .rst, .admit(admit_live), .s_valid(config_in_valid), .s_ready(config_in_ready),
        .s_data(config_in), .m_valid(config_cmd_valid), .m_ready(config_cmd_ready),
        .m_data(config_data), .empty(policy_ingress_empty)
    );

    risk_checkpoint_reconcile #(.ACCOUNTS(ACCOUNTS), .SLOTS(SLOTS), .TOTAL_W(T)) fence (
        .clk, .rst, .begin_valid, .begin_ready, .begin_id, .begin_epoch,
        .row_valid, .row_ready, .row_id, .row_scope, .row_last, .row_view,
        .admit_live, .order_ingress_empty, .policy_ingress_empty, .phase,
        .ctl_s_valid, .ctl_s_ready, .ctl_s_data, .ctl_m_valid, .ctl_m_ready,
        .native_valid, .native_ready, .native_data, .native_m_valid, .native_m_ready,
        .native_m_status(injected_status), .native_m_epoch(injected_epoch), .native_m_view(injected_view),
        .report_valid, .report_ready, .report_id, .report_scope, .report_native_status,
        .report_epoch, .report_expected, .report_actual, .report_fields,
        .done_valid, .done_ready, .done_id, .done_status, .done_expected_epoch, .done_observed_epoch,
        .done_fields, .done_compared, .done_differences, .foreign_rows
    );

    wire [A-1:0] cfg_account, s_account, ctl_account;
    wire [I-1:0] cfg_instrument, s_instrument;
    wire cfg_sell, cfg_enable, s_sell, ctl_firm;
    wire [PRICE_W-1:0] cfg_min_price, cfg_max_price, s_price;
    wire [QTY_W-1:0] cfg_max_order_qty, s_qty;
    wire [AMOUNT-1:0] cfg_max_open_notional;
    wire [C-1:0] cfg_max_open_orders, ctl_count_limit;
    wire [2:0] s_op, ctl_mask;
    wire [TAG_W-1:0] s_tag;
    wire [S-1:0] s_slot;
    wire [GEN_W-1:0] s_generation;
    wire [EVENT_W-1:0] s_event_seq;
    wire [1:0] ctl_op;
    wire [T-1:0] ctl_gross_limit, ctl_usage_limit;
    wire [31:0] ctl_epoch;
    assign {cfg_account, cfg_instrument, cfg_sell, cfg_enable, cfg_min_price,
            cfg_max_price, cfg_max_order_qty, cfg_max_open_notional, cfg_max_open_orders} = config_data;
    assign {s_op, s_tag, s_account, s_instrument, s_sell, s_slot,
            s_generation, s_event_seq, s_price, s_qty} = order_data;
    assign {ctl_op, ctl_firm, ctl_account, ctl_mask, ctl_gross_limit,
            ctl_count_limit, ctl_usage_limit, ctl_epoch} = native_data;

    risk_portfolio_gateway #(
        .NUM_ACCOUNTS(ACCOUNTS), .NUM_INSTRUMENTS(INSTRUMENTS), .ORDER_SLOTS(SLOTS),
        .PRICE_W(PRICE_W), .QTY_W(QTY_W), .GEN_W(GEN_W), .EVENT_W(EVENT_W)
    ) ledger (
        .clk, .rst, .halt_req(1'b0), .halted,
        .cfg_valid(config_cmd_valid), .cfg_ready(config_cmd_ready),
        .cfg_account, .cfg_instrument, .cfg_sell, .cfg_enable, .cfg_min_price, .cfg_max_price,
        .cfg_max_order_qty, .cfg_max_open_notional, .cfg_max_open_orders,
        .s_valid(order_cmd_valid), .s_ready(order_cmd_ready), .s_op, .s_tag, .s_account,
        .s_instrument, .s_sell, .s_slot, .s_generation, .s_event_seq, .s_price, .s_qty,
        .m_valid(order_valid), .m_ready(order_ready), .m_native(order_receipt),
        .m_portfolio_reason(order_reason), .m_account_gross(order_ag), .m_account_turnover(order_at),
        .m_account_orders(order_ao), .m_firm_gross(order_fg), .m_firm_turnover(order_ft),
        .m_firm_orders(order_fo), .m_epoch(order_epoch),
        .ctl_valid(native_valid), .ctl_ready(native_ready), .ctl_op, .ctl_firm, .ctl_account,
        .ctl_mask, .ctl_gross_limit, .ctl_count_limit, .ctl_usage_limit, .ctl_epoch,
        .ctl_m_valid(native_m_valid), .ctl_m_ready(native_m_ready), .ctl_m_status(native_status),
        .ctl_m_mask(native_mask), .ctl_m_gross_limit(cap_gross), .ctl_m_count_limit(cap_count),
        .ctl_m_usage_limit(cap_usage), .ctl_m_gross(gross), .ctl_m_turnover(turnover),
        .ctl_m_orders(orders), .ctl_m_epoch(native_epoch)
    );

    int commands, reports, completions, audits, controls, cycles, fence_stalls, report_stalls, done_stalls;
    logic [7:0] verdicts;
    always @(posedge clk) begin
        cycles <= cycles + 1;
        if (!rst && !admit_live && (order_in_ready || config_in_ready || ctl_s_ready))
            $fatal(1, "fenced commands were allowed into ingress");
        if (!rst && phase == 3 && native_valid && !native_ready)
            fence_stalls <= fence_stalls + 1;
        if (cycles > 250000)
            $fatal(1, "timeout at scenario command %0d phase %0d", commands, phase);
    end

    task automatic check_report(input logic [ID_W+K+3+32+2*V+8-1:0] expected);
        if (!report_valid ||
            {report_id, report_scope, report_native_status, report_epoch,
             report_expected, report_actual, report_fields} !== expected)
            $fatal(1, "report mismatch at command %0d scope %0d fields %0h expected %h actual %h",
                   commands, report_scope, report_fields, expected, report_actual);
    endtask

    task automatic check_done(input logic [ID_W+3+64+8+2*N-1:0] expected);
        if (!done_valid ||
            {done_id, done_status, done_expected_epoch, done_observed_epoch,
             done_fields, done_compared, done_differences} !== expected)
            $fatal(1, "completion mismatch at command %0d id %0d status %0d fields %0h comparisons %0d",
                   commands, done_id, done_status, done_fields, done_compared);
    endtask

    int file, found, kind, stall;
    reg [255:0] x [0:10];
    string file_name, wave;
    initial begin
        rst = 1;
        begin_valid = 0;
        row_valid = 0;
        report_ready = 0;
        done_ready = 0;
        order_in_valid = 0;
        config_in_valid = 0;
        ctl_s_valid = 0;
        order_ready = 0;
        ctl_m_ready = 0;
        commands = 0;
        reports = 0;
        completions = 0;
        audits = 0;
        controls = 0;
        cycles = 0;
        fence_stalls = 0;
        report_stalls = 0;
        done_stalls = 0;
        verdicts = 0;
        fault_type = 0;
        fault_scope = 0;
        if (!$value$plusargs("vectors=%s", file_name))
            $fatal(1, "required +vectors=file");
        if ($value$plusargs("wave=%s", wave)) begin
            $dumpfile(wave);
            $dumpvars(0, tb_risk_checkpoint_reconcile);
        end
        file = $fopen(file_name, "r");
        if (file == 0)
            $fatal(1, "cannot open %s", file_name);
        @(negedge clk);
        while (!$feof(file)) begin
            found = $fscanf(file, "%d %h %h %h %h %h %h %h %h %h %h %h\n",
                            kind, x[0], x[1], x[2], x[3], x[4], x[5], x[6], x[7], x[8], x[9], x[10]);
            if (found != 12) $fatal(1, "malformed vector row %0d", commands);
            commands++;
            case (kind)
                0: begin
                    rst = 1;
                    order_in_valid = 0;
                    repeat (3) @(negedge clk);
                    rst = 0;
                end
                1: begin
                    config_in = {A'(x[0]), I'(x[1]), x[2][0], x[3][0], PRICE_W'(x[4]),
                                 PRICE_W'(x[5]), QTY_W'(x[6]), AMOUNT'(x[7]), C'(x[8])};
                    config_in_valid = 1;
                    do @(posedge clk); while (!config_in_ready);
                    @(negedge clk);
                    config_in_valid = 0;
                end
                2, 12: begin
                    order_in = {3'(x[0]), TAG_W'(x[1]), A'(x[2]), I'(x[3]), x[4][0], S'(x[5]),
                                GEN_W'(x[6]), EVENT_W'(x[7]), PRICE_W'(x[8]), QTY_W'(x[9])};
                    order_in_valid = 1;
                    if (kind == 2) begin
                        do @(posedge clk); while (!order_in_ready);
                        @(negedge clk);
                        order_in_valid = 0;
                    end
                end
                3: begin
                    while (!order_valid) @(negedge clk);
                    if ({order_receipt, order_reason, order_ag, order_at, order_ao,
                         order_fg, order_ft, order_fo, order_epoch} !==
                        {NATIVE'(x[0]), 3'(x[1]), T'(x[2]), T'(x[3]), C'(x[4]),
                         T'(x[5]), T'(x[6]), C'(x[7]), 32'(x[8])})
                        $fatal(1, "ordinary audit mismatch at command %0d", commands);
                    audits++;
                    order_ready = 1;
                    @(negedge clk);
                    order_ready = 0;
                end
                4: begin
                    ctl_s_data = {2'(x[0]), x[1][0], A'(x[2]), 3'(x[3]), T'(x[4]),
                                  C'(x[5]), T'(x[6]), 32'(x[7])};
                    ctl_s_valid = 1;
                    do @(posedge clk); while (!ctl_s_ready);
                    @(negedge clk);
                    ctl_s_valid = 0;
                end
                5: begin
                    while (!ctl_m_valid) @(negedge clk);
                    if ({native_status, native_epoch, native_view} !==
                        {3'(x[0]), 32'(x[1]), V'(x[2])})
                        $fatal(1, "ordinary control reply mismatch at command %0d", commands);
                    controls++;
                    ctl_m_ready = 1;
                    @(negedge clk);
                    ctl_m_ready = 0;
                end
                6: begin
                    begin_valid = 1;
                    begin_id = ID_W'(x[0]);
                    begin_epoch = 32'(x[1]);
                    do @(posedge clk); while (!begin_ready);
                    @(negedge clk);
                    begin_valid = 0;
                end
                7: begin
                    row_valid = 1;
                    row_id = ID_W'(x[0]);
                    row_scope = K'(x[1]);
                    row_last = x[2][0];
                    row_view = V'(x[3]);
                    do @(posedge clk); while (!row_ready);
                    @(negedge clk);
                    row_valid = 0;
                end
                8: begin
                    while (!report_valid) @(negedge clk);
                    stall = int'(x[7]);
                    repeat (stall + 1) begin
                        check_report({ID_W'(x[0]), K'(x[1]), 3'(x[2]), 32'(x[3]),
                                      V'(x[4]), V'(x[5]), 8'(x[6])});
                        if (stall > 0) begin
                            report_stalls++;
                            stall--;
                            @(negedge clk);
                        end
                    end
                    if (ctl_m_valid || admit_live)
                        $fatal(1, "internal reply escaped its owner during scan");
                    reports++;
                    report_ready = 1;
                    @(negedge clk);
                    report_ready = 0;
                end
                9: begin
                    while (!done_valid) @(negedge clk);
                    stall = int'(x[8]);
                    repeat (stall + 1) begin
                        check_done({ID_W'(x[0]), 3'(x[1]), 32'(x[2]), 32'(x[3]),
                                    8'(x[4]), N'(x[5]), N'(x[6])});
                        if (admit_live !== x[7][0]) $fatal(1, "wrong fence state at completion");
                        if (foreign_rows !== 32'(x[9])) $fatal(1, "incorrect foreign row count");
                        if (stall > 0) begin
                            done_stalls++;
                            stall--;
                            @(negedge clk);
                        end
                    end
                    verdicts[done_status] = 1;
                    completions++;
                    done_ready = 1;
                    @(negedge clk);
                    done_ready = 0;
                end
                10: begin
                    fault_type = int'(x[0]);
                    fault_scope = int'(x[1]);
                end
                11: repeat (int'(x[0])) begin
                    @(negedge clk);
                    if (admit_live || report_valid)
                        $fatal(1, "checkpoint crossed the old receipt boundary");
                end
                13: begin
                    if (!order_in_valid || !admit_live)
                        $fatal(1, "order did not wait behind the fence");
                    do @(posedge clk); while (!order_in_ready);
                    @(negedge clk);
                    order_in_valid = 0;
                end
                default: $fatal(1, "unknown scenario command %0d", kind);
            endcase
        end
        $fclose(file);
        if (!halted && verdicts == 8'hff && audits >= 3 && controls >= 2 &&
            fence_stalls >= 8 && report_stalls >= 4 && done_stalls >= 4)
            $display("PASS checkpoint: %0d cycles, %0d scope reports, %0d verdicts, %0d audits, %0d controls, %0d/%0d/%0d holds",
                     cycles, reports, completions, audits, controls, fence_stalls, report_stalls, done_stalls);
        else
            $fatal(1, "coverage missing. verdict mask %h holds %0d/%0d/%0d",
                   verdicts, fence_stalls, report_stalls, done_stalls);
        $finish;
    end
endmodule

`default_nettype wire
