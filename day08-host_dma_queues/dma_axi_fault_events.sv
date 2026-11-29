`timescale 1ns/1ps
`default_nettype none

// Observe the actual ID-zero AXI fabric without inserting backpressure.
module dma_axi_fault_events #(
    parameter integer BANKS=3,
    localparam integer BANK_W=BANKS>1 ? $clog2(BANKS) : 1,
    localparam integer EVENT_W=282+BANK_W
) (
    input wire clk,reset,
    input wire [BANKS-1:0] read_issue,write_issue,
    input wire [63:0] araddr,awaddr,
    input wire [7:0] arlen,awlen,
    input wire rvalid,rready,rlast,
    input wire [1:0] rresp,
    input wire wvalid,wready,wlast,
    input wire bvalid,bready,
    input wire [1:0] bresp,
    input wire axi_read_quarantined,axi_write_quarantined,
    input wire [BANKS-1:0][31:0] inspect_sq_head,inspect_sq_tail,inspect_cq_head,inspect_cq_tail,
    output wire [1:0] event_valid,event_fabric,
    output wire [1:0][BANK_W-1:0] event_bank,
    output wire [1:0][EVENT_W-1:0] event_payload
);
    localparam logic [2:0] READ_RESPONSE=0,READ_LAST=1,READ_UNOWNED=2,
                           WRITE_RESPONSE=3,WRITE_PREMATURE=4;
    logic [63:0] tick;
    logic read_pending,write_pending,write_done,read_error_seen;
    logic [BANK_W-1:0] read_bank,write_bank;
    logic [63:0] read_address,write_address;
    logic [8:0] read_beats,write_beats,read_index,write_count;
    wire accept_r=rvalid && rready;
    wire accept_w=wvalid && wready;
    wire accept_b=bvalid && bready;
    wire expect_last=read_index+9'd1==read_beats;
    wire bad_last=accept_r && read_pending && rlast!=expect_last;
    wire unowned_r=rvalid && !read_pending;
    wire early_b=bvalid && !write_done;
    wire bad_r=accept_r && read_pending && rresp!=0 && !read_error_seen;
    wire bad_b=accept_b && write_done && bresp!=0;

    function automatic logic [BANK_W-1:0] issued_bank(input logic [BANKS-1:0] selected);
        logic [BANK_W-1:0] result;
        begin
            result='0;
            for(integer bank=0;bank<BANKS;bank=bank+1)
                if(selected[bank])
                    result=BANK_W'(bank);
            issued_bank=result;
        end
    endfunction

    function automatic logic [EVENT_W-1:0] event_word(
        input logic [2:0] kind,input logic context_valid,input logic [BANK_W-1:0] bank_id,
        input logic [63:0] address,input logic [8:0] progress,declared,
        input logic expected_last,observed_last,input logic [1:0] response,
        input logic [127:0] cursors,input logic [63:0] observed_tick
    );
        event_word={kind,context_valid,context_valid ? bank_id : BANK_W'(0),
                    context_valid ? address : 64'd0,context_valid ? progress : 9'd0,
                    context_valid ? declared : 9'd0,expected_last,observed_last,response,
                    context_valid ? cursors : 128'd0,observed_tick};
    endfunction

    assign event_valid={!reset && !axi_write_quarantined && (early_b || bad_b),
                        !reset && !axi_read_quarantined && (unowned_r || bad_last || bad_r)};
    assign event_fabric={early_b,unowned_r};
    assign event_bank={write_bank,read_bank};
    assign event_payload[0]=event_word(unowned_r ? READ_UNOWNED : bad_last ? READ_LAST : READ_RESPONSE,
        read_pending,read_bank,read_address,read_index,read_beats,read_pending && expect_last,rlast,rresp,
        {inspect_sq_head[read_bank],inspect_sq_tail[read_bank],inspect_cq_head[read_bank],inspect_cq_tail[read_bank]},tick);
    // A premature B is routed to the fabric journal even when an AW
    // transaction supplies useful surrounding context.
    assign event_payload[1]=event_word(early_b ? WRITE_PREMATURE : WRITE_RESPONSE,
        write_pending,write_bank,write_address,write_count,write_beats,1'b0,1'b0,bresp,
        {inspect_sq_head[write_bank],inspect_sq_tail[write_bank],inspect_cq_head[write_bank],inspect_cq_tail[write_bank]},tick);

    always_ff @(posedge clk) begin
        if(reset) begin
            tick<='0;
            {read_pending,read_bank,read_address,read_beats,read_index,read_error_seen}<='0;
            {write_pending,write_bank,write_address,write_beats,write_count,write_done}<='0;
        end else begin
            tick<=tick+1'b1;
            if(|read_issue) begin
                {read_pending,read_bank,read_address,read_beats,read_index,read_error_seen}<=
                    {1'b1,issued_bank(read_issue),araddr,({1'b0,arlen}+9'd1),9'd0,1'b0};
            end else if(accept_r && read_pending) begin
                if(rresp!=0)
                    read_error_seen<=1;
                if(rlast && expect_last)
                    read_pending<=0;
                else
                    read_index<=read_index+1'b1;
            end
            if(|write_issue) begin
                {write_pending,write_bank,write_address,write_beats,write_count,write_done}<=
                    {1'b1,issued_bank(write_issue),awaddr,({1'b0,awlen}+9'd1),9'd0,1'b0};
            end else if(accept_w && write_pending) begin
                write_count<=write_count+1'b1;
                if(wlast)
                    write_done<=1;
            end
            if(accept_b && write_done)
                {write_pending,write_done}<='0;
        end
    end
endmodule

`default_nettype wire
