PYTHON ?= python3
IVERILOG ?= iverilog
VVP ?= vvp
VERILATOR ?= verilator
YOSYS ?= yosys
NEXTPNR ?= nextpnr-ecp5
SEED ?= 0x0ac405
OPERATIONS ?= 900
REPLAY_OPERATIONS ?= 550
REPLAY_DEPTHS := 1 5 8
ROUTE_FREQ ?= 100
ROUTE_SEED ?= 1
TOP := ouch_order_session
RTL := $(shell cat rtl.f)
VFLAGS := -g2012 -Wall -Wno-sensitivity-entire-array

.PHONY: waveform wave-vcd replay-waveform all test test-host test-session test-replay test-framing test-decimal formal-replay lint synth timing clean
REPLAY_TARGETS := $(addprefix test-replay-,$(REPLAY_DEPTHS))
.PHONY: $(REPLAY_TARGETS)
all: test

test: test-host test-session test-replay test-framing test-decimal

test-host:
	$(PYTHON) -m unittest test_ouch_protocol test_ouch_audit test_ouch_replay

test-session: build/session.vvp build/session-four.vvp build/session-twelve.vvp
	$(PYTHON) gen_ouch_vectors.py --output build/session-eight --slots 8 --operations $(OPERATIONS) --seed $(SEED)
	$(VVP) build/session.vvp +vectors=build/session-eight
	$(PYTHON) ouch_audit.py check-tx build/session-eight/hardware_tx.hex build/session-eight/tx.txt
	$(PYTHON) gen_ouch_vectors.py --output build/session-four --slots 4 --operations $(OPERATIONS) --seed 0x19e503
	$(VVP) build/session-four.vvp +vectors=build/session-four +stall_seed=17951
	$(PYTHON) ouch_audit.py check-tx build/session-four/hardware_tx.hex build/session-four/tx.txt
	$(PYTHON) gen_ouch_vectors.py --output build/session-twelve --slots 12 --operations $(OPERATIONS) --seed 0x69e4af
	$(VVP) build/session-twelve.vvp +vectors=build/session-twelve +stall_seed=27391
	$(PYTHON) ouch_audit.py check-tx build/session-twelve/hardware_tx.hex build/session-twelve/tx.txt

test-replay: $(REPLAY_TARGETS)

$(REPLAY_TARGETS): test-replay-%: build/replay-%.vvp
	$(PYTHON) -B gen_replay_vectors.py --output build/replay-$* --depth $* --seed 0x9c004$* --operations $(REPLAY_OPERATIONS)
	$(VVP) $< +vectors=build/replay-$* +stall_seed=1723$*
	$(PYTHON) -B ouch_audit.py check-tx build/replay-$*/hardware_tx.hex build/replay-$*/tx.txt

test-framing: build/framing.vvp
	$(VVP) $<

test-decimal: build/decimal.vvp
	$(VVP) $<

build:
	mkdir -p $@

build/session.vvp: $(RTL) tb_ouch_order_session.sv rtl.f | build
	$(IVERILOG) $(VFLAGS) -s tb_ouch_order_session -o $@ -f rtl.f tb_ouch_order_session.sv

build/session-four.vvp: $(RTL) tb_ouch_order_session.sv rtl.f | build
	$(IVERILOG) $(VFLAGS) -s tb_ouch_order_session -Ptb_ouch_order_session.ORDER_SLOTS=4 -o $@ -f rtl.f tb_ouch_order_session.sv

build/session-twelve.vvp: $(RTL) tb_ouch_order_session.sv rtl.f | build
	$(IVERILOG) $(VFLAGS) -s tb_ouch_order_session -Ptb_ouch_order_session.ORDER_SLOTS=12 -o $@ -f rtl.f tb_ouch_order_session.sv

build/replay-%.vvp: $(RTL) tb_ouch_order_session.sv rtl.f | build
	$(IVERILOG) $(VFLAGS) -s tb_ouch_order_session -Ptb_ouch_order_session.REPLAY_HISTORY_DEPTH=$* -o $@ -f rtl.f tb_ouch_order_session.sv

build/framing.vvp: $(RTL) tb_ouch_framing.sv rtl.f | build
	$(IVERILOG) $(VFLAGS) -s tb_ouch_framing -o $@ -f rtl.f tb_ouch_framing.sv

build/decimal.vvp: $(RTL) tb_ouch_decimal64.sv rtl.f | build
	$(IVERILOG) $(VFLAGS) -s tb_ouch_decimal64 -o $@ -f rtl.f tb_ouch_decimal64.sv

lint:
	$(VERILATOR) --lint-only -Wall -Wno-UNUSEDSIGNAL --top-module $(TOP) -f rtl.f
	$(VERILATOR) --lint-only -Wall -Wno-UNUSEDSIGNAL --top-module $(TOP) -GREPLAY_HISTORY_DEPTH=5 -f rtl.f

synth: | build
	$(YOSYS) -Q -q -T -m slang -l build/synth.log -p 'read_slang --top $(TOP) $(RTL); synth -top $(TOP); check -assert; stat; write_json build/session-generic.json'
	$(YOSYS) -Q -q -T -m slang -l build/replay-synth.log -p 'read_slang --top $(TOP) -G REPLAY_HISTORY_DEPTH=5 $(RTL); synth -top $(TOP); check -assert; stat; write_json build/replay-generic.json'

.PHONY: formal-replay-1 formal-replay-3
formal-replay: formal-replay-1 formal-replay-3

formal-replay-1 formal-replay-3: formal-replay-%: | build
	$(YOSYS) -Q -q -T -m slang -l build/replay-formal-$*.log -p 'read_slang --formal -D FORMAL --top formal_ouch_replay -G DEPTH=$* ouch_wire_pkg.sv ouch_replay_window.sv formal_ouch_replay.sv; prep -top formal_ouch_replay; memory_map; flatten; async2sync; chformal -lower; opt; sat -seq 12 -set-assumes -prove-asserts -verify'

timing: | build
	$(YOSYS) -Q -q -T -m slang -l build/synth-ecp5.log -p 'read_slang --top $(TOP) $(RTL); synth_ecp5 -top $(TOP) -json build/session-ecp5.json; check -assert; stat'
	$(NEXTPNR) --85k --package CABGA381 --speed 8 --threads 1 --out-of-context \
		--freq $(ROUTE_FREQ) --seed $(ROUTE_SEED) --timing-allow-fail \
		--json build/session-ecp5.json --report build/session-route.json --log build/nextpnr.log --quiet

wave-vcd: build/session.vvp
	$(PYTHON) -B gen_ouch_vectors.py --output build/wave --slots 8 --operations $(OPERATIONS) --seed $(SEED)
	$(VVP) $< +vectors=build/wave +waves=build/wave/session.vcd
	$(PYTHON) -B ouch_audit.py check-tx build/wave/hardware_tx.hex build/wave/tx.txt

waveform: wave-vcd replay-waveform
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/wave/session.vcd waveform.svg \
		--start 13280 --end 15000 --title 'OUCH replay catches up before the live cursor advances' \
		--signal 'tb_ouch_order_session.replaying=Replay Active' \
		--signal 'tb_ouch_order_session.next_sequence=Next Live Sequence' \
		--signal 'tb_ouch_order_session.m_notice_valid=Notice Valid' \
		--signal 'tb_ouch_order_session.m_tx_valid=Client TX Valid' \
		--signal 'tb_ouch_order_session.m_tx_last=Client TX Last' \
		--signal 'tb_ouch_order_session.s_rx_valid=Server RX Valid'

replay-waveform: build/replay-5.vvp
	$(PYTHON) -B gen_replay_vectors.py --output build/replay-wave --depth 5 --seed 0x9c0045 --operations 1
	$(VVP) $< +vectors=build/replay-wave +stall_seed=17235 +waves=build/replay-wave/session.vcd
	$(PYTHON) -B ouch_audit.py check-tx build/replay-wave/hardware_tx.hex build/replay-wave/tx.txt
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/replay-wave/session.vcd replay-integrity-waveform.svg \
		--start 8200 --end 16050 --title 'OUCH replay divergence retains the committed cursor and verification fence' \
		--signal 'tb_ouch_order_session.transport_up=TCP Link Up' \
		--signal 'tb_ouch_order_session.replaying=Replaying' \
		--signal 'tb_ouch_order_session.replay_fence_probe=Verification Required' \
		--signal 'tb_ouch_order_session.socket_cursor_probe=Socket Sequence' \
		--signal 'tb_ouch_order_session.next_sequence=Committed Next' \
		--signal 'tb_ouch_order_session.last_fault=Fault Code' \
		--signal 'tb_ouch_order_session.close_transport=Close TCP Link'

clean:
	rm -rf build

MANIFEST_SLOTS := 2 5 8
MANIFEST_TESTS := $(addprefix test-manifest-,$(MANIFEST_SLOTS))
MANIFEST_SIM := $(addprefix build/manifest-,$(addsuffix .vvp,$(MANIFEST_SLOTS)))
.PHONY: test-manifest $(MANIFEST_TESTS) lint-manifest synth-manifest formal-manifest waveform-manifest
test: test-manifest
lint: lint-manifest
synth: synth-manifest
waveform: waveform-manifest

test-manifest: $(MANIFEST_TESTS)
	$(PYTHON) -B -m unittest test_ouch_recovery_manifest

$(MANIFEST_TESTS): test-manifest-%: build/manifest-%.vvp
	$(PYTHON) -B gen_manifest_vectors.py build/manifest-$* --slots $*
	$(VVP) $< +vectors=build/manifest-$* +stall_seed=7788$*
	$(PYTHON) -B ouch_audit.py check-tx build/manifest-$*/hardware_tx.hex build/manifest-$*/tx.txt

$(MANIFEST_SIM): build/manifest-%.vvp: $(RTL) tb_ouch_order_session.sv rtl.f | build
	$(IVERILOG) $(VFLAGS) -s tb_ouch_order_session -Ptb_ouch_order_session.ORDER_SLOTS=$* \
		-Ptb_ouch_order_session.CERTIFIED=1 -Ptb_ouch_order_session.REPLAY_HISTORY_DEPTH=5 \
		-o $@ -f rtl.f tb_ouch_order_session.sv

lint-manifest:
	$(VERILATOR) --lint-only -Wall -Wno-UNUSEDSIGNAL --top-module ouch_certified_session -f rtl.f
	$(VERILATOR) --lint-only -Wall -Wno-UNUSEDSIGNAL --top-module ouch_certified_session -GORDER_SLOTS=1 -GSOCKET_EPOCH_BITS=2 -f rtl.f

synth-manifest: | build
	$(YOSYS) -Q -q -T -m slang -l build/manifest-synth.log -p 'read_slang --top ouch_certified_session $(RTL); synth -top ouch_certified_session -noabc; check -assert; stat'

formal-manifest: | build
	$(YOSYS) -Q -q -T -m slang -l build/manifest-formal.log -p 'read_slang --formal -D FORMAL_RETRY_MANIFEST --top ouch_retry_manifest -G ORDER_SLOTS=2 -G SOCKET_EPOCH_BITS=2 ouch_wire_pkg.sv ouch_retry_manifest.sv; prep; memory_map; flatten; async2sync; chformal -lower; opt; sat -seq 14 -set-assumes -prove-asserts -verify'

waveform-manifest: build/manifest-8.vvp ../scripts/render_vcd_waveform.py
	$(PYTHON) -B gen_manifest_vectors.py build/manifest-wave --slots 8
	$(VVP) $< +vectors=build/manifest-wave +stall_seed=77885 +waves=build/manifest-wave/session.vcd
	$(PYTHON) -B ouch_audit.py check-tx build/manifest-wave/hardware_tx.hex build/manifest-wave/tx.txt
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/manifest-wave/session.vcd retry-manifest-waveform.svg \
		--start 6080 --end 7350 --title 'Day 07 · A sequenced peer event invalidates a held retry' \
		--signal 'tb_ouch_order_session.manifest_live=Current manifest' \
		--signal 'tb_ouch_order_session.next_sequence=Committed next sequence' \
		--signal 'tb_ouch_order_session.s_cmd_valid=Local command valid' \
		--signal 'tb_ouch_order_session.s_cmd_ready=Local command ready' \
		--signal 'tb_ouch_order_session.retry_enqueued=Native retry enqueue' \
		--signal 'tb_ouch_order_session.spent_mask=Spent slot mask' \
		--signal 'tb_ouch_order_session.m_tx_ready=TCP sink ready' \
		--signal 'tb_ouch_order_session.manifest_notice_status=Native notice status'

CHECKPOINT_SLOTS := 1 4 8 12
CHECKPOINT_TESTS := $(addprefix test-checkpoint-,$(CHECKPOINT_SLOTS))
CHECKPOINT_IMAGES := $(addprefix build/checkpoint-,$(addsuffix .vvp,$(CHECKPOINT_SLOTS)))

.PHONY: test-checkpoint lint-checkpoint synth-checkpoint formal-checkpoint checkpoint-waveform
.PHONY: $(CHECKPOINT_TESTS)

test: test-checkpoint
lint: lint-checkpoint
synth: synth-checkpoint
waveform: checkpoint-waveform

test-checkpoint: $(CHECKPOINT_TESTS)
	$(PYTHON) -B -m unittest test_ouch_checkpoint

$(CHECKPOINT_TESTS): test-checkpoint-%: build/checkpoint-%.vvp
	$(PYTHON) -B gen_checkpoint_vectors.py generate build/checkpoint-$* --slots $*
	$(VVP) $< +vectors=build/checkpoint-$* +stall_seed=30721
	$(PYTHON) -B gen_checkpoint_vectors.py check build/checkpoint-$* --save build/checkpoint-$*/hardware_archive.ocp
	$(PYTHON) -B ouch_audit.py check-tx build/checkpoint-$*/hardware_tx.hex build/checkpoint-$*/tx.txt

$(CHECKPOINT_IMAGES): build/checkpoint-%.vvp: $(RTL) tb_ouch_order_session.sv rtl.f | build
	$(IVERILOG) $(VFLAGS) -s tb_ouch_order_session -Ptb_ouch_order_session.ORDER_SLOTS=$* \
		-Ptb_ouch_order_session.RECOVERABLE=1 -Ptb_ouch_order_session.REPLAY_HISTORY_DEPTH=5 \
		-o $@ -f rtl.f tb_ouch_order_session.sv

lint-checkpoint:
	$(VERILATOR) --lint-only -Wall -Wno-UNUSEDSIGNAL --top-module ouch_recoverable_session -f rtl.f
	$(VERILATOR) --lint-only -Wall -Wno-UNUSEDSIGNAL --top-module ouch_recoverable_session -GORDER_SLOTS=1 -GREPLAY_HISTORY_DEPTH=1 -f rtl.f

synth-checkpoint: | build
	$(YOSYS) -Q -q -T -m slang -l build/checkpoint-synth.log -p 'read_slang --top ouch_recoverable_session $(RTL); synth -top ouch_recoverable_session -noabc; check -assert; stat'

formal-checkpoint: | build
	$(YOSYS) -Q -q -T -m slang -l build/checkpoint-formal.log -p 'read_slang --formal -D FORMAL --top ouch_checkpoint_stream -G ORDER_SLOTS=1 ouch_wire_pkg.sv ouch_checkpoint_validate.sv ouch_checkpoint_stream.sv; prep; memory_map; flatten; async2sync; chformal -lower; opt; sat -seq 15 -set-at 1 rst 1 -set-assumes -prove-asserts -verify'

checkpoint-waveform: build/checkpoint-8.vvp
	$(PYTHON) -B gen_checkpoint_vectors.py generate build/checkpoint-wave
	$(VVP) $< +vectors=build/checkpoint-wave +stall_seed=30721 +waves=build/checkpoint-wave/session.vcd
	$(PYTHON) -B gen_checkpoint_vectors.py check build/checkpoint-wave
	$(PYTHON) -B ouch_audit.py check-tx build/checkpoint-wave/hardware_tx.hex build/checkpoint-wave/tx.txt
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/checkpoint-wave/session.vcd checkpoint-waveform.svg \
		--start 31500 --end 38300 --title 'A verified checkpoint publishes all restored state before retry traffic' \
		--signal 'tb_ouch_order_session.cp_in_last=Import footer offered' \
		--signal 'tb_ouch_order_session.checkpoint_busy=Checkpoint busy' \
		--signal 'tb_ouch_order_session.cp_result_valid=Checkpoint result' \
		--signal 'tb_ouch_order_session.cp_result_status=Result code' \
		--signal 'tb_ouch_order_session.boot_open=Boot permit' \
		--signal 'tb_ouch_order_session.next_sequence=Committed next' \
		--signal 'tb_ouch_order_session.pending_count=Pending commands' \
		--signal 'tb_ouch_order_session.m_tx_valid=Network TX'

DRAIN_SLOTS := 2 5 8
DRAIN_TESTS := $(addprefix test-drain-,$(DRAIN_SLOTS))
.PHONY: test-drain $(DRAIN_TESTS) lint-drain synth-drain formal-drain waveform-drain
test: test-drain
lint: lint-drain
synth: synth-drain
waveform: waveform-drain

test-drain: $(DRAIN_TESTS)

$(DRAIN_TESTS): test-drain-%: build/drain-%.vvp
	$(PYTHON) -B gen_drain_vectors.py build/drain-$* --slots $*
	$(VVP) $< +vectors=build/drain-$* +stall_seed=28224$*
	$(PYTHON) -B ouch_audit.py check-tx build/drain-$*/hardware_tx.hex build/drain-$*/tx.txt

build/drain-%.vvp: $(RTL) tb_ouch_order_session.sv rtl.f | build
	$(IVERILOG) $(VFLAGS) -s tb_ouch_order_session -Ptb_ouch_order_session.ORDER_SLOTS=$* \
		-Ptb_ouch_order_session.DRAIN=1 -Ptb_ouch_order_session.REPLAY_HISTORY_DEPTH=5 \
		-o $@ -f rtl.f tb_ouch_order_session.sv

lint-drain:
	$(VERILATOR) --lint-only -Wall -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM --top-module ouch_session_drain -f rtl.f
	$(VERILATOR) --lint-only -Wall -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM --top-module ouch_session_drain -GORDER_SLOTS=1 -f rtl.f

synth-drain: | build
	$(YOSYS) -Q -q -T -m slang -l build/drain-synth.log -p 'read_slang --top ouch_session_drain $(RTL); synth -top ouch_session_drain -noabc; check -assert; stat'

formal-drain: | build
	$(YOSYS) -Q -q -T -m slang -l build/drain-formal.log -p 'read_slang --formal -D FORMAL_DRAIN --top ouch_session_drain -G ORDER_SLOTS=3 ouch_wire_pkg.sv ouch_session_drain.sv; prep; memory_map; flatten; async2sync; chformal -lower; opt; sat -seq 20 -set-assumes -prove-asserts -verify'

waveform-drain: build/drain-8.vvp ../scripts/render_vcd_waveform.py
	$(PYTHON) -B gen_drain_vectors.py build/drain-wave --worked-only
	$(VVP) $< +vectors=build/drain-wave +stall_seed=282249 +waves=build/drain-wave/session.vcd
	$(PYTHON) -B ouch_audit.py check-tx build/drain-wave/hardware_tx.hex build/drain-wave/tx.txt
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/drain-wave/session.vcd drain-waveform.svg \
		--start 2780 --end 4290 --title 'Day 07 · Graceful drain waits for venue clearance and the final native O' \
		--signal 'tb_ouch_order_session.drain_busy=Drain owns host controls' \
		--signal 'tb_ouch_order_session.live_count=Live orders' \
		--signal 'tb_ouch_order_session.pending_count=Pending requests' \
		--signal 'tb_ouch_order_session.drain_cancel=Automatic cancel offer' \
		--signal 'tb_ouch_order_session.drain_logout=Native logout offer' \
		--signal 'tb_ouch_order_session.m_tx_valid=TCP TX valid' \
		--signal 'tb_ouch_order_session.m_tx_ready=TCP TX ready' \
		--signal 'tb_ouch_order_session.close_transport=Close TCP socket' \
		--signal 'tb_ouch_order_session.drain_result_valid=Held drain report'

.PHONY: test-drain-close
test-drain: test-drain-close
test-drain-close: build/drain-close.vvp
	$(VVP) $<
	$(VVP) $< +fault
	$(VVP) $< +drop
	$(VVP) $< +fault +drop

build/drain-close.vvp: ouch_wire_pkg.sv ouch_session_drain.sv tb_ouch_drain_close.sv | build
	$(IVERILOG) $(VFLAGS) -s tb_ouch_drain_close -o $@ $^

SBY ?= sby
FENCE_RTL := ouch_transport_fence.sv
FENCE_TB := tb_ouch_transport_fence
FENCE_LINK_TB := tb_ouch_transport_link
FENCE_MODELS := gen_transport_vectors.py ouch_transport_model.py gen_ouch_vectors.py ouch_model.py ouch_protocol.py
FENCE_PROFILES := transport-main transport-small transport-wide
.PHONY: test-transport lint-transport synth-transport formal-transport waveform-transport $(FENCE_PROFILES)

test: test-transport
lint: lint-transport
synth: synth-transport
waveform: waveform-transport

define fence_case
build/transport-$(1).vvp: $(FENCE_RTL) $(FENCE_TB).sv | build
	$(IVERILOG) $(VFLAGS) -s $(FENCE_TB) -P$(FENCE_TB).GENERATION_W=$(2) -P$(FENCE_TB).OFFSET_W=$(3) -o $$@ $$^

build/transport-$(1).hex: $(FENCE_MODELS) | build
	$(PYTHON) -B gen_transport_vectors.py $$@ --generation-width $(2) --offset-width $(3) --seed $(4)

transport-$(1): build/transport-$(1).vvp build/transport-$(1).hex
	$(VVP) $$< +tape=build/transport-$(1).hex
endef

$(eval $(call fence_case,main,3,8,703119))
$(eval $(call fence_case,small,2,4,72971))
$(eval $(call fence_case,wide,4,16,79537))

build/transport-link.vvp: $(RTL) $(FENCE_LINK_TB).sv rtl.f | build
	$(IVERILOG) $(VFLAGS) -s $(FENCE_LINK_TB) -o $@ -f rtl.f $(FENCE_LINK_TB).sv

build/transport-native/native.hex: $(FENCE_MODELS) | build
	$(PYTHON) -B gen_transport_vectors.py build/transport-native --native

test-transport: $(FENCE_PROFILES) build/transport-link.vvp build/transport-native/native.hex
	$(VVP) build/transport-link.vvp +inputs=build/transport-native

lint-transport:
	$(VERILATOR) --lint-only -Wall --top-module ouch_transport_fence $(FENCE_RTL)
	$(VERILATOR) --lint-only -Wall --top-module ouch_transport_fence -GGENERATION_W=1 -GOFFSET_W=2 $(FENCE_RTL)

synth-transport: | build
	$(YOSYS) -Q -q -T -m slang -l build/transport-synth.log -p 'read_slang --top ouch_transport_fence $(FENCE_RTL); synth -top ouch_transport_fence -noabc; check -assert; stat'

formal-transport: | build
	$(SBY) -f --prefix build/transport-proof transport_fence.sby

waveform-transport: build/transport-link.vvp build/transport-native/native.hex
	$(VVP) $< +inputs=build/transport-native +wave=build/transport-link.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/transport-link.vcd transport-waveform.svg \
		--start 1110 --end 2660 --title 'Generation fence · An old socket tail cannot enter the replacement Soup stream' \
		--signal '$(FENCE_LINK_TB).generation=Current generation' \
		--signal '$(FENCE_LINK_TB).transport_state=Transport state' \
		--signal '$(FENCE_LINK_TB).link_tx_valid=Adapter TX valid' \
		--signal '$(FENCE_LINK_TB).link_tx_ready=Adapter TX ready' \
		--signal '$(FENCE_LINK_TB).link_rx_valid=Adapter RX valid' \
		--signal '$(FENCE_LINK_TB).link_rx_generation=Offered RX generation' \
		--signal '$(FENCE_LINK_TB).report_valid=RX verdict valid' \
		--signal '$(FENCE_LINK_TB).report_status=RX verdict status' \
		--signal '$(FENCE_LINK_TB).rx_next=Accepted RX byte offset' \
		--signal '$(FENCE_LINK_TB).replaying=Native replay' \
		--signal '$(FENCE_LINK_TB).next_sequence=Committed Soup next' \
		--signal '$(FENCE_LINK_TB).pending_count=Unresolved native commands'
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/transport-link.vcd transport-logout-waveform.svg \
		--start 3740 --end 3840 --title 'Native logout waits for adapter handoff before socket close' \
		--signal '$(FENCE_LINK_TB).core_close=Native close intent' \
		--signal '$(FENCE_LINK_TB).core_up=Native transport up' \
		--signal '$(FENCE_LINK_TB).link_tx_valid=Adapter TX valid' \
		--signal '$(FENCE_LINK_TB).link_tx_ready=Adapter TX ready' \
		--signal '$(FENCE_LINK_TB).link_tx_last=Adapter TX last' \
		--signal '$(FENCE_LINK_TB).close_valid=Adapter close request' \
		--signal '$(FENCE_LINK_TB).close_reason=Close reason' \
		--signal '$(FENCE_LINK_TB).transport_state=Transport state'

MAILBOX_RTL := ouch_wire_pkg.sv ouch_command_mailbox.sv
MAILBOX_TB := tb_ouch_command_mailbox
MAILBOX_NATIVE_TB := tb_native_ouch_mailbox
MAILBOX_MODELS := command_mailbox_model.py command_mailbox_vectors.py ouch_model.py
MAILBOX_NATIVE_MODELS := gen_native_mailbox.py gen_ouch_vectors.py ouch_model.py ouch_protocol.py
MAILBOX_PROFILES := mailbox-main mailbox-narrow mailbox-wide
.PHONY: test-command-mailbox lint-command-mailbox synth-command-mailbox formal-command-mailbox mailbox-waveform $(MAILBOX_PROFILES)

test: test-command-mailbox
lint: lint-command-mailbox
synth: synth-command-mailbox
waveform: mailbox-waveform

define mailbox_case
build/mailbox-$(1).vvp: $(MAILBOX_RTL) $(MAILBOX_TB).sv | build
	$(IVERILOG) $(VFLAGS) -s $(MAILBOX_TB) -P$(MAILBOX_TB).PRODUCERS=$(2) -P$(MAILBOX_TB).DEPTH=$(3) \
		-P$(MAILBOX_TB).ORDER_SLOTS=$(4) -o $$@ $$^

build/mailbox-$(1).hex: $(MAILBOX_MODELS) | build
	$(PYTHON) -B command_mailbox_vectors.py $$@ --producers $(2) --depth $(3) --slots $(4) --seed $(5)

mailbox-$(1): build/mailbox-$(1).vvp build/mailbox-$(1).hex
	$(VVP) $$< +tape=build/mailbox-$(1).hex
endef

$(eval $(call mailbox_case,main,3,3,4,70343))
$(eval $(call mailbox_case,narrow,2,1,2,142789))
$(eval $(call mailbox_case,wide,5,4,6,67321))

build/mailbox-native.vvp: $(RTL) $(MAILBOX_NATIVE_TB).sv rtl.f | build
	$(IVERILOG) $(VFLAGS) -s $(MAILBOX_NATIVE_TB) -o $@ -f rtl.f $(MAILBOX_NATIVE_TB).sv

build/mailbox-native/mailbox.hex: $(MAILBOX_NATIVE_MODELS) | build
	$(PYTHON) -B gen_native_mailbox.py build/mailbox-native

test-command-mailbox: $(MAILBOX_PROFILES) build/mailbox-native.vvp build/mailbox-native/mailbox.hex
	$(VVP) build/mailbox-native.vvp +inputs=build/mailbox-native

lint-command-mailbox:
	$(VERILATOR) --lint-only -Wall -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM --top-module ouch_command_mailbox $(MAILBOX_RTL)
	$(VERILATOR) --lint-only -Wall -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM --top-module ouch_command_mailbox \
		-GPRODUCERS=1 -GDEPTH=1 -GORDER_SLOTS=1 -GGENERATION_W=1 $(MAILBOX_RTL)

synth-command-mailbox: | build
	$(YOSYS) -Q -q -T -m slang -l build/mailbox-synth.log -p 'read_slang --top ouch_command_mailbox $(MAILBOX_RTL); synth -top ouch_command_mailbox -noabc; check -assert; stat'

formal-command-mailbox: | build
	$(SBY) -f --prefix build/mailbox-proof command_mailbox.sby

mailbox-waveform: build/mailbox-native.vvp build/mailbox-native/mailbox.hex ../scripts/render_vcd_waveform.py
	$(VVP) $< +inputs=build/mailbox-native +wave=build/mailbox-native.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/mailbox-native.vcd command-mailbox-waveform.svg \
		--start 1160 --end 1405 --title 'OUCH mailbox · Independent receipts under native serializer backpressure' \
		--signal '$(MAILBOX_NATIVE_TB).s_valid=Producer offers' \
		--signal '$(MAILBOX_NATIVE_TB).queue_depths=Per-producer queue depths' \
		--signal '$(MAILBOX_NATIVE_TB).native_cmd_valid=Native offer' \
		--signal '$(MAILBOX_NATIVE_TB).native_cmd_ready=Native ready' \
		--signal '$(MAILBOX_NATIVE_TB).native_ref=Offered order reference' \
		--signal '$(MAILBOX_NATIVE_TB).highest_order_ref=Committed reference high-water' \
		--signal '$(MAILBOX_NATIVE_TB).m_tx_ready=TCP sink ready' \
		--signal '$(MAILBOX_NATIVE_TB).result_valid=Producer receipts valid' \
		--signal '$(MAILBOX_NATIVE_TB).result_ready=Producer receipts ready'
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/mailbox-native.vcd command-mailbox-lease-waveform.svg \
		--start 2370 --end 2730 --title 'OUCH mailbox · A completed fill releases the slot for a new owner generation' \
		--signal '$(MAILBOX_NATIVE_TB).next_sequence=Native committed next sequence' \
		--signal '$(MAILBOX_NATIVE_TB).live_count=Native live orders' \
		--signal '$(MAILBOX_NATIVE_TB).c_valid=Ownership change offered' \
		--signal '$(MAILBOX_NATIVE_TB).ctl_valid=Ownership receipt valid' \
		--signal '$(MAILBOX_NATIVE_TB).ctl_status=Ownership receipt status' \
		--signal '$(MAILBOX_NATIVE_TB).slot_generations=Packed slot generations' \
		--signal '$(MAILBOX_NATIVE_TB).s_valid=Producer offers' \
		--signal '$(MAILBOX_NATIVE_TB).result_valid=Producer receipts valid' \
		--signal '$(MAILBOX_NATIVE_TB).native_cmd_valid=Native offer' \
		--signal '$(MAILBOX_NATIVE_TB).native_ref=Offered order reference'
