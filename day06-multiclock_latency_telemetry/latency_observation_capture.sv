`timescale 1ns/1ps
`default_nettype none

// Passive, two-window trace of the real reference-domain observation stream.
// Capture never adds readiness to that stream.
module latency_observation_capture #(
    parameter integer ADDRESS_W = 4,
    localparam integer COUNT_W = ADDRESS_W+1
) (
    input wire clk,
    input wire rst,
    input wire [63:0] now_tick,
    input wire active,
    input wire [7:0] active_epoch,
    input wire observation_valid,
    input wire [127:0] observation_data,

    input wire cfg_valid,
    output wire cfg_ready,
    input wire cfg_enable,
    input wire [32:0] cfg_match,
    input wire [32:0] cfg_mask,
    input wire [COUNT_W-1:0] cfg_pre,
    input wire [COUNT_W-1:0] cfg_post,
    input wire [63:0] cfg_post_ticks,
    output logic cfg_error,
    output logic [31:0] generation,
    output wire armed,
    output wire collecting_post,
    output wire [1:0] frozen_windows,
    output wire [639:0] counters,

    output wire m_valid,
    input wire m_ready,
    output wire [319:0] m_data,
    output wire m_first,
    output wire m_last
);
    localparam integer DEPTH = 1 << ADDRESS_W;
    localparam logic [7:0] COMPLETE = 0, DEADLINE = 1, EPOCH = 2, CONFIGURATION = 3;
    logic enabled;
    logic [32:0] selector, selector_mask;
    logic [COUNT_W-1:0] pre_target, post_target;
    logic [63:0] post_ticks;
    logic [7:0] session_epoch;

    logic writer, reader, triggered, reading;
    logic [1:0] frozen;
    logic [ADDRESS_W-1:0] write_pos, read_pos;
    logic [COUNT_W-1:0] pre_held, post_held, remaining;
    logic [63:0] sequence_id, capture_id;
    logic [63:0] trigger_tick;

    logic [ADDRESS_W-1:0] window_start [0:1];
    logic [COUNT_W-1:0] window_pre [0:1], window_post [0:1];
    logic [7:0] window_reason [0:1], window_epoch [0:1];
    logic [31:0] window_generation [0:1];
    logic [63:0] window_trigger [0:1], window_tick [0:1], window_id [0:1];
    logic [255:0] records [0:1][0:DEPTH-1];
    logic [63:0] seen_count, written_count, disabled_count, stale_count, blocked_count;
    logic [63:0] boundary_count, filtered_count, missed_matches, overwritten_count, capture_count;

    wire [COUNT_W:0] requested_storage = (COUNT_W+1)'(cfg_pre)+(COUNT_W+1)'(cfg_post)+1'b1;
    assign cfg_ready = !rst;
    wire config_fire = cfg_valid && cfg_ready;
    wire legal_config = requested_storage <= (COUNT_W+1)'(DEPTH) &&
                        !cfg_post_ticks[63] && (cfg_post == 0 || cfg_post_ticks != 0);
    wire apply = config_fire && legal_config;

    wire [7:0] observation_epoch = observation_data[127:120];
    wire [32:0] key = {observation_data[96],observation_data[71:64],
                        observation_data[95:88],observation_data[87:72]};
    wire selector_hit = ((key ^ selector) & selector_mask) == 0;
    wire epoch_cut = session_epoch != active_epoch || !active;
    wire deadline = triggered && now_tick-trigger_tick >= post_ticks;
    wire boundary = epoch_cut || apply || deadline;
    wire observed = !rst && observation_valid;
    wire disabled = observed && (!enabled || !active);
    wire stale = observed && !disabled && observation_epoch != active_epoch;
    wire eligible = observed && !disabled && !stale;
    wire drops_boundary = eligible && boundary;
    wire blocked = eligible && !boundary && frozen[writer];
    wire can_sample = eligible && !boundary && !frozen[writer];
    wire filtered = can_sample && !triggered && !selector_hit && pre_target == 0;
    wire record_write = can_sample && !filtered;
    wire pre_write = record_write && !triggered && !selector_hit;
    wire trigger_write = record_write && !triggered && selector_hit;
    wire post_write = record_write && triggered;
    wire completes_now = (trigger_write && post_target == 0) ||
                         (post_write && post_held+1'b1 == post_target);
    wire freeze_window = !rst && (completes_now || (triggered && boundary));
    wire [7:0] close_reason = epoch_cut ? EPOCH : apply ? CONFIGURATION : deadline ? DEADLINE : COMPLETE;

    assign armed = !rst && enabled && active;
    assign collecting_post = !rst && triggered;
    assign frozen_windows = rst ? 2'b0 : frozen;
    assign counters = {capture_count,overwritten_count,missed_matches,filtered_count,boundary_count,
                       blocked_count,stale_count,disabled_count,written_count,seen_count};
    assign m_valid = !rst && frozen[reader];
    assign m_first = m_valid && !reading;
    assign m_last = m_valid && reading && remaining == 1;
    assign m_data = reading ? {records[reader][read_pos],64'b0} :
        {32'h4c4f4231,8'd1,window_reason[reader],window_epoch[reader],8'b0,
         window_generation[reader],window_trigger[reader],window_tick[reader],
         16'(window_pre[reader]),16'(window_post[reader]),window_id[reader]};
    wire output_fire = m_valid && m_ready;
    wire release_window = output_fire && m_last;

    initial begin
        if (ADDRESS_W < 1 || ADDRESS_W > 10)
            $fatal(1,"unsupported observation trace storage");
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            {enabled,selector,selector_mask,pre_target,post_target,post_ticks,generation,cfg_error} <= '0;
            session_epoch <= '0;
        end else begin
            session_epoch <= active_epoch;
            cfg_error <= config_fire && !legal_config;
            if (apply) begin
                {enabled,selector,selector_mask,pre_target,post_target,post_ticks} <=
                    {cfg_enable,cfg_match,cfg_mask,cfg_pre,cfg_post,cfg_post_ticks};
                generation <= generation+1'b1;
            end
        end
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            {writer,reader,triggered,reading,frozen,write_pos,read_pos,pre_held,post_held,remaining,
             sequence_id,capture_id,trigger_tick} <= '0;
        end else begin
            if (observed)
                sequence_id <= sequence_id+1'b1;
            if (record_write) begin
                // Keep the original observation bits and the exact manager
                // receipt tick. The event's own sampled tick is in the record.
                records[writer][write_pos] <= {sequence_id,now_tick,observation_data};
                write_pos <= write_pos+1'b1;
            end
            if (trigger_write) begin
                window_start[writer] <= write_pos-ADDRESS_W'(pre_held);
                window_pre[writer] <= pre_held;
                window_epoch[writer] <= active_epoch;
                window_generation[writer] <= generation;
                window_trigger[writer] <= sequence_id;
                window_tick[writer] <= now_tick;
                trigger_tick <= now_tick;
                triggered <= 1;
            end
            if (pre_write && pre_held != pre_target)
                pre_held <= pre_held+1'b1;
            if (post_write)
                post_held <= post_held+1'b1;

            if (freeze_window) begin
                frozen[writer] <= 1;
                window_post[writer] <= post_write ? post_held+1'b1 : post_held;
                window_reason[writer] <= close_reason;
                window_id[writer] <= capture_id;
                capture_id <= capture_id+1'b1;
                writer <= !writer;
            end
            if (freeze_window || boundary) begin
                {triggered,pre_held,post_held,write_pos} <= '0;
            end

            if (output_fire) begin
                if (!reading) begin
                    reading <= 1;
                    read_pos <= window_start[reader];
                    remaining <= window_pre[reader]+window_post[reader]+1'b1;
                end else if (release_window) begin
                    frozen[reader] <= 0;
                    {reading,remaining} <= '0;
                    reader <= !reader;
                end else begin
                    read_pos <= read_pos+1'b1;
                    remaining <= remaining-1'b1;
                end
            end
        end
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            {seen_count,written_count,disabled_count,stale_count,blocked_count,boundary_count,
             filtered_count,missed_matches,overwritten_count,capture_count} <= '0;
        end else begin
            seen_count <= seen_count+64'(observed);
            written_count <= written_count+64'(record_write);
            disabled_count <= disabled_count+64'(disabled);
            stale_count <= stale_count+64'(stale);
            blocked_count <= blocked_count+64'(blocked);
            boundary_count <= boundary_count+64'(drops_boundary);
            filtered_count <= filtered_count+64'(filtered);
            missed_matches <= missed_matches+64'(blocked && selector_hit);
            overwritten_count <= overwritten_count+64'(pre_write && pre_held == pre_target);
            capture_count <= capture_count+64'(freeze_window);
        end
    end
`ifdef FORMAL_OBSERVATION_CAPTURE
    logic initialized = 0;
    always @(posedge clk) begin
        initialized <= 1;
        if (!initialized)
            assume (rst);
        if (rst)
            assert (!m_valid && !armed && !cfg_ready && frozen_windows == 0);
        if (initialized && !rst && $past(!rst)) begin
            assert (m_valid == (|frozen));
            assert (frozen[writer] == (&frozen));
            assert (!reading || (frozen[reader] && remaining != 0));
            assert (!triggered || (!frozen[writer] && post_held < post_target));
            assert (pre_held <= pre_target);
            assert (!record_write || !frozen[writer]);
            assert (!freeze_window || !frozen[writer]);
            if (freeze_window && release_window)
                assert (writer != reader);
            if (m_first)
                assert (window_pre[reader]+window_post[reader] < COUNT_W'(DEPTH));
            if ($past(m_valid && !m_ready))
                assert (m_valid && $stable({m_first,m_last,m_data}));
            if (observed)
                assert ($onehot({record_write,disabled,stale,blocked,drops_boundary,filtered}));
            assert (seen_count == $past(seen_count)+64'($past(observed)));
            assert (written_count == $past(written_count)+64'($past(record_write)));
            assert (disabled_count == $past(disabled_count)+64'($past(disabled)));
            assert (stale_count == $past(stale_count)+64'($past(stale)));
            assert (blocked_count == $past(blocked_count)+64'($past(blocked)));
            assert (boundary_count == $past(boundary_count)+64'($past(drops_boundary)));
            assert (filtered_count == $past(filtered_count)+64'($past(filtered)));
            assert (missed_matches == $past(missed_matches)+64'($past(blocked && selector_hit)));
            assert (generation == $past(generation)+32'($past(apply)));
            if ($past(freeze_window))
                assert (frozen[$past(writer)] && window_reason[$past(writer)] == $past(close_reason));
        end
    end
`endif
endmodule

`default_nettype wire
