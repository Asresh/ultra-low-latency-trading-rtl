`timescale 1ns/1ps
`default_nettype none

// One serialized register write and one independent register read. The native
// request pins connect directly to banked_host_dma and dma_banked_cq_notify.
module dma_axil_control #(
    parameter integer BANKS = 3,
    parameter integer RING_LOG = 3,
    parameter integer AGE_W = 16,
    parameter integer EPOCH_W = 16,
    localparam integer BANK_W = BANKS > 1 ? $clog2(BANKS) : 1,
    localparam integer COUNT_W = RING_LOG+1
) (
    input wire clk,
    input wire reset,
    input wire axil_awvalid,
    output wire axil_awready,
    input wire [16:0] axil_awaddr,
    input wire [2:0] axil_awprot,
    input wire axil_wvalid,
    output wire axil_wready,
    input wire [31:0] axil_wdata,
    input wire [3:0] axil_wstrb,
    output wire axil_bvalid,
    input wire axil_bready,
    output logic [1:0] axil_bresp,
    input wire axil_arvalid,
    output wire axil_arready,
    input wire [16:0] axil_araddr,
    input wire [2:0] axil_arprot,
    output wire axil_rvalid,
    input wire axil_rready,
    output logic [31:0] axil_rdata,
    output logic [1:0] axil_rresp,

    output wire cfg_valid,
    input wire cfg_ready,
    output wire [BANK_W-1:0] cfg_bank,
    output wire cfg_enable,
    output wire [63:0] cfg_submission_base,
    output wire [63:0] cfg_completion_base,
    output wire [63:0] cfg_payload_low,
    output wire [63:0] cfg_payload_high,
    output wire [31:0] cfg_seed,
    output wire [7:0] cfg_irq_batch,
    output wire [31:0] cfg_irq_delay,
    input wire cfg_ack,
    input wire cfg_ok,

    output wire host_valid,
    input wire host_ready,
    output wire [BANK_W-1:0] host_bank,
    output wire [31:0] host_submit_tail,
    output wire [31:0] host_complete_head,
    input wire host_ack,
    input wire host_ok,

    output wire note_cfg_valid,
    input wire note_cfg_ready,
    output wire [BANK_W-1:0] note_cfg_bank,
    output wire [1:0] note_cfg_mode,
    output wire [COUNT_W-1:0] note_cfg_min,
    output wire [COUNT_W-1:0] note_cfg_max,
    output wire [AGE_W-1:0] note_cfg_delay,
    output wire [15:0] note_cfg_vector,
    input wire note_cfg_error,

    input wire [BANKS-1:0] inspect_enabled,
    input wire [BANKS-1:0][31:0] inspect_sq_head,
    input wire [BANKS-1:0][31:0] inspect_sq_tail,
    input wire [BANKS-1:0][31:0] inspect_cq_head,
    input wire [BANKS-1:0][31:0] inspect_cq_tail,
    input wire [BANKS-1:0][7:0] inspect_irq_backlog,
    input wire [BANKS-1:0] irq,
    output wire [BANKS-1:0] irq_ack,
    input wire [BANKS-1:0] busy,
    input wire [BANKS-1:0][1:0] fatal_code,
    input wire axi_read_quarantined,
    input wire axi_write_quarantined,
    input wire [BANKS-1:0][63:0] cycles,
    input wire [BANKS-1:0][31:0] completed,
    input wire [BANKS-1:0][31:0] rejected,
    input wire [BANKS-1:0][63:0] pull_bytes,
    input wire [BANKS-1:0][63:0] push_bytes,
    input wire [BANKS-1:0][EPOCH_W-1:0] current_epoch,
    input wire [BANKS-1:0] epoch_exhausted,
    input wire [BANKS-1:0] cursor_fault
);
    localparam logic [1:0] OKAY = 2'b00, SLVERR = 2'b10, DECERR = 2'b11;
    localparam logic [5:0]
        CFG = 6'h0b, BELL = 6'h0e, NOTE = 6'h13, SNAP = 6'h14,
        GENERATION = 6'h15, SNAP_GENERATION = 6'h16, SNAP_FLAGS = 6'h17,
        SNAP_SQ_HEAD = 6'h18, SNAP_SQ_TAIL = 6'h19, SNAP_CQ_HEAD = 6'h1a,
        SNAP_CQ_TAIL = 6'h1b, SNAP_EPOCH = 6'h1c, SNAP_COMPLETED = 6'h1d,
        SNAP_REJECTED = 6'h1e, SNAP_CYCLES_LO = 6'h1f, SNAP_CYCLES_HI = 6'h20,
        SNAP_PULL_LO = 6'h21, SNAP_PULL_HI = 6'h22, SNAP_PUSH_LO = 6'h23,
        SNAP_PUSH_HI = 6'h24, SNAP_VALID = 6'h25, IRQ_ACK = 6'h26;
    localparam logic [31:0] COUNT_MASK = 32'hffffffff >> (32-COUNT_W);
    localparam logic [31:0] AGE_MASK = 32'hffffffff >> (32-AGE_W);

    typedef enum logic [2:0] {
        COLLECT, ISSUE_CFG, WAIT_CFG, ISSUE_BELL, WAIT_BELL, ISSUE_NOTE, WAIT_NOTE, RESPOND
    } write_state_t;
    typedef struct packed {
        logic [31:0] generation, flags, sq_head, sq_tail, cq_head, cq_tail, epoch;
        logic [31:0] completed, rejected;
        logic [63:0] cycles, pull_bytes, push_bytes;
    } snapshot_t;

    write_state_t state;
    logic aw_pending, w_pending, r_pending;
    logic [16:0] write_address;
    logic [31:0] write_data;
    logic [3:0] write_strobe;
    logic [BANKS-1:0] snapshot_valid;
    logic [31:0] generation [0:BANKS-1];
    logic [31:0] staging [0:BANKS-1][0:18];
    snapshot_t snapshots [0:BANKS-1];

    wire [BANK_W-1:0] write_bank = write_address[8 +: BANK_W];
    wire [5:0] write_word = write_address[7:2];
    wire write_bank_mapped = !write_address[16] && write_address[1:0] == 0 &&
                             9'({1'b0,write_address[15:8]}) < 9'(BANKS);
    wire [BANK_W-1:0] read_bank = axil_araddr[8 +: BANK_W];
    wire [5:0] read_word = axil_araddr[7:2];
    wire read_bank_mapped = !axil_araddr[16] && axil_araddr[1:0] == 0 &&
                            9'({1'b0,axil_araddr[15:8]}) < 9'(BANKS);
    wire execute = !reset && state == COLLECT && aw_pending && w_pending;
    wire full_write = &write_strobe;
    wire matching_generation = write_data == generation[write_bank];
    wire [31:0] byte_mask = {{8{write_strobe[3]}},{8{write_strobe[2]}},
                             {8{write_strobe[1]}},{8{write_strobe[0]}}};
    wire [31:0] merged_stage = (staging[write_bank][write_word[4:0]] & ~byte_mask) |
                               (write_data & byte_mask);
    logic [31:0] decoded_data;
    logic [1:0] decoded_resp;

    function automatic logic is_staging(input logic [5:0] word_index);
        return word_index < CFG || (word_index > CFG && word_index < BELL) ||
               (word_index > BELL && word_index < NOTE);
    endfunction

    function automatic logic [31:0] stage_mask(input logic [5:0] word_index);
        case (word_index)
            6'h09: return 32'h000000ff;
            6'h0f: return 32'hffff0003;
            6'h10,6'h11: return COUNT_MASK;
            6'h12: return AGE_MASK;
            default: return 32'hffffffff;
        endcase
    endfunction

    initial begin
        if (BANKS < 1 || BANKS > 256 || RING_LOG < 1 || RING_LOG > 8 ||
            AGE_W < 1 || AGE_W > 32 || EPOCH_W < 1 || EPOCH_W > 32)
            $fatal(1,"unsupported AXI-Lite DMA register geometry");
    end

    // Protection reaches the system interconnect; every encoding sees the
    // same register permissions in this endpoint.
    wire unused_protection = ^{axil_awprot,axil_arprot};

    assign axil_awready = !reset && state == COLLECT && !aw_pending;
    assign axil_wready = !reset && state == COLLECT && !w_pending;
    assign axil_bvalid = !reset && state == RESPOND;
    assign axil_arready = !reset && (!r_pending || axil_rready);
    assign axil_rvalid = !reset && r_pending;

    assign cfg_valid = !reset && state == ISSUE_CFG;
    assign cfg_bank = write_bank;
    assign cfg_enable = write_data[0];
    assign cfg_submission_base = {staging[write_bank][1],staging[write_bank][0]};
    assign cfg_completion_base = {staging[write_bank][3],staging[write_bank][2]};
    assign cfg_payload_low = {staging[write_bank][5],staging[write_bank][4]};
    assign cfg_payload_high = {staging[write_bank][7],staging[write_bank][6]};
    assign cfg_seed = staging[write_bank][8];
    assign cfg_irq_batch = staging[write_bank][9][7:0];
    assign cfg_irq_delay = staging[write_bank][10];
    assign host_valid = !reset && state == ISSUE_BELL;
    assign host_bank = write_bank;
    assign host_submit_tail = staging[write_bank][12];
    assign host_complete_head = staging[write_bank][13];
    assign note_cfg_valid = !reset && state == ISSUE_NOTE;
    assign note_cfg_bank = write_bank;
    assign {note_cfg_vector,note_cfg_mode} = {staging[write_bank][15][31:16],staging[write_bank][15][1:0]};
    assign note_cfg_min = staging[write_bank][16][COUNT_W-1:0];
    assign note_cfg_max = staging[write_bank][17][COUNT_W-1:0];
    assign note_cfg_delay = staging[write_bank][18][AGE_W-1:0];

    for (genvar bank = 0; bank < BANKS; bank++) begin : native_irq
        assign irq_ack[bank] = execute && write_bank_mapped && write_word == IRQ_ACK &&
                               write_bank == BANK_W'(bank) && full_write && matching_generation;
    end

    always @* begin
        snapshot_t stored;
        stored = snapshots[read_bank];
        decoded_data = 0;
        decoded_resp = DECERR;
        if (axil_araddr == 17'h10000) begin
            decoded_data = 32'h444d4138;
            decoded_resp = OKAY;
        end else if (axil_araddr == 17'h10004) begin
            decoded_data = {8'(EPOCH_W),8'(AGE_W),4'(RING_LOG),3'b0,9'(BANKS)};
            decoded_resp = OKAY;
        end else if (read_bank_mapped) begin
            decoded_resp = OKAY;
            if (is_staging(read_word)) begin
                decoded_data = staging[read_bank][read_word[4:0]];
            end else begin
                case (read_word)
                    GENERATION: decoded_data = generation[read_bank];
                    SNAP_GENERATION: decoded_data = stored.generation;
                    SNAP_FLAGS: decoded_data = stored.flags;
                    SNAP_SQ_HEAD: decoded_data = stored.sq_head;
                    SNAP_SQ_TAIL: decoded_data = stored.sq_tail;
                    SNAP_CQ_HEAD: decoded_data = stored.cq_head;
                    SNAP_CQ_TAIL: decoded_data = stored.cq_tail;
                    SNAP_EPOCH: decoded_data = stored.epoch;
                    SNAP_COMPLETED: decoded_data = stored.completed;
                    SNAP_REJECTED: decoded_data = stored.rejected;
                    SNAP_CYCLES_LO: decoded_data = stored.cycles[31:0];
                    SNAP_CYCLES_HI: decoded_data = stored.cycles[63:32];
                    SNAP_PULL_LO: decoded_data = stored.pull_bytes[31:0];
                    SNAP_PULL_HI: decoded_data = stored.pull_bytes[63:32];
                    SNAP_PUSH_LO: decoded_data = stored.push_bytes[31:0];
                    SNAP_PUSH_HI: decoded_data = stored.push_bytes[63:32];
                    SNAP_VALID: decoded_data = {31'b0,snapshot_valid[read_bank]};
                    CFG,BELL,NOTE,SNAP,IRQ_ACK: decoded_resp = SLVERR;
                    default: decoded_resp = DECERR;
                endcase
            end
        end
    end

    always_ff @(posedge clk) begin
        if (reset) begin
            {r_pending,axil_rdata,axil_rresp} <= '0;
        end else if (axil_arready) begin
            r_pending <= axil_arvalid;
            if (axil_arvalid)
                {axil_rdata,axil_rresp} <= {decoded_data,decoded_resp};
        end
    end

    wire [31:0] live_flags = {15'b0,irq[write_bank],inspect_irq_backlog[write_bank],
        cursor_fault[write_bank],epoch_exhausted[write_bank],axi_write_quarantined,
        axi_read_quarantined,fatal_code[write_bank],busy[write_bank],inspect_enabled[write_bank]};

    always_ff @(posedge clk) begin
        if (reset) begin
            state <= COLLECT;
            {aw_pending,w_pending,write_address,write_data,write_strobe,axil_bresp,snapshot_valid} <= '0;
            for (integer bank = 0; bank < BANKS; bank++) begin
                generation[bank] <= 0;
                snapshots[bank] <= '0;
                for (integer word_index = 0; word_index <= 18; word_index++)
                    staging[bank][word_index] <= 0;
            end
        end else begin
            case (state)
                COLLECT: begin
                    if (axil_awvalid && axil_awready) begin
                        aw_pending <= 1;
                        write_address <= axil_awaddr;
                    end
                    if (axil_wvalid && axil_wready) begin
                        w_pending <= 1;
                        {write_data,write_strobe} <= {axil_wdata,axil_wstrb};
                    end
                    if (execute) begin
                        {aw_pending,w_pending} <= '0;
                        state <= RESPOND;
                        axil_bresp <= SLVERR;
                        if (!write_bank_mapped) begin
                            if (write_address != 17'h10000 && write_address != 17'h10004)
                                axil_bresp <= DECERR;
                        end else if (is_staging(write_word)) begin
                            if ((merged_stage & ~stage_mask(write_word)) == 0) begin
                                staging[write_bank][write_word[4:0]] <= merged_stage;
                                axil_bresp <= OKAY;
                            end
                        end else begin
                            case (write_word)
                                CFG: if (full_write && write_data <= 1 &&
                                         generation[write_bank] != 32'hffffffff)
                                    state <= ISSUE_CFG;
                                BELL: if (full_write && matching_generation)
                                    state <= ISSUE_BELL;
                                NOTE: if (full_write && write_data == 1)
                                    state <= ISSUE_NOTE;
                                SNAP: if (full_write && write_data == 1) begin
                                    snapshot_valid[write_bank] <= 1;
                                    snapshots[write_bank] <= {
                                        generation[write_bank],live_flags,inspect_sq_head[write_bank],
                                        inspect_sq_tail[write_bank],inspect_cq_head[write_bank],
                                        inspect_cq_tail[write_bank],32'(current_epoch[write_bank]),
                                        completed[write_bank],rejected[write_bank],cycles[write_bank],
                                        pull_bytes[write_bank],push_bytes[write_bank]};
                                    axil_bresp <= OKAY;
                                end
                                IRQ_ACK: if (full_write && matching_generation)
                                    axil_bresp <= OKAY;
                                default: if (write_word < GENERATION || write_word > SNAP_VALID)
                                    axil_bresp <= DECERR;
                            endcase
                        end
                    end
                end
                ISSUE_CFG: if (cfg_ready)
                    state <= WAIT_CFG;
                WAIT_CFG: if (cfg_ack) begin
                    state <= RESPOND;
                    axil_bresp <= cfg_ok ? OKAY : SLVERR;
                    if (cfg_ok) begin
                        generation[write_bank] <= generation[write_bank]+1'b1;
                        staging[write_bank][12] <= cfg_seed;
                        staging[write_bank][13] <= cfg_seed;
                    end
                end
                ISSUE_BELL: if (host_ready)
                    state <= WAIT_BELL;
                WAIT_BELL: if (host_ack) begin
                    state <= RESPOND;
                    axil_bresp <= host_ok ? OKAY : SLVERR;
                end
                ISSUE_NOTE: if (note_cfg_ready)
                    state <= WAIT_NOTE;
                WAIT_NOTE: begin
                    state <= RESPOND;
                    axil_bresp <= note_cfg_error ? SLVERR : OKAY;
                end
                RESPOND: if (axil_bready)
                    state <= COLLECT;
                default: state <= COLLECT;
            endcase
        end
    end
`ifdef FORMAL_AXIL_DMA
    logic proof_started = 0;
    wire cfg_transfer = cfg_valid && cfg_ready;
    wire host_transfer = host_valid && host_ready;
    wire note_transfer = note_cfg_valid && note_cfg_ready;
    wire accept_b = axil_bvalid && axil_bready;
    wire accept_r = axil_rvalid && axil_rready;

    always @(posedge clk) begin
        proof_started <= 1;
        if (!proof_started)
            assume(reset);
        if (reset)
            assert(!(axil_awready || axil_wready || axil_arready || axil_bvalid || axil_rvalid ||
                     cfg_valid || host_valid || note_cfg_valid || |irq_ack));
        if (proof_started && !reset && $past(!reset)) begin
            assert($onehot0({cfg_valid,host_valid,note_cfg_valid}));
            assert($onehot0(irq_ack));
            if (axil_bvalid)
                assert(!axil_awready && !axil_wready && !cfg_valid && !host_valid && !note_cfg_valid);
            if (state == COLLECT && (aw_pending ^ w_pending))
                assert(!axil_bvalid && (axil_awready ^ axil_wready));
            if ($past(axil_bvalid && !axil_bready))
                assert(axil_bvalid && $stable(axil_bresp));
            if ($past(axil_rvalid && !axil_rready))
                assert(axil_rvalid && $stable({axil_rresp,axil_rdata}));
            if ($past(accept_b))
                assert(!axil_bvalid && axil_awready && axil_wready);
            if ($past(accept_r && !axil_arvalid))
                assert(!axil_rvalid);
            if ($past(axil_arvalid && axil_arready))
                assert(axil_rvalid && {axil_rresp,axil_rdata} == $past({decoded_resp,decoded_data}));
            if (cfg_valid)
                assert(write_bank_mapped && write_word == CFG && full_write &&
                       write_data <= 1 && generation[write_bank] != 32'hffffffff);
            if (host_valid)
                assert(write_bank_mapped && write_word == BELL && full_write && matching_generation);
            if (note_cfg_valid)
                assert(write_bank_mapped && write_word == NOTE && full_write && write_data == 1);
            if ($past(cfg_valid && !cfg_ready))
                assert(cfg_valid && $stable({cfg_bank,cfg_enable,cfg_submission_base,cfg_completion_base,
                       cfg_payload_low,cfg_payload_high,cfg_seed,cfg_irq_batch,cfg_irq_delay}));
            if ($past(host_valid && !host_ready))
                assert(host_valid && $stable({host_bank,host_submit_tail,host_complete_head}));
            if ($past(note_cfg_valid && !note_cfg_ready))
                assert(note_cfg_valid && $stable({note_cfg_bank,note_cfg_mode,note_cfg_min,note_cfg_max,
                       note_cfg_delay,note_cfg_vector}));
            if ($past(cfg_transfer))
                assert(state == WAIT_CFG && !axil_bvalid);
            if ($past(host_transfer))
                assert(state == WAIT_BELL && !axil_bvalid);
            if ($past(note_transfer))
                assert(state == WAIT_NOTE && !axil_bvalid);
            if ($past(state == WAIT_CFG && cfg_ack))
                assert(axil_bvalid && axil_bresp == ($past(cfg_ok) ? OKAY : SLVERR));
            if ($past(state == WAIT_BELL && host_ack))
                assert(axil_bvalid && axil_bresp == ($past(host_ok) ? OKAY : SLVERR));
            if ($past(state == WAIT_NOTE))
                assert(axil_bvalid && axil_bresp == ($past(note_cfg_error) ? SLVERR : OKAY));
        end
    end

    for (genvar bank = 0; bank < BANKS; bank++) begin : check_bank
        localparam logic [BANK_W-1:0] KEY = BANK_W'(bank);
        wire advance_generation = state == WAIT_CFG && cfg_ack && cfg_ok && write_bank == KEY;
        wire take_snapshot = execute && write_bank_mapped && write_bank == KEY &&
                             write_word == SNAP && full_write && write_data == 1;

        always @(posedge clk)
            if (proof_started && !reset && $past(!reset)) begin
                if ($past(advance_generation)) begin
                    assert(generation[bank] == $past(generation[bank])+1'b1);
                    assert(staging[bank][12] == $past(cfg_seed) && staging[bank][13] == $past(cfg_seed));
                end else begin
                    assert($stable(generation[bank]));
                end
                if (!$past(take_snapshot)) begin
                    assert($stable(snapshots[bank]));
                    assert($stable(snapshot_valid[bank]));
                end else begin
                    assert(snapshot_valid[bank] && snapshots[bank] ==
                           $past({generation[bank],live_flags,inspect_sq_head[bank],inspect_sq_tail[bank],
                                  inspect_cq_head[bank],inspect_cq_tail[bank],32'(current_epoch[bank]),
                                  completed[bank],rejected[bank],cycles[bank],pull_bytes[bank],push_bytes[bank]}));
                end
                if ($past(generation[bank]) == 32'hffffffff)
                    assert(generation[bank] == 32'hffffffff);
            end
    end
`endif
endmodule

`default_nettype wire
