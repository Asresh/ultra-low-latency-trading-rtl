`timescale 1ns/1ps
`default_nettype none

// One independent class retains a published frame through its final beat.
module eth_ingress_class_fifo #(
    parameter integer DEPTH = 2,
    parameter integer MAX_PAYLOAD = 1472,
    localparam integer SLOT_W = DEPTH > 1 ? $clog2(DEPTH) : 1,
    localparam integer COUNT_W = $clog2(DEPTH+1),
    localparam integer WORDS = (MAX_PAYLOAD+7)/8,
    localparam integer WORD_W = WORDS > 1 ? $clog2(WORDS) : 1,
    localparam integer ADDR_W = DEPTH*WORDS > 1 ? $clog2(DEPTH*WORDS) : 1
) (
    input wire clk,
    input wire rst,
    input wire reserve,
    input wire publish,
    input wire [383:0] s_info,
    input wire store,
    input wire [WORD_W-1:0] store_offset,
    input wire [63:0] store_data,
    output wire room,
    output wire [COUNT_W-1:0] occupancy,
    output wire m_info_valid,
    input wire m_info_ready,
    output wire [383:0] m_info,
    output wire m_payload_valid,
    input wire m_payload_ready,
    output wire [63:0] m_payload_data,
    output wire [7:0] m_payload_keep,
    output wire m_payload_first,
    output wire m_payload_last,
    output wire delivered,
    output wire [15:0] delivered_length
);
    logic [SLOT_W-1:0] head, tail;
    logic [COUNT_W-1:0] count;
    logic [383:0] metadata [0:DEPTH-1];
    logic [63:0] packet_words [0:DEPTH*WORDS-1];
    logic emitting, held, fetched_first, fetched_last;
    logic [15:0] left_to_fetch, length;
    logic [WORD_W-1:0] offset;
    logic [7:0] fetched_keep;
    logic [63:0] fetched_data;

    wire info_fire = m_info_valid && m_info_ready;
    wire body_fire = m_payload_valid && m_payload_ready;
    wire fetch = !rst && emitting && left_to_fetch != 0 && (!held || m_payload_ready);
    wire [ADDR_W-1:0] store_address = ADDR_W'(int'(tail)*WORDS+int'(store_offset));
    wire [ADDR_W-1:0] fetch_address = ADDR_W'(int'(head)*WORDS+int'(offset));
    wire [15:0] claimed_length = m_info[95:80];

    assign room = count < COUNT_W'(DEPTH);
    assign occupancy = count;
    assign m_info_valid = !rst && count != 0 && !emitting;
    assign m_info = metadata[head];
    assign m_payload_valid = !rst && emitting && held;
    for (genvar lane = 0; lane < 8; lane++) begin : visible_lane
        assign m_payload_data[8*lane+:8] = fetched_keep[lane] ? fetched_data[8*lane+:8] : 8'd0;
    end
    assign m_payload_keep = fetched_keep;
    assign m_payload_first = fetched_first;
    assign m_payload_last = fetched_last;
    assign delivered = (info_fire && claimed_length == 0) || (body_fire && fetched_last);
    assign delivered_length = emitting ? length : claimed_length;

    always_ff @(posedge clk) begin
        if (reserve)
            metadata[tail] <= s_info;
        if (store)
            packet_words[store_address] <= store_data;
        if (fetch)
            fetched_data <= packet_words[fetch_address];
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            {head,tail,count,emitting,held,fetched_first,fetched_last,fetched_keep} <= '0;
            {left_to_fetch,length,offset} <= '0;
        end else begin
            if (publish)
                tail <= tail == SLOT_W'(DEPTH-1) ? '0 : tail+1'b1;
            if (delivered)
                head <= head == SLOT_W'(DEPTH-1) ? '0 : head+1'b1;
            case ({publish,delivered})
                2'b10: count <= count+1'b1;
                2'b01: count <= count-1'b1;
                default: count <= count;
            endcase
            if (info_fire && claimed_length != 0) begin
                emitting <= 1;
                {length,left_to_fetch} <= {claimed_length,claimed_length};
                offset <= 0;
            end else if (body_fire && fetched_last) begin
                emitting <= 0;
            end
            if (fetch) begin
                held <= 1;
                fetched_first <= offset == 0;
                fetched_last <= left_to_fetch <= 8;
                fetched_keep <= left_to_fetch >= 8 ? 8'hff : (8'd1 << left_to_fetch[2:0])-1'b1;
                left_to_fetch <= left_to_fetch <= 8 ? 16'd0 : left_to_fetch-16'd8;
                offset <= offset+1'b1;
            end else if (body_fire) begin
                held <= 0;
            end
        end
    end
endmodule

`default_nettype wire
