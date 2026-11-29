`timescale 1ns/1ps
`default_nettype none
`include "dma_protocol.svh"

// Follow only validated metadata pointers. The indexable payload plan is
// published atomically after all nodes and the aggregate byte count qualify.
module dma_linked_segment_plan #(
    parameter integer MAX_SEGMENTS = 8,
    localparam integer INDEX_W = MAX_SEGMENTS > 1 ? $clog2(MAX_SEGMENTS) : 1
) (
    input wire clk,
    input wire reset,
    input wire start,
    input wire [63:0] first_node,
    input wire [63:0] aperture_low, aperture_high,
    input wire [31:0] total_length,
    input wire [7:0] node_count,
    input wire [23:0] generation,

    output wire rd_cmd_valid,
    input wire rd_cmd_ready,
    output wire [63:0] rd_cmd_addr,
    input wire rd_valid,
    output wire rd_ready,
    input wire [63:0] rd_data,
    input wire rd_done,
    input wire rd_fault,
    input wire rd_protocol,

    output wire done,
    output logic [7:0] status,
    output logic protocol_error,
    output logic plan_valid,
    input wire [INDEX_W-1:0] lookup_index,
    output wire [63:0] lookup_address,
    output wire [31:0] lookup_length
);
    typedef enum logic [2:0] {IDLE, CHECK_ADDRESS, REQUEST, RECEIVE, CHECK_NODE, RESULT} state_t;
    state_t state;

    logic [63:0] low_bound, high_bound, node, next_node, payload;
    logic [31:0] expected_length, accepted_length, payload_length, ordinal, reserved, node_generation;
    logic [23:0] expected_generation;
    logic [7:0] count;
    logic [INDEX_W-1:0] index;
    logic [2:0] words_received;

    logic [63:0] headers [0:MAX_SEGMENTS-1];
    logic [63:0] addresses [0:MAX_SEGMENTS-1];
    logic [31:0] lengths [0:MAX_SEGMENTS-1];

    function automatic logic [64:0] end_of_payload(input logic [63:0] base,input logic [31:0] size);
        end_of_payload = 65'(base)+((65'(size)+7) & ~65'd7);
    endfunction

    function automatic logic overlaps(input logic [64:0] lo_a,hi_a,lo_b,hi_b);
        overlaps = lo_a < hi_b && lo_b < hi_a;
    endfunction

    wire [64:0] node_end = 65'(node)+65'd32;
    wire [64:0] payload_end = end_of_payload(payload,payload_length);
    wire [32:0] bytes_after = 33'(accepted_length)+33'(payload_length);
    wire more = 8'(index)+8'd1 < count;
    logic node_conflict, payload_conflict;
    always @* begin
        node_conflict = 0;
        payload_conflict = overlaps(65'(node),node_end,65'(payload),payload_end);
        for (integer prior = 0; prior < MAX_SEGMENTS; prior++) begin
            if (INDEX_W'(prior) < index) begin
                node_conflict = node_conflict ||
                    overlaps(65'(node),node_end,65'(headers[prior]),65'(headers[prior])+65'd32) ||
                    overlaps(65'(node),node_end,65'(addresses[prior]),
                             end_of_payload(addresses[prior],lengths[prior]));
                payload_conflict = payload_conflict ||
                    overlaps(65'(payload),payload_end,65'(headers[prior]),65'(headers[prior])+65'd32) ||
                    overlaps(65'(payload),payload_end,65'(addresses[prior]),
                             end_of_payload(addresses[prior],lengths[prior]));
            end
        end
    end

    wire metadata_address_ok = node != 0 && node[2:0] == 0 && node >= low_bound &&
                               node_end <= 65'(high_bound) && !node_conflict;
    wire header_ok = ordinal == 32'(index) && reserved == 0 && node_generation[31:24] == 0 &&
                     ((next_node != 0) == more);
    wire payload_ok = payload_length != 0 && (!more || payload_length[2:0] == 0) &&
                      payload[2:0] == 0 && payload >= low_bound && payload_end <= 65'(high_bound) &&
                      !payload_conflict && bytes_after <= 33'(expected_length) &&
                      (more || bytes_after == 33'(expected_length));

    assign rd_cmd_valid = !reset && state == REQUEST;
    assign rd_cmd_addr = node;
    assign rd_ready = !reset && state == RECEIVE;
    assign done = !reset && state == RESULT;
    assign lookup_address = plan_valid && lookup_index <= index ? addresses[lookup_index] : 64'b0;
    assign lookup_length = plan_valid && lookup_index <= index ? lengths[lookup_index] : 32'b0;

    initial begin
        if (MAX_SEGMENTS < 1 || MAX_SEGMENTS > 255)
            $fatal(1,"linked plan index must fit its descriptor node count");
    end

    task automatic finish(input logic [7:0] code,input logic fatal_transport);
        status <= code;
        protocol_error <= fatal_transport;
        plan_valid <= (code == `DMA_OK) && !fatal_transport;
        state <= RESULT;
    endtask

    always_ff @(posedge clk) begin
        if (reset) begin
            state <= IDLE;
            {low_bound,high_bound,node,next_node,payload,expected_length,accepted_length,payload_length,
             ordinal,reserved,node_generation,expected_generation,count,index,words_received,
             status,protocol_error,plan_valid} <= '0;
        end else begin
            case (state)
                IDLE: if (start) begin
                    {low_bound,high_bound,node,expected_length,expected_generation,count} <=
                        {aperture_low,aperture_high,first_node,total_length,generation,node_count};
                    {accepted_length,index,protocol_error,plan_valid} <= '0;
                    if (node_count == 0 || 32'(node_count) > MAX_SEGMENTS ||
                        total_length == 0 || generation == 0)
                        finish(`DMA_BAD_DESC,0);
                    else
                        state <= CHECK_ADDRESS;
                end
                CHECK_ADDRESS: begin
                    if (metadata_address_ok)
                        state <= REQUEST;
                    else
                        finish(`DMA_CHAIN,0);
                end
                REQUEST: if (rd_cmd_ready) begin
                    words_received <= 0;
                    state <= RECEIVE;
                end
                RECEIVE: begin
                    if (rd_valid) begin
                        case (words_received)
                            0: next_node <= rd_data;
                            1: payload <= rd_data;
                            2: {node_generation,payload_length} <= rd_data;
                            3: {reserved,ordinal} <= rd_data;
                            default: ;
                        endcase
                        if (words_received < 5)
                            words_received <= words_received+1'b1;
                    end
                    if (rd_done) begin
                        if (rd_protocol)
                            finish(`DMA_READ,1);
                        else if (rd_fault)
                            finish(`DMA_READ,0);
                        else if (words_received+3'(rd_valid) != 4)
                            finish(`DMA_READ,1);
                        else
                            state <= CHECK_NODE;
                    end
                end
                CHECK_NODE: begin
                    if (!header_ok)
                        finish(`DMA_CHAIN,0);
                    else if (node_generation[23:0] != expected_generation)
                        finish(`DMA_CHAIN_STALE,0);
                    else if (!payload_ok)
                        finish(`DMA_SEGMENT,0);
                    else begin
                        headers[index] <= node;
                        addresses[index] <= payload;
                        lengths[index] <= payload_length;
                        if (more) begin
                            node <= next_node;
                            accepted_length <= bytes_after[31:0];
                            index <= index+1'b1;
                            state <= CHECK_ADDRESS;
                        end else begin
                            finish(`DMA_OK,0);
                        end
                    end
                end
                RESULT: state <= IDLE;
                default: state <= IDLE;
            endcase
        end
    end
`ifdef FORMAL_LINKED_DMA
    logic initialized = 0;
    logic [MAX_SEGMENTS-1:0] verified_entry;
    wire accepted_node = state == CHECK_NODE && header_ok &&
                         node_generation[23:0] == expected_generation && payload_ok;
    always @(posedge clk) begin
        initialized <= 1;
        if (reset || (state == IDLE && start))
            verified_entry <= 0;
        else if (accepted_node)
            verified_entry[index] <= 1;
        if (!initialized)
            assume (reset);
        // Exercise address conflicts and endpoint addition on a bounded
        // aperture with unrestricted ordering, reset and bus handshakes.
        if (!reset && state == IDLE && start) begin
            assume ({first_node[63:12],aperture_low[63:12],aperture_high[63:12],
                     total_length[31:12]} == 0);
        end
        if (!reset && state == RECEIVE && rd_valid) begin
            if (words_received < 2)
                assume (rd_data[63:12] == 0);
            else if (words_received == 2)
                assume (rd_data[31:12] == 0);
        end
        if (initialized && !reset && $past(!reset)) begin
            assert (!rd_cmd_valid || metadata_address_ok);
            assert (!(rd_cmd_valid && rd_ready));
            if (rd_cmd_valid || rd_ready || state == CHECK_NODE)
                assert (index < count && 32'(count) <= MAX_SEGMENTS);
            if (plan_valid && lookup_index <= index)
                assert (verified_entry[lookup_index] && lookup_length != 0 &&
                        lookup_address[2:0] == 0);
            if ($past(rd_cmd_valid && !rd_cmd_ready))
                assert (rd_cmd_valid && $stable(rd_cmd_addr));
            if (done && plan_valid)
                assert (status == `DMA_OK && !protocol_error && !more);
            if (done && (status != `DMA_OK || protocol_error))
                assert (!plan_valid);
            if ($past(accepted_node)) begin
                assert ({addresses[$past(index)],lengths[$past(index)]} ==
                        $past({payload,payload_length}));
                if ($past(more))
                    assert (!plan_valid && state == CHECK_ADDRESS);
                else
                    assert (done && plan_valid);
            end
            if ($past(state == CHECK_NODE && header_ok && node_generation[23:0] != expected_generation))
                assert (done && !plan_valid && status == `DMA_CHAIN_STALE);
        end
    end
`endif
endmodule

`default_nettype wire
