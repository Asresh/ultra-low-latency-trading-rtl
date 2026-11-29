`timescale 1ns/1ps
`default_nettype none

// Validate the canonical MSN1 rows while the old table remains available.
module mold_book_restore #(
    parameter integer SLOTS = 3,
    parameter integer EPOCH_W = 16,
    parameter integer ORDERS = 8,
    parameter integer MAX_ROWS = 2*ORDERS,
    localparam integer KEY_W = $clog2(SLOTS+1),
    localparam integer COUNT_W = $clog2(MAX_ROWS+2),
    localparam integer ORDER_W = ORDERS > 1 ? $clog2(ORDERS) : 1,
    localparam integer SIZE_W = $clog2(ORDERS+1)
) (
    input wire clk, rst,
    input wire publish_enable,
    input wire prior_seeded,
    input wire [EPOCH_W-1:0] prior_epoch,

    input wire restore_valid,
    output wire restore_ready,
    input wire [1:0] restore_kind,
    input wire [31:0] restore_id,
    input wire [KEY_W-1:0] restore_slot,
    input wire [EPOCH_W-1:0] restore_epoch,
    input wire [63:0] restore_sequence,
    input wire [COUNT_W-1:0] restore_count, restore_index,
    input wire [31:0] restore_crc,
    input wire [127:0] restore_word,

    output wire prepared_valid,
    input wire prepared_ready,
    output logic [31:0] prepared_id,
    output wire prepared_ok,

    output wire stage_active,
    output logic [2:0] stage_error,
    output logic [31:0] unexpected_restore,
    output wire stage_clear, stage_write, stage_publish,
    output logic [KEY_W-1:0] stage_slot,
    output logic [EPOCH_W-1:0] stage_epoch,
    output logic [63:0] stage_sequence,
    output wire [SIZE_W-1:0] stage_size,
    output wire [ORDER_W-1:0] stage_index,
    output wire [151:0] stage_order
);
    typedef enum logic [1:0] {IDLE, COLLECT, REPLY, TERMINAL} phase_t;
    localparam logic [1:0] HEADER = 0, ROW = 1, COMMIT = 2, ABORT = 3;
    localparam logic [2:0] OK = 0, BAD_HEADER = 1, BAD_ROW = 2,
                           BAD_KEY = 3, BAD_VALUE = 4, BAD_CRC = 5;
    phase_t state;
    logic [COUNT_W-1:0] promised, received;
    logic [31:0] declared_crc, running_crc;
    logic [63:0] prev_ref;
    logic [15:0] prev_locate;
    logic [7:0] prev_side;
    logic [2:0] header_error, row_error;

    wire fire = restore_valid && restore_ready;
    wire header_fire = fire && state == IDLE && restore_kind == HEADER;
    wire row_fire = fire && state == COLLECT;
    wire terminal_fire = fire && state == TERMINAL;
    wire owned = restore_id == prepared_id && restore_slot == stage_slot &&
                 restore_epoch == stage_epoch;
    wire same_image = owned && restore_sequence == stage_sequence &&
                      restore_count == promised && restore_crc == declared_crc;
    wire terminal_kind = restore_kind == COMMIT || restore_kind == ABORT;
    wire clean_terminal = same_image && restore_index == 0 && restore_word == 0 && terminal_kind;
    wire held_commit = state == TERMINAL && owned && clean_terminal &&
                       restore_kind == COMMIT && stage_error == OK;
    wire [COUNT_W-1:0] next_row = received + 1'b1;
    wire image_complete = next_row == promised;
    wire key_word = !received[0];
    wire [31:0] crc_next = crc_row(running_crc,restore_word);

    assign stage_active = !rst && state != IDLE;
    assign prepared_valid = !rst && state == REPLY;
    assign prepared_ok = stage_error == OK;
    assign restore_ready = !rst && state != REPLY && (!held_commit || publish_enable);
    assign stage_clear = header_fire && header_error == OK;
    assign stage_write = row_fire && !key_word && stage_error == OK && row_error == OK;
    assign stage_publish = terminal_fire && held_commit;
    assign stage_size = SIZE_W'(promised >> 1);
    assign stage_index = ORDER_W'(received >> 1);
    assign stage_order = {prev_ref,prev_locate,prev_side,restore_word[31:0],restore_word[63:32]};

    `include "mold_snapshot_crc.svh"

    always @* begin
        header_error = OK;
        if (restore_id == 0 || int'(restore_slot) >= SLOTS || restore_epoch == 0 ||
            (prior_seeded && restore_epoch <= prior_epoch) || restore_index != 0 ||
            restore_word != 0 || restore_count[0] || int'(restore_count) > MAX_ROWS ||
            int'(restore_count) > 2*ORDERS)
            header_error = BAD_HEADER;
        else if (restore_count == 0 && restore_crc != 0)
            header_error = BAD_CRC;

        row_error = OK;
        if (restore_kind != ROW || !same_image || restore_index != received)
            row_error = BAD_ROW;
        else if (key_word) begin
            if (restore_word[127:88] != 0 || restore_word[63:0] <= prev_ref ||
                (restore_word[87:80] != "B" && restore_word[87:80] != "S"))
                row_error = BAD_KEY;
        end else if (restore_word[127:64] != 0 || restore_word[63:32] == 0 ||
                     restore_word[31:0] == 0)
            row_error = BAD_VALUE;
        if (row_error == OK && image_complete && ~crc_next != declared_crc)
            row_error = BAD_CRC;
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            state <= IDLE;
            stage_slot <= 0;
            stage_epoch <= 0;
            stage_sequence <= 0;
            stage_error <= OK;
            prepared_id <= 0;
            promised <= 0;
            received <= 0;
            declared_crc <= 0;
            running_crc <= '1;
            prev_ref <= 0;
            prev_locate <= 0;
            prev_side <= 0;
            unexpected_restore <= 0;
        end else begin
            if (header_fire) begin
                if (restore_count == 0) state <= REPLY;
                else state <= COLLECT;
                stage_slot <= restore_slot;
                stage_epoch <= restore_epoch;
                stage_sequence <= restore_sequence;
                stage_error <= header_error;
                prepared_id <= restore_id;
                promised <= restore_count;
                received <= 0;
                declared_crc <= restore_crc;
                running_crc <= '1;
                prev_ref <= 0;
            end else if (row_fire) begin
                received <= next_row;
                running_crc <= crc_next;
                if (stage_error == OK)
                    stage_error <= row_error;
                if (key_word && stage_error == OK && row_error == OK) begin
                    prev_ref <= restore_word[63:0];
                    prev_locate <= restore_word[79:64];
                    prev_side <= restore_word[87:80];
                end
                if (image_complete)
                    state <= REPLY;
            end else if (prepared_valid && prepared_ready) begin
                state <= TERMINAL;
            end else if (terminal_fire && owned && terminal_kind) begin
                state <= IDLE;
            end

            if (fire && ((state == IDLE && !header_fire) ||
                         (state == TERMINAL && !clean_terminal) ||
                         (row_fire && row_error == BAD_ROW)) && !(&unexpected_restore))
                unexpected_restore <= unexpected_restore + 1'b1;
        end
    end

`ifdef FORMAL_BOOK
    logic started = 0;
    always @(posedge clk) begin
        started <= 1;
        if (!started)
            assume(rst);
        if (started && !$past(rst) && !rst) begin
            if ($past(prepared_valid && !prepared_ready)) begin
                assert(prepared_valid);
                assert($stable({prepared_id,prepared_ok,stage_error}));
            end
            if (stage_publish) begin
                assert(prepared_ok && terminal_fire && clean_terminal && publish_enable);
                assert(received == promised && ~running_crc == declared_crc);
                assert(int'(stage_slot) < SLOTS && int'(stage_size) <= ORDERS);
            end
            if (stage_write) begin
                assert(int'(stage_index) < ORDERS);
                assert(stage_order[151:88] != 0 && stage_order[63:32] != 0 &&
                       stage_order[31:0] != 0);
            end
        end
    end
`endif
endmodule

`default_nettype wire
