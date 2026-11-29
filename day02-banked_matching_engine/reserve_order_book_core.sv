`timescale 1ns/1ps
`default_nettype none
`include "reserve_codes.svh"

// Single-clock reserve book. Dense age ranks keep priority exact with no
// deadline on how long an order can remain live.
module reserve_order_book_core #(
    parameter integer PRICE_LEVELS = 12,
    parameter integer ORDER_SLOTS = 12,
    parameter integer QTY_W = 16,
    parameter integer OWNER_W = 8,
    parameter bit ENABLE_OCO = 1'b0,
    localparam integer PRICE_W = $clog2(PRICE_LEVELS + 1),
    localparam integer ID_W = $clog2(ORDER_SLOTS + 1),
    localparam integer SUM_W = QTY_W + ID_W,
    localparam integer COMMAND_W = 8 + ID_W + PRICE_W + 3*QTY_W + OWNER_W,
    localparam integer RESULT_W = 11 + ID_W + PRICE_W + 5*QTY_W
                                + OWNER_W + 2*SUM_W + ID_W
) (
    input  wire                  clk,
    input  wire                  rst,
    input  wire                  s_valid,
    output wire                  s_ready,
    input  wire [COMMAND_W-1:0]  s_command,
    output wire                  m_valid,
    input  wire                  m_ready,
    output wire [RESULT_W-1:0]   m_result,

    input  wire cohort_apply, cohort_discard,
    output wire cohort_ready, cohort_open
);
    localparam integer ADDR_W = ORDER_SLOTS > 1 ? $clog2(ORDER_SLOTS) : 1;
    logic [ORDER_SLOTS-1:0] live;
    logic [ID_W-1:0] live_count;
    logic [ID_W-1:0] age [0:ORDER_SLOTS-1];
    logic side [0:ORDER_SLOTS-1];
    logic [PRICE_W-1:0] price [0:ORDER_SLOTS-1];
    logic [QTY_W-1:0] total [0:ORDER_SLOTS-1];
    logic [QTY_W-1:0] visible [0:ORDER_SLOTS-1];
    logic [QTY_W-1:0] peak [0:ORDER_SLOTS-1];
    logic [OWNER_W-1:0] owner [0:ORDER_SLOTS-1];
    logic [ORDER_SLOTS-1:0] paired, staged_paired;
    logic [ADDR_W-1:0] companion [0:ORDER_SLOTS-1];
    logic [ADDR_W-1:0] staged_companion [0:ORDER_SLOTS-1];
    logic oco_pending;
    logic [ID_W-1:0] oco_retired_id, oco_filled_id;
    logic oco_retired_side;
    logic [PRICE_W-1:0] oco_retired_price;
    logic [QTY_W-1:0] oco_retired_total, oco_retired_visible, oco_retired_peak;
    logic [OWNER_W-1:0] oco_retired_owner;
    logic import_open, strict_pairs;
    logic [ID_W-1:0] staged_links, expected_links;
    wire pair_image_complete = !strict_pairs || staged_links == expected_links;
    logic [ID_W-1:0] staged_count, staged_expected, snapshot_rank;
    logic [ID_W-1:0] bulk_count, bulk_cursor;
    logic [SUM_W-1:0] bulk_total, bulk_visible;
    logic [ORDER_SLOTS-1:0] staged_live;
    logic [ID_W-1:0] staged_age [0:ORDER_SLOTS-1];
    logic staged_side [0:ORDER_SLOTS-1];
    logic [PRICE_W-1:0] staged_price [0:ORDER_SLOTS-1];
    logic [QTY_W-1:0] staged_total [0:ORDER_SLOTS-1];
    logic [QTY_W-1:0] staged_visible [0:ORDER_SLOTS-1];
    logic [QTY_W-1:0] staged_peak [0:ORDER_SLOTS-1];
    logic [OWNER_W-1:0] staged_owner [0:ORDER_SLOTS-1];

    logic active, first_event;
    logic [2:0] operation;
    logic [1:0] tif, stp;
    logic command_side;
    logic [ID_W-1:0] id;
    logic [PRICE_W-1:0] limit_price;
    logic [QTY_W-1:0] remaining, display_peak, import_visible;
    logic [OWNER_W-1:0] account;
    wire [ADDR_W-1:0] slot = ADDR_W'(id);

    logic have_maker;
    logic [ADDR_W-1:0] maker;
    logic [SUM_W-1:0] crossing_depth;
    logic [SUM_W-1:0] level_total, level_visible;
    logic [ID_W-1:0] level_orders;
    logic staged_crosses;
    logic [ADDR_W-1:0] snapshot_slot;
    logic bulk_found;
    logic [ADDR_W-1:0] bulk_slot;

    function automatic logic crosses_limit(
        input logic taker_side,
        input logic [PRICE_W-1:0] limit,
        input logic maker_side,
        input logic [PRICE_W-1:0] maker_price
    );
        crosses_limit = (maker_side != taker_side) &&
            (taker_side ? maker_price >= limit : maker_price <= limit);
    endfunction

    function automatic logic in_scope(
        input logic [1:0] filter,
        input logic row_side, requested_side,
        input logic [PRICE_W-1:0] row_price, requested_price
    );
        case (filter)
            `RM_SCOPE_OWNER: in_scope = 1'b1;
            `RM_SCOPE_SIDE: in_scope = row_side == requested_side;
            `RM_SCOPE_LEVEL: in_scope = row_side == requested_side && row_price == requested_price;
            default: in_scope = row_side == requested_side &&
                (requested_side ? row_price <= requested_price : row_price >= requested_price);
        endcase
    endfunction

    wire bulk_fields_valid = id == 0 && remaining == 0 && display_peak == 0 && import_visible == 0 &&
        (stp != `RM_SCOPE_OWNER || !command_side) &&
        (stp > `RM_SCOPE_SIDE || limit_price == 0);
    wire keeps_priority = price[slot] == limit_price && peak[slot] == display_peak &&
        remaining <= total[slot];

    function automatic logic [QTY_W-1:0] open_slice(
        input logic [QTY_W-1:0] balance, maximum_display
    );
        open_slice = maximum_display == '0 || balance < maximum_display
            ? balance : maximum_display;
    endfunction

    localparam integer PAIR_ARG_W = PRICE_W+3*QTY_W;
    wire [PAIR_ARG_W-1:0] pair_argument = {limit_price,remaining,display_peak,import_visible};
    wire [ID_W-1:0] requested_peer = ID_W'(pair_argument);
    wire peer_in_range = requested_peer < ID_W'(ORDER_SLOTS);
    wire [ADDR_W-1:0] peer_slot = peer_in_range ? ADDR_W'(requested_peer) : '0;
    wire count_pairs_on_begin = ENABLE_OCO && stp == `RM_IMPORT_PAIR_COUNT;
    wire oco_command = operation == `RM_MANAGE && tif == `RM_OCO;
    wire editing_stage = stp == `RM_OCO_STAGE;
    wire creating_pair = stp == `RM_OCO_LINK || editing_stage;
    wire remove_pair = stp == `RM_OCO_REMOVE;
    wire oco_id_present = editing_stage ? staged_live[slot] : live[slot];
    wire oco_id_paired = editing_stage ? staged_paired[slot] : paired[slot];
    wire oco_peer_present = editing_stage ? staged_live[peer_slot] : live[peer_slot];
    wire oco_peer_paired = editing_stage ? staged_paired[peer_slot] : paired[peer_slot];
    wire [OWNER_W-1:0] oco_id_owner = editing_stage ? staged_owner[slot] : owner[slot];
    wire [OWNER_W-1:0] oco_peer_owner = editing_stage ? staged_owner[peer_slot] : owner[peer_slot];
    wire [ADDR_W-1:0] managed_peer = creating_pair ? peer_slot : companion[slot];
    wire [ADDR_W-1:0] maker_peer = companion[maker];
    wire will_trigger = ENABLE_OCO && paired[maker];

    initial begin
        if (ENABLE_OCO && PAIR_ARG_W < ID_W)
            $fatal(1,"OCO command fields cannot encode companion IDs");
    end

    function automatic logic precedes(
        input logic [ADDR_W-1:0] left, right
    );
        precedes = price[left] == price[right] ? age[left] < age[right] :
                   command_side ? price[left] > price[right] : price[left] < price[right];
    endfunction

    function automatic logic discarded_from_fok(
        input logic [ADDR_W-1:0] candidate, peer,
        input logic linked
    );
        discarded_from_fok = ENABLE_OCO && linked &&
            crosses_limit(command_side,limit_price,side[peer],price[peer]) && precedes(peer,candidate);
    endfunction

    // Price prevails before age. FOK accumulates total, so hidden reserve
    // participates in preflight and is exposed in slices during execution.
    always @* begin : scan_live_orders
        logic better_price;
        have_maker = 1'b0;
        maker = '0;
        crossing_depth = '0;
        level_total = '0;
        level_visible = '0;
        level_orders = '0;
        staged_crosses = 1'b0;
        snapshot_slot = '0;
        bulk_found = 1'b0;
        bulk_slot = '0;
        for (integer i = 0; i < ORDER_SLOTS; i = i + 1) begin
            better_price = command_side ? price[i] > price[maker] : price[i] < price[maker];
            if (live[i]) begin
                if (age[i] == snapshot_rank)
                    snapshot_slot = ADDR_W'(i);
                if (owner[i] == account && in_scope(stp, side[i], command_side, price[i], limit_price) &&
                    (tif != `RM_MASS_PREVIEW || age[i] >= bulk_cursor) &&
                    (!bulk_found || age[i] < age[bulk_slot])) begin
                    bulk_found = 1'b1;
                    bulk_slot = ADDR_W'(i);
                end
                if (side[i] == command_side && price[i] == limit_price) begin
                    level_total = level_total + SUM_W'(total[i]);
                    level_visible = level_visible + SUM_W'(visible[i]);
                    level_orders = level_orders + 1'b1;
                end
                if (crosses_limit(command_side, limit_price, side[i], price[i])) begin
                    if ((stp != `RM_STP_MAKER || owner[i] != account) && !discarded_from_fok(ADDR_W'(i),companion[i],paired[i]))
                        crossing_depth = crossing_depth + SUM_W'(total[i]);
                    if (!have_maker || better_price ||
                        (price[i] == price[maker] && age[i] < age[maker])) begin
                        have_maker = 1'b1;
                        maker = ADDR_W'(i);
                    end
                end
            end
            if (staged_live[i] &&
                crosses_limit(command_side, limit_price, staged_side[i], staged_price[i]))
                staged_crosses = 1'b1;
        end
    end

    wire self_match = owner[maker] == account && stp != `RM_STP_NONE;
    wire [QTY_W-1:0] fill_size = remaining < visible[maker] ? remaining : visible[maker];
    wire [QTY_W-1:0] maker_total_after = total[maker] - fill_size;
    wire [QTY_W-1:0] slice_after = visible[maker] - fill_size;
    wire refresh = slice_after == '0 && maker_total_after != '0;

    logic [3:0] event_kind, reason;
    logic event_last, event_side, event_refresh;
    logic [ID_W-1:0] event_maker, event_count;
    logic [PRICE_W-1:0] event_price;
    logic [QTY_W-1:0] event_qty, event_remaining, event_total, event_visible, event_peak;
    logic [OWNER_W-1:0] event_owner;
    logic [SUM_W-1:0] event_level_total, event_level_visible;

    assign cohort_open = !rst && !active && import_open;
    assign cohort_ready = cohort_open && staged_count == staged_expected && pair_image_complete;
    wire shared_apply = cohort_apply && cohort_ready;
    wire shared_discard = cohort_discard && cohort_open;
    assign s_ready = !rst && !active && !shared_apply && !shared_discard;
    assign m_valid = !rst && active;
    assign m_result = {event_kind, event_last, event_side, event_maker, event_price, event_qty,
                       event_remaining, event_total, event_visible, event_peak, event_owner,
                       event_refresh, event_level_total, event_level_visible, event_count, reason};

    // The command queue is independent from the event sink. State only
    // changes on an event transfer, which keeps held reports immutable.
    always @* begin : form_event
        event_kind = `RM_EV_REJECT;
        reason = '0;
        event_last = 1'b1;
        event_side = 1'b0;
        event_refresh = 1'b0;
        event_maker = '0;
        event_count = '0;
        event_price = '0;
        event_qty = '0;
        event_remaining = '0;
        event_total = '0;
        event_visible = '0;
        event_peak = '0;
        event_owner = '0;
        event_level_total = '0;
        event_level_visible = '0;

        if (ENABLE_OCO && oco_pending) begin
            event_kind = `RM_EV_OCO;
            reason = `RM_OCO_TRIGGERED;
            event_last = remaining == 0;
            event_side = oco_retired_side;
            event_maker = oco_retired_id;
            event_count = oco_filled_id;
            event_price = oco_retired_price;
            event_qty = oco_retired_total;
            event_remaining = remaining;
            event_total = oco_retired_total;
            event_visible = oco_retired_visible;
            event_peak = oco_retired_peak;
            event_owner = oco_retired_owner;
        end else if (oco_command) begin
            if (!ENABLE_OCO)
                reason = `RM_ERR_OPCODE;
            else if (editing_stage != import_open || (editing_stage && strict_pairs && pair_image_complete))
                reason = `RM_ERR_IMPORT;
            else if (id >= ID_W'(ORDER_SLOTS) || (creating_pair && (!peer_in_range || requested_peer == id)))
                reason = `RM_ERR_ID;
            else if ((creating_pair ? pair_argument != PAIR_ARG_W'(requested_peer) : pair_argument != 0) ||
                     (!remove_pair && command_side))
                reason = `RM_ERR_POLICY;
            else if (!oco_id_present || (creating_pair && !oco_peer_present))
                reason = `RM_ERR_ABSENT;
            else if (oco_id_owner != account || (creating_pair && oco_peer_owner != account))
                reason = `RM_ERR_OWNER;
            else if ((creating_pair && (oco_id_paired || oco_peer_paired)) || (remove_pair && !oco_id_paired))
                reason = `RM_ERR_POLICY;
            else begin
                event_kind = `RM_EV_OCO;
                case (stp)
                    `RM_OCO_LINK: reason = `RM_OCO_LINKED;
                    `RM_OCO_REMOVE: reason = command_side ? `RM_OCO_CANCELLED : `RM_OCO_UNLINKED;
                    `RM_OCO_QUERY: reason = `RM_OCO_INSPECTED;
                    default: reason = `RM_OCO_STAGED;
                endcase
                event_refresh = creating_pair || (!remove_pair && oco_id_paired);
                event_maker = id;
                if (creating_pair || oco_id_paired)
                    event_count = ID_W'(managed_peer);
                event_side = editing_stage ? staged_side[slot] : side[slot];
                event_price = editing_stage ? staged_price[slot] : price[slot];
                event_total = editing_stage ? staged_total[slot] : total[slot];
                event_visible = editing_stage ? staged_visible[slot] : visible[slot];
                event_peak = editing_stage ? staged_peak[slot] : peak[slot];
                event_owner = account;
                if (reason == `RM_OCO_CANCELLED) begin
                    event_qty = total[slot];
                    event_level_total = SUM_W'(total[managed_peer]);
                    event_level_visible = SUM_W'(visible[managed_peer]);
                end
            end
        end else if (operation == `RM_SNAPSHOT) begin
            event_kind = `RM_EV_SNAPSHOT;
            event_count = snapshot_rank;
            if (snapshot_rank != live_count) begin
                event_last = 1'b0;
                event_side = side[snapshot_slot];
                event_maker = ID_W'(snapshot_slot);
                event_price = price[snapshot_slot];
                event_total = total[snapshot_slot];
                event_visible = visible[snapshot_slot];
                event_peak = peak[snapshot_slot];
                event_owner = owner[snapshot_slot];
                if (ENABLE_OCO && paired[snapshot_slot]) begin
                    event_refresh = 1'b1;
                    event_level_total = SUM_W'(companion[snapshot_slot]);
                end
            end
        end else if (operation == `RM_IMPORT) begin
            case (tif)
                `RM_IMPORT_BEGIN: begin
                    if (import_open) reason = `RM_ERR_IMPORT;
                    else if (id > ID_W'(ORDER_SLOTS)) reason = `RM_ERR_ID;
                    else if (count_pairs_on_begin && pair_argument > PAIR_ARG_W'(id >> 1))
                        reason = `RM_ERR_IMPORT;
                    else event_kind = `RM_EV_IMPORT;
                end
                `RM_IMPORT_ROW: begin
                    if (!import_open || staged_count >= staged_expected)
                        reason = `RM_ERR_IMPORT;
                    else if (id >= ID_W'(ORDER_SLOTS))
                        reason = `RM_ERR_ID;
                    else if (staged_live[slot])
                        reason = `RM_ERR_DUPLICATE;
                    else if (limit_price >= PRICE_W'(PRICE_LEVELS))
                        reason = `RM_ERR_PRICE;
                    else if (remaining == '0)
                        reason = `RM_ERR_QTY;
                    else if (import_visible == '0 || import_visible > remaining ||
                             (display_peak == '0 ? import_visible != remaining
                                                 : import_visible > display_peak))
                        reason = `RM_ERR_DISPLAY;
                    else if (staged_crosses)
                        reason = `RM_ERR_CROSSED;
                    else begin
                        event_kind = `RM_EV_IMPORT;
                        event_count = staged_count + 1'b1;
                        event_side = command_side;
                        event_maker = id;
                        event_price = limit_price;
                        event_total = remaining;
                        event_visible = import_visible;
                        event_peak = display_peak;
                        event_owner = account;
                    end
                end
                default: begin
                    if (!import_open || (tif == `RM_IMPORT_COMMIT &&
                                         (staged_count != staged_expected || !pair_image_complete)))
                        reason = `RM_ERR_IMPORT;
                    else begin
                        event_kind = `RM_EV_IMPORT;
                        event_count = staged_count;
                    end
                end
            endcase
        end else if (import_open && operation != `RM_LEVEL && operation != `RM_ORDER) begin
            reason = `RM_ERR_IMPORT;
        end else if (operation == `RM_MANAGE && tif == `RM_REPLACE) begin
            if (id >= ID_W'(ORDER_SLOTS))
                reason = `RM_ERR_ID;
            else if (!live[slot])
                reason = `RM_ERR_ABSENT;
            else if (owner[slot] != account)
                reason = `RM_ERR_OWNER;
            else if (command_side != side[slot] || stp != 0 || import_visible != 0)
                reason = `RM_ERR_POLICY;
            else if (limit_price >= PRICE_W'(PRICE_LEVELS))
                reason = `RM_ERR_PRICE;
            else if (remaining == 0)
                reason = `RM_ERR_QTY;
            else if (display_peak > remaining && display_peak != peak[slot])
                reason = `RM_ERR_DISPLAY;
            else if (have_maker)
                reason = `RM_ERR_POST;
            else begin
                event_kind = `RM_EV_REPLACE;
                event_side = side[slot];
                event_maker = id;
                event_price = limit_price;
                event_qty = total[slot];
                event_remaining = visible[slot];
                event_total = remaining;
                event_visible = keeps_priority ?
                    (visible[slot] < remaining ? visible[slot] : remaining) :
                    open_slice(remaining, display_peak);
                event_peak = display_peak;
                event_owner = account;
                event_refresh = !keeps_priority;
                event_count = age[slot];
            end
        end else if (operation == `RM_MANAGE) begin
            if (!bulk_fields_valid)
                reason = `RM_ERR_POLICY;
            else if (limit_price >= PRICE_W'(PRICE_LEVELS))
                reason = `RM_ERR_PRICE;
            else begin
                event_kind = tif == `RM_MASS_CANCEL ? `RM_EV_MASS_CANCEL : `RM_EV_MASS_PREVIEW;
                event_owner = account;
                event_count = bulk_count;
                if (bulk_found) begin
                    event_last = 1'b0;
                    event_side = side[bulk_slot];
                    event_maker = ID_W'(bulk_slot);
                    event_price = price[bulk_slot];
                    event_total = total[bulk_slot];
                    event_visible = visible[bulk_slot];
                    event_peak = peak[bulk_slot];
                end else begin
                    event_level_total = bulk_total;
                    event_level_visible = bulk_visible;
                end
            end
        end else if (operation == `RM_LEVEL) begin
            if (limit_price >= PRICE_W'(PRICE_LEVELS)) begin
                reason = `RM_ERR_PRICE;
            end else begin
                event_kind = `RM_EV_LEVEL;
                event_side = command_side;
                event_price = limit_price;
                event_level_total = level_total;
                event_level_visible = level_visible;
                event_count = level_orders;
            end
        end else if (id >= ID_W'(ORDER_SLOTS)) begin
            reason = `RM_ERR_ID;
        end else if (operation != `RM_NEW) begin
            if (!live[slot])
                reason = `RM_ERR_ABSENT;
            else if (owner[slot] != account)
                reason = `RM_ERR_OWNER;
            else if (operation == `RM_REDUCE && (remaining == '0 || remaining >= total[slot]))
                reason = `RM_ERR_REDUCE;
            else begin
                event_side = side[slot];
                event_price = price[slot];
                event_owner = owner[slot];
                if (operation == `RM_CANCEL) begin
                    event_kind = `RM_EV_CANCEL;
                    event_qty = total[slot];
                end else begin
                    event_peak = peak[slot];
                    if (operation == `RM_ORDER) begin
                        event_kind = `RM_EV_ORDER;
                        event_total = total[slot];
                        event_visible = visible[slot];
                    end else begin
                        event_kind = `RM_EV_REDUCE;
                        event_qty = total[slot] - remaining;
                        event_total = remaining;
                        // Cancel the hidden shares before reducing displayed liquidity.
                        event_visible = visible[slot] < remaining ? visible[slot] : remaining;
                    end
                end
            end
        end else if (limit_price >= PRICE_W'(PRICE_LEVELS)) begin
            reason = `RM_ERR_PRICE;
        end else if (remaining == '0) begin
            reason = `RM_ERR_QTY;
        end else if (stp > `RM_STP_TAKER || (tif == `RM_FOK && stp == `RM_STP_TAKER)) begin
            reason = `RM_ERR_POLICY;
        end else if (first_event && display_peak > remaining) begin
            reason = `RM_ERR_DISPLAY;
        end else if (live[slot]) begin
            reason = `RM_ERR_DUPLICATE;
        end else if (have_maker && tif == `RM_POST_ONLY) begin
            reason = `RM_ERR_POST;
        end else if (first_event && tif == `RM_FOK && crossing_depth < SUM_W'(remaining)) begin
            reason = `RM_ERR_FOK;
        end else if (have_maker) begin
            event_side = command_side;
            event_price = price[maker];
            event_maker = ID_W'(maker);
            event_owner = owner[maker];
            if (self_match && stp == `RM_STP_TAKER) begin
                event_kind = `RM_EV_STP_TAKER;
                event_qty = remaining;
                event_total = total[maker];
                event_visible = visible[maker];
                event_peak = peak[maker];
            end else if (self_match) begin
                event_kind = `RM_EV_STP_MAKER;
                event_qty = total[maker];
                event_remaining = remaining;
                event_last = 1'b0;
            end else begin
                event_kind = `RM_EV_FILL;
                event_qty = fill_size;
                event_remaining = remaining - fill_size;
                event_last = remaining == fill_size && !will_trigger;
                event_total = maker_total_after;
                event_visible = refresh ? open_slice(maker_total_after, peak[maker]) : slice_after;
                event_peak = maker_total_after != '0 ? peak[maker] : QTY_W'(0);
                event_refresh = refresh;
            end
        end else begin
            event_kind = tif == `RM_GTC || tif == `RM_POST_ONLY ? `RM_EV_REST : `RM_EV_EXPIRE;
            event_side = command_side;
            event_price = limit_price;
            event_qty = remaining;
            event_owner = account;
            if (event_kind == `RM_EV_REST) begin
                event_remaining = remaining;
                event_total = remaining;
                event_visible = open_slice(remaining, display_peak);
                event_peak = display_peak;
            end
        end
    end

    wire bulk_row = !event_last &&
        (event_kind == `RM_EV_MASS_CANCEL || event_kind == `RM_EV_MASS_PREVIEW);
    wire oco_managed = ENABLE_OCO && event_kind == `RM_EV_OCO && !oco_pending;
    wire paired_cancel = oco_managed && reason == `RM_OCO_CANCELLED;
    wire triggered = event_kind == `RM_EV_FILL && will_trigger;
    wire retire_peer = triggered || paired_cancel;
    wire [ADDR_W-1:0] dropped_peer = paired_cancel ? managed_peer : maker_peer;
    wire [ADDR_W-1:0] current = event_kind == `RM_EV_CANCEL || event_kind == `RM_EV_REPLACE || paired_cancel
        ? slot : (bulk_row ? bulk_slot : maker);
    wire retire_order = event_kind == `RM_EV_CANCEL || event_kind == `RM_EV_STP_MAKER ||
                        (event_kind == `RM_EV_MASS_CANCEL && bulk_row) || paired_cancel ||
                        (event_kind == `RM_EV_FILL && event_total == '0);
    wire renew_order = event_refresh && (event_kind == `RM_EV_FILL || event_kind == `RM_EV_REPLACE);
    wire [ID_W-1:0] live_after_drop = live_count-ID_W'(retire_order)-ID_W'(retire_peer);


    task automatic publish_stage;
        begin
            live <= staged_live;
            live_count <= staged_count;
            paired <= staged_paired;
            for (integer index=0; index<ORDER_SLOTS; index++) begin
                if (staged_live[index]) begin
                    age[index] <= staged_age[index];
                    side[index] <= staged_side[index];
                    price[index] <= staged_price[index];
                    total[index] <= staged_total[index];
                    visible[index] <= staged_visible[index];
                    peak[index] <= staged_peak[index];
                    owner[index] <= staged_owner[index];
                    companion[index] <= staged_companion[index];
                end
            end
        end
    endtask

    always_ff @(posedge clk) begin
        if (rst) begin
            active <= 1'b0;
            first_event <= 1'b0;
            live <= '0;
            live_count <= '0;
            {paired,staged_paired,oco_pending} <= '0;
            {oco_retired_id,oco_filled_id,oco_retired_side,oco_retired_price,
             oco_retired_total,oco_retired_visible,oco_retired_peak,oco_retired_owner} <= '0;
            import_open <= 1'b0;
            {strict_pairs,staged_links,expected_links} <= '0;
            staged_live <= '0;
            staged_count <= '0;
            staged_expected <= '0;
            snapshot_rank <= '0;
            bulk_count <= '0;
            bulk_cursor <= '0;
            bulk_total <= '0;
            bulk_visible <= '0;
            {operation, tif, stp, command_side, id, limit_price,
             remaining, display_peak, import_visible, account} <= '0;
        end else if (shared_apply || shared_discard) begin
            import_open <= 0;
            {strict_pairs,staged_links,expected_links} <= '0;
            staged_live <= '0;
            staged_paired <= '0;
            staged_count <= '0;
            if (shared_apply)
                publish_stage();
        end else if (s_valid && s_ready) begin
            active <= 1'b1;
            first_event <= 1'b1;
            snapshot_rank <= '0;
            bulk_count <= '0;
            bulk_cursor <= '0;
            bulk_total <= '0;
            bulk_visible <= '0;
            {operation, tif, stp, command_side, id, limit_price,
             remaining, display_peak, import_visible, account} <= s_command;
        end else if (m_valid && m_ready) begin
            active <= !event_last;
            first_event <= 1'b0;
            remaining <= event_remaining;
            if (event_kind == `RM_EV_SNAPSHOT && !event_last)
                snapshot_rank <= snapshot_rank + 1'b1;
            if (bulk_row) begin
                bulk_count <= bulk_count + 1'b1;
                bulk_cursor <= age[bulk_slot] + 1'b1;
                bulk_total <= bulk_total + SUM_W'(event_total);
                bulk_visible <= bulk_visible + SUM_W'(event_visible);
            end
            if (event_kind == `RM_EV_IMPORT) begin
                case (tif)
                    `RM_IMPORT_BEGIN: begin
                        import_open <= 1'b1;
                        staged_live <= '0;
                        staged_paired <= '0;
                        staged_count <= '0;
                        staged_expected <= id;
                        strict_pairs <= count_pairs_on_begin;
                        expected_links <= count_pairs_on_begin ? ID_W'(pair_argument) : '0;
                        staged_links <= '0;
                    end
                    `RM_IMPORT_ROW: begin
                        staged_live[slot] <= 1'b1;
                        staged_count <= staged_count + 1'b1;
                        staged_age[slot] <= staged_count;
                        staged_side[slot] <= command_side;
                        staged_price[slot] <= limit_price;
                        staged_total[slot] <= remaining;
                        staged_visible[slot] <= import_visible;
                        staged_peak[slot] <= display_peak;
                        staged_owner[slot] <= account;
                    end
                    default: begin
                        import_open <= 1'b0;
                        {strict_pairs,staged_links,expected_links} <= '0;
                        staged_live <= '0;
                        staged_paired <= '0;
                        staged_count <= '0;
                        if (tif == `RM_IMPORT_COMMIT) begin
                            publish_stage();
                        end
                    end
                endcase
            end
            if (ENABLE_OCO) begin
                oco_pending <= triggered;
                if (triggered)
                    {oco_retired_id,oco_filled_id,oco_retired_side,oco_retired_price,
                     oco_retired_total,oco_retired_visible,oco_retired_peak,oco_retired_owner} <=
                        {ID_W'(maker_peer),ID_W'(maker),side[maker_peer],price[maker_peer],
                         total[maker_peer],visible[maker_peer],peak[maker_peer],owner[maker_peer]};
                if (oco_managed && reason == `RM_OCO_LINKED) begin
                    paired[slot] <= 1'b1;
                    paired[managed_peer] <= 1'b1;
                    companion[slot] <= managed_peer;
                    companion[managed_peer] <= slot;
                end else if (oco_managed && reason == `RM_OCO_STAGED) begin
                    staged_links <= staged_links + 1'b1;
                    staged_paired[slot] <= 1'b1;
                    staged_paired[managed_peer] <= 1'b1;
                    staged_companion[slot] <= managed_peer;
                    staged_companion[managed_peer] <= slot;
                end else if (retire_peer || (retire_order && paired[current])) begin
                    paired[current] <= 1'b0;
                    paired[retire_peer ? dropped_peer : companion[current]] <= 1'b0;
                end else if (oco_managed && reason == `RM_OCO_UNLINKED) begin
                    paired[slot] <= 1'b0;
                    paired[managed_peer] <= 1'b0;
                end
            end
            if (retire_order || renew_order || retire_peer) begin
                for (integer i = 0; i < ORDER_SLOTS; i = i + 1)
                    if (live[i])
                        age[i] <= age[i]
                            - ID_W'((retire_order || renew_order) && age[i] > age[current])
                            - ID_W'(retire_peer && age[i] > age[dropped_peer]);
            end
            if (retire_peer)
                live[dropped_peer] <= 1'b0;
            if (retire_order || retire_peer)
                live_count <= live_after_drop;
            if (retire_order) begin
                live[current] <= 1'b0;
            end else if (event_kind == `RM_EV_FILL) begin
                total[maker] <= event_total;
                visible[maker] <= event_visible;
                if (event_refresh)
                    age[maker] <= live_after_drop - 1'b1;
            end else if (event_kind == `RM_EV_REDUCE) begin
                total[slot] <= event_total;
                visible[slot] <= event_visible;
            end else if (event_kind == `RM_EV_REPLACE) begin
                total[slot] <= event_total;
                visible[slot] <= event_visible;
                peak[slot] <= event_peak;
                price[slot] <= event_price;
                if (event_refresh)
                    age[slot] <= live_count - 1'b1;
            end else if (event_kind == `RM_EV_REST) begin
                live[slot] <= 1'b1;
                live_count <= live_count + 1'b1;
                age[slot] <= live_count;
                price[slot] <= limit_price;
                side[slot] <= command_side;
                total[slot] <= event_total;
                visible[slot] <= event_visible;
                peak[slot] <= display_peak;
                owner[slot] <= account;
            end
        end
    end

`ifdef FORMAL
`ifndef FORMAL_COHORT
`ifndef FORMAL_OCO
`include "reserve_properties.svh"
`endif
`endif
`endif

`ifdef FORMAL_COHORT
    logic formal_past=0;
    always_ff @(posedge clk) begin
        formal_past <= 1;
        if (formal_past && !rst && !$past(rst)) begin
            if ($past(shared_apply)) begin
                assert(!import_open && live==$past(staged_live) && live_count==$past(staged_count));
                for (integer i=0;i<ORDER_SLOTS;i++)
                    if ($past(staged_live[i]))
                        assert({age[i],side[i],price[i],total[i],visible[i],peak[i],owner[i]}==
                            $past({staged_age[i],staged_side[i],staged_price[i],staged_total[i],
                                   staged_visible[i],staged_peak[i],staged_owner[i]}));
            end
            if ($past(shared_discard && !shared_apply)) begin
                assert(!import_open);
                assert($stable({live,live_count}));
            end
        end
    end
`endif
`ifdef FORMAL_OCO
    logic oco_formal_past=0;
    always @(posedge clk) begin
        oco_formal_past <= 1;
        if (!oco_formal_past)
            assume(rst);
        if (oco_formal_past && !rst && !$past(rst)) begin
            assert(int'(live_count)==$countones(live));
            assert(2*int'(staged_links)==$countones(staged_paired));
            if (import_open && strict_pairs)
                assert(staged_links<=expected_links && expected_links<=(staged_expected >> 1));
            for (integer row=0;row<ORDER_SLOTS;row++) begin
                if (live[row]) begin
                    assert(age[row]<live_count);
                    for (integer peer=0;peer<ORDER_SLOTS;peer++)
                        if (peer!=row && live[peer])
                            assert(age[row]!=age[peer]);
                end
                if (paired[row]) begin
                    assert(live[row] && int'(companion[row])<ORDER_SLOTS && int'(companion[row])!=row);
                    assert(paired[companion[row]] && companion[companion[row]]==ADDR_W'(row));
                    assert(owner[row]==owner[companion[row]]);
                end
                if (staged_paired[row]) begin
                    assert(import_open && staged_live[row] && int'(staged_companion[row])<ORDER_SLOTS);
                    assert(int'(staged_companion[row])!=row &&
                           staged_paired[staged_companion[row]] &&
                           staged_companion[staged_companion[row]]==ADDR_W'(row));
                    assert(staged_owner[row]==staged_owner[staged_companion[row]]);
                end
            end
            if ($past(m_valid && !m_ready))
                assert(m_valid && $stable(m_result));
            if ($past(m_valid && m_ready && triggered)) begin
                assert(!live[$past(dropped_peer)] && !paired[$past(current)]);
                assert(live_count==$past(live_count)-1'b1-ID_W'($past(retire_order)));
                assert(active && oco_pending && event_kind==`RM_EV_OCO && reason==`RM_OCO_TRIGGERED);
                assert(event_remaining==$past(event_remaining));
            end
            if ($past(m_valid && m_ready && paired_cancel)) begin
                assert(!live[$past(current)] && !live[$past(dropped_peer)]);
                assert(live_count==$past(live_count)-ID_W'(2));
            end
            if ($past(shared_apply || (m_valid && m_ready && event_kind==`RM_EV_IMPORT && tif==`RM_IMPORT_COMMIT))) begin
                assert(paired==$past(staged_paired));
                assert($past(pair_image_complete));
            end
            if (m_valid && operation==`RM_NEW && tif==`RM_FOK && !first_event)
                assert(event_kind!=`RM_EV_EXPIRE);
            cover(m_valid && m_ready && triggered && !retire_order);
            cover(m_valid && m_ready && triggered && retire_order);
            cover(m_valid && m_ready && paired_cancel);
            cover(m_valid && m_ready && oco_managed && reason==`RM_OCO_STAGED);
            cover(m_valid && m_ready && operation==`RM_IMPORT && tif==`RM_IMPORT_COMMIT &&
                  import_open && staged_count==staged_expected && strict_pairs && !pair_image_complete);
            cover(m_valid && m_ready && event_kind==`RM_EV_REJECT && reason==`RM_ERR_FOK && (|paired));
        end
    end
`endif
endmodule

`default_nettype wire
