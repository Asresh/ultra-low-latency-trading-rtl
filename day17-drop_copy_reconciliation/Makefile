TOP := drop_copy_reconciliation
TB := tb_drop_copy_reconciliation
BUILD := build
PYTHON ?= python3
IVERILOG ?= iverilog
VVP ?= vvp
VERILATOR ?= verilator
YOSYS ?= yosys
SBY ?= sby
RTL := $(shell cat rtl.f)
HEADERS := reconcile_defs.svh

.PHONY: all test lint synth formal clean wave-vcd waveform
all: test

$(BUILD):
	mkdir -p $@

$(BUILD)/reconcile-%.vvp: $(RTL) $(HEADERS) $(TB).sv rtl.f | $(BUILD)
	$(IVERILOG) -g2012 -I. -s $(TB) -P $(TB).SETS=$* -o $@ -f rtl.f $(TB).sv

test: $(BUILD)/reconcile-1.vvp $(BUILD)/reconcile-4.vvp $(BUILD)/reconcile-8.vvp
	$(PYTHON) -B -m unittest discover -v
	@set -e; for depth in 1 4 8; do \
		$(PYTHON) -B check_drop_copy.py generate $(BUILD)/sets-$$depth --sets $$depth --seed $$depth; \
		$(VVP) $(BUILD)/reconcile-$$depth.vvp +vectors=$(BUILD)/sets-$$depth; \
		$(PYTHON) -B check_drop_copy.py check $(BUILD)/sets-$$depth; \
	done

lint:
	$(VERILATOR) --lint-only -Wall --top-module $(TOP) -f rtl.f

synth: | $(BUILD)
	$(YOSYS) -Q -q -m slang -l $(BUILD)/synth.log -p 'read_slang -I. --top $(TOP) $(RTL); synth -top $(TOP) -noabc; check -assert; stat'
	tail -n 22 $(BUILD)/synth.log

formal: | $(BUILD)
	$(SBY) -f --prefix $(BUILD)/formal drop_copy.sby

wave-vcd: $(BUILD)/reconcile-4.vvp
	$(PYTHON) -B check_drop_copy.py generate $(BUILD)/wave --cycles 0
	$(VVP) $< +vectors=$(BUILD)/wave +waves=$(BUILD)/wave/reconcile.vcd
	$(PYTHON) -B check_drop_copy.py check $(BUILD)/wave

waveform: wave-vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/wave/reconcile.vcd waveform.svg \
		--start 25 --end 115 --title 'Drop-copy match and same-lane conflict' \
		--signal 'tb_drop_copy_reconciliation.clk=Clock' \
		--signal 'tb_drop_copy_reconciliation.s_primary_valid=Primary Valid' \
		--signal 'tb_drop_copy_reconciliation.s_copy_valid=Copy Valid' \
		--signal 'tb_drop_copy_reconciliation.s_copy_ready=Copy Ready' \
		--signal 'tb_drop_copy_reconciliation.m_valid=Report Valid' \
		--signal 'tb_drop_copy_reconciliation.m_ready=Report Ready' \
		--signal 'tb_drop_copy_reconciliation.m_status=Report Status' \
		--signal 'tb_drop_copy_reconciliation.m_diff=Field Diff' \
		--signal 'tb_drop_copy_reconciliation.pending_count=Pending Keys'

clean:
	rm -rf $(BUILD)

.PHONY: test-partitions lint-partitions synth-partitions formal-partitions partition-waveform

PARTITION_TB := tb_drop_copy_partitions
PARTITION_TOP := drop_copy_partitions
PARTITION_TESTS := test-partitions-1 test-partitions-3 test-partitions-5
PARTITION_SETS_1 := 1
PARTITION_SETS_3 := 4
PARTITION_SETS_5 := 8

.PHONY: $(PARTITION_TESTS)
test: test-partitions
lint: lint-partitions
synth: synth-partitions
formal: formal-partitions
waveform: partition-waveform

test-partitions: $(PARTITION_TESTS)

$(PARTITION_TESTS): test-partitions-%: $(BUILD)/partitions-%.vvp
	$(PYTHON) -B check_partitions.py generate $(BUILD)/partition-$* --namespaces $* --sets $(PARTITION_SETS_$*) --seed $*
	$(VVP) $< +vectors=$(BUILD)/partition-$*
	$(PYTHON) -B check_partitions.py check $(BUILD)/partition-$*

$(BUILD)/partitions-%.vvp: $(RTL) $(HEADERS) $(PARTITION_TB).sv rtl.f | $(BUILD)
	$(IVERILOG) -g2012 -I. -s $(PARTITION_TB) -P $(PARTITION_TB).NAMESPACES=$* \
		-P $(PARTITION_TB).SETS=$(PARTITION_SETS_$*) -o $@ -f rtl.f $(PARTITION_TB).sv

lint-partitions:
	$(VERILATOR) --lint-only -Wall --top-module $(PARTITION_TOP) -f rtl.f
	$(VERILATOR) --lint-only -Wall --top-module $(PARTITION_TOP) -GNAMESPACES=1 -GSETS=1 -f rtl.f

synth-partitions: | $(BUILD)
	$(YOSYS) -Q -q -m slang -l $(BUILD)/partitions-synth.log -p 'read_slang -I. --top $(PARTITION_TOP) $(RTL); synth -top $(PARTITION_TOP) -noabc; check -assert; stat'

formal-partitions: | $(BUILD)
	$(YOSYS) -Q -q -m slang -l $(BUILD)/partitions-formal.log -p 'read_slang --formal -I. --top formal_drop_copy_partitions $(RTL) formal_drop_copy_partitions.sv; prep -top formal_drop_copy_partitions; memory_map; flatten; async2sync; chformal -lower; opt; sat -seq 8 -set-at 1 rst 1 -prove-asserts -verify'

partition-waveform: $(BUILD)/partitions-3.vvp
	$(PYTHON) -B check_partitions.py generate $(BUILD)/partition-wave --cycles 0
	$(VVP) $< +vectors=$(BUILD)/partition-wave +waves=$(BUILD)/partition-wave/session.vcd
	$(PYTHON) -B check_partitions.py check $(BUILD)/partition-wave
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/partition-wave/session.vcd partition-waveform.svg \
		--start 17 --end 260 --title 'Independent reconciliation and a targeted namespace restart' \
		--signal 'tb_drop_copy_partitions.s_primary_valid=Primary valid' \
		--signal 'tb_drop_copy_partitions.s_copy_valid=Copy valid' \
		--signal 'tb_drop_copy_partitions.m_ready=Audit ready' \
		--signal 'tb_drop_copy_partitions.m_valid=Audit valid' \
		--signal 'tb_drop_copy_partitions.m_namespace=Report namespace' \
		--signal 'tb_drop_copy_partitions.m_status=Report code' \
		--signal 'tb_drop_copy_partitions.s_epoch_valid=Epoch request valid' \
		--signal 'tb_drop_copy_partitions.namespace_incidents=Incident bitmap' \
		--signal 'tb_drop_copy_partitions.active_epochs=Packed epochs'

.PHONY: test-investigator lint-investigator synth-investigator formal-investigator investigation-waveform

AUDIT_TOP := drop_copy_investigator
AUDIT_TB := tb_drop_copy_investigator
AUDIT_TESTS := test-investigator-1 test-investigator-3 test-investigator-5
AUDIT_CYCLES ?= 9600

.PHONY: $(AUDIT_TESTS)
test: test-investigator
lint: lint-investigator
synth: synth-investigator
formal: formal-investigator
waveform: investigation-waveform

test-investigator: $(AUDIT_TESTS)

$(AUDIT_TESTS): test-investigator-%: $(BUILD)/investigator-%.vvp
	$(PYTHON) -B check_investigator.py generate $(BUILD)/investigator-$* \
		--namespaces $* --sets $(PARTITION_SETS_$*) --seed $* --cycles $(AUDIT_CYCLES)
	$(VVP) $< +vectors=$(BUILD)/investigator-$*
	$(PYTHON) -B check_investigator.py check $(BUILD)/investigator-$* --namespaces $* --sets $(PARTITION_SETS_$*)

$(BUILD)/investigator-%.vvp: $(RTL) $(HEADERS) $(AUDIT_TB).sv rtl.f | $(BUILD)
	$(IVERILOG) -g2012 -I. -s $(AUDIT_TB) -P $(AUDIT_TB).NAMESPACES=$* \
		-P $(AUDIT_TB).SETS=$(PARTITION_SETS_$*) -o $@ -f rtl.f $(AUDIT_TB).sv

lint-investigator:
	$(VERILATOR) --lint-only -Wall --top-module $(AUDIT_TOP) -f rtl.f
	$(VERILATOR) --lint-only -Wall --top-module $(AUDIT_TOP) -GNAMESPACES=1 -GSETS=1 -f rtl.f
	$(VERILATOR) --lint-only -Wall --top-module drop_copy_audit_frame -f rtl.f

synth-investigator: | $(BUILD)
	$(YOSYS) -Q -q -m slang -l $(BUILD)/investigator-synth.log -p 'read_slang -I. --top $(AUDIT_TOP) $(RTL); synth -top $(AUDIT_TOP) -noabc; check -assert; stat'
	$(YOSYS) -Q -q -m slang -l $(BUILD)/audit-frame-synth.log -p 'read_slang --top drop_copy_audit_frame drop_copy_audit_frame.sv; synth -top drop_copy_audit_frame -noabc; check -assert; stat'

formal-investigator: | $(BUILD)
	$(YOSYS) -Q -q -m slang -l $(BUILD)/investigator-formal.log -p 'read_slang --formal -D FORMAL -I. --top $(AUDIT_TOP) -G NAMESPACES=1 -G SETS=1 -G WAIT_CYCLES=3 -G HISTORY_CYCLES=5 $(RTL); prep; memory_map; flatten; async2sync; chformal -lower; opt; sat -seq 9 -set-at 1 rst 1 -prove-asserts -verify'
	$(YOSYS) -Q -q -m slang -l $(BUILD)/audit-frame-formal.log -p 'read_slang --formal -D FORMAL --top drop_copy_audit_frame -G RECORD_W=39 drop_copy_audit_frame.sv; prep; memory_map; flatten; async2sync; chformal -lower; opt; sat -seq 12 -set-at 1 rst 1 -prove-asserts -verify'

investigation-waveform: $(BUILD)/investigator-3.vvp
	$(PYTHON) -B check_investigator.py generate $(BUILD)/investigation-wave --cycles 0
	$(VVP) $< +vectors=$(BUILD)/investigation-wave +waves=$(BUILD)/investigation-wave/tape.vcd
	$(PYTHON) -B check_investigator.py check $(BUILD)/investigation-wave
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/investigation-wave/tape.vcd investigation-waveform.svg \
		--start 8 --end 630 --title 'Recorder backpressure preserves a missing-copy and late-mate timeline' \
		--signal 'tb_drop_copy_investigator.s_primary_valid=Primary offer' \
		--signal 'tb_drop_copy_investigator.audit_allow=Recorder enabled' \
		--signal 'tb_drop_copy_investigator.audit_ready=Recorder ready' \
		--signal 'tb_drop_copy_investigator.audit_index=Recorded index' \
		--signal 'tb_drop_copy_investigator.m_valid=Diagnostic valid' \
		--signal 'tb_drop_copy_investigator.m_status=Diagnostic code' \
		--signal 'tb_drop_copy_investigator.s_copy_valid=Late copy offered' \
		--signal 'tb_drop_copy_investigator.s_copy_ready=Late copy ready' \
		--signal 'tb_drop_copy_investigator.m_record_index=Diagnostic record' \
		--signal 'tb_drop_copy_investigator.namespace_incidents=Incident bitmap'

SETTLEMENT_RTL := drop_copy_settlement_core.sv drop_copy_settlement.sv
SETTLEMENT_TB := tb_drop_copy_settlement
.PHONY: test-settlement lint-settlement synth-settlement formal-settlement waveform-settlement
test: test-settlement
lint: lint-settlement
synth: synth-settlement
formal: formal-settlement
waveform: waveform-settlement

define settlement_case
build/settlement-$(1).vvp: $(SETTLEMENT_TB).sv $(SETTLEMENT_RTL) reconcile_defs.svh | build
	$(IVERILOG) -g2012 -I. -s $(SETTLEMENT_TB) -P$(SETTLEMENT_TB).NAMESPACES=$(2) \
		-P$(SETTLEMENT_TB).SLOTS=$(3) -o $$@ $$(filter %.sv,$$^)
build/settlement-$(1).hex: settlement_vectors.py settlement_model.py | build
	$(PYTHON) -B settlement_vectors.py $$@ --namespaces $(2) --slots $(3) --seed $(4)
.PHONY: settlement-$(1)
settlement-$(1): build/settlement-$(1).vvp build/settlement-$(1).hex
	$(VVP) $$< +tape=build/settlement-$(1).hex
endef

$(eval $(call settlement_case,main,3,6,19017))
$(eval $(call settlement_case,solo,1,2,22071))
$(eval $(call settlement_case,odd,4,9,12277))

build/settlement-native.vvp: tb_native_drop_copy_settlement.sv $(SETTLEMENT_RTL) drop_copy_reconciliation.sv reconcile_defs.svh | build
	$(IVERILOG) -g2012 -I. -s tb_native_drop_copy_settlement -o $@ $(filter %.sv,$^)

test-settlement: settlement-main settlement-solo settlement-odd build/settlement-native.vvp
	$(VVP) build/settlement-native.vvp

lint-settlement:
	$(VERILATOR) --lint-only -Wall -I. --top-module drop_copy_settlement $(SETTLEMENT_RTL)

synth-settlement: | build
	$(YOSYS) -Q -q -m slang -l build/settlement-synth.log -p 'read_slang -I. --top drop_copy_settlement $(SETTLEMENT_RTL); synth -top drop_copy_settlement -noabc; check -assert; stat'

formal-settlement: | build
	$(SBY) -f --prefix build/settlement-formal settlement.sby

waveform-settlement: build/settlement-native.vvp
	$(VVP) $< +wave=build/settlement-link.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/settlement-link.vcd settlement-waveform.svg \
		--start 65 --end 710 --title 'Paired execution lifecycle · Replay and busts preserve exact balances' \
		--signal 'tb_native_drop_copy_settlement.native_status=Native verdict' \
		--signal 'tb_native_drop_copy_settlement.m_valid=Receipt valid' \
		--signal 'tb_native_drop_copy_settlement.m_ready=Receipt ready' \
		--signal 'tb_native_drop_copy_settlement.m_outcome=Settlement verdict' \
		--signal 'tb_native_drop_copy_settlement.m_epoch=Evidence epoch' \
		--signal 'tb_native_drop_copy_settlement.m_position=Net position' \
		--signal 'tb_native_drop_copy_settlement.m_cash=Net cash debit in quote units' \
		--signal 'tb_native_drop_copy_settlement.occupancy=Retained fingerprints'

.PHONY: test-settlement-archive
test-settlement: test-settlement-archive

test-settlement-archive: test-investigator
	$(PYTHON) -B settlement_archive.py build/investigator-3/hardware.dca \
		--seal build/investigator-3/hardware.seal.json --slots 12 --include-rows > build/settlement-archive.json

CHECKPOINT_RTL := drop_copy_settlement_core.sv drop_copy_settlement_checkpoint.sv
.PHONY: test-settlement-checkpoint lint-settlement-checkpoint synth-settlement-checkpoint formal-settlement-checkpoint waveform-settlement-checkpoint
test: test-settlement-checkpoint
lint: lint-settlement-checkpoint
synth: synth-settlement-checkpoint
formal: formal-settlement-checkpoint
waveform: waveform-settlement-checkpoint

build/settlement-checkpoint.vvp: tb_drop_copy_settlement_checkpoint.sv $(CHECKPOINT_RTL) reconcile_defs.svh | build
	$(IVERILOG) -g2012 -I. -s tb_drop_copy_settlement_checkpoint -o $@ $(filter %.sv,$^)

build/checkpoint-fixture.hex: settlement_checkpoint_image.py settlement_model.py | build
	$(PYTHON) -B settlement_checkpoint_image.py fixture $@

test-settlement-checkpoint: build/settlement-checkpoint.vvp build/checkpoint-fixture.hex
	$(VVP) $< +fixture=build/checkpoint-fixture.hex +capture=build/checkpoint-test.hex
	$(PYTHON) -B settlement_checkpoint_image.py check build/checkpoint-test.hex build/native-checkpoint.dcs

lint-settlement-checkpoint:
	$(VERILATOR) --lint-only -Wall -I. --top-module drop_copy_settlement_checkpoint $(CHECKPOINT_RTL)

synth-settlement-checkpoint: | build
	$(YOSYS) -Q -q -m slang -l build/settlement-checkpoint-synth.log -p 'read_slang -I. --top drop_copy_settlement_checkpoint $(CHECKPOINT_RTL); synth -top drop_copy_settlement_checkpoint -noabc; check -assert; stat'

formal-settlement-checkpoint: | build
	$(SBY) -f --prefix build/settlement-checkpoint-formal settlement_checkpoint.sby

waveform-settlement-checkpoint: build/settlement-checkpoint.vvp build/checkpoint-fixture.hex
	$(VVP) $< +fixture=build/checkpoint-fixture.hex +capture=build/checkpoint-wave.hex +wave=build/checkpoint-live.vcd
	$(PYTHON) -B settlement_checkpoint_image.py check build/checkpoint-wave.hex build/wave-checkpoint.dcs
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/checkpoint-live.vcd settlement-checkpoint-waveform.svg \
		--start 500 --end 970 --title 'Settlement image · A concurrent bust fences a stale restore' \
		--signal 'tb_drop_copy_settlement_checkpoint.admin_valid=Restore request' \
		--signal 'tb_drop_copy_settlement_checkpoint.load_valid=Image row' \
		--signal 'tb_drop_copy_settlement_checkpoint.revision=Live revision' \
		--signal 'tb_drop_copy_settlement_checkpoint.s_valid=Native diagnostic' \
		--signal 'tb_drop_copy_settlement_checkpoint.dut.active=Selected ledger bank' \
		--signal 'tb_drop_copy_settlement_checkpoint.done_status=Restore verdict' \
		--signal 'tb_drop_copy_settlement_checkpoint.done_valid=Receipt valid' \
		--signal 'tb_drop_copy_settlement_checkpoint.position=Packed live positions'

EVIDENCE_TOP := drop_copy_ordered_partitions
EVIDENCE_RTL := drop_copy_evidence_gate.sv
EVIDENCE_TB := tb_drop_copy_evidence_gate
EVIDENCE_NATIVE := tb_native_ordered_drop_copy
EVIDENCE_PROFILES := evidence-main evidence-solo evidence-wide
.PHONY: test-evidence lint-evidence synth-evidence formal-evidence waveform-evidence $(EVIDENCE_PROFILES)

test: test-evidence
lint: lint-evidence
synth: synth-evidence
formal: formal-evidence
waveform: waveform-evidence

define evidence_case
build/evidence-$(1).vvp: $(EVIDENCE_RTL) $(EVIDENCE_TB).sv $(HEADERS) | build
	$(IVERILOG) -g2012 -I. -s $(EVIDENCE_TB) -P$(EVIDENCE_TB).NAMESPACES=$(2) \
		-P$(EVIDENCE_TB).DEPTH=$(3) -o $$@ $$(filter %.sv,$$^)

build/evidence-$(1).hex: evidence_sequence_vectors.py evidence_sequence_model.py | build
	$(PYTHON) -B evidence_sequence_vectors.py $$@ --namespaces $(2) --depth $(3) --seed $(4)

evidence-$(1): build/evidence-$(1).vvp build/evidence-$(1).hex
	$(VVP) $$< +tape=build/evidence-$(1).hex
endef

$(eval $(call evidence_case,main,3,4,17143))
$(eval $(call evidence_case,solo,1,1,17169))
$(eval $(call evidence_case,wide,5,7,17253))

build/evidence-native.vvp: $(RTL) $(EVIDENCE_NATIVE).sv rtl.f $(HEADERS) | build
	$(IVERILOG) -g2012 -I. -s $(EVIDENCE_NATIVE) -o $@ -f rtl.f $(EVIDENCE_NATIVE).sv

test-evidence: $(EVIDENCE_PROFILES) build/evidence-native.vvp
	$(VVP) build/evidence-native.vvp

lint-evidence:
	$(VERILATOR) --lint-only -Wall --top-module $(EVIDENCE_TOP) -f rtl.f
	$(VERILATOR) --lint-only -Wall --top-module $(EVIDENCE_TOP) -GNAMESPACES=1 -GDEPTH=1 -GSETS=1 -f rtl.f

synth-evidence: | build
	$(YOSYS) -Q -q -m slang -l build/evidence-synth.log -p 'read_slang -I. --top $(EVIDENCE_TOP) $(RTL); synth -top $(EVIDENCE_TOP) -noabc; check -assert; stat'

formal-evidence: | build
	$(SBY) -f --prefix build/evidence-proof evidence_gate.sby

waveform-evidence: build/evidence-native.vvp
	$(VVP) $< +wave=build/evidence-native.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/evidence-native.vcd evidence-waveform.svg \
		--start 100 --end 480 --title 'Ordered evidence · Native settlement waits for exact overlap after a conflict' \
		--signal '$(EVIDENCE_NATIVE).quarantined=Quarantined streams (mask)' \
		--signal '$(EVIDENCE_NATIVE).replay_required=Required exact overlap (mask)' \
		--signal '$(EVIDENCE_NATIVE).report_valid=Evidence receipt valid (mask)' \
		--signal '$(EVIDENCE_NATIVE).primary_ingress_status=Primary evidence outcome' \
		--signal '$(EVIDENCE_NATIVE).ctl_valid=Reconnect receipt valid' \
		--signal '$(EVIDENCE_NATIVE).ctl_status=Reconnect outcome' \
		--signal '$(EVIDENCE_NATIVE).m_valid=Native diagnostic valid' \
		--signal '$(EVIDENCE_NATIVE).m_namespace=Native namespace' \
		--signal '$(EVIDENCE_NATIVE).settlement_valid=Settlement receipt valid' \
		--signal '$(EVIDENCE_NATIVE).settlement_position=Settlement position'

CLOSE_RTL := drop_copy_close_statement.sv
CLOSE_TB := tb_drop_copy_close_statement
CLOSE_NATIVE := tb_native_drop_copy_close
CLOSE_PROFILES := close-main close-solo close-wide
.PHONY: test-close lint-close synth-close formal-close waveform-close $(CLOSE_PROFILES)
test: test-close
lint: lint-close
synth: synth-close
formal: formal-close
waveform: waveform-close

define close_case
build/close-$(1).vvp: $(CLOSE_RTL) $(CLOSE_TB).sv | build
	$(IVERILOG) -g2012 -I. -s $(CLOSE_TB) -P$(CLOSE_TB).NAMESPACES=$(2) \
		-P$(CLOSE_TB).SLOTS=$(3) -o $$@ $$^

build/close-$(1).hex: close_statement_vectors.py | build
	$(PYTHON) -B close_statement_vectors.py $$@ --namespaces $(2) --slots $(3) --seed $(4)

close-$(1): build/close-$(1).vvp build/close-$(1).hex
	$(VVP) $$< +tape=build/close-$(1).hex
endef

$(eval $(call close_case,main,3,12,172409))
$(eval $(call close_case,solo,1,1,17419))
$(eval $(call close_case,wide,5,17,17353))

build/close-native.vvp: $(RTL) $(CLOSE_NATIVE).sv rtl.f $(HEADERS) | build
	$(IVERILOG) -g2012 -I. -s $(CLOSE_NATIVE) -o $@ -f rtl.f $(CLOSE_NATIVE).sv

test-close: $(CLOSE_PROFILES) build/close-native.vvp
	$(VVP) build/close-native.vvp

lint-close:
	$(VERILATOR) --lint-only -Wall -I. --top-module drop_copy_close_ledger -f rtl.f
	$(VERILATOR) --lint-only -Wall -I. --top-module drop_copy_close_ledger \
		-GNAMESPACES=1 -GSLOTS=1 -GREV_W=1 -GID_W=1 -f rtl.f

synth-close: | build
	$(YOSYS) -Q -q -T -m slang -l build/close-synth.log -p 'read_slang -I. --top drop_copy_close_ledger $(RTL); synth -top drop_copy_close_ledger -noabc; check -assert; stat'

formal-close: | build
	$(SBY) -f --prefix build/close-statement-proof close_statement.sby

waveform-close: build/close-native.vvp ../scripts/render_vcd_waveform.py
	$(VVP) $< +wave=build/close-native.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/close-native.vcd close-statement-waveform.svg \
		--start 205 --end 375 --title 'Venue close statement · Independent positions and cash expose the discrepant namespace' \
		--signal '$(CLOSE_NATIVE).row_valid=Statement row valid' \
		--signal '$(CLOSE_NATIVE).row_namespace=Statement namespace' \
		--signal '$(CLOSE_NATIVE).detail_valid=Comparison valid' \
		--signal '$(CLOSE_NATIVE).detail_ready=Comparison ready' \
		--signal '$(CLOSE_NATIVE).detail_namespace=Compared namespace' \
		--signal '$(CLOSE_NATIVE).detail_position_delta=Signed position difference' \
		--signal '$(CLOSE_NATIVE).detail_cash_delta=Signed cash difference' \
		--signal '$(CLOSE_NATIVE).detail_diff=Field difference bitmap' \
		--signal '$(CLOSE_NATIVE).done_valid=Receipt valid' \
		--signal '$(CLOSE_NATIVE).done_status=Receipt status'
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/close-native.vcd close-revision-waveform.svg \
		--start 475 --end 785 --title 'Venue close statement · A native bust invalidates close authorization while the receipt is held' \
		--signal '$(CLOSE_NATIVE).booked_valid=Native settlement valid' \
		--signal '$(CLOSE_NATIVE).booked_outcome=Native settlement outcome' \
		--signal '$(CLOSE_NATIVE).ledger_revision=Live revision' \
		--signal '$(CLOSE_NATIVE).ledger_quiescent=Ledger quiescent' \
		--signal '$(CLOSE_NATIVE).done_id=Statement identifier' \
		--signal '$(CLOSE_NATIVE).done_revision=Receipt revision' \
		--signal '$(CLOSE_NATIVE).done_status=Receipt status' \
		--signal '$(CLOSE_NATIVE).done_valid=Receipt valid' \
		--signal '$(CLOSE_NATIVE).done_ready=Receipt ready' \
		--signal '$(CLOSE_NATIVE).close_authorized=Close authorized at transfer'
