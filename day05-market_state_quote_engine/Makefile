SHELL := /bin/sh

PYTHON ?= python3
IVERILOG ?= iverilog
VVP ?= vvp
YOSYS ?= yosys
VERILATOR ?= verilator
NEXTPNR ?= nextpnr-ecp5
SBY ?= sby
BUILD ?= build
SEED ?= 7201
PROFILE ?= default
ITERATIONS ?= 5000

TOP := market_state_quote_engine
TB := tb_market_state_quote_engine
RTL := $(shell cat rtl.f)
PROFILE_FLAGS := $(shell $(PYTHON) -B verify_market.py params $(PROFILE))

.PHONY: all test replay-demo differential unit regress lint synth route report formal clean
all: test

test: unit differential replay-demo order-bridge-test inventory-test

unit: $(BUILD)/units/quote_publication.vvp $(BUILD)/units/quote_reacquire.vvp $(BUILD)/units/quote_policy.vvp $(BUILD)/units/mbo_book.vvp
	$(VVP) $(BUILD)/units/quote_publication.vvp
	$(VVP) $(BUILD)/units/quote_reacquire.vvp
	$(VVP) $(BUILD)/units/quote_policy.vvp
	$(VVP) $(BUILD)/units/mbo_book.vvp
	$(PYTHON) -B -m unittest discover -p 'test_market*.py'

differential: $(BUILD)/$(PROFILE)/engine.vvp
	$(PYTHON) -B verify_market.py run --profile $(PROFILE) --seed $(SEED) --iterations $(ITERATIONS) \
		--vvp "$(VVP)" --sim $< --build $(BUILD)/$(PROFILE)

regress: unit replay-demo order-bridge-test inventory-test
	$(MAKE) differential PROFILE=default SEED=7201 ITERATIONS=5000
	$(MAKE) differential PROFILE=asym SEED=38177 ITERATIONS=5000
	$(MAKE) differential PROFILE=edge SEED=20283 ITERATIONS=3500
	$(MAKE) differential PROFILE=size_off SEED=88 ITERATIONS=2500

$(BUILD)/$(PROFILE)/engine.vvp: $(RTL) $(TB).sv market_codes.svh market_liquidity_fields.svh rtl.f market_reference.py Makefile
	mkdir -p $(dir $@)
	$(IVERILOG) -g2012 -Wall -s $(TB) $(PROFILE_FLAGS) -o $@ -f rtl.f $(TB).sv

$(BUILD)/units/quote_publication.vvp: quote_publication.sv quote_publication_pipeline.sv tb_quote_publication.sv
	mkdir -p $(dir $@)
	$(IVERILOG) -g2012 -Wall -s tb_quote_publication -o $@ $^

$(BUILD)/units/quote_reacquire.vvp: quote_publication.sv quote_publication_pipeline.sv tb_quote_reacquire.sv
	mkdir -p $(dir $@)
	$(IVERILOG) -g2012 -Wall -s tb_quote_reacquire -o $@ $^

$(BUILD)/units/quote_policy.vvp: passive_quote_policy.sv tb_passive_quote_policy.sv market_codes.svh
	mkdir -p $(dir $@)
	$(IVERILOG) -g2012 -Wall -s tb_passive_quote_policy -o $@ passive_quote_policy.sv tb_passive_quote_policy.sv

$(BUILD)/units/mbo_book.vvp: market_best_price.sv market_mbo_book_core.sv market_mbo_book.sv tb_market_mbo_book.sv market_codes.svh market_liquidity_fields.svh
	mkdir -p $(dir $@)
	$(IVERILOG) -g2012 -Wall -s tb_market_mbo_book -o $@ $(filter %.sv,$^)

lint: order-bridge-lint inventory-lint
	$(VERILATOR) --lint-only -Wall --top-module $(TOP) -f rtl.f

synth: order-bridge-synth inventory-synth
	mkdir -p $(BUILD)
	$(YOSYS) -Q -l $(BUILD)/synth.log -p 'read_verilog -sv $(RTL); synth -top $(TOP); check -assert; stat; write_json $(BUILD)/$(TOP).json'

route:
	mkdir -p $(BUILD)
	$(YOSYS) -ql $(BUILD)/ecp5-synth.log -p 'read_verilog -sv $(RTL); synth_ecp5 -top $(TOP) -json $(BUILD)/ecp5-mapped.json; check -assert'
	$(NEXTPNR) --85k --package CABGA381 --speed 8 --out-of-context --threads 1 --seed 1 \
		--freq 100 --timing-allow-fail --json $(BUILD)/ecp5-mapped.json \
		--report $(BUILD)/ecp5-timing.json --log $(BUILD)/ecp5-route.log -q

report:
	$(PYTHON) -B verify_market.py report $(BUILD)/$(PROFILE)/metrics.json

replay-demo:
	mkdir -p $(BUILD)/replay
	$(PYTHON) -B market_replay.py fixture $(BUILD)/replay/feed.csv
	$(PYTHON) -B market_replay.py replay $(BUILD)/replay/feed.csv \
		--out $(BUILD)/replay/observation.jsonl --inventory $(BUILD)/replay/inventory.json
	$(PYTHON) -B market_trace_tools.py audit $(BUILD)/replay/observation.jsonl --out $(BUILD)/replay/audit.json
	$(PYTHON) -B market_cosim.py run $(BUILD)/replay/observation.jsonl --build $(BUILD)/replay/cosim \
		--iverilog "$(IVERILOG)" --vvp "$(VVP)"
	$(PYTHON) -B market_checkpoint.py plan $(BUILD)/replay/inventory.json --anchor 0=65535 --anchor 1=70 \
		--feed $(BUILD)/replay/restore.csv --manifest $(BUILD)/replay/restore.json
	$(PYTHON) -B market_checkpoint.py verify $(BUILD)/replay/restore.json $(BUILD)/replay/restore.csv
	$(PYTHON) -B market_replay.py replay $(BUILD)/replay/restore.csv --out $(BUILD)/replay/restore.jsonl
	$(PYTHON) -B market_cosim.py run $(BUILD)/replay/restore.jsonl --build $(BUILD)/replay/restore-cosim \
		--iverilog "$(IVERILOG)" --vvp "$(VVP)"

formal:
	mkdir -p $(BUILD)/formal
	cd formal && $(SBY) -f -d "$(abspath $(BUILD)/formal/policy_prove)" policy.sby prove
	cd formal && $(SBY) -f -d "$(abspath $(BUILD)/formal/policy_cover)" policy.sby cover
	cd formal && $(SBY) -f -d "$(abspath $(BUILD)/formal/publication_prove)" publication.sby prove
	cd formal && $(SBY) -f -d "$(abspath $(BUILD)/formal/publication_cover)" publication.sby cover

clean:
	rm -rf $(BUILD)

.PHONY: waveform
waveform: $(BUILD)/units/quote_reacquire.vvp order-bridge-waveform inventory-waveform
	$(VVP) $< +wave=$(BUILD)/quote-reacquire.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/quote-reacquire.vcd waveform.svg \
		--start 25 --end 80 --title 'Quote intents · Stale transfer and revision on reacquisition' \
		--signal 'tb_quote_reacquire.clk=Clock' \
		--signal 'tb_quote_reacquire.q_valid=Quote valid' \
		--signal 'tb_quote_reacquire.q_ready=Quote ready' \
		--signal 'tb_quote_reacquire.q_current=Quote current' \
		--signal 'tb_quote_reacquire.q_instrument=Instrument' \
		--signal 'tb_quote_reacquire.q_revision=Revision' \
		--signal 'tb_quote_reacquire.q_size=Quote size' \
		--signal 'tb_quote_reacquire.q_bid=Quote bid'

.PHONY: order-bridge-test order-bridge-lint order-bridge-synth order-bridge-waveform

ORDER_BRIDGE := quote_order_bridge
ORDER_BRIDGE_TB := tb_quote_order_bridge

$(BUILD)/units/order_bridge.vvp: $(ORDER_BRIDGE).sv $(ORDER_BRIDGE_TB).sv
	mkdir -p $(dir $@)
	$(IVERILOG) -g2012 -Wall -s $(ORDER_BRIDGE_TB) -o $@ $^

order-bridge-test: $(BUILD)/units/order_bridge.vvp
	$(VVP) $<

order-bridge-lint:
	$(VERILATOR) --lint-only -Wall --top-module $(ORDER_BRIDGE) $(ORDER_BRIDGE).sv

order-bridge-synth:
	mkdir -p $(BUILD)
	$(YOSYS) -Q -l $(BUILD)/order-bridge-synth.log -p 'read_verilog -sv $(ORDER_BRIDGE).sv; synth -top $(ORDER_BRIDGE); check -assert; stat; write_json $(BUILD)/$(ORDER_BRIDGE).json'

order-bridge-waveform: $(BUILD)/units/order_bridge.vvp
	$(VVP) $< +wave=$(BUILD)/order-bridge.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/order-bridge.vcd order-bridge.svg \
		--start 30 --end 135 --title 'Quote order bridge · Superseded add under backpressure' \
		--signal 'tb_quote_order_bridge.clk=Clock' \
		--signal 'tb_quote_order_bridge.s_valid=Quote intent' \
		--signal 'tb_quote_order_bridge.s_bid=New bid' \
		--signal 'tb_quote_order_bridge.m_valid=Action valid' \
		--signal 'tb_quote_order_bridge.m_ready=Action ready' \
		--signal 'tb_quote_order_bridge.m_applicable=Applicable' \
		--signal 'tb_quote_order_bridge.m_ask=Ask side' \
		--signal 'tb_quote_order_bridge.m_price=Held action price'

INVENTORY_RTL := quote_inventory_manager.sv quote_inventory_ledger.sv quote_inventory_overlay.sv
INVENTORY_TB := tb_quote_inventory_manager
INVENTORY_SCOPE := $(INVENTORY_TB)
.PHONY: inventory-test inventory-lint inventory-synth inventory-formal inventory-waveform

define inventory_case
$(BUILD)/inventory-$(1).vvp: $(INVENTORY_TB).sv $(INVENTORY_RTL) quote_inventory_codes.svh
	mkdir -p $(BUILD)
	$(IVERILOG) -g2012 -I. -s $(INVENTORY_TB) -P$(INVENTORY_TB).INSTRUMENTS=$(2) \
		-P$(INVENTORY_TB).LEVELS=$(3) -o $$@ $$(filter %.sv,$$^)

$(BUILD)/inventory-$(1).hex: inventory_vectors.py inventory_reference.py
	mkdir -p $(BUILD)
	$(PYTHON) -B inventory_vectors.py $$@ --instruments $(2) --levels $(3) --seed $(4)

.PHONY: inventory-$(1)
inventory-$(1): $(BUILD)/inventory-$(1).vvp $(BUILD)/inventory-$(1).hex
	$(VVP) $$< +vectors=$(BUILD)/inventory-$(1).hex
endef

$(eval $(call inventory_case,main,3,31,54313))
$(eval $(call inventory_case,one,1,11,24425))
$(eval $(call inventory_case,wide,5,64,76039))

inventory-test: inventory-main inventory-one inventory-wide

inventory-lint:
	$(VERILATOR) --lint-only -Wall -I. --top-module quote_inventory_manager $(INVENTORY_RTL)

inventory-synth:
	mkdir -p $(BUILD)
	$(YOSYS) -ql $(BUILD)/inventory-synth.log -p 'read_verilog -sv -I. $(INVENTORY_RTL); synth -top quote_inventory_manager; check -assert; stat'

inventory-formal:
	cd formal && $(SBY) -f --prefix ../$(BUILD)/inventory-formal inventory.sby

inventory-waveform: $(BUILD)/inventory-main.vvp $(BUILD)/inventory-main.hex
	$(VVP) $< +vectors=$(BUILD)/inventory-main.hex +wave=$(BUILD)/inventory.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/inventory.vcd inventory-waveform.svg \
		--start 50 --end 305 --title 'Inventory quote · A fill invalidates a held passive quote' \
		--signal '$(INVENTORY_SCOPE).c_valid=Inventory command' \
		--signal '$(INVENTORY_SCOPE).r_position=Inventory reply position' \
		--signal '$(INVENTORY_SCOPE).m_valid=Quote offer valid' \
		--signal '$(INVENTORY_SCOPE).m_ready=Quote offer ready' \
		--signal '$(INVENTORY_SCOPE).m_current=Quote current' \
		--signal '$(INVENTORY_SCOPE).m_instrument=Instrument' \
		--signal '$(INVENTORY_SCOPE).m_bid_size=Offered bid size' \
		--signal '$(INVENTORY_SCOPE).m_ask_size=Offered ask size'

SELF_MATCH_RTL := quote_self_match_guard.sv
SELF_MATCH_TB := tb_quote_self_match_guard
.PHONY: self-match-test self-match-lint self-match-synth self-match-formal self-match-waveform

test regress: self-match-test
lint: self-match-lint
synth: self-match-synth
formal: self-match-formal
waveform: self-match-waveform

define self_match_case
$(BUILD)/self-match-$(1).vvp: $(SELF_MATCH_TB).sv $(SELF_MATCH_RTL)
	mkdir -p $(BUILD)
	$(IVERILOG) -g2012 -s $(SELF_MATCH_TB) -P$(SELF_MATCH_TB).SLOTS=$(1) -P$(SELF_MATCH_TB).GEN_W=$(2) -o $$@ $$^

.PHONY: self-match-$(1)
self-match-$(1): $(BUILD)/self-match-$(1).vvp
	$(PYTHON) -B self_match_vectors.py $(BUILD)/self-match-$(1).txt --slots $(1) --gen-width $(2) --seed $(3)
	$(VVP) $$< +vectors=$(BUILD)/self-match-$(1).txt
endef

$(eval $(call self_match_case,1,3,191))
$(eval $(call self_match_case,4,3,50315))
$(eval $(call self_match_case,8,8,52002))

$(BUILD)/self-match-bridge.vvp: tb_quote_self_match_bridge.sv $(SELF_MATCH_RTL) quote_order_bridge.sv
	mkdir -p $(BUILD)
	$(IVERILOG) -g2012 -s tb_quote_self_match_bridge -o $@ $^

self-match-test: self-match-1 self-match-4 self-match-8 $(BUILD)/self-match-bridge.vvp
	$(VVP) $(BUILD)/self-match-bridge.vvp

self-match-lint:
	$(VERILATOR) --lint-only -Wall --top-module quote_self_match_guard $(SELF_MATCH_RTL)
	$(VERILATOR) --lint-only -Wall --top-module quote_self_match_guard -GSLOTS=1 -GINSTRUMENTS=1 -GVENUES=1 $(SELF_MATCH_RTL)

self-match-synth:
	mkdir -p $(BUILD)
	$(YOSYS) -Q -q -m slang -l $(BUILD)/self-match-synth.log -p 'read_slang --top quote_self_match_guard $(SELF_MATCH_RTL); synth -top quote_self_match_guard -noabc; check -assert; stat'

self-match-formal:
	mkdir -p $(BUILD)
	cd formal && $(SBY) -f --prefix "$(abspath $(BUILD)/self-match-formal)" self_match.sby

self-match-waveform: $(BUILD)/self-match-4.vvp
	$(PYTHON) -B self_match_vectors.py $(BUILD)/self-match-wave.txt --cycles 0
	$(VVP) $< +vectors=$(BUILD)/self-match-wave.txt +wave=$(BUILD)/self-match-wave.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/self-match-wave.vcd self-match-waveform.svg \
		--start 20 --end 155 --title 'Self-match guard · A confirmed close releases the crossing constraint' \
		--signal '$(SELF_MATCH_TB).s_valid=Order candidate' --signal '$(SELF_MATCH_TB).s_ready=Admission ready' \
		--signal '$(SELF_MATCH_TB).s_price=Candidate price' --signal '$(SELF_MATCH_TB).m_valid=Admission receipt' \
		--signal '$(SELF_MATCH_TB).m_ready=Receipt ready' --signal '$(SELF_MATCH_TB).m_status=Admission status' \
		--signal '$(SELF_MATCH_TB).m_blocker_confirmed=Confirmed blocker' --signal '$(SELF_MATCH_TB).e_valid=Venue evidence' \
		--signal '$(SELF_MATCH_TB).e_op=Evidence operation' --signal '$(SELF_MATCH_TB).confirmed_slots=Confirmed slots'

QUEUE_RTL := market_queue_position.sv
QUEUE_TB := tb_market_queue_position
QUEUE_PROFILES := queue-main queue-solo queue-wide
.PHONY: queue-test queue-lint queue-synth queue-formal queue-waveform $(QUEUE_PROFILES)

test regress: queue-test
lint: queue-lint
synth: queue-synth
formal: queue-formal
waveform: queue-waveform

define queue_case
$(BUILD)/queue-$(1).vvp: $(QUEUE_RTL) $(QUEUE_TB).sv market_codes.svh
	mkdir -p $(BUILD)
	$(IVERILOG) -g2012 -I. -s $(QUEUE_TB) -P$(QUEUE_TB).BANKS=$(2) -P$(QUEUE_TB).SLOTS=$(3) \
		-o $$@ $$(filter %.sv,$$^)

queue-$(1): $(BUILD)/queue-$(1).vvp
	$(PYTHON) -B queue_position_vectors.py $(BUILD)/queue-$(1).txt --banks $(2) --slots $(3) --seed $(4)
	$(VVP) $$< +vectors=$(BUILD)/queue-$(1).txt
endef

$(eval $(call queue_case,main,2,5,50488))
$(eval $(call queue_case,solo,1,1,50302))
$(eval $(call queue_case,wide,3,7,50620))

$(BUILD)/queue-native.vvp: tb_market_queue_native.sv $(QUEUE_RTL) $(RTL) market_codes.svh market_liquidity_fields.svh rtl.f
	mkdir -p $(BUILD)
	$(IVERILOG) -g2012 -I. -s tb_market_queue_native -o $@ -f rtl.f $(QUEUE_RTL) tb_market_queue_native.sv

queue-test: $(QUEUE_PROFILES) $(BUILD)/queue-native.vvp
	$(VVP) $(BUILD)/queue-native.vvp

queue-lint:
	$(VERILATOR) --lint-only -Wall --top-module market_queue_position $(QUEUE_RTL)
	$(VERILATOR) --lint-only -Wall --top-module market_queue_position -GBANKS=1 -GSLOTS=1 $(QUEUE_RTL)

queue-synth:
	mkdir -p $(BUILD)
	$(YOSYS) -Q -q -m slang -l $(BUILD)/queue-synth.log -p 'read_slang --top market_queue_position $(QUEUE_RTL); synth -top market_queue_position -noabc; check -assert; stat'

queue-formal:
	mkdir -p $(BUILD)
	cd formal && $(SBY) -f --prefix "$(abspath $(BUILD)/queue-formal)" queue_position.sby

queue-waveform: $(BUILD)/queue-main.vvp
	$(PYTHON) -B queue_position_vectors.py $(BUILD)/queue-wave.txt --cycles 0
	$(VVP) $< +vectors=$(BUILD)/queue-wave.txt +wave=$(BUILD)/queue-wave.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/queue-wave.vcd queue-position.svg \
		--start 23 --end 100 --title 'Price-time queue depth separates old snapshot uncertainty and live attribution' \
		--signal '$(QUEUE_TB).clk=Clock' --signal '$(QUEUE_TB).x_valid=Committed feed event' \
		--signal '$(QUEUE_TB).x_op=Feed operation' --signal '$(QUEUE_TB).q_valid=Query offered' \
		--signal '$(QUEUE_TB).m_valid=Snapshot valid' --signal '$(QUEUE_TB).m_ready=Snapshot ready' \
		--signal '$(QUEUE_TB).ahead_min=Known ahead' --signal '$(QUEUE_TB).ahead_max=Possible ahead' \
		--signal '$(QUEUE_TB).trade_max=Executed ahead upper' --signal '$(QUEUE_TB).cancel_max=Canceled ahead upper'

LIQUIDITY_RTL := market_refill_episode.sv market_liquidity_observer.sv
LIQUIDITY_TB := tb_market_liquidity_native
LIQUIDITY_HEADER := market_liquidity_fields.svh
LIQUIDITY_PROFILES := main solo wide
LIQUIDITY_TARGETS := $(addprefix liquidity-case-,$(LIQUIDITY_PROFILES))
LIQUIDITY_SEED ?= 61577
LIQUIDITY_EVENTS ?= 250

.PHONY: liquidity-test $(LIQUIDITY_TARGETS) liquidity-lint liquidity-synth liquidity-formal liquidity-waveform

test regress: liquidity-test
lint: liquidity-lint
synth: liquidity-synth
formal: liquidity-formal
waveform: liquidity-waveform

$(BUILD)/liquidity/%.vvp: $(LIQUIDITY_TB).sv $(LIQUIDITY_RTL) $(RTL) $(LIQUIDITY_HEADER) \
                           market_codes.svh rtl.f market_liquidity_verify.py
	mkdir -p $(dir $@)
	$(IVERILOG) -g2012 -I. -s $(LIQUIDITY_TB) \
		$$($(PYTHON) -B market_liquidity_verify.py params --profile $*) \
		-o $@ -f rtl.f $(LIQUIDITY_RTL) $<

liquidity-test: $(LIQUIDITY_TARGETS)

$(LIQUIDITY_TARGETS): liquidity-case-%: $(BUILD)/liquidity/%.vvp
	$(PYTHON) -B market_liquidity_verify.py build $(BUILD)/liquidity/$*.txt --profile $* \
		--seed $(LIQUIDITY_SEED) --events $(LIQUIDITY_EVENTS)
	$(VVP) $< +vectors=$(BUILD)/liquidity/$*.txt

liquidity-lint:
	$(VERILATOR) --lint-only -Wall --top-module market_state_quote_engine_core -f rtl.f
	$(VERILATOR) --lint-only -Wall --top-module market_liquidity_observer $(LIQUIDITY_RTL)
	$(VERILATOR) --lint-only -Wall --top-module market_liquidity_observer -GBANKS=1 -GLEVELS=1 -GSLOTS=1 \
		-GWINDOW_TICKS=1 $(LIQUIDITY_RTL)

liquidity-synth:
	mkdir -p $(BUILD)/liquidity
	$(YOSYS) -Q -q -m slang -l $(BUILD)/liquidity/synth.log -p 'read_slang --top market_liquidity_observer $(LIQUIDITY_RTL); synth -top market_liquidity_observer -noabc; check -assert; stat'

liquidity-formal:
	mkdir -p $(BUILD)/liquidity
	cd formal && $(SBY) -f --prefix "$(abspath $(BUILD)/liquidity/formal)" liquidity.sby

liquidity-waveform: $(BUILD)/liquidity/main.vvp
	$(PYTHON) -B market_liquidity_verify.py build $(BUILD)/liquidity/wave.txt --wave
	$(VVP) $< +vectors=$(BUILD)/liquidity/wave.txt +wave=$(BUILD)/liquidity/wave.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/liquidity/wave.vcd liquidity-refill.svg \
		--start 310 --end 457 --title 'Native execution, price moves and observed refill' \
		--signal '$(LIQUIDITY_TB).s_op=Native Market Operation' \
		--signal '$(LIQUIDITY_TB).o_feed_commit=Native Commit' \
		--signal '$(LIQUIDITY_TB).second_leg_valid=Cross-price Destination Leg' \
		--signal '$(LIQUIDITY_TB).timer=Observation Tick' \
		--signal '$(LIQUIDITY_TB).q_price=Query Price Level' \
		--signal '$(LIQUIDITY_TB).m_valid=Report Valid' \
		--signal '$(LIQUIDITY_TB).report_reason=Episode Reason' \
		--signal '$(LIQUIDITY_TB).report_executed=Executed Shares' \
		--signal '$(LIQUIDITY_TB).report_fresh=Fresh Refill' \
		--signal '$(LIQUIDITY_TB).report_moved=Move Refill' \
		--signal '$(LIQUIDITY_TB).report_requeued=Same-price Requeue'
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/liquidity/wave.vcd liquidity-fencing.svg \
		--start 465 --end 665 --title 'Observer backpressure and independent book fencing' \
		--signal '$(LIQUIDITY_TB).m_valid=Report Valid' \
		--signal '$(LIQUIDITY_TB).m_ready=Report Ready' \
		--signal '$(LIQUIDITY_TB).report_reason=Episode Reason' \
		--signal '$(LIQUIDITY_TB).s_instrument=Native Instrument' \
		--signal '$(LIQUIDITY_TB).o_feed_commit=Native Commit' \
		--signal '$(LIQUIDITY_TB).o_live=Native Live Mask' \
		--signal '$(LIQUIDITY_TB).fault=Injected Witness Fault' \
		--signal '$(LIQUIDITY_TB).lost_witnesses=Lost Witnesses' \
		--signal '$(LIQUIDITY_TB).synchronized_books=Observer Live Mask' \
		--signal '$(LIQUIDITY_TB).report_status=Report Status'

HANDOVER_RTL := market_handover_crc.sv market_handover.sv
HANDOVER_TB := tb_market_handover_native
HANDOVER_TOOLS := market_handover_verify.py market_handover_image.py market_handover_restore.py
HANDOVER_PROFILES := main solo wide
HANDOVER_TARGETS := $(addprefix handover-case-,$(HANDOVER_PROFILES))
HANDOVER_SEED ?= 93821
HANDOVER_SESSIONS ?= 90
HANDOVER_BUILD := $(BUILD)/handover

.PHONY: handover-test $(HANDOVER_TARGETS) handover-lint handover-synth handover-formal handover-waveform

test regress: handover-test
lint: handover-lint
synth: handover-synth
formal: handover-formal
waveform: handover-waveform

$(HANDOVER_BUILD)/%.vvp: $(HANDOVER_TB).sv $(HANDOVER_RTL) $(RTL) $(HANDOVER_TOOLS) rtl.f market_codes.svh
	mkdir -p $(dir $@)
	$(IVERILOG) -g2012 -I. -s $(HANDOVER_TB) \
		$$($(PYTHON) -B market_handover_verify.py params --profile $*) \
		-o $@ -f rtl.f $(HANDOVER_RTL) $<

$(HANDOVER_TARGETS): handover-case-%: $(HANDOVER_BUILD)/%.vvp
	$(PYTHON) -B market_handover_verify.py build $(HANDOVER_BUILD)/$* --profile $* \
		--seed $(HANDOVER_SEED) --sessions $(HANDOVER_SESSIONS)
	$(VVP) $< +out=$(HANDOVER_BUILD)/$*
	$(PYTHON) -B market_handover_verify.py check $(HANDOVER_BUILD)/$* --profile $*
	$(PYTHON) -B market_handover_verify.py prepare-replay $(HANDOVER_BUILD)/$* --profile $*
	$(VVP) $< +out=$(HANDOVER_BUILD)/$*/replay
	$(PYTHON) -B market_handover_verify.py check-replay $(HANDOVER_BUILD)/$* --profile $*

handover-test: $(HANDOVER_TARGETS)
	$(PYTHON) -B -m unittest test_market_handover

handover-lint:
	$(VERILATOR) --lint-only -Wall --top-module market_state_quote_engine_core -f rtl.f
	$(VERILATOR) --lint-only -Wall --top-module market_handover $(HANDOVER_RTL)
	$(VERILATOR) --lint-only -Wall --top-module market_handover -GBANKS=1 -GLEVELS=1 -GSLOTS=1 \
		-GTAIL_DEPTH=1 $(HANDOVER_RTL)

handover-synth:
	mkdir -p $(HANDOVER_BUILD)
	$(YOSYS) -Q -q -T -m slang -l $(HANDOVER_BUILD)/synth.log -p 'read_slang --top market_handover $(HANDOVER_RTL); synth -top market_handover -noabc; check -assert; stat'

handover-formal:
	mkdir -p $(HANDOVER_BUILD)
	cd formal && $(SBY) -f --prefix "$(abspath $(HANDOVER_BUILD)/formal)" handover.sby

handover-waveform: $(HANDOVER_BUILD)/main.vvp
	$(PYTHON) -B market_handover_verify.py build $(HANDOVER_BUILD)/wave --wave
	$(VVP) $< +out=$(HANDOVER_BUILD)/wave +wave=$(HANDOVER_BUILD)/wave/native.vcd
	$(PYTHON) -B market_handover_verify.py check $(HANDOVER_BUILD)/wave --wave
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(HANDOVER_BUILD)/wave/native.vcd handover-cut.svg \
		--start 85 --end 407 --title 'A sealed native book cut stays coherent while the live receiver rebases' \
		--signal '$(HANDOVER_TB).begin_valid=Begin Capture' \
		--signal '$(HANDOVER_TB).native_commit=Native Commit' \
		--signal '$(HANDOVER_TB).s_instrument=Accepted Instrument' \
		--signal '$(HANDOVER_TB).bank_zero_cursor=Live Next Sequence' \
		--signal '$(HANDOVER_TB).seal_valid=Seal Offer' \
		--signal '$(HANDOVER_TB).dut.tail_used=Captured Deltas' \
		--signal '$(HANDOVER_TB).dut.cut_checked=Cut Context Verified' \
		--signal '$(HANDOVER_TB).m_ready=Result Ready' \
		--signal '$(HANDOVER_TB).m_valid=Result Valid' \
		--signal '$(HANDOVER_TB).m_kind=Result Kind' \
		--signal '$(HANDOVER_TB).m_sequence=Header or Cut Cursor'
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(HANDOVER_BUILD)/wave/native.vcd handover-fencing.svg \
		--start 1198 --end 1295 --title 'A watchdog on the seal edge prevents an actionable handover' \
		--signal '$(HANDOVER_TB).tick=Native Watchdog Tick' \
		--signal '$(HANDOVER_TB).book_live=Native Live Mask' \
		--signal '$(HANDOVER_TB).seal_valid=Seal Offer' \
		--signal '$(HANDOVER_TB).seal_ready=Seal Ready' \
		--signal '$(HANDOVER_TB).dut.verifying=Post-edge Verification' \
		--signal '$(HANDOVER_TB).dut.cut_checked=Cut Context Verified' \
		--signal '$(HANDOVER_TB).m_valid=Result Valid' \
		--signal '$(HANDOVER_TB).m_kind=Result Kind' \
		--signal '$(HANDOVER_TB).m_status=Terminal Status' \
		--signal '$(HANDOVER_TB).m_delta_count=Certified Delta Count'
