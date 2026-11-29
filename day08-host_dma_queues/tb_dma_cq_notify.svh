    localparam integer NOTE_COUNT_W = RING_LOG+1;
    localparam integer NOTE_AGE_W = 8;
    localparam integer NOTE_EPOCH_W = 4;
    logic note_cfg_valid = 0, note_ready = 0;
    logic [BANK_W-1:0] note_cfg_bank;
    logic [1:0] note_cfg_mode;
    logic [NOTE_COUNT_W-1:0] note_cfg_min,note_cfg_max;
    logic [NOTE_AGE_W-1:0] note_cfg_delay;
    logic [15:0] note_cfg_vector;
    wire note_cfg_ready,note_cfg_error,note_valid;
    wire [BANK_W-1:0] note_bank;
    wire [NOTE_EPOCH_W-1:0] note_epoch;
    wire [15:0] note_vector;
    wire [2:0] note_reason;
    wire [31:0] note_head,note_first,note_tail;
    wire [NOTE_COUNT_W-1:0] note_count,note_unreturned,note_threshold;
    wire [NOTE_AGE_W-1:0] note_age;
    wire [BANKS-1:0][NOTE_EPOCH_W-1:0] current_epoch;
    wire [BANKS-1:0] configuring,epoch_exhausted,cursor_fault;
    integer notify_phase = 0, notify_transfers = 0;
    wire [31:0] observed_cq0 = inspect_cq_tail[0];
    wire [31:0] observed_head0 = inspect_cq_head[0];
    wire [31:0] observed_head1 = inspect_cq_head[1];
    wire [31:0] observed_cq1 = inspect_cq_tail[1];
    wire [NOTE_EPOCH_W-1:0] observed_epoch0 = current_epoch[0];
    wire [NOTE_COUNT_W-1:0] observed_threshold0 = observer.broker.queue[0].target;
    localparam integer NOTE_BITS = BANK_W+NOTE_EPOCH_W+16+3+96+3*NOTE_COUNT_W+NOTE_AGE_W;
    wire [NOTE_BITS-1:0] note_packet = {note_bank,note_epoch,note_vector,note_reason,note_head,note_first,
                                       note_tail,note_count,note_unreturned,note_age,note_threshold};

    dma_banked_cq_notify #(.BANKS(BANKS),.RING_LOG(RING_LOG),
        .AGE_W(NOTE_AGE_W),.EPOCH_W(NOTE_EPOCH_W)) observer (
        .native_enabled(inspect_enabled),.native_head(inspect_cq_head),.native_tail(inspect_cq_tail),
        .native_cfg_valid(cfg_valid),.native_cfg_ready(cfg_ready),.native_cfg_bank(cfg_bank),
        .native_cfg_ack(cfg_ack),.native_cfg_ok(cfg_ok),.*
    );

    bit note_stalled = 0;
    logic [NOTE_BITS-1:0] note_held;
    always @(posedge clk) begin
        if (reset) begin
            note_stalled = 0;
            notify_transfers = 0;
        end else begin
            if (note_stalled && (!note_valid || note_packet !== note_held))
                $fatal(1,"MSI-style report changed while stalled");
            if (note_valid && note_ready)
                notify_transfers++;
            note_stalled = note_valid && !note_ready;
            note_held = note_packet;
        end
    end

    task automatic notification_policy(
        input integer bank_id, mode, minimum, maximum, delay, input logic [15:0] vector
    );
        @(negedge clk);
        note_cfg_valid = 1;
        note_cfg_bank = BANK_W'(bank_id);
        note_cfg_mode = 2'(mode);
        note_cfg_min = NOTE_COUNT_W'(minimum);
        note_cfg_max = NOTE_COUNT_W'(maximum);
        note_cfg_delay = NOTE_AGE_W'(delay);
        note_cfg_vector = vector;
        do @(posedge clk); while (!note_cfg_ready);
        @(negedge clk);
        note_cfg_valid = 0;
        if (note_cfg_error)
            $fatal(1,"native notification fixture policy was rejected");
    endtask

    task automatic consume_notification;
        @(negedge clk);
        note_ready = 1;
        @(negedge clk);
        note_ready = 0;
    endtask

    task automatic notification_fixture;
        logic [NOTE_BITS-1:0] retained;
        if (BANKS < 3 || SLOTS < 8)
            $fatal(1,"notification fixture requires three native banks and at least eight slots");
        apply_reset();
        enable_all();
        notification_policy(0,2,2,5,100,16'h4000);
        notification_policy(1,1,6,6,55,16'h4001);
        notification_policy(BULK,1,1,1,0,16'h4002);
        notify_phase = 1;
        for (integer item = 0; item < 3; item++)
            prepare(0,3,0,16'(16'h7000+item),0,0,64'(item),0,0);
        block_write_response = 1;
        publish(0);
        while (!memory.write_response_wait) @(negedge clk);
        repeat (14) begin
            @(negedge clk);
            if (note_valid || inspect_cq_tail[0] !== base_seed(0))
                $fatal(1,"speculatively written CQ caused a report before successful B");
        end
        notify_phase = 2;
        block_write_response = 0;
        while (!note_valid) @(negedge clk);
        if (note_bank != 0 || note_epoch != 1 || note_vector != 16'h4000 || note_reason != 3'b001 ||
            note_head !== base_seed(0) || note_first !== base_seed(0) ||
            note_tail !== base_seed(0)+2 || note_count != 2 || note_unreturned != 2 || note_threshold != 2)
            $fatal(1,"first CQ batch report did not match committed cursors");
        retained = note_packet;
        notify_phase = 3;
        await_retire(0,base_seed(0)+3);
        doorbell(0,issued[0],inspect_cq_tail[0],1);
        repeat (2) @(negedge clk);
        if (observer.broker.queue[0].target != 3 || note_packet !== retained)
            $fatal(1,"adaptive threshold ignored actual returned credit or changed a held report");

        prepare(BULK,3,0,16'h7004,0,0,4,0,0);
        publish(BULK);
        await_retire(BULK,base_seed(BULK)+1);
        if (!observer.broker.eligible[BULK])
            @(negedge clk);
        if (!observer.broker.eligible[BULK])
            $fatal(1,"eligible peer did not wait behind the held report");
        doorbell(BULK,issued[BULK],inspect_cq_tail[BULK],1);
        configure(0,1,sq_base(0),cq_base(0),payload_base(0),payload_base(0)+64'h1200,1);
        while (current_epoch[0] != 2) @(negedge clk);
        if (note_packet !== retained || !note_valid || observer.broker.queue[0].target != 2)
            $fatal(1,"CQ incarnation cut did not preserve the old in-flight report");
        notify_phase = 4;
        consume_notification();
        repeat (4) @(negedge clk);
        if (note_valid || notify_transfers != 1)
            $fatal(1,"polling and release failed to suppress an unreported peer");

        prepare(1,3,0,16'h7005,0,0,5,0,0);
        prepare(1,3,0,16'h7006,0,0,6,0,0);
        publish(1);
        await_retire(1,base_seed(1)+2);
        doorbell(1,issued[1],base_seed(1)+1,1);
        notify_phase = 5;
        repeat (18) begin
            @(negedge clk);
            if (note_valid)
                $fatal(1,"released oldest slot continued to trigger the timer");
        end
        while (!note_valid) @(negedge clk);
        if (note_bank != 1 || note_epoch != 1 || note_reason != 3'b010 || note_age != 55 ||
            note_first !== base_seed(1)+1 || note_head !== base_seed(1)+1 ||
            note_tail !== 0 || note_count != 1 || note_unreturned != 1)
            $fatal(1,"timeout did not target the aged, unreturned suffix across wrap");
        notify_phase = 6;
        // A rejected native reconfiguration never starts a new incarnation.
        configure(1,1,sq_base(1),cq_base(1),payload_base(1),payload_base(1)+64'h1200,0);
        if (current_epoch[1] != 1)
            $fatal(1,"failed native configuration changed the report generation");
        consume_notification();
        doorbell(1,issued[1],inspect_cq_tail[1],1);
        if (|cursor_fault || |epoch_exhausted || notify_transfers != 2)
            $fatal(1,"native notification fixture ended with inconsistent observations");
        $display("PASS native CQ notification: commit-on-B, adaptive release, polling suppression, suffix timeout, epoch cut");
    endtask
