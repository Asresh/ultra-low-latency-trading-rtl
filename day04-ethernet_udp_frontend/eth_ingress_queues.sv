`timescale 1ns/1ps
`default_nettype none
`include "frontend_codes.svh"

// The input is the native validated metadata/body interface. An offered
// packet is either copied to one class or drained, independent of its sink.
module eth_ingress_queues #(
    parameter integer CLASSES = 8,
    parameter integer DEPTH = 2,
    parameter integer MAX_PAYLOAD = 1472,
    parameter integer TOKEN_W = 16,
    parameter integer COUNTER_W = 32,
    localparam integer CLASS_W = CLASSES > 1 ? $clog2(CLASSES) : 1,
    localparam integer COUNT_W = $clog2(DEPTH+1),
    localparam integer WORDS = (MAX_PAYLOAD+7)/8,
    localparam integer WORD_W = WORDS > 1 ? $clog2(WORDS) : 1
) (
    input wire clk,
    input wire rst,
    input wire s_info_valid,
    output wire s_info_ready,
    input wire [383:0] s_info,
    input wire s_payload_valid,
    output wire s_payload_ready,
    input wire [63:0] s_payload_data,
    input wire [7:0] s_payload_keep,
    input wire s_payload_first,
    input wire s_payload_last,
    output wire [CLASSES-1:0] m_info_valid,
    input wire [CLASSES-1:0] m_info_ready,
    output wire [CLASSES-1:0][383:0] m_info,
    output wire [CLASSES-1:0] m_payload_valid,
    input wire [CLASSES-1:0] m_payload_ready,
    output wire [CLASSES-1:0][63:0] m_payload_data,
    output wire [CLASSES-1:0][7:0] m_payload_keep,
    output wire [CLASSES-1:0] m_payload_first,
    output wire [CLASSES-1:0] m_payload_last,

    input wire meter_tick,
    input wire admission_cfg_valid,
    output wire admission_cfg_ready,
    input wire [CLASS_W-1:0] admission_cfg_class,
    input wire [1:0] admission_cfg_mode,
    input wire [TOKEN_W-1:0] admission_cfg_packet_cap,
    input wire [TOKEN_W-1:0] admission_cfg_byte_cap,
    input wire [TOKEN_W-1:0] admission_cfg_packet_refill,
    input wire [TOKEN_W-1:0] admission_cfg_byte_refill,
    output logic admission_cfg_error,

    output logic admission_event,
    output logic [2:0] admission_result,
    output logic [15:0] admission_generation,
    output logic [383:0] admission_info,
    input wire class_snapshot,
    input wire [CLASS_W-1:0] class_index,
    input wire [3:0] class_stat_index,
    output logic [63:0] class_stat_data,
    output logic [31:0] class_snapshot_id
);
    localparam logic [2:0] QUEUED = 0, NATIVE = 1, CLASS = 2, LENGTH = 3,
        POLICY = 4, FULL = 5, COPY = 6;
    localparam logic [1:0] BYPASS = 0, CLOSED = 1, METERED = 2;
    wire [CLASSES-1:0] room, delivered;
    wire [CLASSES-1:0][COUNT_W-1:0] occupancy;
    wire [CLASSES-1:0][15:0] delivered_length;
    wire [CLASSES-1:0] allows;
    wire [CLASSES-1:0][15:0] generation;
    wire [CLASSES-1:0][63:0] class_values;
    logic [COUNTER_W-1:0] native_drops, unmapped_drops;
    logic [63:0] frozen_native, frozen_unmapped;
    logic in_body, copy_failed;
    logic [383:0] body_info;
    logic [15:0] body_generation;
    logic [2:0] body_decision, initial_decision;
    logic [15:0] body_remaining;
    logic [WORD_W-1:0] body_offset;
    wire [7:0] incoming_class = s_info[375:368];
    wire [CLASS_W-1:0] incoming_index = CLASS_W'(incoming_class);
    wire [CLASS_W-1:0] body_index = CLASS_W'(body_info[375:368]);
    wire [15:0] incoming_length = s_info[95:80];
    wire [15:0] selected_generation = s_info[383:376] == `FE_OK && incoming_class < 8'(CLASSES) ?
                                        generation[incoming_index] : 16'd0;
    wire body_follows = s_info[383:376] == `FE_OK && incoming_length != 0;
    wire take_info = s_info_valid && s_info_ready;
    wire take_body = s_payload_valid && s_payload_ready;
    wire [7:0] wanted_keep = body_remaining >= 8 ? 8'hff : (8'd1<<body_remaining[2:0])-1'b1;
    wire body_good = body_remaining != 0 && s_payload_keep == wanted_keep &&
        s_payload_first == (body_remaining == body_info[95:80]) && s_payload_last == (body_remaining <= 8);
    wire copying = body_decision == QUEUED && !copy_failed;
    wire final_body = take_body && s_payload_last;
    wire final_info = take_info && !body_follows;
    wire complete = final_info || final_body;
    wire [2:0] final_decision = final_info ? initial_decision :
        (body_decision == QUEUED && (!body_good || copy_failed)) ? COPY : body_decision;
    wire [383:0] completed_info = final_info ? s_info : body_info;
    wire [15:0] completed_generation = final_info ? selected_generation : body_generation;
    wire can_configure = {1'b0,admission_cfg_class} < (CLASS_W+1)'(CLASSES) &&
        (admission_cfg_mode == BYPASS || admission_cfg_mode == CLOSED || admission_cfg_mode == METERED) &&
        (admission_cfg_mode == METERED ?
            (admission_cfg_packet_cap != 0 && admission_cfg_packet_refill <= admission_cfg_packet_cap &&
             admission_cfg_byte_refill <= admission_cfg_byte_cap) :
            ({admission_cfg_packet_cap,admission_cfg_byte_cap,
              admission_cfg_packet_refill,admission_cfg_byte_refill} == 0));
    wire config_transfer = admission_cfg_valid && admission_cfg_ready;
    wire config_write = config_transfer && can_configure;

    function automatic logic [COUNTER_W-1:0] count_add(
        input logic [COUNTER_W-1:0] previous,
        input logic [15:0] change
    );
        localparam integer SUM_W = COUNTER_W > 16 ? COUNTER_W+1 : 17;
        logic [SUM_W-1:0] total;
        begin
            total = SUM_W'(previous) + SUM_W'(change);
            count_add = |total[SUM_W-1:COUNTER_W] ? '1 : COUNTER_W'(total);
        end
    endfunction

    function automatic logic [TOKEN_W-1:0] replenish(
        input logic [TOKEN_W-1:0] balance, rate, cap,
        input logic tick
    );
        logic [TOKEN_W:0] total;
        begin
            total = {1'b0,balance} + {1'b0,rate};
            replenish = tick ? (total > {1'b0,cap} ? cap : total[TOKEN_W-1:0]) : balance;
        end
    endfunction

    initial begin
        if (CLASSES < 1 || CLASSES > 8 || DEPTH < 1 || DEPTH > 255 ||
            MAX_PAYLOAD < 1 || MAX_PAYLOAD > 65535 || TOKEN_W < 1 || TOKEN_W > 16 ||
            COUNTER_W < 1 || COUNTER_W > 64)
            $fatal(1,"unsupported ingress queue geometry");
    end

    assign admission_cfg_ready = !rst;
    assign s_info_ready = !rst && !in_body && !config_transfer;
    assign s_payload_ready = !rst && in_body;

    always @* begin
        if (s_info[383:376] != `FE_OK)
            initial_decision = NATIVE;
        else if (incoming_class >= 8'(CLASSES))
            initial_decision = CLASS;
        else if (incoming_length > 16'(MAX_PAYLOAD))
            initial_decision = LENGTH;
        else if (!allows[incoming_index])
            initial_decision = POLICY;
        else if (!room[incoming_index])
            initial_decision = FULL;
        else
            initial_decision = QUEUED;
    end

    always @* begin
        case (class_stat_index)
            14: class_stat_data = frozen_native;
            15: class_stat_data = frozen_unmapped;
            default: class_stat_data = {1'b0,class_index} < (CLASS_W+1)'(CLASSES) ?
                                           class_values[class_index] : '0;
        endcase
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            {in_body,copy_failed,body_info,body_decision,body_remaining,body_offset,body_generation} <= '0;
            {admission_cfg_error,admission_event,admission_result,admission_info,admission_generation} <= '0;
            {native_drops,unmapped_drops,frozen_native,frozen_unmapped,class_snapshot_id} <= '0;
        end else begin
            admission_cfg_error <= config_transfer && !can_configure;
            admission_event <= complete;
            if (complete) begin
                {admission_result,admission_info,admission_generation} <=
                    {final_decision,completed_info,completed_generation};
                if (final_decision == NATIVE)
                    native_drops <= count_add(native_drops,16'd1);
                if (final_decision == CLASS)
                    unmapped_drops <= count_add(unmapped_drops,16'd1);
            end
            if (take_info && body_follows) begin
                in_body <= 1;
                copy_failed <= 0;
                {body_info,body_decision,body_remaining,body_offset} <=
                    {s_info,initial_decision,incoming_length,WORD_W'(0)};
                body_generation <= selected_generation;
            end else if (take_body) begin
                if (s_payload_last)
                    in_body <= 0;
                if (!body_good)
                    copy_failed <= 1;
                body_remaining <= body_remaining <= 8 ? 16'd0 : body_remaining-16'd8;
                if (copying && body_good)
                    body_offset <= body_offset+1'b1;
            end
            if (class_snapshot) begin
                if (!(&class_snapshot_id))
                    class_snapshot_id <= class_snapshot_id + 1'b1;
                {frozen_native,frozen_unmapped} <= {64'(native_drops),64'(unmapped_drops)};
            end
        end
    end

    for (genvar lane = 0; lane < CLASSES; lane++) begin : queue
        localparam logic [CLASS_W-1:0] KEY = CLASS_W'(lane);
        logic [1:0] mode;
        logic [15:0] policy_generation;
        logic [TOKEN_W-1:0] packet_cap, byte_cap, packet_refill, byte_refill, packets_available, bytes_available;
        logic [COUNTER_W-1:0] offered, queued, policy_loss, full_loss, length_loss, copy_loss,
            sent, queued_bytes, sent_bytes;
        logic [COUNT_W-1:0] peak;
        logic [63:0] frozen [0:13];
        wire offered_here = take_info && s_info[383:376] == `FE_OK && incoming_class == 8'(lane);
        wire reserve = offered_here && initial_decision == QUEUED;
        wire publish = complete && completed_info[375:368] == 8'(lane) && final_decision == QUEUED;
        wire complete_here = complete && completed_info[375:368] == 8'(lane);
        wire [TOKEN_W-1:0] replenished_packets = replenish(packets_available,packet_refill,packet_cap,meter_tick);
        wire [TOKEN_W-1:0] replenished_bytes = replenish(bytes_available,byte_refill,byte_cap,meter_tick);
        assign allows[lane] = mode == BYPASS ||
            (mode == METERED && packets_available != 0 && 16'(bytes_available) >= incoming_length);
        assign generation[lane] = policy_generation;
        assign class_values[lane] = class_stat_index < 14 ? frozen[class_stat_index] : 64'd0;

        eth_ingress_class_fifo #(.DEPTH(DEPTH),.MAX_PAYLOAD(MAX_PAYLOAD)) frames (
            .clk,.rst,.reserve,.publish,.s_info,
            .store(take_body && copying && body_good && body_index == KEY),
            .store_offset(body_offset),.store_data(s_payload_data),.room(room[lane]),.occupancy(occupancy[lane]),
            .m_info_valid(m_info_valid[lane]),.m_info_ready(m_info_ready[lane]),.m_info(m_info[lane]),
            .m_payload_valid(m_payload_valid[lane]),.m_payload_ready(m_payload_ready[lane]),
            .m_payload_data(m_payload_data[lane]),.m_payload_keep(m_payload_keep[lane]),
            .m_payload_first(m_payload_first[lane]),.m_payload_last(m_payload_last[lane]),
            .delivered(delivered[lane]),.delivered_length(delivered_length[lane])
        );

        always_ff @(posedge clk) begin
            if (rst) begin
                {mode,packet_cap,byte_cap,packet_refill,byte_refill,packets_available,bytes_available,
                 policy_generation} <= '0;
                {offered,queued,policy_loss,full_loss,length_loss,copy_loss,sent,queued_bytes,sent_bytes,peak} <= '0;
                for (integer i = 0; i < 14; i++)
                    frozen[i] <= '0;
            end else begin
                if (config_write && admission_cfg_class == KEY) begin
                    mode <= admission_cfg_mode;
                    policy_generation <= policy_generation + 1'b1;
                    {packet_cap,packets_available} <= {2{admission_cfg_packet_cap}};
                    {byte_cap,bytes_available} <= {2{admission_cfg_byte_cap}};
                    {packet_refill,byte_refill} <= {admission_cfg_packet_refill,admission_cfg_byte_refill};
                end else if (reserve && mode == METERED) begin
                    packets_available <= replenished_packets-1'b1;
                    bytes_available <= replenished_bytes-TOKEN_W'(incoming_length);
                end else if (meter_tick) begin
                    {packets_available,bytes_available} <= {replenished_packets,replenished_bytes};
                end
                if (offered_here)
                    offered <= count_add(offered,16'd1);
                if (publish) begin
                    queued <= count_add(queued,16'd1);
                    queued_bytes <= count_add(queued_bytes,completed_info[95:80]);
                end
                if (delivered[lane]) begin
                    sent <= count_add(sent,16'd1);
                    sent_bytes <= count_add(sent_bytes,delivered_length[lane]);
                end
                if (complete_here) begin
                    case (final_decision)
                        POLICY: policy_loss <= count_add(policy_loss,16'd1);
                        FULL: full_loss <= count_add(full_loss,16'd1);
                        LENGTH: length_loss <= count_add(length_loss,16'd1);
                        COPY: copy_loss <= count_add(copy_loss,16'd1);
                        default: begin end
                    endcase
                end
                if (occupancy[lane] > peak)
                    peak <= occupancy[lane];
                if (class_snapshot) begin
                    frozen[0] <= 64'(offered);
                    frozen[1] <= 64'(queued);
                    frozen[2] <= 64'(policy_loss);
                    frozen[3] <= 64'(full_loss);
                    frozen[4] <= 64'(length_loss);
                    frozen[5] <= 64'(copy_loss);
                    frozen[6] <= 64'(sent);
                    frozen[7] <= 64'(queued_bytes);
                    frozen[8] <= 64'(sent_bytes);
                    frozen[9] <= 64'(occupancy[lane]);
                    frozen[10] <= 64'(occupancy[lane] > peak ? occupancy[lane] : peak);
                    frozen[11] <= 64'(packets_available);
                    frozen[12] <= 64'(bytes_available);
                    frozen[13] <= 64'(mode);
                end
            end
        end

`ifdef FORMAL_INGRESS_QUEUES
        logic started = 0;
        always @(posedge clk) begin
            started <= 1;
            if (started && !rst && $past(!rst)) begin
                assert(occupancy[lane] <= COUNT_W'(DEPTH));
                if (!room[lane])
                    assert(!reserve);
                assert(packets_available <= packet_cap && bytes_available <= byte_cap);
                assert(!(m_info_valid[lane] && m_payload_valid[lane]));
                if (publish)
                    assert(room[lane] && complete && final_decision == QUEUED);
                if ($past(publish && !delivered[lane]))
                    assert(occupancy[lane] == $past(occupancy[lane])+1'b1);
                if ($past(delivered[lane] && !publish))
                    assert(occupancy[lane] == $past(occupancy[lane])-1'b1);
                if ($past(delivered[lane] == publish))
                    assert(occupancy[lane] == $past(occupancy[lane]));
                if ($past(m_info_valid[lane] && !m_info_ready[lane]))
                    assert(m_info_valid[lane] &&
                           {m_info[lane][383:368],m_info[lane][95:80]} ==
                           $past({m_info[lane][383:368],m_info[lane][95:80]}));
                if ($past(m_payload_valid[lane] && !m_payload_ready[lane])) begin
                    assert(m_payload_valid[lane]);
                    assert({m_payload_data[lane],m_payload_keep[lane],m_payload_first[lane],m_payload_last[lane]} ==
                           $past({m_payload_data[lane],m_payload_keep[lane],m_payload_first[lane],m_payload_last[lane]}));
                end
            end
        end
`endif
    end

`ifdef FORMAL_INGRESS_QUEUES
    logic started = 0;
    always @(posedge clk) begin
        started <= 1;
        if (!started)
            assume(rst);
        if (rst)
            assert(!s_info_ready && !s_payload_ready && m_info_valid == 0 && m_payload_valid == 0);
        if (started && !rst && $past(!rst)) begin
            assert(!(s_info_ready && s_payload_ready));
            assert(admission_event == $past(complete));
            if (admission_event)
                assert({admission_result,admission_info[383:368],admission_info[95:80],admission_generation} ==
                       $past({final_decision,completed_info[383:368],completed_info[95:80],completed_generation}));
            if ($past(take_body && !s_payload_last))
                assert(in_body && !s_info_ready);
            if ($past(take_body && !s_payload_last && !body_good))
                assert(copy_failed);
            if ($past(in_body && !final_body))
                assert(body_generation == $past(body_generation));
        end
    end
`endif
endmodule

`default_nettype wire
