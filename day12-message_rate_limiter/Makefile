PYTHON ?= python3
IVERILOG ?= iverilog
VVP ?= vvp
VERILATOR ?= verilator
YOSYS ?= yosys
SBY ?= sby
SEED ?= 121203
OPERATIONS ?= 1500
RTL := $(shell cat rtl.f)
TOP := message_rate_limiter
HIERARCHY_RTL := $(shell cat rtl_hierarchical.f)
HIERARCHY_TOP := hierarchical_rate_limiter
DEFERRED_RTL := $(shell cat rtl_deferred.f)
DEFERRED_TOP := deferred_rate_scheduler

.PHONY: all test test-python test-refill test-matrix test-workload test-gate test-netlist lint synth formal clean
.PHONY: test-hierarchy waveform-hierarchy
.PHONY: test-deferred waveform-deferred formal-deferred
all: test

test: test-python test-refill test-matrix test-workload test-gate test-hierarchy test-deferred

test-python:
	$(PYTHON) -B -m unittest discover

test-refill: build/refill.vvp
	$(VVP) $<

test-matrix:
	$(PYTHON) -B run_limiter_matrix.py --iverilog "$(IVERILOG)" --vvp "$(VVP)" \
		--seed $(SEED) --operations $(OPERATIONS)

test-workload:
	$(PYTHON) -B limiter_cli.py sample build/demo
	$(PYTHON) -B limiter_cli.py prepare build/demo/workload.csv build/demo-run --stalls build/demo/stalls.csv --run --iverilog "$(IVERILOG)" --vvp "$(VVP)" > build/demo-run.log

test-gate:
	$(PYTHON) -B run_gate_matrix.py --iverilog "$(IVERILOG)" --vvp "$(VVP)"

test-hierarchy:
	$(PYTHON) -B run_hierarchical_limiter.py --iverilog "$(IVERILOG)" --vvp "$(VVP)"

test-deferred:
	$(PYTHON) -B run_deferred_scheduler.py --iverilog "$(IVERILOG)" --vvp "$(VVP)"

waveform-deferred:
	$(PYTHON) -B run_deferred_scheduler.py --example --iverilog "$(IVERILOG)" --vvp "$(VVP)" \
		--wave build/deferred/example/deferred.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/deferred/example/deferred.vcd deferred_waveform.svg \
		--start 70 --end 535 --title 'Deferred limiter · A blocked tenant does not hold another tenant' \
		--signal 'tb_deferred_rate_scheduler.s_valid=Ingress valid' \
		--signal 'tb_deferred_rate_scheduler.s_tag=Ingress tag' \
		--signal 'tb_deferred_rate_scheduler.occupancy=Packed queue occupancy' \
		--signal 'tb_deferred_rate_scheduler.m_valid=Result valid' \
		--signal 'tb_deferred_rate_scheduler.m_ready=Result ready' \
		--signal 'tb_deferred_rate_scheduler.m_tag=Result tag' \
		--signal 'tb_deferred_rate_scheduler.m_status=Result status' \
		--signal 'tb_deferred_rate_scheduler.m_ttl=Remaining queue lifetime'

waveform-hierarchy:
	$(PYTHON) -B run_hierarchical_limiter.py --iverilog "$(IVERILOG)" --vvp "$(VVP)" \
		--profile default --commands 0 --wave build/hierarchy/default/reservations.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/hierarchy/default/reservations.vcd hierarchy_waveform.svg \
		--start 115 --end 205 --title 'A protected group reserve remains available to a control session' \
		--signal 'tb_hierarchical_rate_limiter.clk=Clock' \
		--signal 'tb_hierarchical_rate_limiter.s_tag=Request tag' \
		--signal 'tb_hierarchical_rate_limiter.s_amount=Token charge' \
		--signal 'tb_hierarchical_rate_limiter.m_tag=Result tag' \
		--signal 'tb_hierarchical_rate_limiter.m_status=Result status' \
		--signal 'tb_hierarchical_rate_limiter.m_critical=Critical session' \
		--signal 'tb_hierarchical_rate_limiter.m_detail=Scope mask' \
		--signal 'tb_hierarchical_rate_limiter.port_balance=Port balance' \
		--signal 'tb_hierarchical_rate_limiter.group_balance=Group balance' \
		--signal 'tb_hierarchical_rate_limiter.session_balance=Session balance'

test-netlist: synth
	$(PYTHON) -B run_limiter_netlist.py --iverilog "$(IVERILOG)" --vvp "$(VVP)" --seed $(SEED)

build:
	mkdir -p $@

build/refill.vvp: rate_refill.sv tb_rate_refill.sv | build
	$(IVERILOG) -g2012 -Wall -s tb_rate_refill -o $@ $^

lint:
	$(VERILATOR) --lint-only -Wall --top-module $(TOP) -f rtl.f
	$(VERILATOR) --lint-only -Wall --top-module message_rate_gate -f rtl.f
	$(VERILATOR) --lint-only -Wall --top-module $(HIERARCHY_TOP) -f rtl_hierarchical.f
	$(VERILATOR) --lint-only -Wall --top-module $(DEFERRED_TOP) -f rtl_deferred.f

synth: | build
	$(YOSYS) -Q -q -T -l build/rate-limiter-synth.log -m slang -p 'read_slang --top $(TOP) $(RTL); synth -top $(TOP); check -assert; stat; write_json build/limiter.json; write_verilog -noattr build/limiter-netlist.v'
	$(YOSYS) -Q -q -T -l build/rate-gate-synth.log -m slang -p 'read_slang --top message_rate_gate $(RTL); synth -top message_rate_gate; check -assert; stat; write_json build/gate.json'
	$(YOSYS) -Q -q -T -l build/rate-hierarchy-synth.log -m slang -p 'read_slang --top $(HIERARCHY_TOP) $(HIERARCHY_RTL); synth -top $(HIERARCHY_TOP); check -assert; stat; write_json build/hierarchy.json'
	$(YOSYS) -Q -q -T -l build/deferred-synth.log -m slang -p 'read_slang --top $(DEFERRED_TOP) $(DEFERRED_RTL); synth -top $(DEFERRED_TOP); check -assert; stat; write_json build/deferred.json'

formal: | build
	cd formal && $(SBY) -f --prefix ../build/formal limiter.sby

formal-deferred:
	mkdir -p build/deferred
	cd formal && $(SBY) -f --prefix ../build/deferred/formal deferred.sby

clean:
	rm -rf build

.PHONY: waveform
waveform:
	$(PYTHON) -B run_gate_matrix.py --iverilog "$(IVERILOG)" --vvp "$(VVP)" --wave build/forwarding-gate.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/forwarding-gate.vcd waveform.svg \
		--start 11 --end 60 --title 'Rate gate · Independent audit and payload handshakes' \
		--signal 'tb_message_rate_gate.clk=Clock' \
		--signal 'tb_message_rate_gate.s_valid=Request valid' \
		--signal 'tb_message_rate_gate.s_ready=Request ready' \
		--signal 'tb_message_rate_gate.s_tag=Request tag' \
		--signal 'tb_message_rate_gate.audit_valid=Audit valid' \
		--signal 'tb_message_rate_gate.audit_ready=Audit ready' \
		--signal 'tb_message_rate_gate.audit_tag=Audit tag' \
		--signal 'tb_message_rate_gate.audit_status=Audit status' \
		--signal 'tb_message_rate_gate.out_valid=Forward valid' \
		--signal 'tb_message_rate_gate.out_ready=Forward ready' \
		--signal 'tb_message_rate_gate.out_tag=Forward tag'

SLIDING_RTL := quota_window_projection.sv sliding_quota_guard.sv sliding_quota_gate.sv
SLIDING_TB := tb_sliding_quota_guard
.PHONY: test-sliding lint-sliding synth-sliding formal-sliding waveform-sliding
test: test-sliding
lint: lint-sliding
synth: synth-sliding
formal: formal-sliding
waveform: waveform-sliding

define sliding_case
build/sliding-$(1).vvp: $(SLIDING_RTL) $(SLIDING_TB).sv | build
	$(IVERILOG) -g2012 -s $(SLIDING_TB) -P$(SLIDING_TB).SESSIONS=$(2) \
		-P$(SLIDING_TB).HISTORY_LOG=$(3) -P$(SLIDING_TB).COST_W=$(4) \
		-P$(SLIDING_TB).TICK_W=$(5) -o $$@ $$^
build/sliding-$(1).hex: sliding_quota_vectors.py sliding_quota_model.py | build
	$(PYTHON) -B sliding_quota_vectors.py $$@ --sessions $(2) --log $(3) \
		--cost $(4) --tick $(5) --seed $(6)
.PHONY: sliding-$(1)
sliding-$(1): build/sliding-$(1).vvp build/sliding-$(1).hex
	$(VVP) $$< +tape=build/sliding-$(1).hex
endef

$(eval $(call sliding_case,main,5,3,12,40,16114))
$(eval $(call sliding_case,tiny,1,2,5,8,1212))
$(eval $(call sliding_case,depth,3,4,8,16,30848))

build/sliding-gate.vvp: $(SLIDING_RTL) tb_sliding_quota_gate.sv | build
	$(IVERILOG) -g2012 -s tb_sliding_quota_gate -o $@ $^

test-sliding: sliding-main sliding-tiny sliding-depth build/sliding-gate.vvp
	$(VVP) build/sliding-gate.vvp

lint-sliding:
	$(VERILATOR) --lint-only -Wall --top-module sliding_quota_gate $(SLIDING_RTL)

synth-sliding: | build
	$(YOSYS) -Q -q -m slang -l build/sliding-synth.log -p 'read_slang --top sliding_quota_gate $(SLIDING_RTL); synth -top sliding_quota_gate -noabc; check -assert; stat'

formal-sliding: | build
	cd formal && $(SBY) -f --prefix ../build/sliding-proof sliding_quota.sby

waveform-sliding: build/sliding-main.vvp build/sliding-main.hex
	$(VVP) $< +tape=build/sliding-main.hex +wave=build/sliding-window.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/sliding-window.vcd sliding-waveform.svg \
		--start 35 --end 199 --title 'Rolling quota · A held limit result reports the exact retry tick' \
		--signal '$(SLIDING_TB).clk=Clock' --signal '$(SLIDING_TB).active_epoch=Policy epoch' \
		--signal '$(SLIDING_TB).s_valid=Offer valid' --signal '$(SLIDING_TB).s_ready=Offer ready' \
		--signal '$(SLIDING_TB).m_valid=Receipt valid' --signal '$(SLIDING_TB).m_ready=Receipt ready' \
		--signal '$(SLIDING_TB).m_blocked=Blocking scopes' --signal '$(SLIDING_TB).m_tick=Offer tick' \
		--signal '$(SLIDING_TB).m_retry_tick=First retry tick'

BURST_RTL := $(SLIDING_RTL) sliding_quota_burst.sv
BURST_TB := tb_sliding_quota_burst
.PHONY: test-burst lint-burst synth-burst formal-burst waveform-burst
test: test-burst
lint: lint-burst
synth: synth-burst
formal: formal-burst
waveform: waveform-burst

define burst_case
build/quota-burst-$(1).vvp: $(BURST_RTL) $(BURST_TB).sv | build
	$(IVERILOG) -g2012 -s $(BURST_TB) -P$(BURST_TB).SESSIONS=$(2) -P$(BURST_TB).DEPTH=$(3) -o $$@ $$^
build/quota-burst-$(1).hex: quota_burst_vectors.py sliding_quota_model.py | build
	$(PYTHON) -B quota_burst_vectors.py $$@ --sessions $(2) --depth $(3) --seed $(4)
.PHONY: burst-$(1)
burst-$(1): build/quota-burst-$(1).vvp build/quota-burst-$(1).hex
	$(VVP) $$< +tape=build/quota-burst-$(1).hex
endef

$(eval $(call burst_case,main,3,5,31120))
$(eval $(call burst_case,solo,1,3,59831))
$(eval $(call burst_case,wide,5,8,13004))

test-burst: burst-main burst-solo burst-wide

lint-burst:
	$(VERILATOR) --lint-only -Wall --top-module sliding_quota_burst $(BURST_RTL)

synth-burst: | build
	$(YOSYS) -Q -q -m slang -l build/quota-burst-synth.log -p 'read_slang --top sliding_quota_burst $(BURST_RTL); synth -top sliding_quota_burst -noabc; check -assert; stat'

formal-burst: | build
	cd formal && $(SBY) -f --prefix ../build/quota-burst-proof quota_burst.sby

waveform-burst: build/quota-burst-main.vvp build/quota-burst-main.hex
	$(VVP) $< +tape=build/quota-burst-main.hex +wave=build/quota-burst.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/quota-burst.vcd quota-burst-waveform.svg \
		--start 40 --end 435 --title 'A staged burst pays one quota charge and retains its policy epoch' \
		--signal '$(BURST_TB).begin_valid=Group header' --signal '$(BURST_TB).row_valid=Upload row' \
		--signal '$(BURST_TB).active_epoch=Current policy epoch' \
		--signal '$(BURST_TB).m_valid=Authorized payload' --signal '$(BURST_TB).m_ready=Payload ready' \
		--signal '$(BURST_TB).done_status=Group verdict' --signal '$(BURST_TB).done_valid=Held report' \
		--signal '$(BURST_TB).done_epoch=Charged policy epoch' --signal '$(BURST_TB).done_total_cost=Aggregate cost'

CALENDAR := scheduled_quota_ledger
CALENDAR_TB := tb_scheduled_quota_ledger
CALENDAR_RTL := quota_calendar_peak.sv $(CALENDAR).sv
CALENDAR_CASES := calendar-main calendar-private calendar-long
CALENDAR_SEED ?= 36919
CALENDAR_CYCLES ?= 1800

.PHONY: test-calendar lint-calendar synth-calendar formal-calendar calendar-waveform $(CALENDAR_CASES)
test: test-calendar
lint: lint-calendar
synth: synth-calendar
formal: formal-calendar
waveform: calendar-waveform

test-calendar: $(CALENDAR_CASES)

define calendar_case
build/calendar-$(1).vvp: $(CALENDAR_RTL) $(CALENDAR_TB).sv | build
	$(IVERILOG) -g2012 -Wall -s $(CALENDAR_TB) -P$(CALENDAR_TB).SESSIONS=$(2) \
		-P$(CALENDAR_TB).TICKETS=$(3) -P$(CALENDAR_TB).SPAN_LOG=$(4) -o $$@ $$^

calendar-$(1): build/calendar-$(1).vvp
	$(PYTHON) -B calendar_quota_vectors.py build/calendar-$(1).hex --sessions $(2) --tickets $(3) \
		--span $(5) --seed $(CALENDAR_SEED) --cycles $(CALENDAR_CYCLES)
	$(VVP) $$< +vectors=build/calendar-$(1).hex
endef

$(eval $(call calendar_case,main,3,6,2,4))
$(eval $(call calendar_case,private,1,2,2,4))
$(eval $(call calendar_case,long,2,5,3,8))

lint-calendar:
	$(VERILATOR) --lint-only -Wall --top-module $(CALENDAR) $(CALENDAR_RTL)
	$(VERILATOR) --lint-only -Wall --top-module $(CALENDAR) -GSESSIONS=1 -GTICKETS=1 -GSPAN_LOG=0 $(CALENDAR_RTL)

synth-calendar: | build
	$(YOSYS) -Q -q -m slang -l build/calendar-synth.log -p 'read_slang --top $(CALENDAR) $(CALENDAR_RTL); synth -top $(CALENDAR) -noabc; check -assert; stat'

formal-calendar: | build
	cd formal && $(SBY) -f --prefix ../build/calendar-formal calendar.sby

calendar-waveform: build/calendar-main.vvp
	$(PYTHON) -B calendar_quota_vectors.py build/calendar-wave.hex --sessions 3 --tickets 6 --span 4 --cycles 0
	$(VVP) $< +vectors=build/calendar-wave.hex +wave=build/calendar.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/calendar.vcd quota-calendar-waveform.svg \
		--start 95 --end 245 --title 'Future quota checks and exact transmit-edge claims' \
		--signal '$(CALENDAR_TB).clk=Clock' \
		--signal '$(CALENDAR_TB).now_tick=Calendar tick' \
		--signal '$(CALENDAR_TB).ctl_valid=Control valid' \
		--signal '$(CALENDAR_TB).ctl_ready=Control ready' \
		--signal '$(CALENDAR_TB).ctl_m_status=Control status' \
		--signal '$(CALENDAR_TB).ctl_m_port_peak=Projected port peak' \
		--signal '$(CALENDAR_TB).claim_valid=Claim attempt' \
		--signal '$(CALENDAR_TB).claim_fire=Transmit handoff' \
		--signal '$(CALENDAR_TB).claim_m_status=Claim status'

PROFILE_BUILD := build/profile
PROFILE_TOP := transactional_rate_limiter
PROFILE_TB := tb_$(PROFILE_TOP)
PROFILE_RTL := $(shell cat rtl_profile.f)
PROFILE_CASES := profile-main profile-narrow
.PHONY: test-profile lint-profile synth-profile formal-profile waveform-profile $(PROFILE_CASES)
test: test-profile
lint: lint-profile
synth: synth-profile
formal: formal-profile
waveform: waveform-profile

define profile_case
$(PROFILE_BUILD)/$(1).vvp: $(PROFILE_TB).sv $(PROFILE_RTL) rtl_profile.f
	mkdir -p $(PROFILE_BUILD)
	$(IVERILOG) -g2012 -s $(PROFILE_TB) -P$(PROFILE_TB).TOKEN_W=$(2) \
		-P$(PROFILE_TB).EPOCH_W=$(3) -P$(PROFILE_TB).TXN_W=$(4) -o $$@ -f rtl_profile.f $$<

profile-$(1): $(PROFILE_BUILD)/$(1).vvp
	$(PYTHON) -B transactional_limiter_vectors.py $(PROFILE_BUILD)/$(1).txt \
		--tokens $(2) --epochs $(3) --owners $(4) --seed $(5)
	$(VVP) $$< +vectors=$(PROFILE_BUILD)/$(1).txt
endef
$(eval $(call profile_case,main,8,4,6,12342))
$(eval $(call profile_case,narrow,6,3,4,12258))

test-profile: $(PROFILE_CASES)

lint-profile:
	$(VERILATOR) --lint-only -Wall --top-module $(PROFILE_TOP) -f rtl_profile.f
	$(VERILATOR) --lint-only -Wall --top-module $(PROFILE_TOP) -GGROUPS=1 -GSESSIONS=1 -f rtl_profile.f

synth-profile:
	mkdir -p $(PROFILE_BUILD)
	$(YOSYS) -Q -q -T -m slang -l $(PROFILE_BUILD)/synth.log -p 'read_slang --top $(PROFILE_TOP) $(PROFILE_RTL); synth -top $(PROFILE_TOP) -noabc; check -assert; stat'

formal-profile:
	mkdir -p $(PROFILE_BUILD)
	$(YOSYS) -Q -q -T -m slang -l $(PROFILE_BUILD)/formal.log -p 'read_slang --formal -D FORMAL_ATOMIC_PROFILES --top $(PROFILE_TOP) -G GROUPS=1 -G SESSIONS=1 -G TICK_W=4 -G TOKEN_W=3 -G EPOCH_W=2 -G TXN_W=2 -G DATA_W=4 $(PROFILE_RTL); prep; memory_map; flatten; async2sync; chformal -lower; opt; sat -seq 13 -set-assumes -prove-asserts -verify'

waveform-profile: $(PROFILE_BUILD)/main.vvp ../scripts/render_vcd_waveform.py
	$(PYTHON) -B transactional_limiter_vectors.py $(PROFILE_BUILD)/wave.txt --seed 12342
	$(VVP) $< +vectors=$(PROFILE_BUILD)/wave.txt +wave=$(PROFILE_BUILD)/native.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(PROFILE_BUILD)/native.vcd atomic-profile-debt-waveform.svg \
		--start 115 --end 258 --title 'Day 12 · Live profile shrink preserves 17 units of shared debt' \
		--signal '$(PROFILE_TB).active_epoch=Active profile epoch' \
		--signal '$(PROFILE_TB).tx_epoch=Held message epoch' \
		--signal '$(PROFILE_TB).tx_valid=Egress word valid' \
		--signal '$(PROFILE_TB).tx_ready=Egress sink ready' \
		--signal '$(PROFILE_TB).port_debt_before=Port debt before offer' \
		--signal '$(PROFILE_TB).port_debt_after=Port debt after offer' \
		--signal '$(PROFILE_TB).a_status=Current audit status'
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(PROFILE_BUILD)/native.vcd atomic-profile-rollback-waveform.svg \
		--start 255 --end 536 --title 'Day 12 · Failed profile transactions preserve the active epoch and unpaid debt' \
		--signal '$(PROFILE_TB).ctl_op=Control operation' \
		--signal '$(PROFILE_TB).ctl_m_status=Control receipt status' \
		--signal '$(PROFILE_TB).transaction_poisoned=Poisoned staging image' \
		--signal '$(PROFILE_TB).active_epoch=Active profile epoch' \
		--signal '$(PROFILE_TB).now_tick=Absolute admission tick' \
		--signal '$(PROFILE_TB).port_debt_before=Port debt before offer' \
		--signal '$(PROFILE_TB).a_status=Current audit status'

ROLL_DEFER_BUILD := build/rolling-deferred
ROLL_DEFER_TOP := rolling_quota_scheduler
ROLL_DEFER_TB := tb_$(ROLL_DEFER_TOP)
ROLL_DEFER_RTL := $(shell cat rtl_rolling_deferred.f)
ROLL_DEFER_CASES := rolling-deferred-multi rolling-deferred-single
.PHONY: test-rolling-deferred lint-rolling-deferred synth-rolling-deferred formal-rolling-deferred waveform-rolling-deferred $(ROLL_DEFER_CASES)
test: test-rolling-deferred
lint: lint-rolling-deferred
synth: synth-rolling-deferred
formal: formal-rolling-deferred
waveform: waveform-rolling-deferred

define rolling_deferred_case
$(ROLL_DEFER_BUILD)/$(1).vvp: $(ROLL_DEFER_TB).sv $(ROLL_DEFER_RTL) rtl_rolling_deferred.f
	mkdir -p $(ROLL_DEFER_BUILD)
	$(IVERILOG) -g2012 -s $(ROLL_DEFER_TB) -P$(ROLL_DEFER_TB).SESSIONS=$(2) \
		-P$(ROLL_DEFER_TB).DEPTH=$(3) -o $$@ -f rtl_rolling_deferred.f $$<

rolling-deferred-$(1): $(ROLL_DEFER_BUILD)/$(1).vvp
	$(PYTHON) -B rolling_quota_vectors.py $(ROLL_DEFER_BUILD)/$(1).hex \
		--sessions $(2) --depth $(3) --seed $(4)
	$(VVP) $$< +vectors=$(ROLL_DEFER_BUILD)/$(1).hex
endef
$(eval $(call rolling_deferred_case,multi,3,3,3381))
$(eval $(call rolling_deferred_case,single,1,1,9638))

test-rolling-deferred: $(ROLL_DEFER_CASES)

lint-rolling-deferred:
	$(VERILATOR) --lint-only -Wall --top-module $(ROLL_DEFER_TOP) -f rtl_rolling_deferred.f
	$(VERILATOR) --lint-only -Wall --top-module $(ROLL_DEFER_TOP) -GSESSIONS=1 -GDEPTH=1 -f rtl_rolling_deferred.f

synth-rolling-deferred:
	mkdir -p $(ROLL_DEFER_BUILD)
	$(YOSYS) -Q -q -T -m slang -l $(ROLL_DEFER_BUILD)/synth.log -p 'read_slang --top $(ROLL_DEFER_TOP) $(ROLL_DEFER_RTL); synth -top $(ROLL_DEFER_TOP) -noabc; check -assert; stat'

formal-rolling-deferred:
	mkdir -p $(ROLL_DEFER_BUILD)
	$(YOSYS) -Q -q -T -m slang -l $(ROLL_DEFER_BUILD)/formal.log -p 'read_slang --formal -D FORMAL_ROLLING_DEFERRED --top $(ROLL_DEFER_TOP) -G SESSIONS=2 -G DEPTH=1 -G TICK_W=4 -G COST_W=2 -G EPOCH_W=3 -G HISTORY_LOG=1 -G DATA_W=4 $(ROLL_DEFER_RTL); prep; memory_map; flatten; async2sync; chformal -lower; opt; sat -seq 14 -set-assumes -prove-asserts -verify'

waveform-rolling-deferred: $(ROLL_DEFER_BUILD)/multi.vvp ../scripts/render_vcd_waveform.py
	$(PYTHON) -B rolling_quota_vectors.py $(ROLL_DEFER_BUILD)/wave.hex --trials 0
	$(VVP) $< +vectors=$(ROLL_DEFER_BUILD)/wave.hex +wave=$(ROLL_DEFER_BUILD)/native.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(ROLL_DEFER_BUILD)/native.vcd rolling-deferred-epoch-waveform.svg \
		--start 128 --end 435 --title 'Day 12 · A parked head retries under a new policy while its peer holds TX' \
		--signal '$(ROLL_DEFER_TB).now_tick=Absolute admission tick' \
		--signal '$(ROLL_DEFER_TB).active_epoch=Native profile epoch' \
		--signal '$(ROLL_DEFER_TB).native_probe=Rolling guard issue' \
		--signal '$(ROLL_DEFER_TB).peer0_retry=Session 0 retry hint' \
		--signal '$(ROLL_DEFER_TB).peer0_tag=Session 0 terminal tag' \
		--signal '$(ROLL_DEFER_TB).peer0_attempts=Session 0 attempts' \
		--signal '$(ROLL_DEFER_TB).peer0_transmit=Session 0 TX valid' \
		--signal '$(ROLL_DEFER_TB).peer1_transmit=Session 1 TX valid' \
		--signal '$(ROLL_DEFER_TB).peer1_ready=Session 1 TX ready'
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(ROLL_DEFER_BUILD)/native.vcd rolling-deferred-expiry-waveform.svg \
		--start 506 --end 642 --title 'Day 12 · Retry beyond the tick range expires without another debit' \
		--signal '$(ROLL_DEFER_TB).now_tick=Absolute admission tick' \
		--signal '$(ROLL_DEFER_TB).native_probe=Rolling guard issue' \
		--signal '$(ROLL_DEFER_TB).native_receipt=Rolling guard receipt' \
		--signal '$(ROLL_DEFER_TB).native_status=Rolling guard status' \
		--signal '$(ROLL_DEFER_TB).native_retry_known=Retry fits tick range' \
		--signal '$(ROLL_DEFER_TB).peer0_audit=Session 0 audit valid' \
		--signal '$(ROLL_DEFER_TB).peer0_status=Session 0 terminal status' \
		--signal '$(ROLL_DEFER_TB).peer0_transmit=Session 0 TX valid'
