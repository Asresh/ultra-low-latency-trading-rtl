PYTHON ?= python3
IVERILOG ?= iverilog
VVP ?= vvp
VERILATOR ?= verilator
YOSYS ?= yosys
SBY ?= sby
BUILD := build
TOP := timestamped_stream_replayer
BANKED_TOP := banked_stream_replayer
BANKED_TB := tb_banked_stream_replayer
RTL := $(shell cat rtl.f)
IMPAIRMENT_TOP := replay_impairment
IMPAIRMENT_TB := tb_replay_impairment
IMPAIRMENT_RTL := $(shell cat impairment.f)
IMPAIRMENT_DEMO := $(BUILD)/impairment-demo
IMPAIRMENT_SCOPE := tb_banked_impairment_demo
DEPTHS := 1 3 16 32
CASES := $(foreach depth,$(DEPTHS),$(BUILD)/depth-$(depth).verified)
TRAFFIC := dense sparse mixed
EXPERIMENTS := $(foreach traffic,$(TRAFFIC),$(BUILD)/$(traffic).verified)

.PHONY: all test test-banked test-banked-bundle lint synth synth-banked formal formal-banked demo waveform waveform-banked clean
all: test

$(BUILD):
	mkdir -p $@

$(BUILD)/depth-%.vvp: tb_timestamped_stream_replayer.sv $(RTL) replay_codes.svh rtl.f | $(BUILD)
	$(IVERILOG) -g2012 -s tb_timestamped_stream_replayer -Ptb_timestamped_stream_replayer.DEPTH=$* -o $@ -f rtl.f $<

$(BUILD)/depth-%.stim: replay_vectors.py replay_program.py replay_model.py | $(BUILD)
	$(PYTHON) -B replay_vectors.py $@ --depth $* --seed $$(expr 13073 + $*)

$(BUILD)/depth-%.verified: $(BUILD)/depth-%.vvp $(BUILD)/depth-%.stim replay_audit.py replay_metrics.py replay_cli.py replay_control.py replay_format.py replay_capture.py replay_planner.py
	$(VVP) $(BUILD)/depth-$*.vvp +stim=$(BUILD)/depth-$*.stim +trace=$(BUILD)/depth-$*.trace
	$(PYTHON) -B replay_audit.py --depth $* --directed $(BUILD)/depth-$*.stim $(BUILD)/depth-$*.trace
	$(PYTHON) -B replay_cli.py metrics $(BUILD)/depth-$*.stim $(BUILD)/depth-$*.trace > $(BUILD)/depth-$*.metrics.json
	touch $@

$(BUILD)/limits.vvp: tb_replayer_limits.sv $(RTL) replay_codes.svh rtl.f | $(BUILD)
	$(IVERILOG) -g2012 -s tb_replayer_limits -o $@ -f rtl.f $<

$(BUILD)/%.verified: $(BUILD)/depth-32.vvp replay_experiment.py replay_compare.py replay_format.py replay_capture.py replay_planner.py replay_metrics.py replay_audit.py replay_model.py replay_program.py replay_vectors.py
	$(PYTHON) -B replay_experiment.py build $(BUILD)/$* --profile $*
	$(VVP) $(BUILD)/depth-32.vvp +stim=$(BUILD)/$*/input.stim +trace=$(BUILD)/$*/output.trace
	$(PYTHON) -B replay_experiment.py check $(BUILD)/$*
	touch $@

test: test-banked test-banked-bundle test-impairment $(CASES) $(EXPERIMENTS) $(BUILD)/limits.vvp
	$(VVP) $(BUILD)/limits.vvp
	$(PYTHON) -B -m unittest discover

$(BUILD)/banked.vvp: $(BANKED_TB).sv $(RTL) replay_codes.svh rtl.f | $(BUILD)
	$(IVERILOG) -g2012 -s $(BANKED_TB) -o $@ -f rtl.f $<

$(BUILD)/banked-default.vvp: $(BANKED_TB).sv $(RTL) replay_codes.svh rtl.f | $(BUILD)
	$(IVERILOG) -g2012 -s $(BANKED_TB) -P$(BANKED_TB).DEPTH=16 -P$(BANKED_TB).RUN_W=32 -o $@ -f rtl.f $<

test-banked: $(BUILD)/banked.vvp $(BUILD)/banked-default.vvp
	$(PYTHON) -B gen_banked_replay_vectors.py $(BUILD)/banked.vec
	$(VVP) $(BUILD)/banked.vvp +vectors=$(BUILD)/banked.vec
	$(PYTHON) -B gen_banked_replay_vectors.py $(BUILD)/banked-default.vec --depth 16 --run-width 32 --seed 78173
	$(VVP) $(BUILD)/banked-default.vvp +vectors=$(BUILD)/banked-default.vec

test-banked-bundle: $(BUILD)/banked.vvp
	$(PYTHON) -B replay_banked_bundle.py fixture $(BUILD)/banked-demo
	$(PYTHON) -B replay_banked_bundle.py build $(BUILD)/banked-demo $(BUILD)/banked-bundle.vec
	$(VVP) $< +vectors=$(BUILD)/banked-bundle.vec +capture=$(BUILD)/banked-accepted.csv +bundle
	$(PYTHON) -B replay_banked_bundle.py check $(BUILD)/banked-demo $(BUILD)/banked-accepted.csv

lint: lint-impairment
	$(VERILATOR) --lint-only -Wall --top-module $(BANKED_TOP) -f rtl.f
	$(VERILATOR) --lint-only -Wall --top-module $(TOP) -f rtl.f

synth: synth-banked synth-impairment | $(BUILD)
	$(YOSYS) -Q -q -l $(BUILD)/synth.log -m slang -p 'read_slang --top $(TOP) $(RTL); synth -top $(TOP) -noabc; check -assert; stat'
	tail -n 20 $(BUILD)/synth.log

synth-banked: | $(BUILD)
	$(YOSYS) -Q -q -l $(BUILD)/synth-banked.log -m slang -p 'read_slang --top $(BANKED_TOP) $(RTL); synth -top $(BANKED_TOP) -noabc; check -assert; stat'
	tail -n 20 $(BUILD)/synth-banked.log

formal-banked: | $(BUILD)
	cd formal && $(SBY) -f --prefix ../$(BUILD)/formal-banked banked_replayer.sby

formal: formal-banked formal-impairment | $(BUILD)
	cd formal && $(SBY) -f --prefix ../$(BUILD)/formal replayer.sby

demo: $(BUILD)/depth-16.verified
	$(PYTHON) -B replay_cli.py metrics $(BUILD)/depth-16.stim $(BUILD)/depth-16.trace | head -60

WAVE_SCOPE := tb_timestamped_stream_replayer
waveform: waveform-banked waveform-impairment $(BUILD)/depth-16.vvp $(BUILD)/depth-16.stim
	$(VVP) $(BUILD)/depth-16.vvp +stim=$(BUILD)/depth-16.stim +trace=$(BUILD)/waveform.trace +waveform=$(BUILD)/replay-waveform.vcd
	$(PYTHON) -B replay_audit.py --depth 16 --directed $(BUILD)/depth-16.stim $(BUILD)/waveform.trace
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/replay-waveform.vcd waveform.svg \
		--start 590 --end 950 --title "Replay holds a pending beat through pause and stop" \
		--signal '$(WAVE_SCOPE).clk=Clock' --signal '$(WAVE_SCOPE).cfg_valid=Command valid' \
		--signal '$(WAVE_SCOPE).cfg_op=Command opcode' --signal '$(WAVE_SCOPE).paused=Paused' \
		--signal '$(WAVE_SCOPE).now_tick=Virtual tick' --signal '$(WAVE_SCOPE).m_valid=Output valid' \
		--signal '$(WAVE_SCOPE).m_ready=Sink ready' --signal '$(WAVE_SCOPE).m_tag=Output tag' \
		--signal '$(WAVE_SCOPE).done=Done'

waveform-banked: $(BUILD)/banked.vvp
	$(PYTHON) -B gen_banked_replay_vectors.py $(BUILD)/banked-directed.vec --cycles 0
	$(VVP) $< +vectors=$(BUILD)/banked-directed.vec +waves=$(BUILD)/banked-replay.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/banked-replay.vcd banked-waveform.svg \
		--start 155 --end 425 --title 'Inactive tape staging and safe run handoff' \
		--signal '$(BANKED_TB).clk=Clock' --signal '$(BANKED_TB).cfg_valid=Command Valid' \
		--signal '$(BANKED_TB).cfg_bank=Command Bank' --signal '$(BANKED_TB).dut.pending=Reservation' \
		--signal '$(BANKED_TB).m_run_id=Active Run ID' --signal '$(BANKED_TB).m_valid=Output Valid' \
		--signal '$(BANKED_TB).m_ready=Sink Ready' --signal '$(BANKED_TB).run_started=Run Started' \
		--signal '$(BANKED_TB).done=Run Retired' --signal '$(BANKED_TB).done_truncated=Last Run Truncated'

.PHONY: test-impairment test-impairment-demo lint-impairment synth-impairment formal-impairment waveform-impairment

$(BUILD)/impairment.vvp: $(IMPAIRMENT_TB).sv $(IMPAIRMENT_RTL) impairment.f | $(BUILD)
	$(IVERILOG) -g2012 -s $(IMPAIRMENT_TB) -o $@ -f impairment.f $<

$(BUILD)/impairment-single.vvp: $(IMPAIRMENT_TB).sv $(IMPAIRMENT_RTL) impairment.f | $(BUILD)
	$(IVERILOG) -g2012 -s $(IMPAIRMENT_TB) -P$(IMPAIRMENT_TB).QUEUE_DEPTH=1 -o $@ -f impairment.f $<

$(BUILD)/impairment-default.vvp: $(IMPAIRMENT_TB).sv $(IMPAIRMENT_RTL) impairment.f | $(BUILD)
	$(IVERILOG) -g2012 -s $(IMPAIRMENT_TB) -P$(IMPAIRMENT_TB).QUEUE_DEPTH=4 -P$(IMPAIRMENT_TB).MAX_BEATS=16 \
		-P$(IMPAIRMENT_TB).RUN_W=32 -P$(IMPAIRMENT_TB).REV_W=16 -o $@ -f impairment.f $<

$(BUILD)/impairment-demo.vvp: tb_banked_impairment_demo.sv $(RTL) $(IMPAIRMENT_RTL) rtl.f impairment.f replay_codes.svh | $(BUILD)
	$(IVERILOG) -g2012 -s $(IMPAIRMENT_SCOPE) -o $@ -f rtl.f -f impairment.f $<

test-impairment-demo: $(BUILD)/impairment-demo.vvp
	$(PYTHON) -B replay_impairment_demo.py seed $(IMPAIRMENT_DEMO)
	$(PYTHON) -B replay_impairment_demo.py build $(IMPAIRMENT_DEMO)
	$(VVP) $< +out=$(IMPAIRMENT_DEMO)
	$(PYTHON) -B replay_impairment_demo.py check $(IMPAIRMENT_DEMO)

test-impairment: $(BUILD)/impairment.vvp $(BUILD)/impairment-single.vvp $(BUILD)/impairment-default.vvp test-impairment-demo
	$(PYTHON) -B gen_impairment_vectors.py $(BUILD)/impairment.txt
	$(VVP) $< +vectors=$(BUILD)/impairment.txt
	$(PYTHON) -B gen_impairment_vectors.py $(BUILD)/impairment-single.txt --queue 1 --seed 52341
	$(VVP) $(BUILD)/impairment-single.vvp +vectors=$(BUILD)/impairment-single.txt
	$(PYTHON) -B gen_impairment_vectors.py $(BUILD)/impairment-default.txt --queue 4 --maximum 16 --run-width 32 --revision-width 16 --seed 61477
	$(VVP) $(BUILD)/impairment-default.vvp +vectors=$(BUILD)/impairment-default.txt

lint-impairment:
	$(VERILATOR) --lint-only -Wall --top-module $(IMPAIRMENT_TOP) -f impairment.f

synth-impairment: | $(BUILD)
	$(YOSYS) -Q -q -l $(BUILD)/synth-impairment.log -m slang -p 'read_slang --top $(IMPAIRMENT_TOP) $(IMPAIRMENT_RTL); synth -top $(IMPAIRMENT_TOP) -noabc; check -assert; stat'

formal-impairment: | $(BUILD)
	cd formal && $(SBY) -f --prefix ../$(BUILD)/formal-impairment replay_impairment.sby

waveform-impairment: $(BUILD)/impairment-demo.vvp
	$(PYTHON) -B replay_impairment_demo.py seed $(BUILD)/impairment-wave
	$(PYTHON) -B replay_impairment_demo.py build $(BUILD)/impairment-wave
	$(VVP) $< +out=$(BUILD)/impairment-wave +waves=$(BUILD)/impairment-wave/live.vcd
	$(PYTHON) -B replay_impairment_demo.py check $(BUILD)/impairment-wave
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/impairment-wave/live.vcd impairment-waveform.svg \
		--start 790 --end 1135 --title 'Replay drops a frame and preserves both copies through stalls' \
		--signal '$(IMPAIRMENT_SCOPE).s_tag=Input Tag' --signal '$(IMPAIRMENT_SCOPE).s_ready=Input Ready' \
		--signal '$(IMPAIRMENT_SCOPE).drops=Dropped Frames' --signal '$(IMPAIRMENT_SCOPE).occupancy=Queued Frames' \
		--signal '$(IMPAIRMENT_SCOPE).m_valid=Output Valid' --signal '$(IMPAIRMENT_SCOPE).m_ready=Sink Ready' \
		--signal '$(IMPAIRMENT_SCOPE).m_tag=Output Tag' --signal '$(IMPAIRMENT_SCOPE).m_copy=Second Copy' \
		--signal '$(IMPAIRMENT_SCOPE).m_action=Output Action'

clean:
	rm -rf $(BUILD)

.SECONDARY:

COHORT_RTL := replay_packet_cohort.sv
COHORT_TB := tb_replay_packet_cohort
.PHONY: test-cohort lint-cohort synth-cohort formal-cohort waveform-cohort
test: test-cohort
lint: lint-cohort
synth: synth-cohort
formal: formal-cohort
waveform: waveform-cohort

define cohort_case
$(BUILD)/cohort-$(1).vvp: $(COHORT_TB).sv $(COHORT_RTL) | $(BUILD)
	$(IVERILOG) -g2012 -s $(COHORT_TB) -P$(COHORT_TB).LANES=$(2) \
		-P$(COHORT_TB).DEPTH=$(3) -P$(COHORT_TB).DATA_W=$(4) -o $$@ $$^
$(BUILD)/cohort-$(1).hex: replay_cohort_vectors.py | $(BUILD)
	$(PYTHON) -B replay_cohort_vectors.py $$@ --lanes $(2) --depth $(3) --data $(4) --seed $(5)
.PHONY: cohort-$(1)
cohort-$(1): $(BUILD)/cohort-$(1).vvp $(BUILD)/cohort-$(1).hex
	$(VVP) $$< +tape=$(BUILD)/cohort-$(1).hex
endef

$(eval $(call cohort_case,main,3,5,32,95527))
$(eval $(call cohort_case,solo,1,1,16,69515))
$(eval $(call cohort_case,wide,4,7,64,58032))

$(BUILD)/cohort-link.vvp: tb_replay_cohort_link.sv $(COHORT_RTL) banked_stream_replayer.sv timestamped_stream_replayer.sv rational_stream_replayer.sv replay_rational_clock.sv replay_event_store.sv replay_codes.svh | $(BUILD)
	$(IVERILOG) -g2012 -I. -s tb_replay_cohort_link -o $@ $(filter %.sv,$^)

test-cohort: cohort-main cohort-solo cohort-wide $(BUILD)/cohort-link.vvp
	$(VVP) $(BUILD)/cohort-link.vvp

lint-cohort:
	$(VERILATOR) --lint-only -Wall --top-module replay_packet_cohort $(COHORT_RTL)

synth-cohort: | $(BUILD)
	$(YOSYS) -Q -q -m slang -l $(BUILD)/cohort-synth.log -p 'read_slang --top replay_packet_cohort $(COHORT_RTL); synth -top replay_packet_cohort -noabc; check -assert; stat'

formal-cohort: | $(BUILD)
	cd formal && $(SBY) -f --prefix ../$(BUILD)/cohort-formal cohort.sby

waveform-cohort: $(BUILD)/cohort-main.vvp $(BUILD)/cohort-main.hex
	$(VVP) $< +tape=$(BUILD)/cohort-main.hex +wave=$(BUILD)/cohort.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/cohort.vcd cohort-waveform.svg \
		--start 28 --end 490 --title 'Replay cohort · Simultaneous start and isolated sink stalls' \
		--signal '$(COHORT_TB).s_begin_valid=Experiment offered' \
		--signal '$(COHORT_TB).i_valid=Incoming frames' --signal '$(COHORT_TB).launched=Common launch' \
		--signal '$(COHORT_TB).m_valid=Lane offers' --signal '$(COHORT_TB).m_ready=Lane ready' \
		--signal '$(COHORT_TB).m_last=Final beats' --signal '$(COHORT_TB).done_valid=Experiment receipt' \
		--signal '$(COHORT_TB).done_late=Per-lane late transfers'

RATIONAL_BUILD := $(BUILD)/rational
RATIONAL_TOP := rational_stream_replayer
RATIONAL_TB := tb_$(RATIONAL_TOP)
RATIONAL_RTL := replay_event_store.sv replay_rational_clock.sv rational_stream_replayer.sv
RATIONAL_GEOMETRIES := 1 4 11
RATIONAL_CASES := $(addprefix rational-,$(RATIONAL_GEOMETRIES))
.PHONY: test-rational lint-rational synth-rational formal-rational waveform-rational $(RATIONAL_CASES)
test: test-rational
lint: lint-rational
synth: synth-rational
formal: formal-rational
waveform: waveform-rational

$(RATIONAL_BUILD)/depth-%.vvp: $(RATIONAL_TB).sv $(RATIONAL_RTL) replay_codes.svh
	mkdir -p $(RATIONAL_BUILD)
	$(IVERILOG) -g2012 -I. -s $(RATIONAL_TB) -P$(RATIONAL_TB).DEPTH=$* -o $@ $(RATIONAL_RTL) $<

$(RATIONAL_CASES): rational-%: $(RATIONAL_BUILD)/depth-%.vvp
	$(PYTHON) -B replay_rational_vectors.py $(RATIONAL_BUILD)/depth-$*.txt --depth $* --seed $$((13045+$*))
	$(VVP) $< +vectors=$(RATIONAL_BUILD)/depth-$*.txt

test-rational: $(RATIONAL_CASES)
	$(PYTHON) -B -m unittest test_replay_rate_plan

lint-rational:
	$(VERILATOR) --lint-only -Wall --top-module $(RATIONAL_TOP) -f rtl.f
	$(VERILATOR) --lint-only -Wall --top-module $(RATIONAL_TOP) -GDEPTH=1 -f rtl.f

synth-rational:
	mkdir -p $(RATIONAL_BUILD)
	$(YOSYS) -Q -q -T -m slang -l $(RATIONAL_BUILD)/synth.log -p 'read_slang -I. --top $(RATIONAL_TOP) $(RATIONAL_RTL); synth -top $(RATIONAL_TOP) -noabc; check -assert; stat'

formal-rational:
	mkdir -p $(RATIONAL_BUILD)
	$(YOSYS) -Q -q -T -m slang -l $(RATIONAL_BUILD)/formal.log -p 'read_slang --formal -D FORMAL_RATIONAL_REPLAY -I. --top $(RATIONAL_TOP) -G DEPTH=2 $(RATIONAL_RTL); prep; memory_map; flatten; async2sync; chformal -lower; opt; sat -seq 15 -set-assumes -prove-asserts -verify'

waveform-rational: $(RATIONAL_BUILD)/depth-4.vvp ../scripts/render_vcd_waveform.py
	$(PYTHON) -B replay_rational_vectors.py $(RATIONAL_BUILD)/wave.txt --depth 4 --runs 0
	$(VVP) $< +vectors=$(RATIONAL_BUILD)/wave.txt +wave=$(RATIONAL_BUILD)/native.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(RATIONAL_BUILD)/native.vcd rational-phase-waveform.svg \
		--start 103 --end 338 --title 'Day 13 · Fractional replay preserves phase across pause and reference wrap' \
		--signal '$(RATIONAL_TB).wall_tick=Reference wall tick' \
		--signal '$(RATIONAL_TB).paused=Native pause' \
		--signal '$(RATIONAL_TB).now_tick=Virtual replay tick' \
		--signal '$(RATIONAL_TB).clock_phase=Fractional remainder' \
		--signal '$(RATIONAL_TB).m_valid=Replay offer valid' \
		--signal '$(RATIONAL_TB).m_ready=Replay sink ready' \
		--signal '$(RATIONAL_TB).m_offered_wall=Held offer wall tick' \
		--signal '$(RATIONAL_TB).clock_fault=Wall clock fault'
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(RATIONAL_BUILD)/native.vcd rational-fence-waveform.svg \
		--start 1140 --end 1238 --title 'Day 13 · A reference jump fences new offers and drains the visible beat' \
		--signal '$(RATIONAL_TB).wall_tick=Reference wall tick' \
		--signal '$(RATIONAL_TB).now_tick=Virtual replay tick' \
		--signal '$(RATIONAL_TB).clock_fault=Wall clock fault' \
		--signal '$(RATIONAL_TB).fault_expected=Expected wall tick' \
		--signal '$(RATIONAL_TB).fault_observed=Observed wall tick' \
		--signal '$(RATIONAL_TB).m_valid=Replay offer valid' \
		--signal '$(RATIONAL_TB).m_ready=Replay sink ready' \
		--signal '$(RATIONAL_TB).done=Run retired'

LIVE_RECORDER := replay_live_recorder
RECORDER_TB := tb_replay_live_recorder
RECORDER_RTL := replay_event_store.sv $(LIVE_RECORDER).sv
RECORDER_TESTS := live-recorder-tiny live-recorder-main live-recorder-deep
RECORDER_SEED ?= 131983
RECORDER_CYCLES ?= 1400

.PHONY: test-live-recorder $(RECORDER_TESTS) live-recorder-loop lint-live-recorder synth-live-recorder formal-live-recorder live-recorder-waveform
test: test-live-recorder
lint: lint-live-recorder
synth: synth-live-recorder
formal: formal-live-recorder
waveform: live-recorder-waveform

test-live-recorder: $(RECORDER_TESTS) live-recorder-loop

define recorder_case
$(BUILD)/live-recorder-$(1).vvp: $(RECORDER_RTL) $(RECORDER_TB).sv | $(BUILD)
	$(IVERILOG) -g2012 -s $(RECORDER_TB) -P$(RECORDER_TB).DEPTH=$(2) -o $$@ $$^

live-recorder-$(1): $(BUILD)/live-recorder-$(1).vvp
	$(PYTHON) -B replay_recorder_vectors.py generate $(BUILD)/live-recorder-$(1).hex --depth $(2) \
		--seed $(RECORDER_SEED) --cycles $(RECORDER_CYCLES)
	$(VVP) $$< +vectors=$(BUILD)/live-recorder-$(1).hex +capture=$(BUILD)/live-recorder-$(1).stream
endef

$(eval $(call recorder_case,tiny,1))
$(eval $(call recorder_case,main,9))
$(eval $(call recorder_case,deep,16))

live-recorder-loop: live-recorder-main $(BUILD)/depth-16.vvp
	$(PYTHON) -B replay_recorder_vectors.py replay $(BUILD)/live-recorder-main.stream \
		$(BUILD)/live-native.stim $(BUILD)/live-capture.trp
	$(VVP) $(BUILD)/depth-16.vvp +stim=$(BUILD)/live-native.stim +trace=$(BUILD)/live-native.trace
	$(PYTHON) -B replay_audit.py --depth 16 $(BUILD)/live-native.stim $(BUILD)/live-native.trace

lint-live-recorder:
	$(VERILATOR) --lint-only -Wall --top-module $(LIVE_RECORDER) $(RECORDER_RTL)
	$(VERILATOR) --lint-only -Wall --top-module $(LIVE_RECORDER) -GDEPTH=1 -GGEN_W=1 -GLOSS_W=1 $(RECORDER_RTL)

synth-live-recorder: | $(BUILD)
	$(YOSYS) -Q -q -T -m slang -l $(BUILD)/live-recorder-synth.log -p 'read_slang --top $(LIVE_RECORDER) $(RECORDER_RTL); synth -top $(LIVE_RECORDER) -noabc; check -assert; stat'

formal-live-recorder: | $(BUILD)
	cd formal && $(SBY) -f --prefix ../$(BUILD)/live-recorder-formal live_recorder.sby

live-recorder-waveform: $(BUILD)/live-recorder-main.vvp
	$(PYTHON) -B replay_recorder_vectors.py generate $(BUILD)/live-recorder-wave.hex --depth 9 --cycles 0
	$(VVP) $< +vectors=$(BUILD)/live-recorder-wave.hex \
		+capture=$(BUILD)/live-recorder-wave.stream +wave=$(BUILD)/live-recorder.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/live-recorder.vcd live-recorder-waveform.svg \
		--start 200 --end 345 --title 'A second capture commits while the first TRP1 header is held' \
		--signal '$(RECORDER_TB).clk=Clock' \
		--signal '$(RECORDER_TB).ctrl_op=Control operation' \
		--signal '$(RECORDER_TB).ctrl_bank=Control bank' \
		--signal '$(RECORDER_TB).sample_valid=Passive sample' \
		--signal '$(RECORDER_TB).response_records=Committed words' \
		--signal '$(RECORDER_TB).image_valid=TRP1 valid' \
		--signal '$(RECORDER_TB).image_ready=Exporter ready' \
		--signal '$(RECORDER_TB).image_bank=Export bank' \
		--signal '$(RECORDER_TB).image_first=Header' \
		--signal '$(RECORDER_TB).image_last=Last word'
