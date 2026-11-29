`timescale 1ns/1ps
`default_nettype none

// One ID-zero read burst and one ID-zero write burst may be active together.
module dma_axi_bank_mux #(
    parameter integer BANKS = 2,
    localparam integer BANK_W = BANKS > 1 ? $clog2(BANKS) : 1
) (
    input  wire clk,
    input  wire reset,
    input  wire [BANKS-1:0] bank_arvalid,
    output wire [BANKS-1:0] bank_arready,
    input  wire [BANKS-1:0][63:0] bank_araddr,
    input  wire [BANKS-1:0][7:0] bank_arlen,
    output wire [BANKS-1:0] bank_rvalid,
    input  wire [BANKS-1:0] bank_rready,
    input  wire [BANKS-1:0] bank_awvalid,
    output wire [BANKS-1:0] bank_awready,
    input  wire [BANKS-1:0][63:0] bank_awaddr,
    input  wire [BANKS-1:0][7:0] bank_awlen,
    input  wire [BANKS-1:0] bank_wvalid,
    output wire [BANKS-1:0] bank_wready,
    input  wire [BANKS-1:0][63:0] bank_wdata,
    input  wire [BANKS-1:0][7:0] bank_wstrb,
    input  wire [BANKS-1:0] bank_wlast,
    output wire [BANKS-1:0] bank_bvalid,
    input  wire [BANKS-1:0] bank_bready,
    output wire arvalid,
    input  wire arready,
    output wire [63:0] araddr,
    output wire [7:0] arlen,
    input  wire rvalid,
    output wire rready,
    input  wire rlast,
    output wire awvalid,
    input  wire awready,
    output wire [63:0] awaddr,
    output wire [7:0] awlen,
    output wire wvalid,
    input  wire wready,
    output wire [63:0] wdata,
    output wire [7:0] wstrb,
    output wire wlast,
    input  wire bvalid,
    output wire bready,
    output logic read_quarantined,
    output logic write_quarantined
);
    wire read_owned, write_owned;
    wire [BANK_W-1:0] read_bank, write_bank;
    logic read_issued, write_issued, write_data_done;
    logic [7:0] read_after;
    wire read_accept = rvalid && rready;
    wire read_shape_error = rlast != (read_after == 0);
    wire unowned_read = rvalid && !read_issued;
    wire unowned_response = bvalid && !write_data_done;
    wire read_complete = read_accept && !read_shape_error && rlast;
    wire write_complete = bvalid && bready;

    dma_fabric_arbiter #(.BANKS(BANKS)) reads (
        .clk,.reset,.request(bank_arvalid & {BANKS{!read_quarantined}}),
        .finish(read_complete),.valid(read_owned),.bank(read_bank)
    );
    dma_fabric_arbiter #(.BANKS(BANKS)) writes (
        .clk,.reset,.request(bank_awvalid & {BANKS{!write_quarantined}}),.finish(write_complete),
        .valid(write_owned),.bank(write_bank)
    );

    assign arvalid = read_owned && !read_issued && !read_quarantined && bank_arvalid[read_bank];
    assign araddr = bank_araddr[read_bank];
    assign arlen = bank_arlen[read_bank];
    assign rready = read_owned && read_issued && !read_quarantined && bank_rready[read_bank];
    assign awvalid = write_owned && !write_issued && !write_quarantined && bank_awvalid[write_bank];
    assign awaddr = bank_awaddr[write_bank];
    assign awlen = bank_awlen[write_bank];
    assign wvalid = write_owned && write_issued && !write_data_done && !write_quarantined && bank_wvalid[write_bank];
    assign wdata = bank_wdata[write_bank];
    assign wstrb = bank_wstrb[write_bank];
    assign wlast = wvalid && bank_wlast[write_bank];
    assign bready = write_owned && write_data_done && !write_quarantined && bank_bready[write_bank];

    for (genvar i = 0; i < BANKS; i++) begin : lane
        wire selected_read = read_owned && read_bank == BANK_W'(i) && !read_quarantined;
        wire selected_write = write_owned && write_bank == BANK_W'(i) && !write_quarantined;
        assign bank_arready[i] = selected_read && !read_issued && arready;
        assign bank_rvalid[i] = selected_read && read_issued && rvalid;
        assign bank_awready[i] = selected_write && !write_issued && awready;
        assign bank_wready[i] = selected_write && write_issued && !write_data_done && wready;
        assign bank_bvalid[i] = selected_write && write_data_done && bvalid;
    end

    always_ff @(posedge clk) begin
        if (reset) begin
            {read_issued,read_after,read_quarantined} <= '0;
            {write_issued,write_data_done,write_quarantined} <= '0;
        end else begin
            if (unowned_read)
                read_quarantined <= 1;
            if (unowned_response)
                write_quarantined <= 1;
            if (arvalid && arready) begin
                read_issued <= 1;
                read_after <= arlen;
            end else if (read_accept) begin
                if (read_shape_error)
                    read_quarantined <= 1;
                else if (read_complete)
                    read_issued <= 0;
                else
                    read_after <= read_after - 1'b1;
            end
            if (awvalid && awready)
                write_issued <= 1;
            if (wvalid && wready && wlast)
                write_data_done <= 1;
            if (write_complete)
                {write_issued,write_data_done} <= '0;
        end
    end

`ifdef FORMAL_BANKED_DMA
    logic formal_started = 0;
    always @(posedge clk) begin
        formal_started <= 1;
        if (!formal_started)
            assume(reset);
        if (reset)
            assert(!arvalid && !rready && !awvalid && !wvalid && !bready);
        if (formal_started && !reset && $past(!reset)) begin
            assert($onehot0(bank_arready) && $onehot0(bank_rvalid));
            assert($onehot0(bank_awready) && $onehot0(bank_wready) && $onehot0(bank_bvalid));
            if (rvalid && rready)
                assert($onehot(bank_rvalid & bank_rready));
            if (bvalid && bready)
                assert($onehot(bank_bvalid & bank_bready));
            if (wvalid && wready)
                assert($onehot(bank_wvalid & bank_wready));
            if (read_quarantined)
                assert(!arvalid && !rready && bank_rvalid == 0);
            if (write_quarantined)
                assert(!awvalid && !wvalid && !bready && bank_bvalid == 0);
            if ($past(read_quarantined || unowned_read || (read_accept && read_shape_error)))
                assert(read_quarantined);
            if ($past(write_quarantined || unowned_response))
                assert(write_quarantined);
            if ($past(arvalid && !arready) && !read_quarantined)
                assert(arvalid && {araddr,arlen} == $past({araddr,arlen}));
            if ($past(awvalid && !awready) && !write_quarantined)
                assert(awvalid && {awaddr,awlen} == $past({awaddr,awlen}));
            if ($past(wvalid && !wready) && !write_quarantined)
                assert(wvalid && {wdata,wstrb,wlast} == $past({wdata,wstrb,wlast}));
        end
    end

    for (genvar j = 0; j < BANKS; j++) begin : held_source
        always @(posedge clk) begin
            if (formal_started && !reset && $past(!reset)) begin
                if ($past(bank_arvalid[j] && !bank_arready[j]))
                    assume(bank_arvalid[j] && {bank_araddr[j],bank_arlen[j]} ==
                           $past({bank_araddr[j],bank_arlen[j]}));
                if ($past(bank_awvalid[j] && !bank_awready[j]))
                    assume(bank_awvalid[j] && {bank_awaddr[j],bank_awlen[j]} ==
                           $past({bank_awaddr[j],bank_awlen[j]}));
                if ($past(bank_wvalid[j] && !bank_wready[j]))
                    assume(bank_wvalid[j] && {bank_wdata[j],bank_wstrb[j],bank_wlast[j]} ==
                           $past({bank_wdata[j],bank_wstrb[j],bank_wlast[j]}));
            end
        end
    end
`endif
endmodule

`default_nettype wire
