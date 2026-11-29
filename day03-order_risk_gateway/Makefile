PYTHON ?= python3
IVERILOG ?= iverilog
VVP ?= vvp
VERILATOR ?= verilator
YOSYS ?= yosys
SBY ?= sby
SEED ?= 0xd03a11
OPERATIONS ?= 3600
PORTFOLIO_OPERATIONS ?= 850
PORTFOLIO_SEED ?= 30971
RTL := $(shell cat rtl.f)
TOP := hft_order_risk_gateway
PORTFOLIO := risk_portfolio_gateway
PORTFOLIO_TB := tb_risk_portfolio_gateway
NATIVE_RTL := risk_native_context.sv hft_order_risk_gateway.sv
PORTFOLIO_RTL := $(NATIVE_RTL) risk_portfolio_ledger.sv risk_portfolio_context.sv risk_portfolio_gateway.sv
PORTFOLIO_PROFILES := narrow wide singleton

.PHONY: all test lint synth clean test-host test-narrow test-wide test-boundaries test-tap test-gate
.PHONY: test-portfolio test-portfolio-journal formal-portfolio portfolio-waveform
all: test

test: test-host test-narrow test-wide test-boundaries test-tap test-portfolio-journal

test-host:
	$(PYTHON) -m unittest test_audit_trace

test-narrow: build/narrow.vvp
	$(PYTHON) gen_risk_vectors.py --profile narrow --output build/narrow --seed $(SEED) --operations $(OPERATIONS)
	$(VVP) $< +vector_dir=build/narrow
	$(PYTHON) audit_trace.py check --profile narrow --capture build/narrow/audit.hex --expected build/narrow/expected.txt

test-wide: build/wide.vvp
	$(PYTHON) gen_risk_vectors.py --profile wide --output build/wide --seed $(SEED) --operations $(OPERATIONS)
	$(VVP) $< +vector_dir=build/wide
	$(PYTHON) audit_trace.py check --profile wide --capture build/wide/audit.hex --expected build/wide/expected.txt

test-boundaries: build/boundaries.vvp
	$(VVP) $<

test-tap: build/tap.vvp build/tap-one.vvp
	$(VVP) build/tap.vvp
	$(VVP) build/tap-one.vvp

test-gate: build/gate.vvp
	$(PYTHON) gen_risk_vectors.py --profile narrow --output build/gate --operations 100
	$(VVP) $< +vector_dir=build/gate
	$(PYTHON) audit_trace.py check --profile narrow --capture build/gate/audit.hex --expected build/gate/expected.txt

build:
	mkdir -p $@

build/narrow.vvp: rtl.f $(RTL) tb_order_risk_gateway.sv | build
	$(IVERILOG) -g2012 -Wall -s tb_order_risk_gateway -o $@ -f rtl.f tb_order_risk_gateway.sv

build/wide.vvp: rtl.f $(RTL) tb_order_risk_gateway.sv | build
	$(IVERILOG) -g2012 -Wall -s tb_order_risk_gateway -Ptb_order_risk_gateway.PRICE_W=24 \
		-Ptb_order_risk_gateway.QTY_W=16 -o $@ -f rtl.f tb_order_risk_gateway.sv

build/boundaries.vvp: rtl.f $(RTL) tb_risk_boundaries.sv | build
	$(IVERILOG) -g2012 -Wall -s tb_risk_boundaries -o $@ -f rtl.f tb_risk_boundaries.sv

build/tap.vvp: rtl.f $(RTL) tb_risk_audit_tap.sv | build
	$(IVERILOG) -g2012 -Wall -s tb_risk_audit_tap -o $@ -f rtl.f tb_risk_audit_tap.sv

build/tap-one.vvp: rtl.f $(RTL) tb_risk_audit_tap.sv | build
	$(IVERILOG) -g2012 -Wall -s tb_risk_audit_tap -Ptb_risk_audit_tap.DEPTH=1 \
		-o $@ -f rtl.f tb_risk_audit_tap.sv

build/narrow-gates.v: $(NATIVE_RTL) | build
	$(YOSYS) -Q -q -T -l build/narrow-gates.log -p 'read_verilog -sv $(NATIVE_RTL); chparam -set NUM_ACCOUNTS 3 -set NUM_INSTRUMENTS 3 -set ORDER_SLOTS 5 -set PRICE_W 8 -set QTY_W 8 -set GEN_W 3 -set EVENT_W 4 $(TOP); synth -top $(TOP); check -assert; write_verilog -noattr $@'

build/gate.vvp: build/narrow-gates.v risk_audit_tap.sv risk_audit_serializer.sv tb_order_risk_gateway.sv
	$(IVERILOG) -g2012 -DRISK_POST_SYNTH -s tb_order_risk_gateway -o $@ $^

build/portfolio-narrow.vvp: $(PORTFOLIO_RTL) $(PORTFOLIO_TB).sv | build
	$(IVERILOG) -g2012 -s $(PORTFOLIO_TB) -o $@ $^

build/portfolio-wide.vvp: $(PORTFOLIO_RTL) $(PORTFOLIO_TB).sv | build
	$(IVERILOG) -g2012 -s $(PORTFOLIO_TB) -P$(PORTFOLIO_TB).PRICE_W=24 \
		-P$(PORTFOLIO_TB).QTY_W=16 -o $@ $^

build/portfolio-singleton.vvp: $(PORTFOLIO_RTL) $(PORTFOLIO_TB).sv | build
	$(IVERILOG) -g2012 -s $(PORTFOLIO_TB) -P$(PORTFOLIO_TB).NUM_ACCOUNTS=1 \
		-P$(PORTFOLIO_TB).NUM_INSTRUMENTS=1 -P$(PORTFOLIO_TB).ORDER_SLOTS=1 \
		-P$(PORTFOLIO_TB).GEN_W=3 -P$(PORTFOLIO_TB).EVENT_W=4 -o $@ $^

test-portfolio: $(patsubst %,build/portfolio-%.vvp,$(PORTFOLIO_PROFILES))
	@set -e; for profile in $(PORTFOLIO_PROFILES); do \
		out=build/portfolio-$$profile; \
		$(PYTHON) -B portfolio_vectors.py generate $$out --profile $$profile \
			--seed $(PORTFOLIO_SEED) --operations $(PORTFOLIO_OPERATIONS); \
		$(VVP) $$out.vvp +vector_dir=$$out; \
		$(PYTHON) -B portfolio_vectors.py check $$out; \
	done

test-portfolio-journal: test-portfolio
	$(PYTHON) -B -m unittest test_portfolio_journal
	mkdir -p build/portfolio-replayed
	$(PYTHON) -B portfolio_journal.py seal --profile narrow build/portfolio-narrow/stimulus.hex \
		build/portfolio-narrow/actual.hex build/portfolio-narrow/recovery.jsonl
	$(PYTHON) -B portfolio_journal.py snapshot build/portfolio-narrow/recovery.jsonl \
		build/portfolio-narrow/snapshot.json
	$(PYTHON) -B portfolio_journal.py export-stimulus build/portfolio-narrow/recovery.jsonl \
		build/portfolio-replayed/stimulus.hex
	cmp build/portfolio-narrow/stimulus.hex build/portfolio-replayed/stimulus.hex
	$(VVP) build/portfolio-narrow.vvp +vector_dir=build/portfolio-replayed
	cmp build/portfolio-narrow/actual.hex build/portfolio-replayed/actual.hex

lint:
	$(VERILATOR) --lint-only -Wall --top-module $(TOP) -f rtl.f
	$(VERILATOR) --lint-only -Wall --top-module risk_audit_tap -f rtl.f
	$(VERILATOR) --lint-only -Wall --top-module risk_audit_serializer -f rtl.f
	$(VERILATOR) --lint-only -Wall --top-module $(PORTFOLIO) -f rtl.f

synth: | build
	$(YOSYS) -Q -q -T -l build/gateway-synth.log -p 'read_verilog -sv $(RTL); synth -top $(TOP); check -assert; stat; write_json build/gateway.json'
	$(YOSYS) -Q -q -T -l build/audit-tap-synth.log -p 'read_verilog -sv $(RTL); synth -top risk_audit_tap; check -assert; stat'
	$(YOSYS) -Q -q -T -l build/audit-serializer-synth.log -p 'read_verilog -sv $(RTL); synth -top risk_audit_serializer; check -assert; stat'
	$(YOSYS) -Q -q -T -l build/portfolio-synth.log -p 'read_verilog -sv $(PORTFOLIO_RTL); synth -top $(PORTFOLIO); check -assert; stat'

formal-portfolio: | build
	$(YOSYS) -Q -q -T -l build/portfolio-formal.log -p 'read_verilog -formal -sv $(PORTFOLIO_RTL); chparam -set NUM_ACCOUNTS 2 -set NUM_INSTRUMENTS 1 -set ORDER_SLOTS 2 -set PRICE_W 3 -set QTY_W 3 -set GEN_W 2 -set EVENT_W 2 $(PORTFOLIO); hierarchy -check -top $(PORTFOLIO); proc; flatten; memory_map; async2sync; chformal -lower; opt; sat -seq 15 -set-at 1 rst 1 -set-init-zero -prove-asserts -verify'
	@rg 'SUCCESS' build/portfolio-formal.log

clean:
	rm -rf build

.PHONY: waveform
waveform: build/boundaries.vvp portfolio-waveform
	$(VVP) $< +wave=build/risk-halt.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/risk-halt.vcd waveform.svg \
		--start 390 --end 525 --title 'Risk gateway · Halt between admission and commit' \
		--signal 'tb_risk_boundaries.clk=Clock' \
		--signal 'tb_risk_boundaries.s_valid=Request valid' \
		--signal 'tb_risk_boundaries.s_ready=Request ready' \
		--signal 'tb_risk_boundaries.s_tag=Request tag' \
		--signal 'tb_risk_boundaries.halt_req=Halt request' \
		--signal 'tb_risk_boundaries.halted=Halted' \
		--signal 'tb_risk_boundaries.m_valid=Reply valid' \
		--signal 'tb_risk_boundaries.m_ready=Reply ready' \
		--signal 'tb_risk_boundaries.m_tag=Reply tag' \
		--signal 'tb_risk_boundaries.m_code=Reply code' \
		--signal 'tb_risk_boundaries.m_open_orders=Open orders'

portfolio-waveform: build/portfolio-narrow.vvp
	$(PYTHON) -B portfolio_vectors.py generate build/portfolio-wave --operations 0
	$(VVP) $< +vector_dir=build/portfolio-wave +wave=build/portfolio-wave/risk.vcd
	$(PYTHON) -B portfolio_vectors.py check build/portfolio-wave
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/portfolio-wave/risk.vcd portfolio-waveform.svg \
		--start 255 --end 720 --title 'Portfolio risk rejects an exposure-increasing amendment' \
		--signal '$(PORTFOLIO_TB).clk=Clock' \
		--signal '$(PORTFOLIO_TB).s_valid=Request valid' \
		--signal '$(PORTFOLIO_TB).s_ready=Request ready' \
		--signal '$(PORTFOLIO_TB).s_op=Operation' \
		--signal '$(PORTFOLIO_TB).m_valid=Receipt valid' \
		--signal '$(PORTFOLIO_TB).m_ready=Receipt ready' \
		--signal '$(PORTFOLIO_TB).m_portfolio_reason=Cap reason' \
		--signal '$(PORTFOLIO_TB).m_account_gross=Account open notional' \
		--signal '$(PORTFOLIO_TB).m_firm_gross=Firm open notional'

.PHONY: test-handoff lint-handoff synth-handoff formal-handoff handoff-waveform

HANDOFF := risk_venue_handoff
HANDOFF_TB := tb_risk_venue_handoff
HANDOFF_RTL := $(PORTFOLIO_RTL) risk_venue_lease.sv risk_venue_history.sv risk_venue_handoff.sv
HANDOFF_IMAGES := $(addprefix build/handoff-,$(addsuffix .vvp,$(PORTFOLIO_PROFILES)))
HANDOFF_TESTS := $(addprefix test-handoff-,$(PORTFOLIO_PROFILES))
HANDOFF_TRIALS ?= 125
HANDOFF_OPTS_wide := -P$(HANDOFF_TB).PRICE_W=24 -P$(HANDOFF_TB).QTY_W=16 -P$(HANDOFF_TB).HISTORY=5
HANDOFF_OPTS_singleton := -P$(HANDOFF_TB).NUM_ACCOUNTS=1 -P$(HANDOFF_TB).NUM_INSTRUMENTS=1 \
	-P$(HANDOFF_TB).ORDER_SLOTS=1 -P$(HANDOFF_TB).VENUES=1 -P$(HANDOFF_TB).HISTORY=1 \
	-P$(HANDOFF_TB).GEN_W=3 -P$(HANDOFF_TB).EVENT_W=4

.PHONY: $(HANDOFF_TESTS)
test: test-handoff
lint: lint-handoff
synth: synth-handoff
waveform: handoff-waveform

test-handoff: $(HANDOFF_TESTS)

$(HANDOFF_TESTS): test-handoff-%: build/handoff-%.vvp
	$(PYTHON) -B check_venue_handoff.py generate build/handoff-$* --profile $* --trials $(HANDOFF_TRIALS)
	$(VVP) $< +vector_dir=build/handoff-$*
	$(PYTHON) -B check_venue_handoff.py check build/handoff-$*

$(HANDOFF_IMAGES): build/handoff-%.vvp: $(HANDOFF_RTL) $(HANDOFF_TB).sv | build
	$(IVERILOG) -g2012 -s $(HANDOFF_TB) $(HANDOFF_OPTS_$*) -o $@ $^

lint-handoff:
	$(VERILATOR) --lint-only -Wall --top-module $(HANDOFF) $(HANDOFF_RTL)
	$(VERILATOR) --lint-only -Wall --top-module $(HANDOFF) -Wno-CMPCONST -GNUM_ACCOUNTS=1 -GNUM_INSTRUMENTS=1 \
		-GORDER_SLOTS=1 -GVENUES=1 -GHISTORY=1 $(HANDOFF_RTL)

synth-handoff: | build
	$(YOSYS) -Q -q -T -m slang -l build/handoff-synth.log -p 'read_slang --top $(HANDOFF) $(HANDOFF_RTL); synth -top $(HANDOFF) -noabc; check -assert; stat'

formal-handoff: | build
	$(YOSYS) -Q -q -T -m slang -l build/lease-formal.log -p 'read_slang --formal -D FORMAL --top risk_venue_lease -G VENUES=2 -G LEASE_W=3 -G TIMER_W=3 risk_venue_lease.sv; prep; memory_map; flatten; async2sync; chformal -lower; opt; sat -seq 12 -set-at 1 rst 1 -prove-asserts -verify'
	$(YOSYS) -Q -q -T -m slang -l build/handoff-formal.log -p 'read_slang --formal -D FORMAL --top $(HANDOFF) -G NUM_ACCOUNTS=1 -G NUM_INSTRUMENTS=1 -G ORDER_SLOTS=1 -G VENUES=1 -G TAG_W=2 -G PRICE_W=3 -G QTY_W=3 -G GEN_W=2 -G EVENT_W=2 -G LEASE_W=2 -G TIMER_W=2 -G REPORT_W=2 -G MATCH_W=2 -G HISTORY=1 -G ACTION_W=2 $(HANDOFF_RTL); prep; memory_map; flatten; async2sync; chformal -lower; opt; sat -seq 15 -set-at 1 rst 1 -prove-asserts -verify'

handoff-waveform: build/handoff-narrow.vvp
	$(PYTHON) -B check_venue_handoff.py generate build/handoff-demo --demo
	$(VVP) $< +vector_dir=build/handoff-demo +wave=build/handoff-demo/risk.vcd
	$(PYTHON) -B check_venue_handoff.py check build/handoff-demo
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/handoff-demo/risk.vcd handoff-waveform.svg \
		--start 175 --end 555 --title 'Venue handoff revokes a never-transferred order and unwinds its reservation' \
		--signal '$(HANDOFF_TB).link_loss=Link loss' \
		--signal '$(HANDOFF_TB).venue_allowed=Venue allowed' \
		--signal '$(HANDOFF_TB).tx_valid=Egress valid' \
		--signal '$(HANDOFF_TB).tx_ready=Egress ready' \
		--signal '$(HANDOFF_TB).tx_applicable=Egress applicable' \
		--signal '$(HANDOFF_TB).m_valid=Audit valid' \
		--signal '$(HANDOFF_TB).m_source=Audit source' \
		--signal '$(HANDOFF_TB).ctl_m_gross=Last firm snapshot'

CHECKPOINT := risk_checkpoint_reconcile
CHECKPOINT_TB := tb_risk_checkpoint_reconcile
CHECKPOINT_RTL := risk_checkpoint_gate.sv risk_checkpoint_reconcile.sv
CHECKPOINT_TESTS := $(addprefix test-checkpoint-,$(PORTFOLIO_PROFILES))
CHECKPOINT_IMAGES := $(addprefix build/checkpoint-,$(addsuffix .vvp,$(PORTFOLIO_PROFILES)))
CHECKPOINT_TRIALS ?= 100
CHECKPOINT_SEED ?= 7003
CHECKPOINT_OPTS_wide := -P$(CHECKPOINT_TB).PRICE_W=24 -P$(CHECKPOINT_TB).QTY_W=16
CHECKPOINT_OPTS_singleton := -P$(CHECKPOINT_TB).ACCOUNTS=1 -P$(CHECKPOINT_TB).INSTRUMENTS=1 \
	-P$(CHECKPOINT_TB).SLOTS=1 -P$(CHECKPOINT_TB).GEN_W=3 -P$(CHECKPOINT_TB).EVENT_W=4

.PHONY: test-checkpoint $(CHECKPOINT_TESTS) lint-checkpoint synth-checkpoint formal-checkpoint checkpoint-waveform

test: test-checkpoint
lint: lint-checkpoint
synth: synth-checkpoint
waveform: checkpoint-waveform

test-checkpoint: $(CHECKPOINT_TESTS)
	$(PYTHON) -B -m unittest test_risk_checkpoint

$(CHECKPOINT_TESTS): test-checkpoint-%: build/checkpoint-%.vvp
	$(PYTHON) -B checkpoint_vectors.py build/checkpoint-$* --profile $* \
		--seed $(CHECKPOINT_SEED) --trials $(CHECKPOINT_TRIALS)
	$(VVP) $< +vectors=build/checkpoint-$*/vectors.txt

$(CHECKPOINT_IMAGES): build/checkpoint-%.vvp: $(CHECKPOINT_RTL) $(PORTFOLIO_RTL) $(CHECKPOINT_TB).sv | build
	$(IVERILOG) -g2012 -s $(CHECKPOINT_TB) $(CHECKPOINT_OPTS_$*) -o $@ $^

lint-checkpoint:
	$(VERILATOR) --lint-only -Wall --top-module $(CHECKPOINT) $(CHECKPOINT_RTL)

synth-checkpoint: | build
	$(YOSYS) -Q -q -T -m slang -l build/checkpoint-synth.log -p 'read_slang --top $(CHECKPOINT) $(CHECKPOINT_RTL); synth -top $(CHECKPOINT) -noabc; check -assert; stat'

formal-checkpoint: | build
	$(YOSYS) -Q -q -T -m slang -l build/checkpoint-formal.log -p 'read_slang --formal -D FORMAL --top $(CHECKPOINT) -G ACCOUNTS=1 -G SLOTS=1 -G TOTAL_W=4 -G ID_W=3 $(CHECKPOINT_RTL); prep; memory_map; flatten; async2sync; chformal -lower; opt; sat -seq 18 -set-at 1 rst 1 -prove-asserts -verify'
	@rg 'SUCCESS' build/checkpoint-formal.log

checkpoint-waveform: build/checkpoint-narrow.vvp
	$(PYTHON) -B checkpoint_vectors.py build/checkpoint-wave --trials 0
	$(VVP) $< +vectors=build/checkpoint-wave/vectors.txt +wave=build/checkpoint-wave/checkpoint.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/checkpoint-wave/checkpoint.vcd checkpoint-waveform.svg \
		--start 250 --end 1070 --title 'Checkpoint fences new orders, drains audit, and compares each scope' \
		--signal '$(CHECKPOINT_TB).phase=Transaction phase' \
		--signal '$(CHECKPOINT_TB).admit_live=Live admission enabled' \
		--signal '$(CHECKPOINT_TB).order_in_valid=New order offer' \
		--signal '$(CHECKPOINT_TB).order_in_ready=Order ingress ready' \
		--signal '$(CHECKPOINT_TB).order_valid=Existing audit valid' \
		--signal '$(CHECKPOINT_TB).order_ready=Existing audit ready' \
		--signal '$(CHECKPOINT_TB).native_valid=Internal read valid' \
		--signal '$(CHECKPOINT_TB).native_ready=Internal read ready' \
		--signal '$(CHECKPOINT_TB).report_valid=Scope report valid' \
		--signal '$(CHECKPOINT_TB).report_scope=Scope index' \
		--signal '$(CHECKPOINT_TB).gross=Read open notional' \
		--signal '$(CHECKPOINT_TB).done_valid=Completion valid' \
		--signal '$(CHECKPOINT_TB).done_ready=Completion ready'

BASKET_TOP := risk_basket_gateway
BASKET_TB := tb_risk_basket_gateway
BASKET_RTL := $(shell cat basket.f)
BASKET_PROFILES := normal wide small
BASKET_TESTS := $(addprefix test-basket-,$(BASKET_PROFILES))
BASKET_IMAGES := $(addsuffix /engine.vvp,$(addprefix build/basket/,$(BASKET_PROFILES)))
BASKET_TRIALS ?= 60
BASKET_SEED ?= 38641

.PHONY: test-basket $(BASKET_TESTS) lint-basket synth-basket formal-basket basket-waveform
test: test-basket
lint: lint-basket
synth: synth-basket
waveform: basket-waveform

test-basket: $(BASKET_TESTS)

$(BASKET_IMAGES): build/basket/%/engine.vvp: $(PORTFOLIO_RTL) $(BASKET_RTL) $(BASKET_TB).sv basket_verify.py
	mkdir -p $(dir $@)
	$(IVERILOG) -g2012 -s $(BASKET_TB) `$(PYTHON) -B basket_verify.py parameters --profile $*` -o $@ $(filter %.sv,$^)

$(BASKET_TESTS): test-basket-%: build/basket/%/engine.vvp
	$(PYTHON) -B basket_verify.py generate build/basket/$*/vectors.txt --profile $* \
		--trials $(BASKET_TRIALS) --seed $(BASKET_SEED)
	$(VVP) $< +vectors=build/basket/$*/vectors.txt

lint-basket:
	$(VERILATOR) --lint-only -Wall --top-module $(BASKET_TOP) $(PORTFOLIO_RTL) $(BASKET_RTL)

synth-basket: | build
	$(YOSYS) -Q -q -T -m slang -l build/basket-synth.log -p 'read_slang --top $(BASKET_TOP) $(PORTFOLIO_RTL) $(BASKET_RTL); synth -top $(BASKET_TOP) -noabc; check -assert; stat'

formal-basket: | build
	cd formal && $(SBY) -f --prefix ../build/formal-basket basket.sby

basket-waveform: build/basket/normal/engine.vvp ../scripts/render_vcd_waveform.py
	$(PYTHON) -B basket_verify.py generate build/basket-wave/vectors.txt --trials 0
	$(VVP) $< +vectors=build/basket-wave/vectors.txt +wave=build/basket-wave/native.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/basket-wave/native.vcd basket-waveform.svg \
		--start 2810 --end 4350 --title 'Prepared two-leg basket commits once and releases both native receipts' \
		--signal '$(BASKET_TB).frozen=Ordinary admission fenced' \
		--signal '$(BASKET_TB).phase=Transaction phase' \
		--signal '$(BASKET_TB).m_valid=Old ordinary receipt valid' \
		--signal '$(BASKET_TB).m_ready=Old ordinary receipt ready' \
		--signal '$(BASKET_TB).prepared_valid=Prepared verdict valid' \
		--signal '$(BASKET_TB).prepared_gross=Proposed firm gross' \
		--signal '$(BASKET_TB).decision_valid=Operator decision' \
		--signal '$(BASKET_TB).active_context=Visible native context' \
		--signal '$(BASKET_TB).visible_firm_gross=Selected native receipt gross' \
		--signal '$(BASKET_TB).done_valid=Final verdict valid' \
		--signal '$(BASKET_TB).member_valid=Member receipt valid' \
		--signal '$(BASKET_TB).member_index=Member index'

SCENARIO := risk_scenario_gate
SCENARIO_TB := tb_risk_scenario_gate
SCENARIO_SEED ?= 93487
SCENARIO_GROUPS ?= 120
SCENARIO_TESTS := test-scenario-main test-scenario-odd test-scenario-single
SCENARIO_PARAMS_main := 3 4 5 6
SCENARIO_PARAMS_odd := 2 3 2 5
SCENARIO_PARAMS_single := 1 1 1 3

.PHONY: test-scenarios $(SCENARIO_TESTS) lint-scenarios synth-scenarios formal-scenarios scenario-waveform
test: test-scenarios
lint: lint-scenarios
synth: synth-scenarios
waveform: scenario-waveform

test-scenarios: $(SCENARIO_TESTS)

build/scenario-%.vvp: $(SCENARIO).sv $(SCENARIO_TB).sv | build
	set -- $(SCENARIO_PARAMS_$*); \
	$(IVERILOG) -g2012 -Wall -s $(SCENARIO_TB) -o $@ -P$(SCENARIO_TB).ACCOUNTS=$$1 \
		-P$(SCENARIO_TB).INSTRUMENTS=$$2 -P$(SCENARIO_TB).SCENARIOS=$$3 \
		-P$(SCENARIO_TB).MAX_ROWS=$$4 $^

$(SCENARIO_TESTS): test-scenario-%: build/scenario-%.vvp
	set -- $(SCENARIO_PARAMS_$*); \
	$(PYTHON) -B scenario_gate_vectors.py build/scenario-$*.hex --accounts $$1 \
		--instruments $$2 --scenarios $$3 --rows $$4 --seed $(SCENARIO_SEED) --groups $(SCENARIO_GROUPS)
	$(VVP) $< +vectors=build/scenario-$*.hex

lint-scenarios:
	$(VERILATOR) --lint-only -Wall --top-module $(SCENARIO) $(SCENARIO).sv
	$(VERILATOR) --lint-only -Wall --top-module $(SCENARIO) -GACCOUNTS=1 -GINSTRUMENTS=1 -GSCENARIOS=1 $(SCENARIO).sv

synth-scenarios: | build
	$(YOSYS) -Q -q -T -m slang -l build/scenario-synth.log -p 'read_slang --top $(SCENARIO) $(SCENARIO).sv; synth -top $(SCENARIO); check -assert; stat'

formal-scenarios: | build
	cd formal && $(SBY) -f --prefix ../build/formal-scenarios scenarios.sby

scenario-waveform: build/scenario-main.vvp
	$(PYTHON) -B scenario_gate_vectors.py build/scenario-wave.hex --accounts 3 --instruments 4 \
		--scenarios 5 --rows 6 --seed 93487 --groups 0
	$(VVP) $< +vectors=build/scenario-wave.hex +wave=build/scenario.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/scenario.vcd scenario-waveform.svg \
		--start 4810 --end 5310 --title 'Scenario risk · A policy install invalidates a prepared projection' \
		--signal '$(SCENARIO_TB).clk=Clock' \
		--signal '$(SCENARIO_TB).m_valid=Score valid' \
		--signal '$(SCENARIO_TB).m_ready=Score ready' \
		--signal '$(SCENARIO_TB).m_scenario=Scenario index' \
		--signal '$(SCENARIO_TB).m_pass=Within cap' \
		--signal '$(SCENARIO_TB).decision_valid=Commit decision' \
		--signal '$(SCENARIO_TB).cfg_valid=Install request' \
		--signal '$(SCENARIO_TB).active_epoch=Active policy epoch' \
		--signal '$(SCENARIO_TB).done_valid=Receipt valid' \
		--signal '$(SCENARIO_TB).done_status=Receipt status' \
		--signal '$(SCENARIO_TB).done_epoch=Receipt policy epoch'

DRAWDOWN := risk_drawdown_guard
DRAWDOWN_TB := tb_risk_drawdown_guard
DRAWDOWN_SEED ?= 38319
DRAWDOWN_CYCLES ?= 1300
DRAWDOWN_CASES := drawdown-single drawdown-main drawdown-odd

.PHONY: test-drawdown $(DRAWDOWN_CASES) lint-drawdown synth-drawdown formal-drawdown drawdown-waveform
test: test-drawdown
lint: lint-drawdown
synth: synth-drawdown
waveform: drawdown-waveform

test-drawdown: $(DRAWDOWN_CASES) build/drawdown-link.vvp
	$(VVP) build/drawdown-link.vvp

define drawdown_case
build/drawdown-$(1).vvp: $(DRAWDOWN).sv $(DRAWDOWN_TB).sv | build
	$(IVERILOG) -g2012 -s $(DRAWDOWN_TB) -P$(DRAWDOWN_TB).ACCOUNTS=$(2) -o $$@ $$^

drawdown-$(1): build/drawdown-$(1).vvp
	$(PYTHON) -B risk_drawdown_vectors.py build/drawdown-$(1).hex --accounts $(2) \
		--seed $(DRAWDOWN_SEED) --cycles $(DRAWDOWN_CYCLES)
	$(VVP) $$< +vectors=build/drawdown-$(1).hex
endef

$(eval $(call drawdown_case,single,1))
$(eval $(call drawdown_case,main,3))
$(eval $(call drawdown_case,odd,5))

build/drawdown-link.vvp: $(NATIVE_RTL) $(DRAWDOWN).sv tb_risk_drawdown_link.sv | build
	$(IVERILOG) -g2012 -s tb_risk_drawdown_link -o $@ $^

lint-drawdown:
	$(VERILATOR) --lint-only -Wall --top-module $(DRAWDOWN) $(DRAWDOWN).sv
	$(VERILATOR) --lint-only -Wall --top-module $(DRAWDOWN) -GACCOUNTS=1 $(DRAWDOWN).sv

synth-drawdown: | build
	$(YOSYS) -Q -q -T -m slang -l build/drawdown-synth.log -p 'read_slang --top $(DRAWDOWN) $(DRAWDOWN).sv; synth -top $(DRAWDOWN) -noabc; check -assert; stat'

formal-drawdown: | build
	cd formal && $(SBY) -f --prefix ../build/drawdown-formal drawdown.sby

drawdown-waveform: build/drawdown-link.vvp
	$(VVP) $< +wave=build/drawdown-link.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/drawdown-link.vcd drawdown-waveform.svg \
		--start 140 --end 367 --title 'An exact loss boundary halts admission while native settlement continues' \
		--signal 'tb_risk_drawdown_link.clk=Clock' \
		--signal 'tb_risk_drawdown_link.s_valid=Native request valid' \
		--signal 'tb_risk_drawdown_link.mark_valid=Adverse mark' \
		--signal 'tb_risk_drawdown_link.halt_request=Same-edge halt' \
		--signal 'tb_risk_drawdown_link.trip_accounts=Latched account trip' \
		--signal 'tb_risk_drawdown_link.m_valid=Native reply valid' \
		--signal 'tb_risk_drawdown_link.m_tag=Native reply tag' \
		--signal 'tb_risk_drawdown_link.m_code=Native status' \
		--signal 'tb_risk_drawdown_link.m_open_notional=Open reserve' \
		--signal 'tb_risk_drawdown_link.m_executed_notional=Executed amount'
