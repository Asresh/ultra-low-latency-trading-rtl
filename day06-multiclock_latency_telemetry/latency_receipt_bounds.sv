`timescale 1ns/1ps
`default_nettype none

// Bound local probe acceptances by sampled reference time and merger receipt.
// Both taps are passive and must observe the same native time/epoch domain.
module latency_receipt_bounds #(
    parameter integer ADDRESS_W=4,
    parameter logic [63:0] MAX_EVIDENCE_AGE=64'h00000000ffffffff
) (
    input wire clk,
    input wire rst,
    input wire [63:0] now_tick,
    input wire active,
    input wire [7:0] active_epoch,
    input wire observation_valid,
    input wire [127:0] observation_data,
    input wire event_valid,
    input wire [7:0] event_epoch,
    input wire [319:0] event_data,
    input wire [63:0] deadline,

    output logic m_valid,
    input wire m_ready,
    output logic [2:0] m_status,
    output logic [1:0] m_found,
    output logic [7:0] m_epoch,
    output logic [319:0] m_event,
    output logic [63:0] m_report_tick, m_deadline,
    output logic [63:0] m_start_receipt, m_stop_receipt,
    output logic signed [64:0] m_lower, m_upper,
    output logic [63:0] seen, queued, lost
);
    localparam integer DEPTH=1 << ADDRESS_W;
    localparam logic [2:0] ON_TIME=0, LATE=1, UNRESOLVED=2, MISSING=3, BAD_TIME=4, FENCED=5;
    logic [ADDRESS_W-1:0] writer;
    logic [7:0] remembered_epoch;
    logic [DEPTH-1:0] occupied;
    logic [96:0] identities [0:DEPTH-1];
    logic [63:0] receipts [0:DEPTH-1];

    wire epoch_edge = remembered_epoch != active_epoch;
    wire capture = !rst && active && observation_valid &&
                   observation_data[127:120] == active_epoch && observation_data[119:97] == 0 &&
                   now_tick-observation_data[63:0] <= MAX_EVIDENCE_AGE;
    wire [ADDRESS_W-1:0] placement = epoch_edge ? '0 : writer;

    wire incoming = !rst && event_valid && event_data[319:317] == 3'd1;
    wire available = !m_valid || m_ready;
    wire issue = incoming && available;
    wire [63:0] start_sample = event_data[255:192], stop_sample = event_data[191:128];
    wire [63:0] start_age = now_tick-start_sample, stop_age = now_tick-stop_sample;
    wire [63:0] producer_age = now_tick-event_data[63:0];
    wire [63:0] duration = stop_sample-start_sample;
    wire [95:0] start_key = {event_data[316:293],event_data[292:285],start_sample};
    wire [95:0] stop_key = {event_data[316:293],event_data[284:277],stop_sample};
    wire coherent = event_data[276:256] == 0 && event_data[127:64] == duration &&
                    !duration[63] && start_age <= MAX_EVIDENCE_AGE &&
                    stop_age <= MAX_EVIDENCE_AGE && producer_age <= stop_age;
    wire eligible = active && !epoch_edge && event_epoch == active_epoch;

    logic have_start,have_stop;
    logic [63:0] best_start,best_stop,receipt_start,receipt_stop;
    wire [DEPTH-1:0][63:0] ages;
    wire [DEPTH-1:0] start_hit,stop_hit;
    for (genvar slot=0;slot<DEPTH;slot++) begin : candidates
        assign ages[slot] = now_tick-receipts[slot];
        assign start_hit[slot] = occupied[slot] && identities[slot] == {1'b0,start_key} &&
                                 ages[slot] <= start_age;
        assign stop_hit[slot] = occupied[slot] && identities[slot] == {1'b1,stop_key} &&
                                ages[slot] <= stop_age;
    end

    // The latest matching receipt gives the conservative endpoint bound
    // when a faster local probe reuses one sampled tick for several beats.
    always @* begin
        have_start=0;
        have_stop=0;
        {best_start,best_stop,receipt_start,receipt_stop}='0;
        for (integer slot=0;slot<DEPTH;slot++) begin
            if (start_hit[slot] && (!have_start || ages[slot]<best_start)) begin
                have_start=1;
                best_start=ages[slot];
                receipt_start=receipts[slot];
            end
            if (stop_hit[slot] && (!have_stop || ages[slot]<best_stop)) begin
                have_stop=1;
                best_stop=ages[slot];
                receipt_stop=receipts[slot];
            end
        end
    end

    wire signed [64:0] lower = $signed({1'b0,best_start})-$signed({1'b0,stop_age});
    wire signed [64:0] upper = $signed({1'b0,start_age})-$signed({1'b0,best_stop});
    wire signed [64:0] limit = $signed({1'b0,deadline});
    wire proven = eligible && coherent && have_start && have_stop;
    wire [2:0] status = !eligible ? FENCED : !coherent ? BAD_TIME : !proven ? MISSING :
                        upper<=limit ? ON_TIME : lower>limit ? LATE : UNRESOLVED;

    initial begin
        if (ADDRESS_W<1 || ADDRESS_W>8 || MAX_EVIDENCE_AGE==0 || MAX_EVIDENCE_AGE[63])
            $fatal(1,"receipt bounds require a finite, unambiguous evidence window");
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            {remembered_epoch,occupied,writer} <= '0;
        end else begin
            remembered_epoch <= active_epoch;
            if (!active || epoch_edge) begin
                occupied <= capture ? DEPTH'(1) : '0;
                writer <= capture ? ADDRESS_W'(1) : '0;
            end else if (capture) begin
                writer <= writer+1'b1;
                occupied[writer] <= 1;
            end
            if (capture) begin
                identities[placement] <= observation_data[96:0];
                receipts[placement] <= now_tick;
            end
        end
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            {m_valid,m_status,m_found,m_epoch,m_event,m_report_tick,m_deadline,
             m_start_receipt,m_stop_receipt,m_lower,m_upper,seen,queued,lost} <= '0;
        end else begin
            seen <= seen+64'(incoming);
            queued <= queued+64'(issue);
            lost <= lost+64'(incoming && !available);
            if (available)
                m_valid <= issue;
            if (issue) begin
                {m_status,m_epoch,m_event,m_report_tick,m_deadline} <=
                    {status,event_epoch,event_data,now_tick,deadline};
                m_found <= eligible && coherent ? {have_stop,have_start} : 2'b0;
                m_start_receipt <= eligible && coherent && have_start ? receipt_start : 64'b0;
                m_stop_receipt <= eligible && coherent && have_stop ? receipt_stop : 64'b0;
                m_lower <= proven ? lower : 65'sd0;
                m_upper <= proven ? upper : 65'sd0;
            end
        end
    end
`ifdef FORMAL_RECEIPT_BOUNDS
    logic initialized=0;
    always @(posedge clk) begin
        initialized <= 1;
        if (!initialized)
            assume (rst);
        if (initialized && !rst && $past(!rst)) begin
            if ($past(m_valid && !m_ready))
                assert (m_valid && $stable({m_status,m_found,m_epoch,m_event,m_report_tick,m_deadline,
                                            m_start_receipt,m_stop_receipt,m_lower,m_upper}));
            assert (seen == $past(seen)+64'($past(incoming)));
            assert (queued == $past(queued)+64'($past(issue)));
            assert (lost == $past(lost)+64'($past(incoming && !available)));
            if ($past(issue && proven)) begin
                assert (m_valid && m_found==3 && m_lower<=m_upper);
                if (m_status==ON_TIME)
                    assert (m_upper <= $signed({1'b0,m_deadline}));
                if (m_status==LATE)
                    assert (m_lower > $signed({1'b0,m_deadline}));
                if (m_status==UNRESOLVED)
                    assert (m_lower <= $signed({1'b0,m_deadline}) && m_upper > $signed({1'b0,m_deadline}));
            end
            if ($past(issue && !proven))
                assert (m_valid && m_lower==0 && m_upper==0 && m_status>=MISSING);
            if ($past(!active || epoch_edge))
                assert (occupied == ($past(capture) ? DEPTH'(1) : '0));
        end
    end
`endif
endmodule

`default_nettype wire
