`timescale 1ns/1ps
`default_nettype none
`include "frontend_codes.svh"
`include "ipv6_rx_codes.svh"

module eth_ipv6_rx_bank #(
    parameter integer MAX_FRAME = 1536,
    parameter integer MAX_EXT_BYTES = 128
) (
    input wire clk,
    input wire rst,
    input wire [63:0] timestamp,
    input wire mac_valid,
    output wire mac_ready,
    input wire [74:0] mac_beat,
    output wire info_valid,
    input wire info_ready,
    output wire [639:0] info_data,
    output wire payload_valid,
    input wire payload_ready,
    output wire [63:0] payload_data,
    output wire [7:0] payload_keep,
    output wire payload_first,
    output wire payload_last
);
    `include "frontend_words.svh"
    localparam integer ADDRESS_BITS = $clog2((MAX_FRAME+7)/8);
    localparam logic [16:0] FRAME_LIMIT = 17'(MAX_FRAME);
    localparam logic [7:0] HOP_BY_HOP = 0, UDP = 17, FRAGMENT = 44,
                           NO_NEXT = 59, DESTINATION_OPTIONS = 60;
    typedef enum logic [4:0] {
        CAPTURE, FRAME_SHAPE, L2_REQUEST, L2_VALUE, IP_REQUEST, IP_VALUE,
        ADDRESS_REQUEST, ADDRESS_VALUE, NEXT_HEADER, EXT_REQUEST, EXT_VALUE,
        OPTION_REQUEST, OPTION_VALUE, UDP_REQUEST, UDP_VALUE, SUM_REQUEST,
        SUM_VALUE, REPORT, PAYLOAD_REQUEST, PAYLOAD_VALUE
    } state_t;

    state_t state;
    logic in_frame, invalid_stream, invalid_mac, oversize;
    logic [15:0] captured, wire_length;
    logic [63:0] arrival_tick;
    logic [47:0] mac_destination, mac_source;
    logic [15:0] cursor, next_start, upper_left;
    logic [15:0] option_end, extension_bytes;
    logic [7:0] extension_next;
    logic seen_destination_options;
    logic [15:0] outer_tci, inner_tci;
    logic [1:0] vlan_depth, address_chunk;
    logic [15:0] ip_payload_length, udp_source, udp_destination, udp_checksum, payload_length;
    logic [7:0] initial_header, next_header, hop_limit, reason;
    logic [31:0] ip_control;
    logic [127:0] ipv6_source, ipv6_destination;
    logic [15:0] payload_start, remaining;
    logic [31:0] checksum;
    logic read_enable;
    logic [15:0] read_position;
    logic [2:0] read_shift;
    wire [127:0] ram_pair;

    wire [63:0] mac_data = mac_beat[63:0];
    wire [7:0] mac_keep = mac_beat[71:64];
    wire mac_last = mac_beat[72], mac_first = mac_beat[73], mac_bad = mac_beat[74];
    wire [3:0] accepted_bytes = prefix_bytes(mac_keep);
    wire [16:0] capture_end = {1'b0,captured}+17'(mac_last ? accepted_bytes : 4'd8);
    wire capture_fire = mac_valid && mac_ready;
    wire write_enable = capture_fire && !oversize && capture_end <= FRAME_LIMIT;
    wire frame_fault = mac_first == in_frame ||
                       (mac_last ? accepted_bytes == 0 : mac_keep != 8'hff);
    wire [63:0] net_mac = wire_big(mac_data);
    wire [63:0] lane_word = 64'(ram_pair >> {read_shift,3'b0});
    wire [63:0] net_word = wire_big(lane_word);
    wire [15:0] ethertype = net_word[63:48];
    wire [16:0] expected_end = 17'(cursor)+17'd40+17'(net_word[31:16]);
    wire [16:0] permitted_end = expected_end < 17'd60 ? 17'd60 : expected_end;
    wire [15:0] ext_length = (16'(net_word[55:48])+1'b1) << 3;
    wire [16:0] ext_end = 17'(cursor)+17'(ext_length);
    wire [16:0] ext_total = 17'(extension_bytes)+17'(ext_length);
    wire [7:0] option_type = net_word[63:56];
    wire [16:0] option_next = 17'(cursor)+(option_type == 0 ? 17'd1 :
                                        17'(net_word[55:48])+17'd2);
    wire [3:0] sum_bytes = remaining >= 16'd8 ? 4'd8 : remaining[3:0];

    initial begin
        if (MAX_FRAME < 64 || MAX_FRAME > 65535 || MAX_EXT_BYTES < 0 || MAX_EXT_BYTES > 65535)
            $fatal(1,"unsupported IPv6 RX geometry");
    end

    frontend_pair_ram #(.ADDRESS_BITS(ADDRESS_BITS)) packet_store (
        .clk, .write_enable, .write_address(ADDRESS_BITS'(captured >> 3)), .write_data(mac_data),
        .read_enable, .read_address(ADDRESS_BITS'(read_position >> 3)), .read_pair(ram_pair)
    );

    always_ff @(posedge clk)
        if (read_enable)
            read_shift <= read_position[2:0];

    // Refill the pair RAM in the same cycle a consumed eight-byte word advances.
    always @* begin
        read_enable = 1;
        read_position = cursor;
        case (state)
            L2_REQUEST, IP_REQUEST, ADDRESS_REQUEST, EXT_REQUEST, OPTION_REQUEST,
            UDP_REQUEST, SUM_REQUEST, PAYLOAD_REQUEST: ;
            ADDRESS_VALUE: begin
                read_enable = address_chunk != 3;
                read_position = cursor+16'd8;
            end
            SUM_VALUE: begin
                read_enable = remaining > 8;
                read_position = cursor+16'd8;
            end
            PAYLOAD_VALUE: begin
                read_enable = payload_ready && remaining > 8;
                read_position = cursor+16'd8;
            end
            default: read_enable = 0;
        endcase
    end

    assign mac_ready = !rst && state == CAPTURE;
    assign info_valid = !rst && state == REPORT;
    assign info_data = {reason,initial_header,next_header,hop_limit,ip_control,arrival_tick,
        mac_destination,mac_source,ipv6_source,ipv6_destination,udp_source,udp_destination,
        payload_length,wire_length,outer_tci,inner_tci,ip_payload_length,extension_bytes,
        udp_checksum,14'b0,vlan_depth};
    assign payload_valid = !rst && state == PAYLOAD_VALUE;
    assign payload_first = state == PAYLOAD_VALUE && cursor == payload_start;
    assign payload_last = state == PAYLOAD_VALUE && remaining <= 8;
    for (genvar lane=0; lane<8; lane++) begin : application_bytes
        assign payload_keep[lane] = payload_valid && remaining > 16'(lane);
        assign payload_data[8*lane +: 8] = payload_keep[lane] ? lane_word[8*lane +: 8] : 8'b0;
    end

    task automatic reject(input logic [7:0] status);
        reason <= status;
        state <= REPORT;
    endtask

    task automatic clear_metadata;
        {mac_destination,mac_source,outer_tci,inner_tci,vlan_depth} <= '0;
        {initial_header,next_header,hop_limit,ip_control,ip_payload_length} <= '0;
        {extension_bytes,seen_destination_options,ipv6_source,ipv6_destination} <= '0;
        {udp_source,udp_destination,udp_checksum,payload_length} <= '0;
        reason <= `FE_OK;
    endtask

    task automatic release_bank;
        state <= CAPTURE;
        {in_frame,invalid_stream,invalid_mac,oversize,captured} <= '0;
    endtask

    always_ff @(posedge clk) begin
        if (rst) begin
            release_bank();
            clear_metadata();
            {arrival_tick,wire_length,cursor,next_start,upper_left,option_end,extension_next,
             address_chunk,payload_start,remaining,checksum} <= '0;
        end else begin
            case (state)
                CAPTURE: if (capture_fire) begin
                    invalid_stream <= invalid_stream || frame_fault;
                    invalid_mac <= invalid_mac || mac_bad;
                    oversize <= oversize || capture_end > FRAME_LIMIT;
                    in_frame <= !mac_last;
                    if (write_enable)
                        captured <= capture_end[15:0];
                    if (!in_frame) begin
                        clear_metadata();
                        arrival_tick <= timestamp;
                        mac_destination <= net_mac[63:16];
                        mac_source[47:32] <= net_mac[15:0];
                    end else if (captured == 8) begin
                        mac_source[31:0] <= net_mac[63:32];
                    end
                    if (mac_last) begin
                        wire_length <= oversize || capture_end > FRAME_LIMIT ?
                                       FRAME_LIMIT[15:0] : capture_end[15:0];
                        state <= FRAME_SHAPE;
                    end
                end
                FRAME_SHAPE: begin
                    if (invalid_stream)
                        reject(`FE_BAD_AXIS);
                    else if (invalid_mac)
                        reject(`FE_MAC_BAD);
                    else if (oversize)
                        reject(`FE_FRAME_LIMIT);
                    else if (wire_length < 14)
                        reject(`FE_L2_SHORT);
                    else begin
                        cursor <= 16'd12;
                        state <= L2_REQUEST;
                    end
                end
                L2_REQUEST: state <= L2_VALUE;
                L2_VALUE: begin
                    if (ethertype == 16'h8100 || ethertype == 16'h88a8) begin
                        if (vlan_depth == 2)
                            reject(`FE_VLAN_LIMIT);
                        else if (wire_length < cursor+16'd6)
                            reject(`FE_L2_SHORT);
                        else begin
                            if (vlan_depth == 0)
                                outer_tci <= net_word[47:32];
                            else
                                inner_tci <= net_word[47:32];
                            vlan_depth <= vlan_depth+1'b1;
                            cursor <= cursor+16'd4;
                            state <= L2_REQUEST;
                        end
                    end else if (ethertype != 16'h86dd)
                        reject(`FE_L2_TYPE);
                    else if (wire_length < cursor+16'd42)
                        reject(`FE_IP_LENGTH);
                    else begin
                        cursor <= cursor+16'd2;
                        state <= IP_REQUEST;
                    end
                end
                IP_REQUEST: state <= IP_VALUE;
                IP_VALUE: begin
                    ip_control <= net_word[63:32];
                    ip_payload_length <= net_word[31:16];
                    upper_left <= net_word[31:16];
                    initial_header <= net_word[15:8];
                    next_header <= net_word[15:8];
                    hop_limit <= net_word[7:0];
                    if (net_word[63:60] != 6)
                        reject(`FE_IP_SHAPE);
                    else if (expected_end > 17'(wire_length) || 17'(wire_length) > permitted_end)
                        reject(`FE_IP_LENGTH);
                    else begin
                        cursor <= cursor+16'd8;
                        next_start <= cursor+16'd40;
                        address_chunk <= 0;
                        checksum <= 0;
                        state <= ADDRESS_REQUEST;
                    end
                end
                ADDRESS_REQUEST: state <= ADDRESS_VALUE;
                ADDRESS_VALUE: begin
                    case (address_chunk)
                        0: ipv6_source[127:64] <= net_word;
                        1: ipv6_source[63:0] <= net_word;
                        2: ipv6_destination[127:64] <= net_word;
                        default: ipv6_destination[63:0] <= net_word;
                    endcase
                    checksum <= sum_word(checksum,lane_word,4'd8);
                    cursor <= cursor+16'd8;
                    if (address_chunk == 3)
                        state <= NEXT_HEADER;
                    else
                        address_chunk <= address_chunk+1'b1;
                end
                NEXT_HEADER: begin
                    cursor <= next_start;
                    case (next_header)
                        UDP: if (upper_left < 8)
                            reject(`FE_UDP_LENGTH);
                        else
                            state <= UDP_REQUEST;
                        FRAGMENT: reject(`FE_IP_FRAGMENT);
                        NO_NEXT: reject(`V6_NO_NEXT);
                        HOP_BY_HOP,DESTINATION_OPTIONS: begin
                            if (next_header == HOP_BY_HOP && ip_payload_length == 0)
                                reject(`V6_JUMBO);
                            else if ((next_header == HOP_BY_HOP && extension_bytes != 0) ||
                                     (next_header == DESTINATION_OPTIONS && seen_destination_options))
                                reject(`V6_EXT_ORDER);
                            else if (upper_left < 8)
                                reject(`V6_EXT_LENGTH);
                            else
                                state <= EXT_REQUEST;
                        end
                        default: reject(`FE_IP_PROTOCOL);
                    endcase
                end
                EXT_REQUEST: state <= EXT_VALUE;
                EXT_VALUE: begin
                    if (ext_length > upper_left || ext_end > 17'(wire_length))
                        reject(`V6_EXT_LENGTH);
                    else if (ext_total > 17'(MAX_EXT_BYTES))
                        reject(`V6_EXT_LIMIT);
                    else begin
                        extension_next <= net_word[63:56];
                        next_start <= ext_end[15:0];
                        option_end <= ext_end[15:0];
                        upper_left <= upper_left-ext_length;
                        extension_bytes <= ext_total[15:0];
                        seen_destination_options <= seen_destination_options ||
                                                    next_header == DESTINATION_OPTIONS;
                        cursor <= cursor+16'd2;
                        state <= OPTION_REQUEST;
                    end
                end
                OPTION_REQUEST: state <= OPTION_VALUE;
                OPTION_VALUE: begin
                    if ((option_type != 0 && cursor+16'd1 == option_end) ||
                        option_next > 17'(option_end))
                        reject(`V6_EXT_LENGTH);
                    else if (option_type[7:6] != 0)
                        reject(`V6_OPTION_ACTION);
                    else begin
                        cursor <= option_next[15:0];
                        if (option_next == 17'(option_end)) begin
                            next_header <= extension_next;
                            state <= NEXT_HEADER;
                        end else begin
                            state <= OPTION_REQUEST;
                        end
                    end
                end
                UDP_REQUEST: state <= UDP_VALUE;
                UDP_VALUE: begin
                    udp_source <= net_word[63:48];
                    udp_destination <= net_word[47:32];
                    udp_checksum <= net_word[15:0];
                    if (net_word[31:16] != upper_left)
                        reject(`FE_UDP_LENGTH);
                    else if (net_word[15:0] == 0)
                        reject(`FE_UDP_ZERO);
                    else begin
                        payload_length <= upper_left-16'd8;
                        payload_start <= cursor+16'd8;
                        remaining <= upper_left;
                        checksum <= checksum+32'(upper_left)+32'd17;
                        state <= SUM_REQUEST;
                    end
                end
                SUM_REQUEST: state <= SUM_VALUE;
                SUM_VALUE: begin
                    if (remaining > 8) begin
                        remaining <= remaining-16'd8;
                        cursor <= cursor+16'd8;
                        checksum <= sum_word(checksum,lane_word,sum_bytes);
                    end else if (fold_sum(sum_word(checksum,lane_word,sum_bytes)) != 16'hffff)
                        reject(`FE_UDP_CHECKSUM);
                    else
                        state <= REPORT;
                end
                REPORT: if (info_ready) begin
                    if (reason == `FE_OK && payload_length != 0) begin
                        cursor <= payload_start;
                        remaining <= payload_length;
                        state <= PAYLOAD_REQUEST;
                    end else
                        release_bank();
                end
                PAYLOAD_REQUEST: state <= PAYLOAD_VALUE;
                PAYLOAD_VALUE: if (payload_ready) begin
                    if (payload_last)
                        release_bank();
                    else begin
                        cursor <= cursor+16'd8;
                        remaining <= remaining-16'd8;
                    end
                end
                default: release_bank();
            endcase
        end
    end
`ifdef FORMAL_IPV6_RX
    logic started = 0;
    always @(posedge clk) begin
        started <= 1;
        if (!started)
            assume (rst);
        if (started && !rst && $past(!rst)) begin
            if (state == OPTION_REQUEST || state == OPTION_VALUE)
                assert (cursor < option_end && option_end <= wire_length && extension_bytes != 0);
            if (state == SUM_REQUEST || state == SUM_VALUE || payload_valid)
                assert (remaining != 0 && 17'(cursor)+17'(remaining) <= 17'(wire_length));
            if (info_valid && reason == `FE_OK)
                assert (next_header == UDP && udp_checksum != 0 && upper_left >= 8 &&
                        payload_length == upper_left-16'd8 && wire_length <= FRAME_LIMIT);
            if (payload_valid)
                assert (reason == `FE_OK && payload_length != 0 && cursor >= payload_start);
            if (oversize)
                assert (!write_enable);
        end
    end
`endif
endmodule

`default_nettype wire
