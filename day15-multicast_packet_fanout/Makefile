PYTHON ?= python3
IVERILOG ?= iverilog
VVP ?= vvp
VERILATOR ?= verilator
YOSYS ?= yosys
SBY ?= sby

RTL := multicast_packet_fanout.sv fanout_status.svh
TB := tb_multicast_packet_fanout.sv
PROFILES := default odd solo
IMAGES := $(addsuffix .vvp,$(addprefix build/,$(PROFILES)))
SOURCES := fanout_model.py fanout_verify.py
POLICY_RTL := $(shell cat rtl_policy.f)
REPLAY_RTL := $(shell cat rtl_replay.f)

.PHONY: test test-policy test-replay lint synth formal formal-replay waveform waveform-policy waveform-replay clean

test: $(IMAGES) test-policy test-replay
	$(PYTHON) -B fanout_verify.py example --image build/default.vvp --simulator "$(VVP)" --directory build/example
	$(PYTHON) -B -m unittest -v test_fanout_audit
	for profile in $(PROFILES); do \
		$(PYTHON) -B fanout_verify.py check --profile $$profile --image build/$$profile.vvp --simulator "$(VVP)" --directory build/$$profile || exit 1; \
		$(PYTHON) -B fanout_audit.py --profile $$profile build/$$profile/inputs.hex build/$$profile/observed.hex --output build/$$profile/audit.json || exit 1; \
	done

test-policy:
	$(PYTHON) -B run_fanout_policy.py --iverilog "$(IVERILOG)" --vvp "$(VVP)" --example
	$(PYTHON) -B run_fanout_policy.py --iverilog "$(IVERILOG)" --vvp "$(VVP)"

test-replay:
	$(PYTHON) -B -m unittest -v test_replay_checkpoint
	$(PYTHON) -B replay_verify.py --iverilog "$(IVERILOG)" --vvp "$(VVP)"
	$(PYTHON) -B replay_verify.py --handoff --iverilog "$(IVERILOG)" --vvp "$(VVP)"

build/%.vvp: $(RTL) rtl.f $(TB) $(SOURCES)
	mkdir -p build
	params=$$($(PYTHON) -B fanout_verify.py parameters --profile $*) && \
	$(IVERILOG) -g2012 -s tb_multicast_packet_fanout $$params -o $@ -f rtl.f $(TB)

lint:
	$(VERILATOR) --lint-only -Wall --top-module multicast_packet_fanout -f rtl.f
	$(VERILATOR) --lint-only -Wall --top-module multicast_policy_fanout -f rtl_policy.f
	$(VERILATOR) --lint-only -Wall --top-module multicast_replay_buffer -f rtl_replay.f

synth:
	mkdir -p build
	$(YOSYS) -Q -T -l build/synth.log -q -p 'read_verilog -sv multicast_packet_fanout.sv; synth -top multicast_packet_fanout; check -assert; stat'
	$(PYTHON) -c 'from pathlib import Path; print(Path("build/synth.log").read_text().rsplit("=== multicast_packet_fanout ===", 1)[-1].strip())'
	$(YOSYS) -Q -T -l build/synth_policy.log -q -p 'read_verilog -sv $(POLICY_RTL); synth -top multicast_policy_fanout; check -assert; stat'
	$(YOSYS) -Q -T -l build/synth_replay.log -q -p 'read_verilog -sv $(REPLAY_RTL); synth -top multicast_replay_buffer -noabc; check -assert; stat; write_json build/replay.json'

formal: formal/formal_multicast_packet_fanout.sv $(RTL)
	mkdir -p build
	$(YOSYS) -Q -T -l build/formal.log -q -p 'read_verilog -formal -sv multicast_packet_fanout.sv formal/formal_multicast_packet_fanout.sv; hierarchy -check -top formal_multicast_packet_fanout; proc; flatten; memory_map; async2sync; chformal -lower; opt; sat -seq 9 -set-at 1 rst 1 -prove-asserts -verify'
	@grep 'SUCCESS' build/formal.log

formal-replay:
	mkdir -p build/replay
	cd formal && $(SBY) -f --prefix ../build/replay/formal replay.sby

waveform: build/default.vvp ../scripts/render_vcd_waveform.py
	mkdir -p docs
	$(PYTHON) -B fanout_verify.py example --image build/default.vvp --simulator "$(VVP)" --directory build/example --waveform build/fanout.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/fanout.vcd docs/waveform.svg \
		--start 32 --end 150 --title 'Day 15 · A slow subscriber retains its own packet copy' \
		--signal 'tb_multicast_packet_fanout.clk=Clock' \
		--signal 'tb_multicast_packet_fanout.s_valid=Input valid' \
		--signal 'tb_multicast_packet_fanout.s_last=Input last' \
		--signal 'tb_multicast_packet_fanout.s_tag=Input tag' \
		--signal 'tb_multicast_packet_fanout.m_valid=Output valid mask' \
		--signal 'tb_multicast_packet_fanout.m_ready=Output ready mask' \
		--signal 'tb_multicast_packet_fanout.m_last=Output last mask' \
		--signal 'tb_multicast_packet_fanout.resident_slots=Live shared slots' \
		--signal 'tb_multicast_packet_fanout.report_valid=Report valid' \
		--signal 'tb_multicast_packet_fanout.report_status=Report status'

waveform-policy: ../scripts/render_vcd_waveform.py
	$(PYTHON) -B run_fanout_policy.py --iverilog "$(IVERILOG)" --vvp "$(VVP)" \
		--example --wave build/policy/example/policy.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/policy/example/policy.vcd docs/policy_waveform.svg \
		--start 34 --end 190 --title 'Day 15 · A required copy continues while a recorder holds credit' \
		--signal 'tb_multicast_policy_fanout.clk=Clock' \
		--signal 'tb_multicast_policy_fanout.s_tag=Ingress tag' \
		--signal 'tb_multicast_policy_fanout.report_valid=Report valid' \
		--signal 'tb_multicast_policy_fanout.report_tag=Report tag' \
		--signal 'tb_multicast_policy_fanout.report_status=Report status' \
		--signal 'tb_multicast_policy_fanout.report_epoch=Policy epoch' \
		--signal 'tb_multicast_policy_fanout.report_enqueued=Copies committed' \
		--signal 'tb_multicast_policy_fanout.report_no_credit=No-credit mask' \
		--signal 'tb_multicast_policy_fanout.m_valid=Output valid mask' \
		--signal 'tb_multicast_policy_fanout.m_ready=Output ready mask'

waveform-replay: ../scripts/render_vcd_waveform.py
	$(PYTHON) -B replay_verify.py --example --iverilog "$(IVERILOG)" --vvp "$(VVP)" \
		--wave build/replay/example/replay.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/replay/example/replay.vcd docs/replay_waveform.svg \
		--start 48 --end 580 --title 'Day 15 · A pinned frame survives eviction, followed by exact gaps' \
		--signal 'tb_multicast_replay_buffer.next_sequence=Next journal sequence' \
		--signal 'tb_multicast_replay_buffer.earliest_sequence=Earliest retained sequence' \
		--signal 'tb_multicast_replay_buffer.resident_slots=Physical slots in use' \
		--signal 'tb_multicast_replay_buffer.m_valid=Output valid mask' \
		--signal 'tb_multicast_replay_buffer.m_ready=Output ready mask' \
		--signal 'tb_multicast_replay_buffer.m_gap=Gap notice mask' \
		--signal 'tb_multicast_replay_buffer.p0_seq=Healthy port sequence' \
		--signal 'tb_multicast_replay_buffer.p1_seq=Lagging port sequence' \
		--signal 'tb_multicast_replay_buffer.p1_resume=Lagging port resume' \
		--signal 'tb_multicast_replay_buffer.m_last=Last event mask'

clean:
	rm -rf build obj_dir

REPAIR_RTL := $(shell cat rtl_repair.f)
REPAIR_TB := tb_multicast_repair_journal
REPAIR_PROFILES := repair-main repair-solo repair-wide
.PHONY: test-repair lint-repair synth-repair formal-repair waveform-repair $(REPAIR_PROFILES)

test: test-repair
lint: lint-repair
synth: synth-repair
formal: formal-repair
waveform: waveform-repair

define repair_case
build/repair-$(1).vvp: $(REPAIR_RTL) $(REPAIR_TB).sv rtl_repair.f fanout_status.svh
	mkdir -p build
	$(IVERILOG) -g2012 -s $(REPAIR_TB) -P$(REPAIR_TB).PEERS=$(2) -P$(REPAIR_TB).ENTRIES=$(3) \
		-P$(REPAIR_TB).COALESCE_CYCLES=$(4) -P$(REPAIR_TB).LIVE_PORTS=$(5) -P$(REPAIR_TB).RETAIN=$(6) \
		-o $$@ -f rtl_repair.f $(REPAIR_TB).sv

repair-$(1): build/repair-$(1).vvp
	$(PYTHON) -B repair_vectors.py build/repair-$(1).txt --peers $(2) --entries $(3) \
		--wait $(4) --live $(5) --retain $(6) --seed $(7)
	$(VVP) $$< +vectors=build/repair-$(1).txt
endef

$(eval $(call repair_case,main,3,3,4,1,3,15041))
$(eval $(call repair_case,solo,1,1,0,1,1,11908))
$(eval $(call repair_case,wide,4,5,6,2,5,15132))

build/repair-faults.vvp: multicast_repair_coordinator.sv tb_repair_backend_faults.sv
	mkdir -p build
	$(IVERILOG) -g2012 -s tb_repair_backend_faults -o $@ $^

test-repair: $(REPAIR_PROFILES) build/repair-faults.vvp
	$(VVP) build/repair-faults.vvp

lint-repair:
	$(VERILATOR) --lint-only -Wall -Wno-PINCONNECTEMPTY --top-module multicast_repair_journal -f rtl_repair.f
	$(VERILATOR) --lint-only -Wall -Wno-PINCONNECTEMPTY --top-module multicast_repair_journal \
		-GPEERS=1 -GENTRIES=1 -GCOALESCE_CYCLES=0 -GLIVE_PORTS=1 -GRETAIN=1 -f rtl_repair.f

synth-repair:
	mkdir -p build
	$(YOSYS) -Q -q -m slang -l build/repair-synth.log -p 'read_slang --top multicast_repair_journal $(REPAIR_RTL); synth -top multicast_repair_journal -noabc; check -assert; stat'

formal-repair:
	mkdir -p build
	cd formal && $(SBY) -f --prefix ../build/repair-formal repair.sby

waveform-repair: build/repair-main.vvp
	$(PYTHON) -B repair_vectors.py build/repair-wave.txt --cycles 0
	$(VVP) $< +vectors=build/repair-wave.txt +wave=build/repair-wave.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/repair-wave.vcd docs/repair-waveform.svg \
		--start 26 --end 88 --title 'One journal seek serves the requested peers while the bystander sees no repair' \
		--signal '$(REPAIR_TB).n_valid=NACK offered' --signal '$(REPAIR_TB).n_peer=Requesting peer' \
		--signal '$(REPAIR_TB).nack_status=NACK verdict' --signal '$(REPAIR_TB).private_seek=Private seek' \
		--signal '$(REPAIR_TB).private_data=Journal packet' --signal '$(REPAIR_TB).m_valid=Repair offers' \
		--signal '$(REPAIR_TB).m_ready=Peer ready' --signal '$(REPAIR_TB).m_applicable=Current recipients' \
		--signal '$(REPAIR_TB).live_report_valid=Host report held' --signal '$(REPAIR_TB).peer_sessions=Peer sessions'
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/repair-wave.vcd docs/repair-miss-waveform.svg \
		--start 136 --end 184 --title 'An evicted repair returns a resume boundary only to its requester' \
		--signal '$(REPAIR_TB).live_valid=Live packet valid' --signal '$(REPAIR_TB).journal_earliest=Retained start' \
		--signal '$(REPAIR_TB).n_valid=NACK offered' --signal '$(REPAIR_TB).repair_sequence=Repair sequence' \
		--signal '$(REPAIR_TB).private_seek=Private seek' --signal '$(REPAIR_TB).private_gap=Journal gap' \
		--signal '$(REPAIR_TB).m_valid=Repair offers' --signal '$(REPAIR_TB).m_applicable=Current recipients' \
		--signal '$(REPAIR_TB).repair_code=Peer zero status' --signal '$(REPAIR_TB).repair_resume=Reported resume'

MEMBERSHIP_RTL := $(shell cat rtl_membership.f)
MEMBERSHIP_TB := tb_multicast_membership
MEMBERSHIP_MODELS := membership_vectors.py membership_model.py membership_checkpoint.py replay_checkpoint.py replay_model.py repair_model.py
MEMBERSHIP_PROFILES := membership-main membership-solo membership-wide
.PHONY: test-membership lint-membership synth-membership formal-membership waveform-membership $(MEMBERSHIP_PROFILES)

test: test-membership
lint: lint-membership
synth: synth-membership
formal: formal-membership
waveform: waveform-membership

define membership_case
build/membership-$(1).vvp: $(MEMBERSHIP_RTL) $(MEMBERSHIP_TB).sv rtl_membership.f fanout_status.svh
	mkdir -p build
	$(IVERILOG) -g2012 -s $(MEMBERSHIP_TB) -P$(MEMBERSHIP_TB).PORTS=$(2) \
		-P$(MEMBERSHIP_TB).RETAIN=$(3) -o $$@ -f rtl_membership.f $(MEMBERSHIP_TB).sv

build/membership-$(1).hex: $(MEMBERSHIP_MODELS)
	mkdir -p build
	$(PYTHON) -B membership_vectors.py $$@ --ports $(2) --retain $(3) --seed $(4)

membership-$(1): build/membership-$(1).vvp build/membership-$(1).hex
	$(VVP) $$< +tape=build/membership-$(1).hex
endef

$(eval $(call membership_case,main,3,4,15178))
$(eval $(call membership_case,solo,1,2,15181))
$(eval $(call membership_case,wide,5,5,15373))

build/membership-fault.vvp: multicast_membership_control.sv tb_membership_backend_fault.sv
	mkdir -p build
	$(IVERILOG) -g2012 -s tb_membership_backend_fault -o $@ $^

test-membership: $(MEMBERSHIP_PROFILES) build/membership-fault.vvp
	$(VVP) build/membership-fault.vvp
	$(PYTHON) -B -m unittest -v test_membership_checkpoint

lint-membership:
	$(VERILATOR) --lint-only -Wall -Wno-PINCONNECTEMPTY --top-module multicast_membership_journal -f rtl_membership.f
	$(VERILATOR) --lint-only -Wall -Wno-PINCONNECTEMPTY --top-module multicast_membership_journal \
		-GPORTS=1 -GRETAIN=1 -GMAX_BEATS=1 -GDATA_BYTES=1 -f rtl_membership.f

synth-membership:
	mkdir -p build
	$(YOSYS) -Q -q -T -m slang -l build/membership-synth.log -p 'read_slang --top multicast_membership_journal $(MEMBERSHIP_RTL); synth -top multicast_membership_journal -noabc; check -assert; stat'

formal-membership:
	mkdir -p build
	cd formal && $(SBY) -f --prefix ../build/membership-proof membership.sby

build/membership-wave.hex: $(MEMBERSHIP_MODELS)
	mkdir -p build
	$(PYTHON) -B membership_vectors.py $@ --cycles 0

waveform-membership: build/membership-main.vvp build/membership-wave.hex
	$(VVP) $< +tape=build/membership-wave.hex +wave=build/membership.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/membership.vcd docs/membership-waveform.svg \
		--start 50 --end 162 --title 'Membership change drains selected ports before publishing their new version' \
		--signal '$(MEMBERSHIP_TB).c_valid=Membership command' \
		--signal '$(MEMBERSHIP_TB).pause_ports=Fenced ports (mask)' \
		--signal '$(MEMBERSHIP_TB).m_valid=Available outputs (mask)' \
		--signal '$(MEMBERSHIP_TB).m_ready=Output ready (mask)' \
		--signal '$(MEMBERSHIP_TB).m_last=Output last (mask)' \
		--signal '$(MEMBERSHIP_TB).m_sequence=Output sequence (packed)' \
		--signal '$(MEMBERSHIP_TB).members=Committed members (mask)' \
		--signal '$(MEMBERSHIP_TB).port_versions=Port versions (packed)' \
		--signal '$(MEMBERSHIP_TB).result_cutover=New live start'
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/membership.vcd docs/membership-restore.svg \
		--start 320 --end 433 --title 'Retained journal and acknowledged cursors restore under a fresh epoch' \
		--signal '$(MEMBERSHIP_TB).snapshot_valid=Checkpoint valid' \
		--signal '$(MEMBERSHIP_TB).snapshot_ready=Checkpoint ready' \
		--signal '$(MEMBERSHIP_TB).snapshot_cursors=Saved cursors (packed)' \
		--signal '$(MEMBERSHIP_TB).journal_epoch=Journal epoch' \
		--signal '$(MEMBERSHIP_TB).journal_next=Journal next' \
		--signal '$(MEMBERSHIP_TB).members=Committed members (mask)' \
		--signal '$(MEMBERSHIP_TB).m_valid=Available outputs (mask)' \
		--signal '$(MEMBERSHIP_TB).m_sequence=Output sequence (packed)'

RECEIVER_RTL := multicast_repair_receiver.sv multicast_receive_assembler.sv
RECEIVER_TB := tb_multicast_repair_receiver
RECEIVER_NATIVE := tb_native_repair_receiver
RECEIVER_MODELS := receiver_vectors.py receiver_model.py repair_model.py replay_model.py
RECEIVER_PROFILES := receiver-main receiver-narrow receiver-wide
.PHONY: test-receiver lint-receiver synth-receiver formal-receiver waveform-receiver $(RECEIVER_PROFILES)

test: test-receiver
lint: lint-receiver
synth: synth-receiver
formal: formal-receiver
waveform: waveform-receiver

define receiver_case
build/receiver-$(1).vvp: $(RECEIVER_RTL) $(RECEIVER_TB).sv
	mkdir -p build
	$(IVERILOG) -g2012 -s $(RECEIVER_TB) -P$(RECEIVER_TB).WINDOW=$(2) \
		-P$(RECEIVER_TB).RETRY_CYCLES=$(3) -o $$@ $$^

build/receiver-$(1).hex: $(RECEIVER_MODELS)
	mkdir -p build
	$(PYTHON) -B receiver_vectors.py $$@ --window $(2) --retry $(3) --seed $(4)

receiver-$(1): build/receiver-$(1).vvp build/receiver-$(1).hex
	$(VVP) $$< +tape=build/receiver-$(1).hex
endef

$(eval $(call receiver_case,main,5,7,15171))
$(eval $(call receiver_case,narrow,2,2,15519))
$(eval $(call receiver_case,wide,7,11,15903))

build/receiver-native.vvp: $(RECEIVER_NATIVE).sv $(RECEIVER_RTL) $(REPAIR_RTL) rtl_repair.f fanout_status.svh
	mkdir -p build
	$(IVERILOG) -g2012 -s $(RECEIVER_NATIVE) -o $@ -f rtl_repair.f $(RECEIVER_RTL) $(RECEIVER_NATIVE).sv

test-receiver: $(RECEIVER_PROFILES) build/receiver-native.vvp
	$(VVP) build/receiver-native.vvp

lint-receiver:
	$(VERILATOR) --lint-only -Wall --top-module multicast_repair_receiver $(RECEIVER_RTL)
	$(VERILATOR) --lint-only -Wall --top-module multicast_repair_receiver -GWINDOW=1 -GRETRY_CYCLES=0 \
		-GMAX_BEATS=1 -GDATA_BYTES=1 $(RECEIVER_RTL)
	$(VERILATOR) --lint-only -Wall --top-module multicast_receive_assembler $(RECEIVER_RTL)

synth-receiver:
	mkdir -p build
	$(YOSYS) -Q -q -m slang -l build/receiver-synth.log -p 'read_slang --top multicast_repair_receiver $(RECEIVER_RTL); synth -top multicast_repair_receiver -noabc; check -assert; stat'
	$(YOSYS) -Q -q -m slang -l build/receiver-assembler-synth.log -p 'read_slang --top multicast_receive_assembler $(RECEIVER_RTL); synth -top multicast_receive_assembler -noabc; check -assert; stat'

formal-receiver:
	mkdir -p build
	cd formal && $(SBY) -f --prefix ../build/receiver-proof receiver.sby

waveform-receiver: build/receiver-native.vvp
	$(VVP) $< +wave=build/receiver-native.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/receiver-native.vcd docs/receiver-waveform.svg \
		--start 28 --end 230 --title 'Receiver closure · Native repair fills a hole before ordered delivery' \
		--signal '$(RECEIVER_NATIVE).l_valid=Live frame valid' \
		--signal '$(RECEIVER_NATIVE).l_sequence=Live sequence' \
		--signal '$(RECEIVER_NATIVE).gap_present=Gap exists' \
		--signal '$(RECEIVER_NATIVE).gap_first=First missing sequence' \
		--signal '$(RECEIVER_NATIVE).n_valid=Private NACK valid' \
		--signal '$(RECEIVER_NATIVE).n_sequence=Requested sequence' \
		--signal '$(RECEIVER_NATIVE).r_valid=Native repair valid' \
		--signal '$(RECEIVER_NATIVE).m_valid=Ordered output valid' \
		--signal '$(RECEIVER_NATIVE).m_ready=Ordered output ready' \
		--signal '$(RECEIVER_NATIVE).m_sequence=Ordered output sequence'
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/receiver-native.vcd docs/receiver-rebind.svg \
		--start 176 --end 474 --title 'Retention miss · Rebind supplies a new starting cursor explicitly' \
		--signal '$(RECEIVER_NATIVE).journal_earliest=Oldest journal sequence' \
		--signal '$(RECEIVER_NATIVE).n_valid=Private NACK valid' \
		--signal '$(RECEIVER_NATIVE).n_sequence=Requested sequence' \
		--signal '$(RECEIVER_NATIVE).report_valid=Receive verdict valid' \
		--signal '$(RECEIVER_NATIVE).report_status=Receive verdict' \
		--signal '$(RECEIVER_NATIVE).blocked_head=Head unavailable' \
		--signal '$(RECEIVER_NATIVE).active_session=Receiver session' \
		--signal '$(RECEIVER_NATIVE).expected_sequence=Next expected sequence' \
		--signal '$(RECEIVER_NATIVE).m_valid=Ordered output valid'

XOR_RECOVERY := multicast_xor_recovery
XOR_TB := tb_multicast_xor_recovery
XOR_CASES := xor-main xor-narrow xor-wide
XOR_SEED ?= 15339
XOR_GROUPS ?= 75

.PHONY: test-xor lint-xor synth-xor formal-xor xor-waveform $(XOR_CASES)
test: test-xor
lint: lint-xor
synth: synth-xor
formal: formal-xor
waveform: xor-waveform

test-xor: $(XOR_CASES) build/fec-native.vvp
	$(VVP) build/fec-native.vvp

define xor_case
build/fec-$(1).vvp: $(XOR_RECOVERY).sv $(XOR_TB).sv | build
	$(IVERILOG) -g2012 -s $(XOR_TB) -P$(XOR_TB).MEMBERS=$(2) -P$(XOR_TB).BUS_BYTES=$(3) \
		-P$(XOR_TB).MAX_BYTES=$(4) -o $$@ $$^

xor-$(1): build/fec-$(1).vvp
	$(PYTHON) -B multicast_xor_vectors.py build/fec-$(1).hex --members $(2) --width $(3) \
		--maximum $(4) --seed $(XOR_SEED) --groups $(XOR_GROUPS)
	$(VVP) $$< +vectors=build/fec-$(1).hex
endef

$(eval $(call xor_case,main,4,4,17))
$(eval $(call xor_case,narrow,2,1,7))
$(eval $(call xor_case,wide,5,8,31))

build/fec-native.vvp: $(XOR_RECOVERY).sv multicast_receive_assembler.sv multicast_repair_receiver.sv tb_native_multicast_xor.sv | build
	$(IVERILOG) -g2012 -s tb_native_multicast_xor -o $@ $^

lint-xor:
	$(VERILATOR) --lint-only -Wall --top-module $(XOR_RECOVERY) $(XOR_RECOVERY).sv
	$(VERILATOR) --lint-only -Wall --top-module $(XOR_RECOVERY) -GMEMBERS=2 -GBUS_BYTES=1 -GMAX_BYTES=1 $(XOR_RECOVERY).sv

synth-xor: | build
	$(YOSYS) -Q -q -T -m slang -l build/fec-synth.log -p 'read_slang --top $(XOR_RECOVERY) $(XOR_RECOVERY).sv; synth -top $(XOR_RECOVERY) -noabc; check -assert; stat'

formal-xor: | build
	cd formal && $(SBY) -f --prefix ../build/fec-formal xor_recovery.sby

xor-waveform: build/fec-native.vvp
	$(VVP) $< +wave=build/fec-native.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/fec-native.vcd docs/xor-repair.svg \
		--start 175 --end 367 --title 'Verified local parity fills a native multicast gap before the next frame' \
		--signal 'tb_native_multicast_xor.clk=Clock' \
		--signal 'tb_native_multicast_xor.gap_present=Native gap present' \
		--signal 'tb_native_multicast_xor.expected_sequence=Native expected sequence' \
		--signal 'tb_native_multicast_xor.recover_valid=Local parity request' \
		--signal 'tb_native_multicast_xor.fix_valid=Verified repaired beat' \
		--signal 'tb_native_multicast_xor.fix_last=Repair last beat' \
		--signal 'tb_native_multicast_xor.deliver=Native output valid' \
		--signal 'tb_native_multicast_xor.deliver_ready=Native sink ready' \
		--signal 'tb_native_multicast_xor.deliver_sequence=Native output sequence'
