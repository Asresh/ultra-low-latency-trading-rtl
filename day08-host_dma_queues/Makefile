PYTHON ?= python3
IVERILOG ?= iverilog
VVP ?= vvp
VERILATOR ?= verilator
YOSYS ?= yosys
BUILD := build
TOP := host_dma_queues
RTL := $(shell cat rtl.f)
HEADERS := dma_protocol.svh
MEMORY_MODEL := tb_dma_memory.sv
INTEGRATION_HEADERS := tb_dma_readback.svh tb_dma_scatter.svh tb_dma_checkpoint.svh

.PHONY: waveform wave-vcd waveform-readback waveform-scatter all test regress icarus test-host test-components test-integration test-readback test-isolation test-scatter lint synth clean
.PHONY: test-checkpoint checkpoint-capture waveform-checkpoint
all: test
regress icarus: test
test: test-host test-components test-integration test-readback test-isolation test-scatter test-checkpoint

test-host: | $(BUILD)
	$(PYTHON) -B -m unittest discover -v
	$(PYTHON) -B dma_workload.py --seed 8088 --requests 96 --depth 8 --output $(BUILD)/ledger.json

test-components: $(BUILD)/tb_dma_axi64.vvp $(BUILD)/tb_dma_axi64_max.vvp $(BUILD)/tb_dma_queue_table.vvp $(BUILD)/tb_dma_crc_irq.vvp
	@set -e; for bench in $^; do $(VVP) "$$bench"; done

test-integration: $(BUILD)/tb_host_dma_queues.vvp $(BUILD)/tb_dma_contention.vvp
	$(VVP) $(BUILD)/tb_host_dma_queues.vvp +capture=$(BUILD)
	$(PYTHON) -B audit_directed_capture.py $(BUILD)
	$(VVP) $(BUILD)/tb_dma_contention.vvp

test-readback: $(BUILD)/tb_host_dma_queues.vvp
	mkdir -p $(BUILD)/readback
	$(VVP) $< +readback +capture=$(BUILD)/readback
	$(PYTHON) -B audit_dma_readback.py $(BUILD)/readback

test-isolation: $(BUILD)/tb_dma_queue_isolation.vvp $(BUILD)/tb_host_dma_isolation.vvp
	$(VVP) $(BUILD)/tb_dma_queue_isolation.vvp
	$(VVP) $(BUILD)/tb_host_dma_isolation.vvp +isolation-access
	mkdir -p $(BUILD)/isolation
	$(VVP) $(BUILD)/tb_host_dma_isolation.vvp +readback +capture=$(BUILD)/isolation
	$(PYTHON) -B audit_dma_readback.py $(BUILD)/isolation

test-scatter: $(BUILD)/tb_host_dma_queues.vvp $(BUILD)/tb_host_dma_seg1.vvp $(BUILD)/tb_host_dma_seg3.vvp
	mkdir -p $(BUILD)/scatter
	$(VVP) $< +scatter +capture=$(BUILD)/scatter
	$(PYTHON) -B audit_dma_scatter.py $(BUILD)/scatter
	@set -e; for bench in $^; do $(VVP) "$$bench" +segment-capacity; done

test-checkpoint: checkpoint-capture
	$(PYTHON) -B audit_dma_checkpoint.py $(BUILD)/checkpoint

checkpoint-capture: $(BUILD)/tb_host_dma_queues.vvp
	mkdir -p $(BUILD)/checkpoint
	$(VVP) $< +checkpoint +checkpoint-dir=$(BUILD)/checkpoint +waves=$(BUILD)/checkpoint/checkpoint.vcd

waveform-checkpoint: test-checkpoint ../scripts/render_vcd_waveform.py
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/checkpoint/checkpoint.vcd checkpoint_waveform.svg \
		--start 115 --end 1080 --title 'Day 08 · Crash recovery follows committed ring cursors' \
		--signal 'tb_host_dma_queues.checkpoint_phase=Snapshot count' \
		--signal 'tb_host_dma_queues.block_write_response=Memory holds B' \
		--signal 'tb_host_dma_queues.wlast=Last CQ write beat' \
		--signal 'tb_host_dma_queues.bvalid=AXI B valid' \
		--signal 'tb_host_dma_queues.host_valid=Host doorbell valid' \
		--signal 'tb_host_dma_queues.inspect_sq_tail=Published SQ tail' \
		--signal 'tb_host_dma_queues.inspect_cq_tail=Committed CQ tail' \
		--signal 'tb_host_dma_queues.inspect_cq_head=Released CQ head'

waveform-readback: $(BUILD)/tb_host_dma_queues.vvp ../scripts/render_vcd_waveform.py
	mkdir -p $(BUILD)/readback-wave
	$(VVP) $< +readback +capture=$(BUILD)/readback-wave +waves=$(BUILD)/readback-wave/readback.vcd
	$(PYTHON) -B audit_dma_readback.py $(BUILD)/readback-wave
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/readback-wave/readback.vcd readback_waveform.svg \
		--start 1090 --end 1855 --title 'Verified PUSH waits for payload B, readback, and CQ B' \
		--signal 'tb_host_dma_queues.dut.state=DMA worker state' \
		--signal 'tb_host_dma_queues.block_write_response=Memory holds B' \
		--signal 'tb_host_dma_queues.bvalid=AXI B valid' \
		--signal 'tb_host_dma_queues.bready=AXI B ready' \
		--signal 'tb_host_dma_queues.arvalid=AXI AR valid' \
		--signal 'tb_host_dma_queues.rvalid=AXI R valid' \
		--signal 'tb_host_dma_queues.rlast=AXI R last' \
		--signal 'tb_host_dma_queues.awvalid=AXI AW valid' \
		--signal 'tb_host_dma_queues.inspect_cq_tail=Queue 0 CQ tail' \
		--signal 'tb_host_dma_queues.irq=IRQ'

waveform-scatter: $(BUILD)/tb_host_dma_queues.vvp ../scripts/render_vcd_waveform.py
	mkdir -p $(BUILD)/scatter-wave
	$(VVP) $< +scatter +capture=$(BUILD)/scatter-wave +waves=$(BUILD)/scatter-wave/scatter.vcd
	$(PYTHON) -B audit_dma_scatter.py $(BUILD)/scatter-wave
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/scatter-wave/scatter.vcd scatter_waveform.svg \
		--start 2490 --end 3710 --title 'Verified scatter waits for every payload response before readback' \
		--signal 'tb_host_dma_queues.dut.state=DMA worker state' \
		--signal 'tb_host_dma_queues.dut.segment=Segment index' \
		--signal 'tb_host_dma_queues.block_write_response=Memory holds B' \
		--signal 'tb_host_dma_queues.awvalid=AXI AW valid' \
		--signal 'tb_host_dma_queues.bvalid=AXI B valid' \
		--signal 'tb_host_dma_queues.arvalid=AXI AR valid' \
		--signal 'tb_host_dma_queues.inspect_cq_tail=Queue 1 CQ tail' \
		--signal 'tb_host_dma_queues.irq=Interrupt levels'

$(BUILD):
	mkdir -p $@

$(BUILD)/tb_dma_axi64_max.vvp: tb_dma_axi64.sv $(RTL) $(HEADERS) rtl.f | $(BUILD)
	$(IVERILOG) -g2012 -I . -s tb_dma_axi64 -Ptb_dma_axi64.MAX_BURST=16 -o $@ -f rtl.f $<

$(BUILD)/tb_dma_queue_isolation.vvp: tb_dma_queue_table.sv $(RTL) $(HEADERS) rtl.f | $(BUILD)
	$(IVERILOG) -g2012 -I . -s tb_dma_queue_table -Ptb_dma_queue_table.ENFORCE_QUEUE_ISOLATION=1 -o $@ -f rtl.f $<

$(BUILD)/tb_host_dma_isolation.vvp: tb_host_dma_queues.sv $(INTEGRATION_HEADERS) $(MEMORY_MODEL) $(RTL) $(HEADERS) rtl.f | $(BUILD)
	$(IVERILOG) -g2012 -I . -s tb_host_dma_queues -Ptb_host_dma_queues.ENFORCE_QUEUE_ISOLATION=1 -o $@ -f rtl.f $< $(MEMORY_MODEL)

$(BUILD)/tb_host_dma_seg%.vvp: tb_host_dma_queues.sv $(INTEGRATION_HEADERS) $(MEMORY_MODEL) $(RTL) $(HEADERS) rtl.f | $(BUILD)
	$(IVERILOG) -g2012 -I . -s tb_host_dma_queues -Ptb_host_dma_queues.TEST_SEGMENTS=$* -o $@ -f rtl.f $< $(MEMORY_MODEL)

$(BUILD)/tb_host_dma_queues.vvp $(BUILD)/tb_dma_contention.vvp: $(BUILD)/tb_%.vvp: tb_%.sv $(MEMORY_MODEL) $(RTL) $(HEADERS) rtl.f | $(BUILD)
	$(IVERILOG) -g2012 -I . -s tb_$* -o $@ -f rtl.f $< $(MEMORY_MODEL)

$(BUILD)/tb_host_dma_queues.vvp: $(INTEGRATION_HEADERS)

$(BUILD)/tb_%.vvp: tb_%.sv $(RTL) $(HEADERS) rtl.f | $(BUILD)
	$(IVERILOG) -g2012 -I . -s tb_$* -o $@ -f rtl.f $<

lint:
	$(VERILATOR) --lint-only -Wall -Wno-PINCONNECTEMPTY -I. --top-module $(TOP) -f rtl.f
	$(VERILATOR) --lint-only -Wall -Wno-PINCONNECTEMPTY -I. --top-module $(TOP) -GENFORCE_QUEUE_ISOLATION=1 -f rtl.f

synth: | $(BUILD)
	$(YOSYS) -Q -q -l $(BUILD)/synth.log -m slang -p 'read_slang -I. --top $(TOP) $(RTL); synth -top $(TOP) -noabc; check -assert; stat'
	tail -n 22 $(BUILD)/synth.log
	$(YOSYS) -Q -q -l $(BUILD)/synth_isolation.log -m slang -p 'read_slang -I. --top $(TOP) -G ENFORCE_QUEUE_ISOLATION=1 $(RTL); synth -top $(TOP) -noabc; check -assert; stat'
	tail -n 22 $(BUILD)/synth_isolation.log

wave-vcd: $(BUILD)/tb_host_dma_queues.vvp
	mkdir -p $(BUILD)/wave
	$(VVP) $< +capture=$(BUILD)/wave +waves=$(BUILD)/wave/dma.vcd
	$(PYTHON) -B audit_directed_capture.py $(BUILD)/wave

waveform: wave-vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/wave/dma.vcd waveform.svg \
		--start 8990 --end 9195 --title 'Completion publication waits for the AXI write response' \
		--signal 'tb_host_dma_queues.clk=Clock' \
		--signal 'tb_host_dma_queues.block_write_response=Memory Holds B' \
		--signal 'tb_host_dma_queues.wvalid=AXI W Valid' \
		--signal 'tb_host_dma_queues.wready=AXI W Ready' \
		--signal 'tb_host_dma_queues.wlast=AXI W Last' \
		--signal 'tb_host_dma_queues.bvalid=AXI B Valid' \
		--signal 'tb_host_dma_queues.bready=AXI B Ready' \
		--signal 'tb_host_dma_queues.inspect_cq_tail=Queue 0 CQ Tail'

clean:
	rm -rf $(BUILD)

BANKED_TOP := banked_host_dma
BANKED_BUILD := $(BUILD)/banked
BANKED_CASES := 2 3 5
BANKED_TESTS := $(addprefix test-banked-,$(BANKED_CASES))
BANKED_BINS := $(addprefix $(BANKED_BUILD)/top-,$(addsuffix .vvp,$(BANKED_CASES)))
.PHONY: test-banked $(BANKED_TESTS) lint-banked synth-banked formal-banked formal-banked-control formal-banked-fabric waveform-banked
test: test-banked
lint: lint-banked
synth: synth-banked

test-banked: $(BANKED_TESTS)
	$(PYTHON) -B dma_fabric_verify.py --iverilog "$(IVERILOG)" --vvp "$(VVP)" --build $(BANKED_BUILD)

$(BANKED_TESTS): test-banked-%: $(BANKED_BUILD)/top-%.vvp
	mkdir -p $(BANKED_BUILD)/integration-$*
	$(VVP) $< +capture=$(BANKED_BUILD)/integration-$*
	$(PYTHON) -B audit_banked_dma.py $(BANKED_BUILD)/integration-$* --banks $*

$(BANKED_BINS): $(BANKED_BUILD)/top-%.vvp: tb_dma_banked.sv $(MEMORY_MODEL) $(RTL) $(HEADERS) rtl.f
	mkdir -p $(BANKED_BUILD)
	$(IVERILOG) -g2012 -I. -s tb_dma_banked -Ptb_dma_banked.BANKS=$* \
		-Ptb_dma_banked.RING_LOG=$(if $(filter 2,$*),2,3) \
		-Ptb_dma_banked.MAX_BURST=$(if $(filter 5,$*),5,4) \
		-o $@ -f rtl.f $< $(MEMORY_MODEL)
$(BANKED_BINS): tb_dma_cq_notify.svh

lint-banked:
	$(VERILATOR) --lint-only -Wall -Wno-PINCONNECTEMPTY -I. --top-module $(BANKED_TOP) -f rtl.f
	$(VERILATOR) --lint-only -Wall -Wno-PINCONNECTEMPTY -I. --top-module $(BANKED_TOP) -GBANKS=1 -f rtl.f

synth-banked: | $(BUILD)
	mkdir -p $(BANKED_BUILD)
	$(YOSYS) -Q -q -l $(BANKED_BUILD)/synth.log -m slang -p 'read_slang -I. --top $(BANKED_TOP) $(RTL); synth -top $(BANKED_TOP) -noabc; check -assert; stat'
	tail -n 25 $(BANKED_BUILD)/synth.log

formal-banked: formal-banked-fabric formal-banked-control

formal-banked-fabric: | $(BUILD)
	mkdir -p $(BANKED_BUILD)
	$(YOSYS) -Q -q -T -m slang -l $(BANKED_BUILD)/formal-fabric.log -p 'read_slang --formal -D FORMAL_BANKED_DMA --top dma_axi_bank_mux -G BANKS=3 dma_fabric_arbiter.sv dma_axi_bank_mux.sv; prep; memory_map; flatten; async2sync; chformal -lower; opt; sat -seq 18 -set-assumes -prove-asserts -verify'

formal-banked-control: | $(BUILD)
	mkdir -p $(BANKED_BUILD)
	$(YOSYS) -Q -q -T -m slang -l $(BANKED_BUILD)/formal-control-12bit.log -p 'read_slang --formal -D FORMAL_BANKED_DMA --top dma_bank_control -G BANKS=2 -G ADDR_W=12 dma_bank_control.sv; prep; memory_map; flatten; async2sync; chformal -lower; opt; sat -seq 9 -set-assumes -prove-asserts -verify'

waveform-banked: $(BANKED_BUILD)/top-3.vvp ../scripts/render_vcd_waveform.py
	mkdir -p $(BANKED_BUILD)/waveform
	$(VVP) $< +capture=$(BANKED_BUILD)/waveform +example-only +waves=$(BANKED_BUILD)/waveform/banked.vcd
	$(PYTHON) -B audit_banked_dma.py $(BANKED_BUILD)/waveform --banks 3
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BANKED_BUILD)/waveform/banked.vcd banked_isolation_waveform.svg \
		--start 305 --end 2148 --title 'Day 08 · Independent DMA queues under stream stalls' \
		--signal 'tb_dma_banked.capture_zero=Bank 0 capture offer' \
		--signal 'tb_dma_banked.packet_valid=PULL packet valid' \
		--signal 'tb_dma_banked.packet_ready=PULL sink ready' \
		--signal 'tb_dma_banked.packet_bank=PULL packet owner' \
		--signal 'tb_dma_banked.packet_last=Final packet beat' \
		--signal 'tb_dma_banked.cq_zero=Bank 0 CQ tail' \
		--signal 'tb_dma_banked.cq_bulk=Bank 2 CQ tail'

NOTIFY_BUILD := $(BUILD)/notify
NOTIFY_RTL := dma_cq_notifications.sv dma_banked_cq_notify.sv
.PHONY: test-notifications lint-notifications synth-notifications formal-notifications waveform-notifications
test: test-notifications
lint: lint-notifications
synth: synth-notifications

test-notifications: $(BANKED_BUILD)/top-3.vvp
	$(VVP) $< +notifications
	$(PYTHON) -B verify_cq_notifications.py --build $(NOTIFY_BUILD)/cycles --iverilog "$(IVERILOG)" --vvp "$(VVP)"

lint-notifications:
	$(VERILATOR) --lint-only -Wall --top-module dma_banked_cq_notify $(NOTIFY_RTL)
	$(VERILATOR) --lint-only -Wall --top-module dma_cq_notifications -GBANKS=1 -GRING_LOG=1 -GAGE_W=4 -GEPOCH_W=2 dma_cq_notifications.sv

synth-notifications:
	mkdir -p $(NOTIFY_BUILD)
	$(YOSYS) -Q -q -T -m slang -l $(NOTIFY_BUILD)/synth.log -p 'read_slang --top dma_banked_cq_notify $(NOTIFY_RTL); synth -top dma_banked_cq_notify -noabc; check -assert; stat'

formal-notifications:
	mkdir -p $(NOTIFY_BUILD)
	$(YOSYS) -Q -q -T -m slang -l $(NOTIFY_BUILD)/formal.log -p 'read_slang --formal -D FORMAL_CQ_NOTIFY --top dma_cq_notifications -G BANKS=2 -G RING_LOG=1 -G AGE_W=3 -G EPOCH_W=2 dma_cq_notifications.sv; prep; memory_map; flatten; async2sync; chformal -lower; opt; sat -seq 16 -set-assumes -prove-asserts -verify'

waveform-notifications: $(BANKED_BUILD)/top-3.vvp ../scripts/render_vcd_waveform.py
	mkdir -p $(NOTIFY_BUILD)
	$(VVP) $< +notifications +waves=$(NOTIFY_BUILD)/notifications.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(NOTIFY_BUILD)/notifications.vcd completion-batch-waveform.svg \
		--start 185 --end 1650 --title 'Day 08 · Committed CQ batches and held notification epochs' \
		--signal 'tb_dma_banked.block_write_response=Memory holds B' \
		--signal 'tb_dma_banked.observed_cq0=Bank 0 committed CQ tail' \
		--signal 'tb_dma_banked.observed_head0=Bank 0 released CQ head' \
		--signal 'tb_dma_banked.observed_threshold0=Adaptive threshold' \
		--signal 'tb_dma_banked.note_valid=Notification valid' \
		--signal 'tb_dma_banked.note_ready=Notification sink ready' \
		--signal 'tb_dma_banked.note_epoch=Held report epoch' \
		--signal 'tb_dma_banked.observed_epoch0=Current bank 0 epoch'
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(NOTIFY_BUILD)/notifications.vcd completion-timeout-waveform.svg \
		--start 1840 --end 2850 --title 'Day 08 · Partial host release moves the timeout to the surviving CQ slot' \
		--signal 'tb_dma_banked.observed_cq1=Bank 1 committed CQ tail' \
		--signal 'tb_dma_banked.observed_head1=Bank 1 released CQ head' \
		--signal 'tb_dma_banked.note_bank=Notification bank' \
		--signal 'tb_dma_banked.note_reason=Notification reason' \
		--signal 'tb_dma_banked.note_age=Oldest eligible slot age' \
		--signal 'tb_dma_banked.note_valid=Notification valid' \
		--signal 'tb_dma_banked.note_ready=Notification sink ready'
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BANKED_BUILD)/waveform/banked.vcd banked_duplex_waveform.svg \
		--start 2140 --end 2810 --title 'Day 08 · Read progress during a held write response' \
		--signal 'tb_dma_banked.block_write_response=Memory holds B' \
		--signal 'tb_dma_banked.rvalid=AXI R valid' \
		--signal 'tb_dma_banked.rready=AXI R ready' \
		--signal 'tb_dma_banked.rlast=AXI R last' \
		--signal 'tb_dma_banked.bvalid=AXI B valid' \
		--signal 'tb_dma_banked.bready=AXI B ready' \
		--signal 'tb_dma_banked.cq_zero=Bank 0 CQ tail' \
		--signal 'tb_dma_banked.cq_bulk=Bank 2 CQ tail'

AXIL_BUILD := $(BUILD)/axil
AXIL_BENCH := $(AXIL_BUILD)/tb.vvp
AXIL_TOP := banked_host_dma_axil
.PHONY: test-axil lint-axil synth-axil formal-axil waveform-axil
test: test-axil
lint: lint-axil
synth: synth-axil

$(AXIL_BENCH): tb_dma_axil.sv tb_dma_linked_axil.svh $(MEMORY_MODEL) $(RTL) $(HEADERS) rtl.f
	mkdir -p $(AXIL_BUILD)
	$(IVERILOG) -g2012 -I . -s tb_dma_axil -o $@ -f rtl.f $< $(MEMORY_MODEL)

$(AXIL_BUILD)/vectors.txt: dma_axil_vectors.py
	mkdir -p $(AXIL_BUILD)
	$(PYTHON) -B $< $@

test-axil: $(AXIL_BENCH) $(AXIL_BUILD)/vectors.txt
	$(VVP) $(AXIL_BENCH)
	$(VVP) $(AXIL_BENCH) +vectors=$(AXIL_BUILD)/vectors.txt

lint-axil:
	$(VERILATOR) --lint-only -Wall -Wno-PINCONNECTEMPTY -I. --top-module $(AXIL_TOP) -f rtl.f
	$(VERILATOR) --lint-only -Wall -Wno-PINCONNECTEMPTY -I. --top-module $(AXIL_TOP) -GBANKS=1 -GRING_LOG=1 -GAGE_W=32 -GEPOCH_W=32 -f rtl.f

synth-axil:
	mkdir -p $(AXIL_BUILD)
	$(YOSYS) -Q -q -T -m slang -l $(AXIL_BUILD)/synth.log -p 'read_slang -I. --top $(AXIL_TOP) $(RTL); synth -top $(AXIL_TOP) -noabc; check -assert; stat'

formal-axil:
	mkdir -p $(AXIL_BUILD)
	$(YOSYS) -Q -q -T -m slang -l $(AXIL_BUILD)/formal.log -p 'read_slang --formal -D FORMAL_AXIL_DMA --top dma_axil_control -G BANKS=2 -G RING_LOG=1 -G AGE_W=4 -G EPOCH_W=3 dma_axil_control.sv; prep; memory_map; flatten; async2sync; chformal -lower; opt; sat -seq 13 -set-assumes -prove-asserts -verify'

waveform-axil: $(AXIL_BENCH) ../scripts/render_vcd_waveform.py
	$(VVP) $(AXIL_BENCH) +waves=$(AXIL_BUILD)/native.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(AXIL_BUILD)/native.vcd axil-doorbell-waveform.svg \
		--start 1755 --end 2160 --title 'Day 08 · Split AXI-Lite writes and revision-checked doorbells' \
		--signal 'tb_dma_axil.axil_wvalid=MMIO W valid' \
		--signal 'tb_dma_axil.axil_awvalid=MMIO AW valid' \
		--signal 'tb_dma_axil.axil_bvalid=MMIO B valid' \
		--signal 'tb_dma_axil.axil_bresp=MMIO B response' \
		--signal 'tb_dma_axil.dut.host_valid=Native doorbell valid' \
		--signal 'tb_dma_axil.native_sq0=Bank 0 SQ tail'
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(AXIL_BUILD)/native.vcd axil-snapshot-waveform.svg \
		--start 2600 --end 2885 --title 'Day 08 · A held MMIO read preserves its snapshot across CQ commit' \
		--signal 'tb_dma_axil.block_write_response=Memory holds B' \
		--signal 'tb_dma_axil.bvalid=Memory B valid' \
		--signal 'tb_dma_axil.native_cq0=Bank 0 committed CQ tail' \
		--signal 'tb_dma_axil.note_valid=Notification valid' \
		--signal 'tb_dma_axil.axil_rvalid=MMIO R valid' \
		--signal 'tb_dma_axil.axil_rready=MMIO R ready' \
		--signal 'tb_dma_axil.axil_rdata=MMIO R data'

LINKED_BUILD := $(BUILD)/linked
LINKED_BENCH := $(LINKED_BUILD)/tb.vvp
LINKED_PLAN := dma_linked_segment_plan
.PHONY: test-linked lint-linked synth-linked formal-linked waveform-linked
test: test-linked
lint: lint-linked
synth: synth-linked

$(LINKED_BENCH): tb_dma_axil.sv tb_dma_linked_axil.svh $(MEMORY_MODEL) $(RTL) $(HEADERS) rtl.f
	mkdir -p $(LINKED_BUILD)
	$(IVERILOG) -g2012 -I . -s tb_dma_axil -Ptb_dma_axil.LINKED=1 -o $@ -f rtl.f $< $(MEMORY_MODEL)

$(LINKED_BUILD)/vectors.txt: dma_linked_vectors.py dma_linked.py dma_protocol.py
	mkdir -p $(LINKED_BUILD)
	$(PYTHON) -B $< $@

test-linked: $(LINKED_BENCH) $(LINKED_BUILD)/vectors.txt
	$(VVP) $(LINKED_BENCH) +linked=$(LINKED_BUILD)/vectors.txt

lint-linked:
	$(VERILATOR) --lint-only -Wall -Wno-PINCONNECTEMPTY -I. --top-module banked_host_dma_axil -GENABLE_LINKED_SEGMENTS=1 -f rtl.f
	$(VERILATOR) --lint-only -Wall -I. --top-module $(LINKED_PLAN) -GMAX_SEGMENTS=1 $(LINKED_PLAN).sv

synth-linked:
	mkdir -p $(LINKED_BUILD)
	$(YOSYS) -Q -q -T -m slang -l $(LINKED_BUILD)/synth.log -p 'read_slang -I. --top $(LINKED_PLAN) $(LINKED_PLAN).sv; synth -top $(LINKED_PLAN) -noabc; check -assert; stat'

formal-linked:
	mkdir -p $(LINKED_BUILD)
	$(YOSYS) -Q -q -T -m slang -l $(LINKED_BUILD)/formal.log -p 'read_slang --formal -D FORMAL_LINKED_DMA -I. --top $(LINKED_PLAN) -G MAX_SEGMENTS=2 $(LINKED_PLAN).sv; prep; memory_map; flatten; async2sync; chformal -lower; opt; sat -seq 22 -set-assumes -prove-asserts -verify'

waveform-linked: $(LINKED_BENCH) $(LINKED_BUILD)/vectors.txt ../scripts/render_vcd_waveform.py
	$(VVP) $(LINKED_BENCH) +linked=$(LINKED_BUILD)/vectors.txt +waves=$(LINKED_BUILD)/native.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(LINKED_BUILD)/native.vcd linked-preflight-waveform.svg \
		--start 930 --end 1590 --title 'Day 08 · The linked metadata plan completes before payload fetch and offer' \
		--signal 'tb_dma_axil.native_bus_ar_fire=Native AXI AR transfer' \
		--signal 'tb_dma_axil.link_reads=Bank 0 read bursts accepted' \
		--signal 'tb_dma_axil.linked_read_address=Last accepted bank 0 AR address' \
		--signal 'tb_dma_axil.packet_valid=Gather packet offered' \
		--signal 'tb_dma_axil.packet_ready=Gather sink ready'
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(LINKED_BUILD)/native.vcd linked-commit-waveform.svg \
		--start 1540 --end 2240 --title 'Day 08 · A peer retires while linked gather and its CQ commit are held' \
		--signal 'tb_dma_axil.packet_valid=Gather packet valid' \
		--signal 'tb_dma_axil.packet_ready=Gather sink ready' \
		--signal 'tb_dma_axil.packet_last=Gather final beat' \
		--signal 'tb_dma_axil.linked_peer_cq=Peer committed CQ tail' \
		--signal 'tb_dma_axil.block_write_response=Memory holds B' \
		--signal 'tb_dma_axil.bvalid=Memory B valid' \
		--signal 'tb_dma_axil.native_cq0=Linked queue committed CQ tail'

SBY ?= sby
FAULT_BUILD := $(BUILD)/faults
FAULT_TB := tb_dma_fault_journal
FAULT_NATIVE := tb_native_dma_faults
FAULT_CASES := fault-main fault-solo fault-wide
.PHONY: test-faults lint-faults synth-faults formal-faults waveform-faults $(FAULT_CASES)
test: test-faults
lint: lint-faults
synth: synth-faults
waveform: waveform-faults

$(FAULT_BUILD):
	mkdir -p $@

define fault_case
$(FAULT_BUILD)/$(1).vvp: dma_fault_journal.sv $(FAULT_TB).sv | $(FAULT_BUILD)
	$(IVERILOG) -g2012 -s $(FAULT_TB) -P$(FAULT_TB).BANKS=$(2) -P$(FAULT_TB).DEPTH=$(3) -o $$@ $$^

$(FAULT_BUILD)/$(1).hex: dma_fault_journal_vectors.py | $(FAULT_BUILD)
	$(PYTHON) -B dma_fault_journal_vectors.py $$@ --banks $(2) --depth $(3) --seed $(4)

fault-$(1): $(FAULT_BUILD)/$(1).vvp $(FAULT_BUILD)/$(1).hex
	$(VVP) $$< +tape=$(FAULT_BUILD)/$(1).hex
endef

$(eval $(call fault_case,main,3,3,82931))
$(eval $(call fault_case,solo,1,1,82997))
$(eval $(call fault_case,wide,5,4,83113))

$(FAULT_BUILD)/native.vvp: $(RTL) rtl.f $(FAULT_NATIVE).sv $(MEMORY_MODEL) $(HEADERS) | $(FAULT_BUILD)
	$(IVERILOG) -g2012 -I. -s $(FAULT_NATIVE) -o $@ -f rtl.f $(FAULT_NATIVE).sv $(MEMORY_MODEL)

test-faults: $(FAULT_CASES) $(FAULT_BUILD)/native.vvp
	$(VVP) $(FAULT_BUILD)/native.vvp +capture=$(FAULT_BUILD)/records.txt +trace=$(FAULT_BUILD)/bus.txt
	$(PYTHON) -B audit_dma_faults.py $(FAULT_BUILD)/records.txt --banks 2 \
		--verify-native-trace $(FAULT_BUILD)/bus.txt > $(FAULT_BUILD)/audit.json

lint-faults:
	$(VERILATOR) --lint-only -Wall -Wno-PINCONNECTEMPTY -I. --top-module banked_host_dma_observed -f rtl.f
	$(VERILATOR) --lint-only -Wall -Wno-PINCONNECTEMPTY -I. --top-module banked_host_dma_observed \
		-GBANKS=1 -GJOURNAL_DEPTH=1 -GSEQ_W=1 -GDROP_W=1 -f rtl.f

synth-faults: | $(FAULT_BUILD)
	$(YOSYS) -Q -q -T -m slang -l $(FAULT_BUILD)/synth.log -p 'read_slang -I. --top banked_host_dma_observed $(RTL); synth -top banked_host_dma_observed -noabc; check -assert; stat'

formal-faults: | $(FAULT_BUILD)
	$(SBY) -f --prefix $(FAULT_BUILD)/journal-proof dma_fault_journal.sby

waveform-faults: $(FAULT_BUILD)/native.vvp ../scripts/render_vcd_waveform.py
	$(VVP) $< +wave=$(FAULT_BUILD)/native.vcd +capture=$(FAULT_BUILD)/wave-records.txt +trace=$(FAULT_BUILD)/wave-bus.txt
	$(PYTHON) -B audit_dma_faults.py $(FAULT_BUILD)/wave-records.txt --banks 2 \
		--verify-native-trace $(FAULT_BUILD)/wave-bus.txt > $(FAULT_BUILD)/wave-audit.json
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(FAULT_BUILD)/native.vcd dma-owned-fault-waveform.svg \
		--start 348 --end 1060 --title 'DMA fault evidence · A stalled audit sink preserves a local CQ error and peer rollover' \
		--signal '$(FAULT_NATIVE).bvalid=AXI write response valid' \
		--signal '$(FAULT_NATIVE).bresp=AXI write response status' \
		--signal '$(FAULT_NATIVE).fatal_zero=Bank 0 fatal code' \
		--signal '$(FAULT_NATIVE).cq_zero=Bank 0 committed CQ tail' \
		--signal '$(FAULT_NATIVE).cq_one=Bank 1 committed CQ tail' \
		--signal '$(FAULT_NATIVE).pending_domains=Pending journal bitmap' \
		--signal '$(FAULT_NATIVE).report_valid=Host report valid' \
		--signal '$(FAULT_NATIVE).report_ready=Host report ready' \
		--signal '$(FAULT_NATIVE).report_status=Host command status'
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(FAULT_BUILD)/native.vcd dma-fabric-fault-waveform.svg \
		--start 1720 --end 1865 --title 'DMA fault evidence · Simultaneous ambiguous responses stay in separate fabric journals' \
		--signal '$(FAULT_NATIVE).unsolicited_r=Unowned R injected' \
		--signal '$(FAULT_NATIVE).unsolicited_b=Premature B injected' \
		--signal '$(FAULT_NATIVE).axi_read_quarantined=Native read quarantine' \
		--signal '$(FAULT_NATIVE).axi_write_quarantined=Native write quarantine' \
		--signal '$(FAULT_NATIVE).pending_domains=Pending journal bitmap' \
		--signal '$(FAULT_NATIVE).report_valid=Host report valid' \
		--signal '$(FAULT_NATIVE).report_fabric=Report is fabric-level' \
		--signal '$(FAULT_NATIVE).report_write=Report direction' \
		--signal '$(FAULT_NATIVE).detail_kind=Captured incident reason'
