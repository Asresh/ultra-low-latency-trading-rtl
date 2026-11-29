`timescale 1ns/1ps
`default_nettype none

// Own one shared native return until its acknowledgement routes back to
// the physical adapter that actually submitted it.
module vector_frame_return_mux #(
    parameter integer PATHS=2,
    parameter integer REQUEST_W=64,
    parameter integer REPLY_W=64,
    localparam integer PATH_W=$clog2(PATHS+1)
) (
    input wire clk,rst,
    input wire [PATHS-1:0] s_valid,
    output logic [PATHS-1:0] s_ready,
    input wire [PATHS*REQUEST_W-1:0] s_requests,
    output wire r_valid,
    input wire r_ready,
    output wire [PATH_W-1:0] r_path,
    output wire [REQUEST_W-1:0] r_request,
    input wire a_valid,
    output wire a_ready,
    input wire [PATH_W-1:0] a_path,
    input wire [REPLY_W-1:0] a_reply,
    output logic [PATHS-1:0] m_valid,
    input wire [PATHS-1:0] m_ready,
    output wire [REPLY_W-1:0] m_reply,
    output wire m_address_fault
);
    localparam integer IDX_W=PATHS>1 ? $clog2(PATHS) : 1;
    logic locked,waiting;
    logic [IDX_W-1:0] selected,scan;
    logic found;
    logic [IDX_W-1:0] candidate;
    integer probe;

    always_comb begin
        found=0;
        candidate=0;
        for (integer step=0;step<PATHS;step=step+1) begin
            probe=int'(scan)+step;
            if (probe>=PATHS) probe=probe-PATHS;
            if (!found && s_valid[probe]) begin
                found=1;
                candidate=IDX_W'(probe);
            end
        end
    end

    wire [IDX_W-1:0] owner=locked ? selected : candidate;
    assign r_valid=!rst && !waiting && (locked ? s_valid[selected] : found);
    assign r_path=PATH_W'(owner);
    assign r_request=s_requests[owner*REQUEST_W+:REQUEST_W];
    assign a_ready=!rst && waiting && m_ready[selected];
    assign m_reply=a_reply;
    assign m_address_fault=waiting && a_valid && a_path!=PATH_W'(selected);

    always_comb begin
        s_ready='0;
        m_valid='0;
        if (r_valid) s_ready[owner]=r_ready;
        if (!rst && waiting) m_valid[selected]=a_valid;
    end

    always_ff @(posedge clk) begin
        if (rst)
            {locked,waiting,selected,scan}<='0;
        else begin
            if (r_valid) begin
                selected<=owner;
                locked<=!r_ready;
                if (r_ready) begin
                    waiting<=1;
                    scan<=owner==IDX_W'(PATHS-1) ? '0 : owner+1'b1;
                end
            end
            if (a_valid && a_ready)
                waiting<=0;
        end
    end

`ifdef FORMAL_VECTOR_FRAME
    logic started=0;
    always_ff @(posedge clk) begin
        started<=1;
        if (!started) assume(rst);
        if (started && !rst && !$past(rst)) begin
            for (integer source=0;source<PATHS;source=source+1)
                if ($past(s_valid[source] && !s_ready[source]))
                    assume(s_valid[source] && $stable(s_requests[source*REQUEST_W+:REQUEST_W]));
            if ($past(a_valid && !a_ready))
                assume(a_valid && $stable({a_path,a_reply}));
            for (integer sink=0;sink<PATHS;sink=sink+1)
                if ($past(m_valid[sink] && !m_ready[sink]))
                    assert(m_valid[sink] && $stable({m_reply,m_address_fault}));
            if ($past(r_valid && !r_ready))
                assert(r_valid && $stable({r_path,r_request}));
            assert($onehot0(s_ready) && $onehot0(m_valid));
            assert(!waiting || !r_valid);
            if (a_ready)
                assert(waiting && m_ready[selected]);
            if (|m_valid)
                assert(a_valid && m_valid[selected] && (m_address_fault==(a_path!=PATH_W'(selected))));
            cover(locked && r_ready);
            cover((|m_valid) && a_ready && m_address_fault);
        end
    end
`endif
endmodule

`default_nettype wire
