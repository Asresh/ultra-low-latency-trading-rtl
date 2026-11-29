PYTHON ?= python3
IVERILOG ?= iverilog
VVP ?= vvp
VERILATOR ?= verilator
YOSYS ?= yosys
SBY ?= sby
BUILD := build
TOP := multiclock_latency_telemetry
DEADLINE_TOP := latency_deadline_monitor
DEADLINE_RTL := latency_alert_fifo.sv latency_deadline_monitor.sv
DEADLINE_TB := tb_latency_deadline_monitor
DISCIPLINE_TOP := latency_disciplined_timebase
DISCIPLINE_RTL := $(shell cat discipline.f)
DISCIPLINE_TB := tb_latency_pps_discipline
DISCIPLINE_SIGNALS := tb_latency_disciplined_timebase
RTL := $(shell cat rtl.f)
TB := tb_latency_axil tb_latency_trace tb_latency_timebase tb_latency_probe_burst tb_latency_capacity tb_histogram_swap
COMPONENTS := $(addprefix $(BUILD)/,$(addsuffix .vvp,$(TB)))

.PHONY: waveform wave-vcd deadline-wave-vcd waveform-deadline all test test-deadline regress icarus lint synth synth-deadline clean
all: test
icarus: test
regress: test

test: test-deadline test-discipline $(COMPONENTS) $(BUILD)/correlator.vvp $(BUILD)/correlator-small.vvp $(BUILD)/histogram.vvp $(BUILD)/fifo.vvp $(BUILD)/fifo-reverse.vvp $(BUILD)/telemetry.vvp
	$(PYTHON) -B -m unittest test_latency_host test_latency_config test_latency_units
	$(PYTHON) gen_latency_vectors.py correlator $(BUILD)/correlator.txt
	$(VVP) $(BUILD)/correlator.vvp +vectors=$(BUILD)/correlator.txt
	$(PYTHON) gen_latency_vectors.py correlator $(BUILD)/correlator-small.txt --seed 27539 --index-width 2 --scan-log 2 --cycles 3200
	$(VVP) $(BUILD)/correlator-small.vvp +vectors=$(BUILD)/correlator-small.txt
	$(PYTHON) gen_latency_vectors.py histogram $(BUILD)/histogram.txt
	$(VVP) $(BUILD)/histogram.vvp +vectors=$(BUILD)/histogram.txt
	$(VVP) $(BUILD)/fifo.vvp
	$(VVP) $(BUILD)/fifo-reverse.vvp
	@set -e; for component in $(COMPONENTS); do $(VVP) "$$component"; done
	$(VVP) $(BUILD)/telemetry.vvp +out=$(BUILD)
	$(PYTHON) verify_latency_capture.py $(BUILD)
	$(PYTHON) -B verify_deadline_capture.py $(BUILD)

test-deadline: $(BUILD)/deadline.vvp $(BUILD)/deadline-single.vvp $(BUILD)/deadline-default.vvp
	$(PYTHON) -B -m unittest test_deadline
	$(PYTHON) -B gen_deadline_vectors.py $(BUILD)/deadline.txt
	$(VVP) $(BUILD)/deadline.vvp +vectors=$(BUILD)/deadline.txt +capture=$(BUILD)/deadline-differential-alerts.txt
	$(PYTHON) -B deadline_alert.py $(BUILD)/deadline-differential-alerts.txt > $(BUILD)/deadline-differential-alerts.jsonl
	$(PYTHON) -B gen_deadline_vectors.py $(BUILD)/deadline-single.txt --rules 1 --depth 1 --seed 8049
	$(VVP) $(BUILD)/deadline-single.vvp +vectors=$(BUILD)/deadline-single.txt
	$(PYTHON) -B gen_deadline_vectors.py $(BUILD)/deadline-default.txt --rules 4 --depth 8 --revision-width 16 --seed 90517
	$(VVP) $(BUILD)/deadline-default.vvp +vectors=$(BUILD)/deadline-default.txt

$(BUILD)/deadline.vvp: $(DEADLINE_TB).sv $(DEADLINE_RTL) | $(BUILD)
	$(IVERILOG) -g2012 -s $(DEADLINE_TB) -o $@ $^

$(BUILD)/deadline-single.vvp: $(DEADLINE_TB).sv $(DEADLINE_RTL) | $(BUILD)
	$(IVERILOG) -g2012 -s $(DEADLINE_TB) -P$(DEADLINE_TB).RULES=1 -P$(DEADLINE_TB).DEPTH=1 -o $@ $^

$(BUILD)/deadline-default.vvp: $(DEADLINE_TB).sv $(DEADLINE_RTL) | $(BUILD)
	$(IVERILOG) -g2012 -s $(DEADLINE_TB) -P$(DEADLINE_TB).RULES=4 -P$(DEADLINE_TB).DEPTH=8 -P$(DEADLINE_TB).REV_W=16 -o $@ $^

$(BUILD):
	mkdir -p $@

$(BUILD)/tb_%.vvp: tb_%.sv rtl.f $(RTL) | $(BUILD)
	$(IVERILOG) -g2012 -s tb_$* -o $@ -f rtl.f $<

$(BUILD)/correlator.vvp: tb_latency_correlator.sv rtl.f $(RTL) | $(BUILD)
	$(IVERILOG) -g2012 -s tb_latency_correlator -o $@ -f rtl.f $<

$(BUILD)/correlator-small.vvp: tb_latency_correlator.sv rtl.f $(RTL) | $(BUILD)
	$(IVERILOG) -g2012 -s tb_latency_correlator -Ptb_latency_correlator.INDEX_W=2 -Ptb_latency_correlator.SCAN_LOG=2 -o $@ -f rtl.f $<

$(BUILD)/histogram.vvp: tb_latency_histogram.sv rtl.f $(RTL) | $(BUILD)
	$(IVERILOG) -g2012 -s tb_latency_histogram -o $@ -f rtl.f $<

$(BUILD)/fifo.vvp: tb_latency_fifo.sv rtl.f $(RTL) | $(BUILD)
	$(IVERILOG) -g2012 -s tb_latency_fifo -o $@ -f rtl.f $<

$(BUILD)/fifo-reverse.vvp: tb_latency_fifo.sv rtl.f $(RTL) | $(BUILD)
	$(IVERILOG) -g2012 -s tb_latency_fifo -Ptb_latency_fifo.W_HALF=9 -Ptb_latency_fifo.R_HALF=3 -Ptb_latency_fifo.ADDRESS_W=1 -o $@ -f rtl.f $<

$(BUILD)/telemetry.vvp: tb_multiclock_latency_telemetry.sv rtl.f $(RTL) | $(BUILD)
	$(IVERILOG) -g2012 -s tb_multiclock_latency_telemetry -o $@ -f rtl.f $<

lint: lint-discipline
	$(VERILATOR) --lint-only -Wall --top-module $(DEADLINE_TOP) $(DEADLINE_RTL)
	$(VERILATOR) --lint-only -Wall -Wno-SYNCASYNCNET --top-module $(TOP) -f rtl.f

synth: synth-deadline synth-discipline | $(BUILD)
	$(YOSYS) -Q -q -l $(BUILD)/synth.log -m slang -p 'read_slang --top $(TOP) $(RTL); synth -top $(TOP) -noabc; check -assert; stat'
	tail -n 22 $(BUILD)/synth.log

synth-deadline: | $(BUILD)
	$(YOSYS) -Q -q -l $(BUILD)/synth-deadline.log -m slang -p 'read_slang --top $(DEADLINE_TOP) $(DEADLINE_RTL); synth -top $(DEADLINE_TOP) -noabc; check -assert; stat'
	tail -n 20 $(BUILD)/synth-deadline.log

wave-vcd: $(BUILD)/telemetry.vvp
	mkdir -p $(BUILD)/wave
	$(VVP) $< +out=$(BUILD)/wave +waves=$(BUILD)/wave/telemetry.vcd
	$(PYTHON) -B verify_latency_capture.py $(BUILD)/wave
	$(PYTHON) -B verify_deadline_capture.py $(BUILD)/wave

waveform: wave-vcd waveform-deadline waveform-discipline
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/wave/telemetry.vcd waveform.svg \
		--start 1535 --end 1720 --title 'Cross-clock tag pairing and duplicate start' \
		--signal 'tb_multiclock_latency_telemetry.ref_clk=Reference Clock' \
		--signal 'tb_multiclock_latency_telemetry.probe_valid=Probe Valid Mask' \
		--signal 'tb_multiclock_latency_telemetry.probe_end=Probe End Mask' \
		--signal 'tb_multiclock_latency_telemetry.waveform_report_tag=Report Tag' \
		--signal 'tb_multiclock_latency_telemetry.waveform_report_status=Report Status' \
		--signal 'tb_multiclock_latency_telemetry.waveform_report_latency=Latency (ns)' \
		--signal 'tb_multiclock_latency_telemetry.event_valid=Report Valid' \
		--signal 'tb_multiclock_latency_telemetry.report_count=Reports Accepted'

deadline-wave-vcd: $(BUILD)/deadline.vvp
	mkdir -p $(BUILD)/wave
	$(PYTHON) -B gen_deadline_vectors.py $(BUILD)/wave/deadline-directed.txt --cycles 0
	$(VVP) $< +vectors=$(BUILD)/wave/deadline-directed.txt +deadline_waves=$(BUILD)/wave/deadline.vcd

waveform-deadline: deadline-wave-vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/wave/deadline.vcd deadline-waveform.svg \
		--start 180 --end 310 --title 'Deadline alerts hold through backpressure' \
		--signal 'tb_latency_deadline_monitor.clk=Reference Clock' \
		--signal 'tb_latency_deadline_monitor.sample_valid=Accepted Report' \
		--signal 'tb_latency_deadline_monitor.duration=Duration in Ticks' \
		--signal 'tb_latency_deadline_monitor.dut.transition=Alarm Transition' \
		--signal 'tb_latency_deadline_monitor.alert_valid=Alert Valid' \
		--signal 'tb_latency_deadline_monitor.alert_ready=Alert Ready' \
		--signal 'tb_latency_deadline_monitor.alert_code=Held Alert Code' \
		--signal 'tb_latency_deadline_monitor.alert_occupancy=Queued Alerts' \
		--signal 'tb_latency_deadline_monitor.lost_alerts=Lost Alerts'

clean:
	rm -rf $(BUILD)

.PHONY: test-discipline lint-discipline synth-discipline waveform-discipline

$(BUILD)/discipline.vvp: $(DISCIPLINE_TB).sv $(DISCIPLINE_RTL) discipline.f | $(BUILD)
	$(IVERILOG) -g2012 -Wall -s $(DISCIPLINE_TB) -o $@ -f discipline.f $<

$(BUILD)/discipline-small.vvp: $(DISCIPLINE_TB).sv $(DISCIPLINE_RTL) discipline.f | $(BUILD)
	$(IVERILOG) -g2012 -Wall -s $(DISCIPLINE_TB) -P$(DISCIPLINE_TB).AUDIT_DEPTH=1 -o $@ -f discipline.f $<

$(BUILD)/discipline-default.vvp: $(DISCIPLINE_TB).sv $(DISCIPLINE_RTL) discipline.f | $(BUILD)
	$(IVERILOG) -g2012 -Wall -s $(DISCIPLINE_TB) -P$(DISCIPLINE_TB).REV_W=16 \
		-P$(DISCIPLINE_TB).AUDIT_DEPTH=8 -o $@ -f discipline.f $<

$(BUILD)/discipline-divider.vvp: tb_latency_period_divide.sv latency_period_divide.sv | $(BUILD)
	$(IVERILOG) -g2012 -Wall -s tb_latency_period_divide -o $@ $^

$(BUILD)/discipline-live.vvp: tb_latency_disciplined_timebase.sv $(DISCIPLINE_RTL) discipline.f | $(BUILD)
	$(IVERILOG) -g2012 -Wall -s tb_latency_disciplined_timebase -o $@ -f discipline.f $<

test-discipline: $(BUILD)/discipline.vvp $(BUILD)/discipline-small.vvp $(BUILD)/discipline-default.vvp $(BUILD)/discipline-divider.vvp $(BUILD)/discipline-live.vvp
	$(PYTHON) -B -m unittest test_pps_discipline
	$(PYTHON) -B gen_pps_discipline_vectors.py $(BUILD)/discipline.txt
	$(VVP) $< +vectors=$(BUILD)/discipline.txt
	$(PYTHON) -B gen_pps_discipline_vectors.py $(BUILD)/discipline-small.txt --depth 1 --seed 6218
	$(VVP) $(BUILD)/discipline-small.vvp +vectors=$(BUILD)/discipline-small.txt
	$(PYTHON) -B gen_pps_discipline_vectors.py $(BUILD)/discipline-default.txt --depth 8 --revision-width 16 --seed 59273
	$(VVP) $(BUILD)/discipline-default.vvp +vectors=$(BUILD)/discipline-default.txt
	$(PYTHON) -B gen_pps_divider_vectors.py $(BUILD)/discipline-divider.txt
	$(VVP) $(BUILD)/discipline-divider.vvp +vectors=$(BUILD)/discipline-divider.txt
	$(VVP) $(BUILD)/discipline-live.vvp +out=$(BUILD)
	$(PYTHON) -B verify_disciplined_capture.py $(BUILD)

lint-discipline:
	$(VERILATOR) --lint-only -Wall --top-module latency_pps_discipline -f discipline.f
	$(VERILATOR) --lint-only -Wall -Wno-SYNCASYNCNET --top-module $(DISCIPLINE_TOP) -f discipline.f

synth-discipline: | $(BUILD)
	$(YOSYS) -Q -q -l $(BUILD)/discipline-synth.log -m slang -p 'read_slang --top $(DISCIPLINE_TOP) $(DISCIPLINE_RTL); synth -top $(DISCIPLINE_TOP) -noabc; check -assert; stat'
	tail -n 16 $(BUILD)/discipline-synth.log

waveform-discipline: $(BUILD)/discipline-live.vvp
	mkdir -p $(BUILD)/wave/discipline
	$(VVP) $< +out=$(BUILD)/wave/discipline +waves=$(BUILD)/wave/discipline/live.vcd
	$(PYTHON) -B verify_disciplined_capture.py $(BUILD)/wave/discipline
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/wave/discipline/live.vcd pps-discipline-waveform.svg \
		--start 3680 --end 5080 --title 'PPS capture, overrun, and first rate correction' \
		--signal '$(DISCIPLINE_SIGNALS).pps_async=Asynchronous Input' \
		--signal '$(DISCIPLINE_SIGNALS).pps_observed=Sample Accepted' \
		--signal '$(DISCIPLINE_SIGNALS).pps_missed=Capture Overruns' \
		--signal '$(DISCIPLINE_SIGNALS).mode=Servo Mode' \
		--signal '$(DISCIPLINE_SIGNALS).active_period=Applied 32.32 Period' \
		--signal '$(DISCIPLINE_SIGNALS).audit_valid=Audit Valid' \
		--signal '$(DISCIPLINE_SIGNALS).audit_code=Audit Code'
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/wave/discipline/live.vcd pps-holdover-waveform.svg \
		--start 11200 --end 21800 --title 'Missing PPS holds the rate through reacquisition' \
		--signal '$(DISCIPLINE_SIGNALS).pps_async=Asynchronous Input' \
		--signal '$(DISCIPLINE_SIGNALS).mode=Servo Mode' \
		--signal '$(DISCIPLINE_SIGNALS).anchor_valid=Trusted PPS Anchor' \
		--signal '$(DISCIPLINE_SIGNALS).holdovers=Holdover Entries' \
		--signal '$(DISCIPLINE_SIGNALS).active_period=Applied 32.32 Period'

WINDOW_RTL := latency_exact_window.sv
WINDOW_TB := tb_latency_exact_window
.PHONY: test-window lint-window synth-window formal formal-window waveform-window

test: test-window
lint: lint-window
synth: synth-window
formal: formal-window
waveform: waveform-window

define window_profile
$(BUILD)/window-$(1).vvp: $(WINDOW_TB).sv $(WINDOW_RTL) | $(BUILD)
	$(IVERILOG) -g2012 -s $(WINDOW_TB) -P$(WINDOW_TB).DEPTH=$(1) \
		-P$(WINDOW_TB).COUNTER_W=$(2) -P$(WINDOW_TB).EPOCH_W=$(3) -o $$@ $$^

.PHONY: window-$(1)
window-$(1): $(BUILD)/window-$(1).vvp
	$(PYTHON) -B latency_window_vectors.py $(BUILD)/window-$(1).txt --depth $(1) --counter-width $(2) --epoch-width $(3) --seed $(4)
	$(VVP) $$< +vectors=$(BUILD)/window-$(1).txt
endef

$(eval $(call window_profile,1,3,3,407))
$(eval $(call window_profile,7,4,4,60871))
$(eval $(call window_profile,24,32,16,72217))

test-window: window-1 window-7 window-24

lint-window:
	$(VERILATOR) --lint-only -Wall --top-module latency_exact_window $(WINDOW_RTL)
	$(VERILATOR) --lint-only -Wall --top-module latency_exact_window -GDEPTH=1 -GCOUNTER_W=3 -GEPOCH_W=3 $(WINDOW_RTL)

synth-window: | $(BUILD)
	$(YOSYS) -Q -q -m slang -l $(BUILD)/window-synth.log -p 'read_slang --top latency_exact_window $(WINDOW_RTL); synth -top latency_exact_window -noabc; check -assert; stat'

formal-window: | $(BUILD)
	$(SBY) -f --prefix $(BUILD)/window-formal window.sby

waveform-window: $(BUILD)/window-7.vvp
	$(PYTHON) -B latency_window_vectors.py $(BUILD)/window-wave.txt --cycles 0
	$(VVP) $< +vectors=$(BUILD)/window-wave.txt +wave=$(BUILD)/window-wave.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/window-wave.vcd window-waveform.svg \
		--start 90 --end 275 --title 'Exact latency window holds one snapshot while the next window samples' \
		--signal '$(WINDOW_TB).duration=Sample ticks' --signal '$(WINDOW_TB).dut.evict=Evict oldest sample' \
		--signal '$(WINDOW_TB).cut_valid=Cut offered' --signal '$(WINDOW_TB).cut_ready=Cut ready' \
		--signal '$(WINDOW_TB).active_epoch=Active epoch' --signal '$(WINDOW_TB).m_valid=Snapshot offered' \
		--signal '$(WINDOW_TB).m_ready=Snapshot ready' --signal '$(WINDOW_TB).m_retained=Retained samples' \
		--signal '$(WINDOW_TB).m_seen=Eligible samples' --signal '$(WINDOW_TB).m_evicted=Evicted samples' \
		--signal '$(WINDOW_TB).m_p50=P50 ticks' --signal '$(WINDOW_TB).m_p95=P95 ticks' \
		--signal '$(WINDOW_TB).m_overruns=Deadline overruns'

OPERATION_TOP := latency_operation_attribution
OPERATION_TB := tb_latency_operation_attribution
OPERATION_PROFILES := operation-small operation-main operation-wide
.PHONY: test-operation lint-operation synth-operation formal-operation waveform-operation $(OPERATION_PROFILES)

test: test-operation
lint: lint-operation
synth: synth-operation
formal: formal-operation
waveform: waveform-operation

define operation_case
$(BUILD)/operation-$(1).vvp: $(OPERATION_TOP).sv $(OPERATION_TB).sv | $(BUILD)
	$(IVERILOG) -g2012 -s $(OPERATION_TB) -P$(OPERATION_TB).STAGES=$(2) -P$(OPERATION_TB).ROWS=$(3) -o $$@ $$^

operation-$(1): $(BUILD)/operation-$(1).vvp
	$(PYTHON) -B operation_vectors.py $(BUILD)/operation-$(1).txt --stages $(2) --depth $(3) --seed $(4)
	$(VVP) $$< +vectors=$(BUILD)/operation-$(1).txt
endef

$(eval $(call operation_case,small,2,1,60401))
$(eval $(call operation_case,main,3,5,60313))
$(eval $(call operation_case,wide,4,7,60427))

$(BUILD)/operation-native.vvp: tb_latency_operation_native.sv $(RTL) rtl.f | $(BUILD)
	$(IVERILOG) -g2012 -s tb_latency_operation_native -o $@ -f rtl.f $<

test-operation: $(OPERATION_PROFILES) $(BUILD)/operation-native.vvp
	$(VVP) $(BUILD)/operation-native.vvp

lint-operation:
	$(VERILATOR) --lint-only -Wall --top-module $(OPERATION_TOP) $(OPERATION_TOP).sv
	$(VERILATOR) --lint-only -Wall --top-module $(OPERATION_TOP) -GSTAGES=2 -GROWS=1 -GEPOCH_W=3 $(OPERATION_TOP).sv

synth-operation: | $(BUILD)
	$(YOSYS) -Q -q -m slang -l $(BUILD)/operation-synth.log -p 'read_slang --top $(OPERATION_TOP) $(OPERATION_TOP).sv; synth -top $(OPERATION_TOP) -noabc; check -assert; stat'

formal-operation: | $(BUILD)
	$(SBY) -f --prefix $(BUILD)/operation-formal operation.sby

waveform-operation: $(BUILD)/operation-main.vvp
	$(PYTHON) -B operation_vectors.py $(BUILD)/operation-wave.txt --cycles 0
	$(VVP) $< +vectors=$(BUILD)/operation-wave.txt +wave=$(BUILD)/operation-wave.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/operation-wave.vcd operation-waveform.svg \
		--start 5 --end 78 --title 'Out-of-order stage reports reconstruct one held operation timeline' \
		--signal '$(OPERATION_TB).clk=Reference clock' \
		--signal '$(OPERATION_TB).sample_valid=Report offered' --signal '$(OPERATION_TB).report_class=Stage class' \
		--signal '$(OPERATION_TB).sampled_status=Sample decision' --signal '$(OPERATION_TB).m_valid=Timeline offered' \
		--signal '$(OPERATION_TB).m_ready=Timeline ready' --signal '$(OPERATION_TB).m_present=Stage mask' \
		--signal '$(OPERATION_TB).m_span=Total span' --signal '$(OPERATION_TB).m_stage_sum=Stage work' \
		--signal '$(OPERATION_TB).m_seam_sum=Handoff ticks' --signal '$(OPERATION_TB).m_peak_stage=Longest stage'
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/operation-wave.vcd operation-fence.svg \
		--start 230 --end 308 --title 'The same logical tag cannot join across a telemetry epoch fence' \
		--signal '$(OPERATION_TB).sample_valid=Report offered' --signal '$(OPERATION_TB).report_tag=Logical tag' \
		--signal '$(OPERATION_TB).active_epoch=Manager epoch' --signal '$(OPERATION_TB).sample_epoch=Report epoch' \
		--signal '$(OPERATION_TB).sampled_status=Sample decision' --signal '$(OPERATION_TB).m_valid=Timeline valid' \
		--signal '$(OPERATION_TB).m_epoch=Timeline epoch' --signal '$(OPERATION_TB).m_status=Timeline verdict' \
		--signal '$(OPERATION_TB).m_present=Stage mask'

OBS_BUILD := $(BUILD)/observation
OBS_TOP := latency_observation_capture
OBS_TB := tb_$(OBS_TOP)
OBS_NATIVE := tb_latency_observation_native
OBS_CASES := 1 2 4
OBS_TESTS := $(addprefix observation-,$(OBS_CASES))
.PHONY: test-observation lint-observation synth-observation formal-observation waveform-observation $(OBS_TESTS)
test: test-observation
lint: lint-observation
synth: synth-observation
formal: formal-observation
waveform: waveform-observation

$(OBS_TESTS): observation-%: $(OBS_BUILD)/model-%.vvp
	$(PYTHON) -B observation_capture_vectors.py $(OBS_BUILD)/vectors-$*.txt --address $* --seed $$((6105+$*))
	$(VVP) $< +vectors=$(OBS_BUILD)/vectors-$*.txt

$(OBS_BUILD)/model-%.vvp: $(OBS_TOP).sv $(OBS_TB).sv
	mkdir -p $(OBS_BUILD)
	$(IVERILOG) -g2012 -s $(OBS_TB) -P$(OBS_TB).ADDRESS_W=$* -o $@ $^

$(OBS_BUILD)/native.vvp: $(OBS_NATIVE).sv $(RTL) rtl.f
	mkdir -p $(OBS_BUILD)
	$(IVERILOG) -g2012 -s $(OBS_NATIVE) -o $@ -f rtl.f $<

$(OBS_BUILD)/native-reverse.vvp: $(OBS_NATIVE).sv $(RTL) rtl.f
	mkdir -p $(OBS_BUILD)
	$(IVERILOG) -g2012 -s $(OBS_NATIVE) -P$(OBS_NATIVE).HALF0=13 -P$(OBS_NATIVE).HALF1=2 \
		-P$(OBS_NATIVE).HALF2=9 -o $@ -f rtl.f $<

test-observation: $(OBS_TESTS) $(OBS_BUILD)/native.vvp $(OBS_BUILD)/native-reverse.vvp
	$(PYTHON) -B -m unittest test_observation_capture
	$(VVP) $(OBS_BUILD)/native.vvp +capture=$(OBS_BUILD)/native.txt
	$(PYTHON) -B observation_capture.py $(OBS_BUILD)/native.txt --native-fixture > $(OBS_BUILD)/native.jsonl
	$(VVP) $(OBS_BUILD)/native-reverse.vvp +capture=$(OBS_BUILD)/native-reverse.txt
	$(PYTHON) -B observation_capture.py $(OBS_BUILD)/native-reverse.txt --native-fixture > $(OBS_BUILD)/native-reverse.jsonl

lint-observation:
	$(VERILATOR) --lint-only -Wall --top-module $(OBS_TOP) $(OBS_TOP).sv
	$(VERILATOR) --lint-only -Wall --top-module $(OBS_TOP) -GADDRESS_W=1 $(OBS_TOP).sv

synth-observation:
	mkdir -p $(OBS_BUILD)
	$(YOSYS) -Q -q -T -m slang -l $(OBS_BUILD)/synth.log -p 'read_slang --top $(OBS_TOP) $(OBS_TOP).sv; synth -top $(OBS_TOP) -noabc; check -assert; stat'

formal-observation:
	mkdir -p $(OBS_BUILD)
	$(YOSYS) -Q -q -T -m slang -l $(OBS_BUILD)/formal.log -p 'read_slang --formal -D FORMAL_OBSERVATION_CAPTURE --top $(OBS_TOP) -G ADDRESS_W=1 $(OBS_TOP).sv; prep; memory_map; flatten; async2sync; chformal -lower; opt; sat -seq 14 -set-assumes -prove-asserts -verify'

waveform-observation: $(OBS_BUILD)/native.vvp ../scripts/render_vcd_waveform.py
	$(VVP) $< +wave=$(OBS_BUILD)/native.vcd +capture=$(OBS_BUILD)/waveform.txt
	$(PYTHON) -B observation_capture.py $(OBS_BUILD)/waveform.txt --native-fixture > $(OBS_BUILD)/waveform.jsonl
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(OBS_BUILD)/native.vcd observation-overrun-waveform.svg \
		--start 410 --end 1050 --title 'Day 06 · Native observations continue while both recorder banks are frozen' \
		--signal '$(OBS_NATIVE).observation_valid=Native merged acceptance' \
		--signal '$(OBS_NATIVE).native_tag=Native operation tag' \
		--signal '$(OBS_NATIVE).frozen_windows=Frozen banks' \
		--signal '$(OBS_NATIVE).blocked=Blocked observations' \
		--signal '$(OBS_NATIVE).missed=Blocked trigger matches' \
		--signal '$(OBS_NATIVE).m_first=Trace header valid' \
		--signal '$(OBS_NATIVE).m_ready=Trace read ready'
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(OBS_BUILD)/native.vcd observation-fence-waveform.svg \
		--start 1180 --end 1740 --title 'Day 06 · Old-epoch CDC evidence is counted beside a partial trace' \
		--signal '$(OBS_NATIVE).event_epoch=Native active epoch' \
		--signal '$(OBS_NATIVE).crossed_epoch=Observation epoch' \
		--signal '$(OBS_NATIVE).observation_valid=Native merged acceptance' \
		--signal '$(OBS_NATIVE).collecting_post=Collecting post-context' \
		--signal '$(OBS_NATIVE).stale=Stale observation count' \
		--signal '$(OBS_NATIVE).m_first=Trace header valid' \
		--signal '$(OBS_NATIVE).displayed_reason=Header closure reason'

BOUNDS_BUILD := $(BUILD)/bounds
BOUNDS_TOP := latency_receipt_bounds
BOUNDS_TB := tb_$(BOUNDS_TOP)
BOUNDS_NATIVE := tb_latency_receipt_native
BOUNDS_CASES := bounds-1 bounds-2 bounds-3
.PHONY: test-bounds lint-bounds synth-bounds formal-bounds waveform-bounds $(BOUNDS_CASES)
test: test-bounds
lint: lint-bounds
synth: synth-bounds
formal: formal-bounds
waveform: waveform-bounds

$(BOUNDS_BUILD)/model-%.vvp: $(BOUNDS_TOP).sv $(BOUNDS_TB).sv
	mkdir -p $(BOUNDS_BUILD)
	$(IVERILOG) -g2012 -s $(BOUNDS_TB) -P$(BOUNDS_TB).ADDRESS_W=$* -o $@ $^

$(BOUNDS_CASES): bounds-%: $(BOUNDS_BUILD)/model-%.vvp
	$(PYTHON) -B receipt_bounds_vectors.py $(BOUNDS_BUILD)/vectors-$*.txt --address $* --seed $$((6138+$*))
	$(VVP) $< +vectors=$(BOUNDS_BUILD)/vectors-$*.txt

$(BOUNDS_BUILD)/native.vvp: $(BOUNDS_NATIVE).sv $(RTL) rtl.f
	mkdir -p $(BOUNDS_BUILD)
	$(IVERILOG) -g2012 -s $(BOUNDS_NATIVE) -o $@ -f rtl.f $<

$(BOUNDS_BUILD)/native-reverse.vvp: $(BOUNDS_NATIVE).sv $(RTL) rtl.f
	mkdir -p $(BOUNDS_BUILD)
	$(IVERILOG) -g2012 -s $(BOUNDS_NATIVE) -P$(BOUNDS_NATIVE).HALF0=13 -P$(BOUNDS_NATIVE).HALF1=2 \
		-P$(BOUNDS_NATIVE).HALF2=9 -o $@ -f rtl.f $<

test-bounds: $(BOUNDS_CASES) $(BOUNDS_BUILD)/native.vvp $(BOUNDS_BUILD)/native-reverse.vvp
	$(PYTHON) -B -m unittest test_receipt_bounds_audit
	$(VVP) $(BOUNDS_BUILD)/native.vvp +capture=$(BOUNDS_BUILD)/native.txt
	$(PYTHON) -B receipt_bounds_audit.py $(BOUNDS_BUILD)/native.txt --native-fixture > $(BOUNDS_BUILD)/native.jsonl
	$(VVP) $(BOUNDS_BUILD)/native-reverse.vvp +capture=$(BOUNDS_BUILD)/native-reverse.txt
	$(PYTHON) -B receipt_bounds_audit.py $(BOUNDS_BUILD)/native-reverse.txt --native-fixture > $(BOUNDS_BUILD)/native-reverse.jsonl

lint-bounds:
	$(VERILATOR) --lint-only -Wall --top-module $(BOUNDS_TOP) $(BOUNDS_TOP).sv
	$(VERILATOR) --lint-only -Wall --top-module $(BOUNDS_TOP) -GADDRESS_W=1 $(BOUNDS_TOP).sv

synth-bounds:
	mkdir -p $(BOUNDS_BUILD)
	$(YOSYS) -Q -q -T -m slang -l $(BOUNDS_BUILD)/synth.log -p 'read_slang --top $(BOUNDS_TOP) $(BOUNDS_TOP).sv; synth -top $(BOUNDS_TOP) -noabc; check -assert; stat'

formal-bounds:
	mkdir -p $(BOUNDS_BUILD)
	$(YOSYS) -Q -q -T -m slang -l $(BOUNDS_BUILD)/formal.log -p 'read_slang --formal -D FORMAL_RECEIPT_BOUNDS --top $(BOUNDS_TOP) -G ADDRESS_W=1 -G MAX_EVIDENCE_AGE=15 $(BOUNDS_TOP).sv; prep; memory_map; flatten; async2sync; chformal -lower; opt; sat -seq 12 -set-assumes -prove-asserts -verify'

waveform-bounds: $(BOUNDS_BUILD)/native.vvp ../scripts/render_vcd_waveform.py
	$(VVP) $< +wave=$(BOUNDS_BUILD)/native.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BOUNDS_BUILD)/native.vcd receipt-deadline-waveform.svg \
		--start 420 --end 995 --title 'Day 06 · Native CDC receipt bounds separate three deadline decisions' \
		--signal '$(BOUNDS_NATIVE).m_valid=Bound result valid' \
		--signal '$(BOUNDS_NATIVE).report_tag=Native tag' \
		--signal '$(BOUNDS_NATIVE).sampled_duration=Sampled duration ticks' \
		--signal '$(BOUNDS_NATIVE).m_lower=Signed lower bound' \
		--signal '$(BOUNDS_NATIVE).m_upper=Signed upper bound' \
		--signal '$(BOUNDS_NATIVE).m_deadline=Configured deadline' \
		--signal '$(BOUNDS_NATIVE).m_status=Deadline disposition'
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BOUNDS_BUILD)/native.vcd receipt-evidence-waveform.svg \
		--start 1325 --end 1910 --title 'Day 06 · Missing and blocked evidence remain explicit across a flush' \
		--signal '$(BOUNDS_NATIVE).m_valid=Bound result valid' \
		--signal '$(BOUNDS_NATIVE).m_ready=Diagnostic sink ready' \
		--signal '$(BOUNDS_NATIVE).report_tag=Held tag' \
		--signal '$(BOUNDS_NATIVE).m_found=Stop and start evidence mask' \
		--signal '$(BOUNDS_NATIVE).m_status=Deadline disposition' \
		--signal '$(BOUNDS_NATIVE).event_epoch=Native current epoch' \
		--signal '$(BOUNDS_NATIVE).m_epoch=Held report epoch' \
		--signal '$(BOUNDS_NATIVE).lost=Lost diagnostic reports'
