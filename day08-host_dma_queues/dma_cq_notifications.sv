`timescale 1ns/1ps
`default_nettype none

// Coalesce committed but unreturned CQ positions into held control messages.
module dma_cq_notifications #(
    parameter integer BANKS = 3,
    parameter integer RING_LOG = 3,
    parameter integer AGE_W = 16,
    parameter integer EPOCH_W = 16,
    localparam integer BANK_W = BANKS > 1 ? $clog2(BANKS) : 1,
    localparam integer COUNT_W = RING_LOG+1
) (
    input wire clk,
    input wire reset,
    input wire [BANKS-1:0] native_enabled,
    input wire [BANKS-1:0][31:0] native_head,
    input wire [BANKS-1:0][31:0] native_tail,
    input wire [BANKS-1:0] epoch_step,
    input wire [BANKS-1:0] configuring,

    input wire note_cfg_valid,
    output wire note_cfg_ready,
    input wire [BANK_W-1:0] note_cfg_bank,
    input wire [1:0] note_cfg_mode,
    input wire [COUNT_W-1:0] note_cfg_min,
    input wire [COUNT_W-1:0] note_cfg_max,
    input wire [AGE_W-1:0] note_cfg_delay,
    input wire [15:0] note_cfg_vector,
    output logic note_cfg_error,

    output wire note_valid,
    input wire note_ready,
    output logic [BANK_W-1:0] note_bank,
    output logic [EPOCH_W-1:0] note_epoch,
    output logic [15:0] note_vector,
    output logic [2:0] note_reason,
    output logic [31:0] note_head,
    output logic [31:0] note_first,
    output logic [31:0] note_tail,
    output logic [COUNT_W-1:0] note_count,
    output logic [COUNT_W-1:0] note_unreturned,
    output logic [AGE_W-1:0] note_age,
    output logic [COUNT_W-1:0] note_threshold,
    output wire [BANKS-1:0][EPOCH_W-1:0] current_epoch,
    output wire [BANKS-1:0] epoch_exhausted,
    output wire [BANKS-1:0] cursor_fault
);
    localparam integer DEPTH = 1 << RING_LOG;
    localparam logic [1:0] OFF = 0, FIXED = 1, ADAPTIVE = 2;
    logic held;
    logic [BANK_W-1:0] next_bank, selected;
    logic found;
    wire [BANKS-1:0] eligible;
    wire [BANKS-1:0][COUNT_W-1:0] candidate_count,candidate_unreturned,candidate_threshold;
    wire [BANKS-1:0][AGE_W-1:0] candidate_age;
    wire [BANKS-1:0][31:0] candidate_first;
    wire [BANKS-1:0][15:0] candidate_vector;
    wire [BANKS-1:0][2:0] candidate_reason;
    wire config_transfer = note_cfg_valid && note_cfg_ready;
    wire known_key = {1'b0,note_cfg_bank} < (BANK_W+1)'(BANKS);
    wire good_config = known_key &&
        ((note_cfg_mode == OFF && note_cfg_min == 0 && note_cfg_max == 0 && note_cfg_delay == 0) ||
         (note_cfg_mode == FIXED && note_cfg_min != 0 && note_cfg_max == note_cfg_min &&
          note_cfg_max <= COUNT_W'(DEPTH)) ||
         (note_cfg_mode == ADAPTIVE && note_cfg_min != 0 && note_cfg_min <= note_cfg_max &&
          note_cfg_max <= COUNT_W'(DEPTH)));
    wire config_write = config_transfer && good_config;
    wire produce = !reset && found && (!held || note_ready);
    assign note_cfg_ready = !reset;
    assign note_valid = !reset && held;

    initial begin
        if (BANKS < 1 || BANKS > 256 || RING_LOG < 1 || RING_LOG > 8 ||
            AGE_W < 1 || AGE_W > 32 || EPOCH_W < 1 || EPOCH_W > 32)
            $fatal(1,"unsupported completion notification geometry");
    end

    always_comb begin
        integer trial;
        selected = next_bank;
        found = 0;
        for (integer distance = 0; distance < BANKS; distance++) begin
            trial = int'(next_bank) + distance;
            if (trial >= BANKS)
                trial = trial - BANKS;
            if (!found && eligible[trial]) begin
                found = 1;
                selected = BANK_W'(trial);
            end
        end
    end

    always_ff @(posedge clk) begin
        if (reset) begin
            {held,next_bank,note_cfg_error} <= '0;
            {note_bank,note_epoch,note_vector,note_reason,note_head,note_first,note_tail,
             note_count,note_unreturned,note_age,note_threshold} <= '0;
        end else begin
            note_cfg_error <= config_transfer && !good_config;
            if (produce) begin
                held <= 1;
                next_bank <= selected == BANK_W'(BANKS-1) ? '0 : selected+1'b1;
                {note_bank,note_epoch,note_vector,note_reason} <=
                    {selected,current_epoch[selected],candidate_vector[selected],candidate_reason[selected]};
                {note_head,note_first,note_tail} <=
                    {native_head[selected],candidate_first[selected],native_tail[selected]};
                {note_count,note_unreturned,note_age,note_threshold} <=
                    {candidate_count[selected],candidate_unreturned[selected],candidate_age[selected],
                     candidate_threshold[selected]};
            end else if (note_ready) begin
                held <= 0;
            end
        end
    end

    for (genvar bank = 0; bank < BANKS; bank++) begin : queue
        localparam logic [BANK_W-1:0] KEY = BANK_W'(bank);
        logic tracking, exhausted, faulted;
        logic [EPOCH_W-1:0] epoch;
        logic [31:0] seen_tail, seen_head, advertised;
        logic [AGE_W-1:0] ages [0:DEPTH-1];
        logic [1:0] mode;
        logic [COUNT_W-1:0] minimum, maximum, target;
        logic [AGE_W-1:0] delay_limit;
        logic [15:0] vector;
        wire [31:0] occupancy = native_tail[bank]-native_head[bank];
        wire [31:0] retired = native_tail[bank]-seen_tail;
        wire [31:0] released = native_head[bank]-seen_head;
        wire [31:0] advertised_distance = native_tail[bank]-advertised;
        wire [31:0] first = advertised_distance <= occupancy ? advertised : native_head[bank];
        wire [31:0] new_count = native_tail[bank]-first;
        wire [AGE_W-1:0] oldest = retired == 1 && first == seen_tail ? '0 : ages[first[RING_LOG-1:0]];
        wire consistent = retired <= 1 && occupancy <= DEPTH && released <= seen_tail-seen_head;
        wire current = tracking && native_enabled[bank] && !epoch_step[bank] &&
                       !exhausted && !configuring[bank];
        wire usable = current && !faulted && consistent;
        wire reconfigure = config_write && note_cfg_bank == KEY;
        wire choose = produce && selected == KEY;
        wire batch_due = new_count >= 32'(target);
        wire timer_due = delay_limit != 0 && oldest >= delay_limit;
        wire full_due = occupancy == DEPTH;
        assign eligible[bank] = usable && !reconfigure && mode != OFF && new_count != 0 &&
                                (batch_due || timer_due || full_due);
        assign current_epoch[bank] = epoch;
        assign epoch_exhausted[bank] = exhausted;
        assign cursor_fault[bank] = faulted;
        assign candidate_count[bank] = COUNT_W'(new_count);
        assign candidate_unreturned[bank] = COUNT_W'(occupancy);
        assign candidate_first[bank] = first;
        assign candidate_age[bank] = oldest;
        assign candidate_reason[bank] = {full_due,timer_due,batch_due};
        assign candidate_vector[bank] = vector;
        assign candidate_threshold[bank] = target;

        always_ff @(posedge clk) begin
            if (reset) begin
                {tracking,exhausted,faulted,epoch,seen_tail,seen_head,advertised} <= '0;
                {mode,minimum,maximum,target,delay_limit,vector} <= '0;
            end else begin
                if (epoch_step[bank]) begin
                    tracking <= native_enabled[bank];
                    faulted <= occupancy != 0;
                    if (&epoch)
                        exhausted <= 1;
                    else
                        epoch <= epoch+1'b1;
                    {seen_tail,seen_head,advertised} <= {native_tail[bank],native_head[bank],native_head[bank]};
                end else if (usable) begin
                    {seen_tail,seen_head} <= {native_tail[bank],native_head[bank]};
                    advertised <= choose ? native_tail[bank] : first;
                end else if (current && !consistent) begin
                    faulted <= 1;
                end

                if (reconfigure) begin
                    {mode,minimum,maximum,target,delay_limit,vector} <=
                        {note_cfg_mode,note_cfg_min,note_cfg_max,note_cfg_min,note_cfg_delay,note_cfg_vector};
                end else if (epoch_step[bank]) begin
                    target <= minimum;
                end else if (usable && mode == ADAPTIVE && released != 0) begin
                    if (released < 32'(minimum))
                        target <= minimum;
                    else if (released > 32'(maximum))
                        target <= maximum;
                    else
                        target <= COUNT_W'(released);
                end
            end
        end

        for (genvar slot = 0; slot < DEPTH; slot++) begin : age_slot
            wire [RING_LOG-1:0] from_head = RING_LOG'(slot)-native_head[bank][RING_LOG-1:0];
            wire resident = 32'(from_head) < occupancy;
            wire arriving = retired == 1 && seen_tail[RING_LOG-1:0] == RING_LOG'(slot);
            always_ff @(posedge clk) begin
                if (reset || epoch_step[bank])
                    ages[slot] <= '0;
                else if (usable) begin
                    if (!resident || arriving)
                        ages[slot] <= '0;
                    else if (!(&ages[slot]))
                        ages[slot] <= ages[slot]+1'b1;
                end
            end
        end

`ifdef FORMAL_CQ_NOTIFY
        logic started = 0;
        always @(posedge clk) begin
            started <= 1;
            if (started && !reset && $past(!reset)) begin
                if (mode != OFF)
                    assert(target != 0 && target >= minimum && target <= maximum);
                if (eligible[bank])
                    assert(new_count != 0 && new_count <= occupancy && occupancy <= DEPTH);
                if ($past(choose))
                    assert(advertised == $past(native_tail[bank]));
                if ($past(current && !consistent))
                    assert(faulted);
                if ($past(faulted && !epoch_step[bank]))
                    assert(faulted && !eligible[bank]);
                if ($past(exhausted))
                    assert(exhausted && !eligible[bank] && epoch == $past(epoch));
                if ($past(epoch_step[bank] && (&epoch)))
                    assert(exhausted && epoch == $past(epoch));
            end
        end
`endif
    end

`ifdef FORMAL_CQ_NOTIFY
    localparam integer NOTE_W = BANK_W+EPOCH_W+16+3+96+3*COUNT_W+AGE_W;
    wire [NOTE_W-1:0] whole_note = {note_bank,note_epoch,note_vector,note_reason,note_head,
        note_first,note_tail,note_count,note_unreturned,note_age,note_threshold};
    logic started = 0;
    always @(posedge clk) begin
        started <= 1;
        if (!started)
            assume(reset);
        if (reset)
            assert(!note_valid && !note_cfg_ready);
        if (started && !reset && $past(!reset)) begin
            if ($past(note_valid && !note_ready))
                assert(note_valid && whole_note == $past(whole_note));
            if (note_valid) begin
                assert(note_count != 0 && note_count <= note_unreturned && note_unreturned <= DEPTH);
                assert(note_tail-note_first == 32'(note_count) && note_tail-note_head == 32'(note_unreturned));
                assert(note_reason != 0);
            end
            if ($past(produce))
                assert(note_valid && note_bank == $past(selected));
        end
    end
`endif
endmodule

`default_nettype wire
