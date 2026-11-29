`timescale 1ns/1ps
`default_nettype none

// Read the existing portfolio controller at one boundary after its regular
// commands and their visible replies have drained. Stage and validate an
// expected checkpoint before closing admission to those regular commands.
module risk_checkpoint_reconcile #(
    parameter integer ACCOUNTS = 3,
    parameter integer SLOTS = 8,
    parameter integer TOTAL_W = 45,
    parameter integer ID_W = 16,
    localparam integer ACCOUNT_W = ACCOUNTS > 1 ? $clog2(ACCOUNTS) : 1,
    localparam integer SCOPE_W = $clog2(ACCOUNTS+1),
    localparam integer SEEN_W = $clog2(ACCOUNTS+2),
    localparam integer COUNT_W = $clog2(SLOTS+1),
    localparam integer VIEW_W = 4*TOTAL_W + 2*COUNT_W + 3,
    localparam integer CONTROL_W = 2 + 1 + ACCOUNT_W + 3 + 2*TOTAL_W + COUNT_W + 32
) (
    input wire clk, rst,

    input wire begin_valid,
    output wire begin_ready,
    input wire [ID_W-1:0] begin_id,
    input wire [31:0] begin_epoch,
    input wire row_valid,
    output wire row_ready,
    input wire [ID_W-1:0] row_id,
    input wire [SCOPE_W-1:0] row_scope,
    input wire row_last,
    input wire [VIEW_W-1:0] row_view,

    output wire admit_live,
    input wire order_ingress_empty, policy_ingress_empty,
    output logic [2:0] phase,

    input wire ctl_s_valid,
    output wire ctl_s_ready,
    input wire [CONTROL_W-1:0] ctl_s_data,
    output wire ctl_m_valid,
    input wire ctl_m_ready,

    output wire native_valid,
    input wire native_ready,
    output wire [CONTROL_W-1:0] native_data,
    input wire native_m_valid,
    output wire native_m_ready,
    input wire [2:0] native_m_status,
    input wire [31:0] native_m_epoch,
    input wire [VIEW_W-1:0] native_m_view,

    output wire report_valid,
    input wire report_ready,
    output wire [ID_W-1:0] report_id,
    output wire [SCOPE_W-1:0] report_scope,
    output logic [2:0] report_native_status,
    output logic [31:0] report_epoch,
    output wire [VIEW_W-1:0] report_expected,
    output logic [VIEW_W-1:0] report_actual,
    output logic [7:0] report_fields,

    output wire done_valid,
    input wire done_ready,
    output logic [ID_W-1:0] done_id,
    output logic [2:0] done_status,
    output logic [31:0] done_expected_epoch, done_observed_epoch,
    output logic [7:0] done_fields,
    output logic [SEEN_W-1:0] done_compared, done_differences,
    output logic [31:0] foreign_rows
);
    typedef struct packed {
        logic [TOTAL_W-1:0] gross;
        logic [TOTAL_W-1:0] turnover;
        logic [COUNT_W-1:0] orders;
        logic [2:0] cap_mask;
        logic [TOTAL_W-1:0] cap_gross;
        logic [COUNT_W-1:0] cap_count;
        logic [TOTAL_W-1:0] cap_usage;
    } view_t;
    localparam integer SUM_W = TOTAL_W + SCOPE_W;
    localparam integer ORDER_SUM_W = COUNT_W + SCOPE_W;
    localparam logic [2:0] IDLE=0, LOAD=1, DRAIN=2, ISSUE=3, READBACK=4, REPORT=5, DONE=6;
    localparam logic [2:0] OK=0, STALE_ID=1, BAD_ROW=2, EXPECTED_TOTAL=3,
                           NATIVE_ERROR=4, BAD_EPOCH=5, CHANGED=6, OBSERVED_TOTAL=7;
    localparam logic [SCOPE_W-1:0] FIRM = SCOPE_W'(ACCOUNTS);

    // Scope indices address 0 through ACCOUNTS. The terminal counters include
    // that final firm scope as well, including power-of-two scope counts.
    logic [SEEN_W-1:0] compared, differences;
    logic [ID_W-1:0] greatest_id, identity;
    logic [31:0] epoch, first_epoch;
    logic [SCOPE_W-1:0] scope_index;
    logic sealed, native_bad;
    logic [7:0] all_fields;
    logic [SUM_W-1:0] account_gross, account_turnover;
    logic [ORDER_SUM_W-1:0] account_orders;
    logic [VIEW_W-1:0] staged [0:ACCOUNTS];
    wire regular_empty, regular_valid, regular_ready;
    wire [CONTROL_W-1:0] regular_data;

    assign begin_ready = !rst && phase == IDLE;
    assign row_ready = !rst && phase == LOAD;
    assign admit_live = !rst && !sealed;
    assign report_valid = !rst && phase == REPORT;
    assign report_id = identity;
    assign report_scope = scope_index;
    assign report_expected = staged[scope_index];
    assign done_valid = !rst && phase == DONE;

    wire row_fire = row_valid && row_ready;
    wire selected_row = row_fire && row_id == identity;
    wire at_firm = scope_index == FIRM;
    view_t row, expected, observed;
    assign row = row_view;
    assign expected = staged[scope_index];
    assign observed = native_m_view;
    wire row_shape_ok = row_scope == scope_index && row_last == at_firm &&
                        row.orders <= COUNT_W'(SLOTS) &&
                        (row.cap_mask[0] || row.cap_gross == 0) &&
                        (row.cap_mask[1] ? row.cap_count <= COUNT_W'(SLOTS) : row.cap_count == 0) &&
                        (row.cap_mask[2] || row.cap_usage == 0);
    wire expected_balanced = account_gross == SUM_W'(row.gross) &&
                             account_turnover == SUM_W'(row.turnover) &&
                             account_orders == ORDER_SUM_W'(row.orders);
    wire observed_balanced = account_gross == SUM_W'(observed.gross) &&
                             account_turnover == SUM_W'(observed.turnover) &&
                             account_orders == ORDER_SUM_W'(observed.orders);
    wire [7:0] changed_fields = {
        native_m_epoch != epoch, observed.cap_usage != expected.cap_usage,
        observed.cap_count != expected.cap_count, observed.cap_gross != expected.cap_gross,
        observed.cap_mask != expected.cap_mask, observed.orders != expected.orders,
        observed.turnover != expected.turnover, observed.gross != expected.gross
    };
    wire scan_request = !rst && phase == ISSUE;
    wire scan_reply = !rst && phase == READBACK;
    wire [CONTROL_W-1:0] scan_control = {2'd1, at_firm,
                                        at_firm ? ACCOUNT_W'(0) : ACCOUNT_W'(scope_index),
                                        (CONTROL_W-3-ACCOUNT_W)'(0)};
    wire read_fire = scan_reply && native_m_valid;
    wire native_failed = native_bad || native_m_status != 0;
    wire [7:0] transaction_fields = all_fields | changed_fields;
    wire [2:0] verdict = native_failed ? NATIVE_ERROR :
                         transaction_fields[7] ? BAD_EPOCH :
                         !observed_balanced ? OBSERVED_TOTAL :
                         transaction_fields != 0 ? CHANGED : OK;
    wire [SEEN_W-1:0] increment_differences = differences +
                                                SEEN_W'((changed_fields != 0) || (native_m_status != 0));

    assign native_valid = scan_request || regular_valid;
    assign native_data = scan_request ? scan_control : regular_data;
    assign regular_ready = !scan_request && !scan_reply && native_ready;
    assign ctl_m_valid = !rst && !scan_reply && native_m_valid;
    assign native_m_ready = !rst && (scan_reply || ctl_m_ready);

    risk_checkpoint_gate #(.WIDTH(CONTROL_W)) regular_commands (
        .clk, .rst, .admit(admit_live),
        .s_valid(ctl_s_valid), .s_ready(ctl_s_ready), .s_data(ctl_s_data),
        .m_valid(regular_valid), .m_ready(regular_ready), .m_data(regular_data),
        .empty(regular_empty)
    );

    always_ff @(posedge clk) begin
        if (selected_row && row_shape_ok)
            staged[scope_index] <= row_view;
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            phase <= IDLE;
            greatest_id <= 0;
            identity <= 0;
            epoch <= 0;
            first_epoch <= 0;
            scope_index <= 0;
            account_gross <= 0;
            account_turnover <= 0;
            account_orders <= 0;
            sealed <= 0;
            native_bad <= 0;
            all_fields <= 0;
            compared <= 0;
            differences <= 0;
            report_native_status <= 0;
            report_epoch <= 0;
            report_actual <= 0;
            report_fields <= 0;
            done_id <= 0;
            done_status <= OK;
            done_expected_epoch <= 0;
            done_observed_epoch <= 0;
            done_fields <= 0;
            done_compared <= 0;
            done_differences <= 0;
            foreign_rows <= 0;
        end else begin
            if (row_fire && !selected_row && !(&foreign_rows))
                foreign_rows <= foreign_rows + 1'b1;
            case (phase)
                IDLE: if (begin_valid) begin
                    identity <= begin_id;
                    epoch <= begin_epoch;
                    scope_index <= 0;
                    account_gross <= 0;
                    account_turnover <= 0;
                    account_orders <= 0;
                    native_bad <= 0;
                    all_fields <= 0;
                    compared <= 0;
                    differences <= 0;
                    done_id <= begin_id;
                    done_expected_epoch <= begin_epoch;
                    done_observed_epoch <= 0;
                    done_fields <= 0;
                    done_compared <= 0;
                    done_differences <= 0;
                    if (begin_id <= greatest_id) begin
                        done_status <= STALE_ID;
                        phase <= DONE;
                    end else begin
                        greatest_id <= begin_id;
                        phase <= LOAD;
                    end
                end
                LOAD: if (selected_row) begin
                    if (!row_shape_ok || (at_firm && !expected_balanced)) begin
                        done_status <= !row_shape_ok ? BAD_ROW : EXPECTED_TOTAL;
                        phase <= DONE;
                    end else if (at_firm) begin
                        sealed <= 1;
                        scope_index <= 0;
                        account_gross <= 0;
                        account_turnover <= 0;
                        account_orders <= 0;
                        phase <= DRAIN;
                    end else begin
                        scope_index <= scope_index + 1'b1;
                        account_gross <= account_gross + SUM_W'(row.gross);
                        account_turnover <= account_turnover + SUM_W'(row.turnover);
                        account_orders <= account_orders + ORDER_SUM_W'(row.orders);
                    end
                end
                DRAIN: if (order_ingress_empty && policy_ingress_empty && regular_empty)
                    phase <= ISSUE;
                ISSUE: if (native_ready)
                    phase <= READBACK;
                READBACK: if (read_fire) begin
                    report_native_status <= native_m_status;
                    report_epoch <= native_m_epoch;
                    report_actual <= native_m_view;
                    report_fields <= changed_fields;
                    if (scope_index == 0)
                        first_epoch <= native_m_epoch;
                    native_bad <= native_failed;
                    all_fields <= transaction_fields;
                    compared <= compared + 1'b1;
                    differences <= increment_differences;
                    if (at_firm) begin
                        done_status <= verdict;
                        done_observed_epoch <= first_epoch;
                        done_fields <= transaction_fields;
                        done_compared <= compared + 1'b1;
                        done_differences <= increment_differences;
                    end else begin
                        account_gross <= account_gross + SUM_W'(observed.gross);
                        account_turnover <= account_turnover + SUM_W'(observed.turnover);
                        account_orders <= account_orders + ORDER_SUM_W'(observed.orders);
                    end
                    phase <= REPORT;
                end
                REPORT: if (report_ready) begin
                    if (at_firm)
                        phase <= DONE;
                    else begin
                        scope_index <= scope_index + 1'b1;
                        phase <= ISSUE;
                    end
                end
                DONE: if (done_ready) begin
                    sealed <= 0;
                    phase <= IDLE;
                end
                default: phase <= IDLE;
            endcase
        end
    end

`ifdef FORMAL
    logic previous_cycle;
    initial previous_cycle = 0;
    always_ff @(posedge clk) begin
        previous_cycle <= 1;
        if (previous_cycle && !rst && !$past(rst)) begin
            if ($past(report_valid && !report_ready)) begin
                assert (report_valid);
                assert ($stable({report_id, report_scope, report_native_status, report_epoch,
                                 report_expected, report_actual, report_fields}));
            end
            if ($past(done_valid && !done_ready)) begin
                assert (done_valid);
                assert ($stable({done_id, done_status, done_expected_epoch, done_observed_epoch,
                                 done_fields, done_compared, done_differences}));
            end
            if (phase == ISSUE || phase == READBACK || phase == REPORT) begin
                assert (!admit_live && !ctl_s_ready);
                assert (regular_empty);
            end
            if (phase == READBACK)
                assert (!ctl_m_valid && native_m_ready);
            if (done_valid && done_status == OK) begin
                assert (done_compared == SEEN_W'(ACCOUNTS+1));
                assert (done_fields == 0 && done_differences == 0);
                assert (done_expected_epoch == done_observed_epoch);
                assert (!admit_live);
            end
        end
    end
`endif
endmodule

`default_nettype wire
