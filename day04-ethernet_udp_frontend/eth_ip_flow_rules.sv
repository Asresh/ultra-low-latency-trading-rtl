`timescale 1ns/1ps
`default_nettype none

// Two-bank IPv4/IPv6 classifier. The previous active bank is invalidated
// on commit, leaving an empty staging image for the next publication.
module eth_ip_flow_rules #(
    parameter integer ROWS=8,
    parameter integer QUEUES=8,
    parameter integer EPOCH_W=16,
    parameter logic [351:0] RSS_KEY=352'h6d5a_56da_255b_0ec2_4167_25f9_fcf8_3c37_6d19_143a_4f25_0ed6_8b17_52da_9f76_a0d4_6f2e_4a5c_c91b_d48b_6370_0c11,
    localparam integer ROW_W=ROWS > 1 ? $clog2(ROWS) : 1
) (
    input wire clk,
    input wire rst,
    input wire cfg_valid,
    output wire cfg_ready,
    input wire [ROW_W-1:0] cfg_row,
    input wire [383:0] cfg_rule,
    input wire commit_valid,
    output wire commit_ready,
    output logic cfg_error,
    output logic [EPOCH_W-1:0] active_epoch,

    input wire ipv6,
    input wire [127:0] source_address, destination_address,
    input wire [15:0] source_port, destination_port,
    input wire [1:0] vlan_depth,
    input wire [11:0] outer_vid, inner_vid,
    output logic match_valid,
    output logic match_drop,
    output logic [ROW_W-1:0] match_row,
    output logic [3:0] match_queue,
    output wire [31:0] flow_hash
);
    typedef struct packed {
        logic [3:0] queue_base;
        logic [2:0] shard_log;
        logic [1:0] vlan;
        logic [11:0] outer, inner;
        logic [15:0] sport_low, sport_high, dport_low, dport_high;
        logic [7:0] source_prefix, destination_prefix;
        logic [127:0] source, destination;
        logic v6, drop, enabled;
        logic [11:0] reserved;
    } rule_t;

    rule_t programmed [0:1][0:ROWS-1];
    logic [127:0] src_mask [0:1][0:ROWS-1], dst_mask [0:1][0:ROWS-1];
    logic [ROWS-1:0] valid [0:1];
    logic active;
    wire [ROWS-1:0] hit, drop_hit;
    wire [ROWS-1:0][7:0] source_prefix, destination_prefix;
    wire [ROWS-1:0][3:0] queue;
    wire [314:0] flow = {ipv6,source_address,destination_address,source_port,destination_port,
                         vlan_depth,outer_vid,inner_vid};
    rule_t proposal;
    assign proposal = cfg_rule;
    wire [127:0] src_proposal_mask = prefix_mask(proposal.v6,proposal.source_prefix);
    wire [127:0] dst_proposal_mask = prefix_mask(proposal.v6,proposal.destination_prefix);
    wire [4:0] span = 5'd1 << proposal.shard_log;
    wire [3:0] shard_mask = span[3:0]-1'b1;
    wire good_range = 5'(proposal.queue_base)+span <= 5'(QUEUES) &&
                      (proposal.queue_base & shard_mask) == 0 && proposal.shard_log <= 4;
    wire good_vlan = (proposal.vlan >= 1 || proposal.outer == 0) &&
                     (proposal.vlan == 2 || proposal.inner == 0) &&
                     (proposal.vlan != 3 || proposal.outer == 0);
    wire good_prefix = proposal.source_prefix <= (proposal.v6 ? 8'd128 : 8'd32) &&
                       proposal.destination_prefix <= (proposal.v6 ? 8'd128 : 8'd32) &&
                       (proposal.source & ~src_proposal_mask) == 0 &&
                       (proposal.destination & ~dst_proposal_mask) == 0;
    wire good_rule = (ROW_W+1)'(cfg_row) < (ROW_W+1)'(ROWS) && proposal.reserved == 0 &&
                     (!proposal.enabled || (good_vlan && good_prefix && good_range &&
                        proposal.sport_low <= proposal.sport_high &&
                        proposal.dport_low <= proposal.dport_high));
    wire apply = commit_valid && commit_ready && !(&active_epoch);

    initial begin
        if (ROWS < 1 || ROWS > 32 || QUEUES < 1 || QUEUES > 16 || EPOCH_W < 1 || EPOCH_W > 32)
            $fatal(1,"unsupported dual-stack flow policy geometry");
    end

    function automatic logic [127:0] prefix_mask(input logic v6,input logic [7:0] prefix);
        if (v6 && prefix <= 128)
            prefix_mask = {128{1'b1}} << (8'd128-prefix);
        else if (!v6 && prefix <= 32)
            prefix_mask = 128'(32'hffffffff << (8'd32-prefix));
        else
            prefix_mask = 0;
    endfunction

    // One XOR reduction per output bit lets synthesis balance the
    // fixed-key Toeplitz matrix independently of the rule selection.
    for (genvar hash_bit=0; hash_bit<32; hash_bit++) begin : rss
        wire [314:0] taps;
        for (genvar position=0; position<315; position++) begin : coefficient
            assign taps[position] = flow[314-position] & RSS_KEY[320+hash_bit-position];
        end
        assign flow_hash[hash_bit] = ^taps;
    end

    assign cfg_ready = !rst && !commit_valid;
    assign commit_ready = !rst;

    for (genvar slot=0; slot<ROWS; slot++) begin : candidates
        rule_t entry;
        wire [4:0] slots_in_group = 5'd1 << entry.shard_log;
        wire [3:0] group_mask = slots_in_group[3:0]-1'b1;
        assign entry = programmed[active][slot];
        assign hit[slot] = valid[active][slot] && entry.v6 == ipv6 &&
            (source_address & src_mask[active][slot]) == entry.source &&
            (destination_address & dst_mask[active][slot]) == entry.destination &&
            source_port >= entry.sport_low && source_port <= entry.sport_high &&
            destination_port >= entry.dport_low && destination_port <= entry.dport_high &&
            (entry.vlan == 3 || (entry.vlan == vlan_depth &&
              (entry.vlan == 0 || entry.outer == outer_vid) &&
              (entry.vlan < 2 || entry.inner == inner_vid)));
        assign source_prefix[slot] = entry.source_prefix;
        assign destination_prefix[slot] = entry.destination_prefix;
        assign drop_hit[slot] = entry.drop;
        assign queue[slot] = entry.queue_base | (flow_hash[3:0] & group_mask);
        wire unused_entry = ^{entry.enabled,entry.reserved,slots_in_group[4]};
    end

    always @* begin
        logic [7:0] best_dst, best_src;
        best_dst = 0;
        best_src = 0;
        match_valid = 0;
        match_drop = 0;
        match_queue = 0;
        match_row = 0;
        for (integer slot=0; slot<ROWS; slot++) begin
            if (hit[slot] && (!match_valid || destination_prefix[slot] > best_dst ||
                (destination_prefix[slot] == best_dst && source_prefix[slot] > best_src))) begin
                best_dst = destination_prefix[slot];
                best_src = source_prefix[slot];
                match_valid = 1;
                match_drop = drop_hit[slot];
                match_row = ROW_W'(slot);
                match_queue = drop_hit[slot] ? 4'b0 : queue[slot];
            end
        end
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            {active,active_epoch,cfg_error} <= '0;
            valid[0] <= 0;
            valid[1] <= 0;
        end else begin
            cfg_error <= 0;
            if (commit_valid && commit_ready) begin
                if (apply) begin
                    active <= !active;
                    active_epoch <= active_epoch+1'b1;
                    valid[active] <= 0;
                end else begin
                    cfg_error <= 1;
                end
            end else if (cfg_valid && cfg_ready) begin
                if (good_rule) begin
                    programmed[!active][cfg_row] <= proposal;
                    src_mask[!active][cfg_row] <= src_proposal_mask;
                    dst_mask[!active][cfg_row] <= dst_proposal_mask;
                    valid[!active][cfg_row] <= proposal.enabled;
                end else begin
                    cfg_error <= 1;
                end
            end
        end
    end
`ifdef FORMAL_DUAL_FLOW
    logic started = 0;
    always @(posedge clk) begin
        started <= 1;
        if (!started)
            assume (rst);
        if (started && !rst && $past(!rst)) begin
            if ($past(apply)) begin
                assert (active != $past(active));
                assert (active_epoch == $past(active_epoch)+1'b1);
                assert (valid[!active] == 0);
            end else begin
                assert (active == $past(active) && active_epoch == $past(active_epoch));
                assert ($stable(valid[active]));
            end
            if ($past((commit_valid && commit_ready && !apply) ||
                      (cfg_valid && cfg_ready && !good_rule)))
                assert (cfg_error && $stable(valid[!active]));
            if (match_valid)
                assert (hit[match_row] && match_queue < QUEUES);
            else
                assert (hit == 0 && !match_drop && match_queue == 0);
            if (match_drop)
                assert (match_valid && match_queue == 0);
        end
    end
    for (genvar row=0; row<ROWS; row++) begin : formal_priority
        always @(posedge clk) if (started && !rst && $past(!rst) && hit[row]) begin
            assert (match_valid);
            assert ({destination_prefix[match_row],source_prefix[match_row]} >=
                    {destination_prefix[row],source_prefix[row]});
            if ({destination_prefix[match_row],source_prefix[match_row]} ==
                {destination_prefix[row],source_prefix[row]})
                assert (match_row <= ROW_W'(row));
        end
    end
`endif
endmodule
`default_nettype wire
