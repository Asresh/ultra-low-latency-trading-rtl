PYTHON ?= python3
IVERILOG ?= iverilog
VVP ?= vvp
VERILATOR ?= verilator
YOSYS ?= yosys
SBY ?= sby
BUILD := build
TOP := stream_width_converter
RTL := $(shell cat rtl.f)

.PHONY: all test lint synth formal clean
all: test

$(BUILD):
	mkdir -p $@

define lane
$(BUILD)/$(1): tb_packet_gearbox.sv $(RTL) rtl.f | $(BUILD)
	$(IVERILOG) -g2012 -s tb_packet_gearbox -Ptb_packet_gearbox.IN_BYTES=$(2) -Ptb_packet_gearbox.OUT_BYTES=$(3) -Ptb_packet_gearbox.MAX_FRAME=$(4) -o $$@ -f rtl.f $$<
endef
$(eval $(call lane,up,4,8,128))
$(eval $(call lane,down,8,4,128))
$(eval $(call lane,odd,3,5,31))
$(eval $(call lane,tiny,1,2,3))

$(BUILD)/stream_up.vvp: tb_streaming_gearbox.sv streaming_gearbox.sv | $(BUILD)
	$(IVERILOG) -g2012 -s tb_streaming_gearbox -o $@ $^

$(BUILD)/stream_odd.vvp: tb_streaming_gearbox.sv streaming_gearbox.sv | $(BUILD)
	$(IVERILOG) -g2012 -s tb_streaming_gearbox -Ptb_streaming_gearbox.IN_BYTES=5 -Ptb_streaming_gearbox.OUT_BYTES=3 -Ptb_streaming_gearbox.CAPACITY=11 -o $@ $^

$(BUILD)/duplex.vvp: tb_stream_width_converter.sv $(RTL) rtl.f | $(BUILD)
	$(IVERILOG) -g2012 -s tb_stream_width_converter -o $@ -f rtl.f $<

$(BUILD)/faults.vvp: tb_gearbox_faults.sv packet_gearbox.sv | $(BUILD)
	$(IVERILOG) -g2012 -s tb_gearbox_faults -o $@ $^

test: integrity-test async-test splice-test $(BUILD)/faults.vvp $(BUILD)/duplex.vvp $(BUILD)/stream_up.vvp $(BUILD)/stream_odd.vvp $(BUILD)/up $(BUILD)/down $(BUILD)/odd $(BUILD)/tiny
	$(PYTHON) -B -m unittest discover -v
	$(VVP) $(BUILD)/faults.vvp
	$(VVP) $(BUILD)/duplex.vvp
	$(PYTHON) -B width_stream.py $(BUILD)
	@set -e; for profile in up odd; do $(VVP) $(BUILD)/stream_$$profile.vvp +tape=$(BUILD)/stream_$$profile.txt; done
	$(PYTHON) -B width_workload.py $(BUILD)
	@set -e; for profile in up down odd tiny; do $(VVP) $(BUILD)/$$profile +tape=$(BUILD)/$$profile.txt +trace=$(BUILD)/$$profile.trace; done
	$(PYTHON) -B width_audit.py $(BUILD)
	$(PYTHON) -B width_capture.py pack $(BUILD)/up.trace $(BUILD)/up.wgc --input-width 4 --output-width 8 --capacity 128
	$(PYTHON) -B width_capture.py check $(BUILD)/up.wgc
	$(PYTHON) -B width_chain.py $(BUILD)/chain --iverilog "$(IVERILOG)" --vvp "$(VVP)"
	$(PYTHON) -B width_demo.py $(BUILD)/up $(BUILD)/lesson --vvp "$(VVP)"
	$(PYTHON) -B width_campaign.py $(BUILD)/campaign --iverilog "$(IVERILOG)" --vvp "$(VVP)"

lint: integrity-lint async-lint splice-lint
	$(VERILATOR) --lint-only -Wall --top-module $(TOP) -f rtl.f
	$(VERILATOR) --lint-only -Wall --top-module streaming_gearbox -f rtl.f

synth: integrity-synth async-synth splice-synth | $(BUILD)
	$(YOSYS) -Q -q -l $(BUILD)/synth.log -m slang -p 'read_slang --top $(TOP) $(RTL); synth -top $(TOP) -noabc; check -assert; stat'
	$(YOSYS) -Q -q -l $(BUILD)/streaming-synth.log -m slang -p 'read_slang --top streaming_gearbox $(RTL); synth -top streaming_gearbox -noabc; check -assert; stat'
	tail -n 20 $(BUILD)/synth.log
	tail -n 20 $(BUILD)/streaming-synth.log

formal: splice-formal | $(BUILD)
	cd formal && $(SBY) -f --prefix ../$(BUILD)/byte_order byte_order.sby bmc cover

clean:
	rm -rf $(BUILD)

.PHONY: waveform

waveform: $(BUILD)/up ../scripts/render_vcd_waveform.py integrity-waveform async-waveform splice-waveform
	$(PYTHON) -B width_demo.py $< $(BUILD)/waveform --vvp "$(VVP)" --waveform $(BUILD)/stream_width_converter.vcd
	mkdir -p docs
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/stream_width_converter.vcd docs/waveform.svg \
		--start 20 --end 180 --title 'Day 10 · Coalesce valid bytes and reject a bad mask' \
		--signal 'tb_packet_gearbox.clk=Clock' \
		--signal 'tb_packet_gearbox.s_valid=Input valid' \
		--signal 'tb_packet_gearbox.s_ready=Input ready' \
		--signal 'tb_packet_gearbox.s_keep=Input byte mask' \
		--signal 'tb_packet_gearbox.s_last=Input last' \
		--signal 'tb_packet_gearbox.m_valid=Output valid' \
		--signal 'tb_packet_gearbox.m_ready=Output ready' \
		--signal 'tb_packet_gearbox.m_keep=Output byte mask' \
		--signal 'tb_packet_gearbox.m_last=Output last' \
		--signal 'tb_packet_gearbox.report_valid=Report valid' \
		--signal 'tb_packet_gearbox.report_status=Report status'

INTEGRITY_RTL := integrity_gearbox.sv packet_gearbox.sv
INTEGRITY_TB := tb_integrity_gearbox
.PHONY: integrity-test integrity-lint integrity-synth integrity-waveform

define integrity
$(BUILD)/integrity-$(1).vvp: $(INTEGRITY_TB).sv $(INTEGRITY_RTL) | $(BUILD)
	$(IVERILOG) -g2012 -s $(INTEGRITY_TB) \
		-P$(INTEGRITY_TB).IN_BYTES=$(2) -P$(INTEGRITY_TB).OUT_BYTES=$(3) -P$(INTEGRITY_TB).MAX_FRAME=$(4) -o $$@ $$^

$(BUILD)/integrity-$(1)/audit.txt: integrity_vectors.py | $(BUILD)
	$(PYTHON) -B integrity_vectors.py $(BUILD)/integrity-$(1) --in-bytes $(2) --out-bytes $(3) --capacity $(4) --seed $(5)

.PHONY: integrity-$(1)
integrity-$(1): $(BUILD)/integrity-$(1).vvp $(BUILD)/integrity-$(1)/audit.txt
	$(VVP) $$< +tape=$(BUILD)/integrity-$(1)
endef

$(eval $(call integrity,main,4,8,128,90211))
$(eval $(call integrity,odd,5,3,61,63577))
$(eval $(call integrity,tiny,1,2,3,98237))

integrity-test: integrity-main integrity-odd integrity-tiny

integrity-lint:
	$(VERILATOR) --lint-only -Wall --top-module integrity_gearbox $(INTEGRITY_RTL)

integrity-synth: | $(BUILD)
	$(YOSYS) -Q -q -l $(BUILD)/integrity-synth.log -m slang -p 'read_slang --top integrity_gearbox $(INTEGRITY_RTL); synth -top integrity_gearbox -noabc; check -assert; stat'

integrity-waveform: $(BUILD)/integrity-main.vvp $(BUILD)/integrity-main/audit.txt
	$(VVP) $< +tape=$(BUILD)/integrity-main +wave=$(BUILD)/integrity.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/integrity.vcd docs/integrity.svg \
		--start 30 --end 350 --title 'Width converter · CRC verification and packet release' \
		--signal 'tb_integrity_gearbox.clk=Clock' \
		--signal 'tb_integrity_gearbox.s_last=Input last' \
		--signal 'tb_integrity_gearbox.s_valid=Input valid' \
		--signal 'tb_integrity_gearbox.s_ready=Input ready' \
		--signal 'tb_integrity_gearbox.audit_valid=Audit valid' \
		--signal 'tb_integrity_gearbox.audit_status=Audit status' \
		--signal 'tb_integrity_gearbox.m_valid=Packet valid' \
		--signal 'tb_integrity_gearbox.m_ready=Packet ready' \
		--signal 'tb_integrity_gearbox.m_keep=Output byte mask'

ASYNC_COMMON := ../day06-multiclock_latency_telemetry
ASYNC_RTL := async_integrity_gearbox.sv $(INTEGRITY_RTL) $(ASYNC_COMMON)/latency_async_fifo.sv $(ASYNC_COMMON)/latency_reset_sync.sv
ASYNC_TB := tb_async_integrity_gearbox
.PHONY: async-test async-lint async-synth async-waveform

define async_case
$(BUILD)/async-$(1).vvp: $(ASYNC_TB).sv $(ASYNC_RTL) | $(BUILD)
	$(IVERILOG) -g2012 -s $(ASYNC_TB) -P$(ASYNC_TB).IN_BYTES=$(2) -P$(ASYNC_TB).OUT_BYTES=$(3) \
		-P$(ASYNC_TB).MAX_FRAME=$(4) -P$(ASYNC_TB).SOURCE_HALF=$(5) -P$(ASYNC_TB).DEST_HALF=$(6) \
		-P$(ASYNC_TB).IN_ADDR_W=$(7) -P$(ASYNC_TB).AUDIT_ADDR_W=$(8) -o $$@ $$^

$(BUILD)/async-$(1)/commands.txt: async_integrity_vectors.py integrity_vectors.py | $(BUILD)
	$(PYTHON) -B async_integrity_vectors.py $(BUILD)/async-$(1) --in-bytes $(2) --out-bytes $(3) \
		--capacity $(4) --seed $(9)

.PHONY: async-$(1)
async-$(1): $(BUILD)/async-$(1).vvp $(BUILD)/async-$(1)/commands.txt
	$(VVP) $$< +vectors=$(BUILD)/async-$(1)
endef

$(eval $(call async_case,main,4,8,64,3,5,2,1,98229))
$(eval $(call async_case,odd,5,3,61,7,3,1,3,97011))
$(eval $(call async_case,tiny,1,2,3,4,5,3,1,77541))

async-test: async-main async-odd async-tiny

async-lint:
	$(VERILATOR) --lint-only -Wall -Wno-SYNCASYNCNET --top-module async_integrity_gearbox $(ASYNC_RTL)

async-synth: | $(BUILD)
	$(YOSYS) -Q -q -l $(BUILD)/async-synth.log -m slang -p 'read_slang --top async_integrity_gearbox $(ASYNC_RTL); synth -top async_integrity_gearbox -noabc; check -assert; stat'

async-waveform: $(BUILD)/async-main.vvp $(BUILD)/async-main/commands.txt
	$(VVP) $< +vectors=$(BUILD)/async-main +wave=$(BUILD)/async.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/async.vcd docs/async.svg \
		--start 990 --end 1150 --title 'Width converter · A drain barrier waits on destination packet completion' \
		--signal '$(ASYNC_TB).barrier_valid=Source barrier valid' \
		--signal '$(ASYNC_TB).barrier_ready=Source barrier ready' \
		--signal '$(ASYNC_TB).dut.seen_barrier=Barrier at destination head' \
		--signal '$(ASYNC_TB).dut.emit_barrier=Destination acknowledgment permitted' \
		--signal '$(ASYNC_TB).m_valid=Destination packet valid' \
		--signal '$(ASYNC_TB).m_ready=Destination packet ready' \
		--signal '$(ASYNC_TB).m_last=Destination packet last' \
		--signal '$(ASYNC_TB).audit_valid=Source audit valid' \
		--signal '$(ASYNC_TB).audit_barrier=Source audit is barrier' \
		--signal '$(ASYNC_TB).audit_tag=Source audit tag'

SPLICE_RTL := spliced_packet_gearbox.sv
SPLICE_TB := tb_spliced_packet_gearbox
.PHONY: splice-test splice-lint splice-synth splice-formal splice-waveform

define splice_case
$(BUILD)/splice-$(1).vvp: $(SPLICE_TB).sv $(SPLICE_RTL) | $(BUILD)
	$(IVERILOG) -g2012 -s $(SPLICE_TB) -P$(SPLICE_TB).IN_BYTES=$(2) -P$(SPLICE_TB).OUT_BYTES=$(3) \
		-P$(SPLICE_TB).MAX_FRAME=$(4) -P$(SPLICE_TB).MAX_PREFIX=$(5) -o $$@ $$^

$(BUILD)/splice-$(1)/commands.txt: splice_vectors.py | $(BUILD)
	$(PYTHON) -B splice_vectors.py $(BUILD)/splice-$(1) --in-width $(2) --out-width $(3) \
		--capacity $(4) --prefix $(5) --seed $(6) $(7)

.PHONY: splice-$(1)
splice-$(1): $(BUILD)/splice-$(1).vvp $(BUILD)/splice-$(1)/commands.txt
	$(VVP) $$< +vectors=$(BUILD)/splice-$(1)
endef

$(eval $(call splice_case,main,8,5,128,8,76532))
$(eval $(call splice_case,odd,3,7,31,3,27442))
$(eval $(call splice_case,tiny,1,2,3,2,84403))
$(eval $(call splice_case,length,8,5,8,131071,1,--frames 0 --length-boundary))

splice-test: splice-main splice-odd splice-tiny splice-length

splice-lint:
	$(VERILATOR) --lint-only -Wall --top-module spliced_packet_gearbox $(SPLICE_RTL)

splice-synth: | $(BUILD)
	$(YOSYS) -Q -q -l $(BUILD)/splice-synth.log -m slang -p 'read_slang --top spliced_packet_gearbox $(SPLICE_RTL); synth -top spliced_packet_gearbox -noabc; check -assert; stat'

splice-formal: | $(BUILD)
	cd formal && $(SBY) -f --prefix ../$(BUILD)/splice-formal splice.sby

splice-waveform: $(BUILD)/splice-main.vvp $(BUILD)/splice-main/commands.txt
	$(VVP) $< +vectors=$(BUILD)/splice-main +wave=$(BUILD)/splice.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/splice.vcd docs/splice.svg \
		--start 25 --end 460 --title 'Packet splice · Normalize an offset frame and append a CRC' \
		--signal '$(SPLICE_TB).edit_valid=Edit descriptor valid' --signal '$(SPLICE_TB).s_valid=Ingress beat valid' \
		--signal '$(SPLICE_TB).s_keep=Ingress byte lanes' --signal '$(SPLICE_TB).report_valid=Verdict valid' \
		--signal '$(SPLICE_TB).m_valid=Output beat valid' --signal '$(SPLICE_TB).m_ready=Output beat ready' \
		--signal '$(SPLICE_TB).m_keep=Output byte lanes' --signal '$(SPLICE_TB).m_data=Edited data' \
		--signal '$(SPLICE_TB).dut.crc_after=Internal CRC state'

POOL_RTL := channel_packet_pool.sv
POOL_TB := tb_channel_packet_pool
POOL_PROFILES := pool-main pool-solo pool-wide pool-crowded
.PHONY: pool-test pool-lint pool-synth pool-formal pool-waveform $(POOL_PROFILES)

test: pool-test
lint: pool-lint
synth: pool-synth
formal: pool-formal
waveform: pool-waveform

define pool_case
$(BUILD)/pool-$(1).vvp: $(POOL_RTL) $(POOL_TB).sv | $(BUILD)
	$(IVERILOG) -g2012 -s $(POOL_TB) -P$(POOL_TB).FLOWS=$(2) -P$(POOL_TB).SLOTS=$(3) \
		-P$(POOL_TB).IN_BYTES=$(4) -P$(POOL_TB).OUT_BYTES=$(5) -P$(POOL_TB).MAX_FRAME=$(6) -o $$@ $$^

pool-$(1): $(BUILD)/pool-$(1).vvp
	$(PYTHON) -B channel_pool_vectors.py $(BUILD)/pool-$(1).txt --flows $(2) --slots $(3) \
		--in-width $(4) --out-width $(5) --capacity $(6) --seed $(7) $(8)
	$(VVP) $$< +vectors=$(BUILD)/pool-$(1).txt $(9)
endef

$(eval $(call pool_case,main,3,5,3,4,24,10575))
$(eval $(call pool_case,solo,1,1,1,2,7,10369))
$(eval $(call pool_case,wide,4,6,8,5,31,10746,--saturation,+saturation))
$(eval $(call pool_case,crowded,4,2,5,3,9,10342))

$(BUILD)/pool-link.vvp: tb_channel_pool_link.sv $(POOL_RTL) packet_gearbox.sv | $(BUILD)
	$(IVERILOG) -g2012 -s tb_channel_pool_link -o $@ $^

pool-test: $(POOL_PROFILES) $(BUILD)/pool-link.vvp
	$(VVP) $(BUILD)/pool-link.vvp

pool-lint:
	$(VERILATOR) --lint-only -Wall --top-module channel_packet_pool $(POOL_RTL)
	$(VERILATOR) --lint-only -Wall --top-module channel_packet_pool -GFLOWS=1 -GSLOTS=1 -GIN_BYTES=1 -GOUT_BYTES=2 $(POOL_RTL)

pool-synth: | $(BUILD)
	$(YOSYS) -Q -q -m slang -l $(BUILD)/pool-synth.log -p 'read_slang --top channel_packet_pool $(POOL_RTL); synth -top channel_packet_pool -noabc; check -assert; stat'

pool-formal: | $(BUILD)
	cd formal && $(SBY) -f --prefix ../$(BUILD)/pool-formal pool.sby

pool-waveform: $(BUILD)/pool-main.vvp
	$(PYTHON) -B channel_pool_vectors.py $(BUILD)/pool-wave.txt --cycles 0
	$(VVP) $< +vectors=$(BUILD)/pool-wave.txt +wave=$(BUILD)/pool-wave.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/pool-wave.vcd docs/pool-waveform.svg \
		--start 16 --end 114 --title 'Shared frame pool preserves reserved capacity under a held packet' \
		--signal '$(POOL_TB).clk=Clock' --signal '$(POOL_TB).s_valid=Ingress offers' \
		--signal '$(POOL_TB).input_fire=Selected ingress' --signal '$(POOL_TB).free_slots=Free slots' \
		--signal '$(POOL_TB).m_valid=Packet output valid' --signal '$(POOL_TB).m_ready=Packet output ready' \
		--signal '$(POOL_TB).m_flow=Output flow' --signal '$(POOL_TB).m_tag=Output frame tag' \
		--signal '$(POOL_TB).m_first=Output first' --signal '$(POOL_TB).m_last=Output last'
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/pool-wave.vcd docs/pool-recovery.svg \
		--start 106 --end 227 --title 'Malformed packet releases its slot before drain and other flows continue' \
		--signal '$(POOL_TB).clk=Clock' --signal '$(POOL_TB).s_valid=Ingress offers' \
		--signal '$(POOL_TB).s_last=Input final masks' --signal '$(POOL_TB).released=Capture released' \
		--signal '$(POOL_TB).abort_valid=Abort requested' --signal '$(POOL_TB).free_slots=Free slots' \
		--signal '$(POOL_TB).report_valid=Verdict valid' --signal '$(POOL_TB).report_status=Verdict codes' \
		--signal '$(POOL_TB).m_flow=Output flow' --signal '$(POOL_TB).transfer_out=Output handshake'

FCS_RTL := fcs_packet_gearbox.sv $(SPLICE_RTL)
FCS_TB := tb_fcs_packet_gearbox
FCS_PROFILES := fcs-main fcs-odd fcs-byte
.PHONY: fcs-test fcs-lint fcs-synth fcs-formal fcs-waveform $(FCS_PROFILES)

test: fcs-test
lint: fcs-lint
synth: fcs-synth
formal: fcs-formal
waveform: fcs-waveform

define fcs_case
$(BUILD)/fcs-$(1).vvp: $(FCS_RTL) $(FCS_TB).sv | $(BUILD)
	$(IVERILOG) -g2012 -s $(FCS_TB) -P$(FCS_TB).IN_BYTES=$(2) -P$(FCS_TB).OUT_BYTES=$(3) \
		-P$(FCS_TB).MAX_FRAME=$(4) -P$(FCS_TB).MAX_PREFIX=$(5) -o $$@ $$^

$(BUILD)/fcs-$(1)/commands.txt: fcs_vectors.py splice_vectors.py | $(BUILD)
	$(PYTHON) -B fcs_vectors.py $(BUILD)/fcs-$(1) --in-width $(2) --out-width $(3) \
		--capacity $(4) --prefix $(5) --seed $(6)

fcs-$(1): $(BUILD)/fcs-$(1).vvp $(BUILD)/fcs-$(1)/commands.txt
	$(VVP) $$< +vectors=$(BUILD)/fcs-$(1)
endef

$(eval $(call fcs_case,main,8,5,64,8,10651))
$(eval $(call fcs_case,odd,3,7,31,3,10751))
$(eval $(call fcs_case,byte,1,2,19,2,10914))

fcs-test: $(FCS_PROFILES)

fcs-lint:
	$(VERILATOR) --lint-only -Wall --top-module fcs_packet_gearbox $(FCS_RTL)
	$(VERILATOR) --lint-only -Wall --top-module fcs_packet_gearbox -GIN_BYTES=1 -GOUT_BYTES=2 -GMAX_FRAME=5 -GMAX_PREFIX=1 $(FCS_RTL)

fcs-synth: | $(BUILD)
	$(YOSYS) -Q -q -l $(BUILD)/fcs-synth.log -m slang -p 'read_slang --top fcs_packet_gearbox $(FCS_RTL); synth -top fcs_packet_gearbox -noabc; check -assert; stat'

fcs-formal: | $(BUILD)
	cd formal && $(SBY) -f --prefix ../$(BUILD)/fcs-formal fcs.sby

$(BUILD)/fcs-wave/commands.txt: fcs_vectors.py splice_vectors.py | $(BUILD)
	$(PYTHON) -B fcs_vectors.py $(BUILD)/fcs-wave --frames 0

fcs-waveform: $(BUILD)/fcs-main.vvp $(BUILD)/fcs-wave/commands.txt
	$(VVP) $< +vectors=$(BUILD)/fcs-wave +wave=$(BUILD)/fcs.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/fcs.vcd docs/fcs-waveform.svg \
		--start 80 --end 520 --title 'In-band FCS · A rejected frame drains, a verified frame waits for its verdict' \
		--signal '$(FCS_TB).s_valid=Input valid' --signal '$(FCS_TB).s_last=Input last' \
		--signal '$(FCS_TB).s_keep=Input byte mask' --signal '$(FCS_TB).report_valid=Verdict valid' \
		--signal '$(FCS_TB).report_ready=Verdict ready' --signal '$(FCS_TB).report_tag=Verdict tag' \
		--signal '$(FCS_TB).report_status=Verdict status' --signal '$(FCS_TB).dut.core.committed=Committed banks' \
		--signal '$(FCS_TB).dut.core.approved=Approved banks' --signal '$(FCS_TB).m_valid=Edited output valid' \
		--signal '$(FCS_TB).m_ready=Edited output ready' --signal '$(FCS_TB).m_tag=Edited output tag' \
		--signal '$(FCS_TB).m_last=Edited output last' --signal '$(FCS_TB).m_data=Edited output bytes'

FRAGMENT_RTL := fragment_lane_reassembler.sv
FRAGMENT_TB := tb_fragment_lane_reassembler
FRAGMENT_MODELS := fragment_reassembly_vectors.py fragment_reassembly_model.py
FRAGMENT_MATRIX := fragment-main fragment-tiny fragment-wide
.PHONY: fragment-test fragment-lint fragment-synth fragment-formal fragment-waveform $(FRAGMENT_MATRIX)

test: fragment-test
lint: fragment-lint
synth: fragment-synth
formal: fragment-formal
waveform: fragment-waveform

define fragment_case
$(BUILD)/fragment-$(1).vvp: $(FRAGMENT_RTL) $(FRAGMENT_TB).sv | $(BUILD)
	$(IVERILOG) -g2012 -s $(FRAGMENT_TB) -P$(FRAGMENT_TB).LANES=$(2) -P$(FRAGMENT_TB).FLOWS=$(3) \
		-P$(FRAGMENT_TB).WINDOW=$(4) -P$(FRAGMENT_TB).IN_BYTES=$(5) -P$(FRAGMENT_TB).OUT_BYTES=$(6) \
		-P$(FRAGMENT_TB).MAX_FRAME=$(7) -o $$@ $$^

$(BUILD)/fragment-$(1).hex: $(FRAGMENT_MODELS) | $(BUILD)
	$(PYTHON) -B fragment_reassembly_vectors.py $$@ --lanes $(2) --flows $(3) --window $(4) \
		--in-width $(5) --out-width $(6) --capacity $(7) --seed $(8)

fragment-$(1): $(BUILD)/fragment-$(1).vvp $(BUILD)/fragment-$(1).hex
	$(VVP) $$< +tape=$(BUILD)/fragment-$(1).hex
endef

$(eval $(call fragment_case,main,3,2,3,4,3,24,10351))
$(eval $(call fragment_case,tiny,2,1,2,1,2,13,17354))
$(eval $(call fragment_case,wide,4,3,5,7,5,31,18442))

$(BUILD)/fragment-link.vvp: $(FRAGMENT_RTL) $(FCS_RTL) tb_fragment_fcs_link.sv | $(BUILD)
	$(IVERILOG) -g2012 -s tb_fragment_fcs_link -o $@ $^

fragment-test: $(FRAGMENT_MATRIX) $(BUILD)/fragment-link.vvp
	$(VVP) $(BUILD)/fragment-link.vvp

fragment-lint:
	$(VERILATOR) --lint-only -Wall --top-module fragment_lane_reassembler $(FRAGMENT_RTL)
	$(VERILATOR) --lint-only -Wall --top-module fragment_lane_reassembler -GLANES=1 -GFLOWS=1 \
		-GWINDOW=1 -GIN_BYTES=1 -GOUT_BYTES=1 $(FRAGMENT_RTL)

fragment-synth: | $(BUILD)
	$(YOSYS) -Q -q -l $(BUILD)/fragment-synth.log -m slang -p 'read_slang --top fragment_lane_reassembler $(FRAGMENT_RTL); synth -top fragment_lane_reassembler -noabc; check -assert; stat'

fragment-formal: | $(BUILD)
	cd formal && $(SBY) -f --prefix ../$(BUILD)/fragment-proof fragment.sby

$(BUILD)/fragment-wave.hex: $(FRAGMENT_MODELS) | $(BUILD)
	$(PYTHON) -B fragment_reassembly_vectors.py $@ --cycles 0

fragment-waveform: $(BUILD)/fragment-main.vvp $(BUILD)/fragment-wave.hex
	$(VVP) $< +tape=$(BUILD)/fragment-wave.hex +wave=$(BUILD)/fragment-bond.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/fragment-bond.vcd docs/fragment-waveform.svg \
		--start 9 --end 174 --title 'Fragment reassembly · Cross-lane fragments commit in sequence order' \
		--signal '$(FRAGMENT_TB).s_valid=Offered fragments (mask)' \
		--signal '$(FRAGMENT_TB).s_ready=Selected physical lane' \
		--signal '$(FRAGMENT_TB).report_valid=Fragment verdicts (mask)' \
		--signal '$(FRAGMENT_TB).report_status=Fragment status (packed)' \
		--signal '$(FRAGMENT_TB).complete_contexts=Complete contexts (mask)' \
		--signal '$(FRAGMENT_TB).expected_sequences=Next sequence (packed)' \
		--signal '$(FRAGMENT_TB).drop_valid=Skip command' \
		--signal '$(FRAGMENT_TB).d_valid=Skip receipt' \
		--signal '$(FRAGMENT_TB).d_status=Skip outcome' \
		--signal '$(FRAGMENT_TB).m_valid=Output valid' \
		--signal '$(FRAGMENT_TB).m_ready=Output ready' \
		--signal '$(FRAGMENT_TB).m_flow=Output flow' \
		--signal '$(FRAGMENT_TB).m_sequence=Output sequence' \
		--signal '$(FRAGMENT_TB).m_data=Output slice'

PATCH_RTL := patch_program_gearbox.sv $(SPLICE_RTL)
PATCH_TB := tb_patch_program_gearbox
PATCH_MATRIX := patch-main patch-fcs patch-byte
PATCH_MODELS := patch_program_vectors.py splice_vectors.py fcs_vectors.py
.PHONY: patch-test patch-lint patch-synth patch-formal patch-waveform $(PATCH_MATRIX)

test: patch-test
lint: patch-lint
synth: patch-synth
formal: patch-formal
waveform: patch-waveform

define patch_case
$(BUILD)/patch-$(1).vvp: $(PATCH_RTL) $(PATCH_TB).sv | $(BUILD)
	$(IVERILOG) -g2012 -s $(PATCH_TB) -P$(PATCH_TB).IN_BYTES=$(2) -P$(PATCH_TB).OUT_BYTES=$(3) \
		-P$(PATCH_TB).MAX_FRAME=$(4) -P$(PATCH_TB).MAX_PREFIX=$(5) -P$(PATCH_TB).PATCH_OPS=$(6) \
		-P$(PATCH_TB).INPUT_FCS=$(7) -o $$@ $$^

$(BUILD)/patch-$(1)/commands.txt: $(PATCH_MODELS) | $(BUILD)
	$(PYTHON) -B patch_program_vectors.py $(BUILD)/patch-$(1) --in-width $(2) --out-width $(3) \
		--capacity $(4) --prefix $(5) --operations $(6) $(8) --seed $(9)

patch-$(1): $(BUILD)/patch-$(1).vvp $(BUILD)/patch-$(1)/commands.txt
	$(VVP) $$< +vectors=$(BUILD)/patch-$(1)
endef

$(eval $(call patch_case,main,8,5,64,6,3,0,,10489))
$(eval $(call patch_case,fcs,3,7,31,3,3,1,--checked-fcs,10851))
$(eval $(call patch_case,byte,1,2,19,2,2,0,,11153))

$(BUILD)/patch-link.vvp: $(FRAGMENT_RTL) $(PATCH_RTL) tb_fragment_fcs_link.sv | $(BUILD)
	$(IVERILOG) -g2012 -s tb_fragment_fcs_link -Ptb_fragment_fcs_link.PATCH_PROGRAM=1 -o $@ $^

patch-test: $(PATCH_MATRIX) $(BUILD)/patch-link.vvp
	$(VVP) $(BUILD)/patch-link.vvp

patch-lint:
	$(VERILATOR) --lint-only -Wall --top-module patch_program_gearbox $(PATCH_RTL)
	$(VERILATOR) --lint-only -Wall --top-module patch_program_gearbox -GIN_BYTES=1 -GOUT_BYTES=2 \
		-GPATCH_OPS=1 -GINPUT_FCS=1 $(PATCH_RTL)

patch-synth: | $(BUILD)
	$(YOSYS) -Q -q -m slang -l $(BUILD)/patch-synth.log -p 'read_slang --top patch_program_gearbox $(PATCH_RTL); synth -top patch_program_gearbox -noabc; check -assert; stat'

patch-formal: | $(BUILD)
	cd formal && $(SBY) -f --prefix ../$(BUILD)/patch-proof patch_program.sby

$(BUILD)/patch-wave/commands.txt: $(PATCH_MODELS) | $(BUILD)
	$(PYTHON) -B patch_program_vectors.py $(BUILD)/patch-wave --frames 0

patch-waveform: $(BUILD)/patch-main.vvp $(BUILD)/patch-wave/commands.txt
	$(VVP) $< +vectors=$(BUILD)/patch-wave +wave=$(BUILD)/patch-program.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/patch-program.vcd docs/patch-program.svg \
		--start 25 --end 600 --title 'Sparse patch program · Only a checked bank reaches the output' \
		--signal '$(PATCH_TB).edit_valid=Descriptor valid' \
		--signal '$(PATCH_TB).s_valid=Input valid' \
		--signal '$(PATCH_TB).s_last=Input last' \
		--signal '$(PATCH_TB).report_valid=Verdict valid' \
		--signal '$(PATCH_TB).report_ready=Verdict ready' \
		--signal '$(PATCH_TB).report_status=Verdict status' \
		--signal '$(PATCH_TB).report_tag=Verdict tag' \
		--signal '$(PATCH_TB).dut.core.approved=Approved banks (mask)' \
		--signal '$(PATCH_TB).m_valid=Output valid' \
		--signal '$(PATCH_TB).m_ready=Output ready' \
		--signal '$(PATCH_TB).m_tag=Output tag' \
		--signal '$(PATCH_TB).m_data=Edited output slice'

EPOCH_BUILD := $(BUILD)/epoch
EPOCH_TOP := epoch_packet_gearbox
EPOCH_TB := tb_$(EPOCH_TOP)
EPOCH_RTL := $(shell cat rtl_epoch.f)
EPOCH_CASES := epoch-main epoch-reverse epoch-narrow
.PHONY: epoch-test epoch-lint epoch-synth epoch-formal epoch-waveform $(EPOCH_CASES)
test: epoch-test
lint: epoch-lint
synth: epoch-synth
formal: epoch-formal
waveform: epoch-waveform

define epoch_case
$(EPOCH_BUILD)/$(1).vvp: $(EPOCH_TB).sv $(EPOCH_RTL) rtl_epoch.f
	mkdir -p $(EPOCH_BUILD)
	$(IVERILOG) -g2012 -s $(EPOCH_TB) -P$(EPOCH_TB).IN_BYTES=$(2) -P$(EPOCH_TB).OUT_BYTES=$(3) \
		-P$(EPOCH_TB).MAX_FRAME=$(4) -P$(EPOCH_TB).SLOT_W=$(5) \
		-P$(EPOCH_TB).SOURCE_HALF=$(6) -P$(EPOCH_TB).DEST_HALF=$(7) -o $$@ -f rtl_epoch.f $$<

$(EPOCH_BUILD)/$(1).txt: epoch_packet_vectors.py
	mkdir -p $(EPOCH_BUILD)
	$(PYTHON) -B epoch_packet_vectors.py $$@ --input $(2) --width $(3) --capacity $(4) --seed $(8)

epoch-$(1): $(EPOCH_BUILD)/$(1).vvp $(EPOCH_BUILD)/$(1).txt
	$(VVP) $$< +vectors=$(EPOCH_BUILD)/$(1).txt
endef
$(eval $(call epoch_case,main,3,5,47,1,3,7,10927))
$(eval $(call epoch_case,reverse,7,3,29,2,8,3,10501))
$(eval $(call epoch_case,narrow,1,2,11,1,4,11,11002))

epoch-test: $(EPOCH_CASES)

epoch-lint:
	$(VERILATOR) --lint-only -Wall -Wno-SYNCASYNCNET --top-module $(EPOCH_TOP) -f rtl_epoch.f
	$(VERILATOR) --lint-only -Wall -Wno-SYNCASYNCNET --top-module $(EPOCH_TOP) -GIN_BYTES=1 \
		-GOUT_BYTES=2 -GMAX_FRAME=1 -GSLOT_W=1 -GEPOCH_W=1 -f rtl_epoch.f

epoch-synth:
	mkdir -p $(EPOCH_BUILD)
	$(YOSYS) -Q -q -T -m slang -l $(EPOCH_BUILD)/synth.log -p 'read_slang --top $(EPOCH_TOP) $(EPOCH_RTL); synth -top $(EPOCH_TOP) -noabc; check -assert; stat'

epoch-formal:
	mkdir -p $(EPOCH_BUILD)
	$(YOSYS) -Q -q -T -m slang -l $(EPOCH_BUILD)/formal.log -p 'read_slang --formal -D FORMAL_FRAME_CREDITS --top frame_credit_ledger frame_credit_ledger.sv; prep; memory_map; flatten; async2sync; chformal -lower; opt; sat -seq 18 -set-assumes -prove-asserts -verify'

epoch-waveform: $(EPOCH_BUILD)/main.vvp $(EPOCH_BUILD)/main.txt ../scripts/render_vcd_waveform.py
	$(VVP) $< +vectors=$(EPOCH_BUILD)/main.txt +wave=$(EPOCH_BUILD)/cdc.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(EPOCH_BUILD)/cdc.vcd docs/epoch-credit.svg \
		--start 2160 --end 2470 --title 'Day 10 · Slot credit returns only after the destination final transfer' \
		--signal '$(EPOCH_TB).m_valid=Destination word valid' \
		--signal '$(EPOCH_TB).m_ready=Destination ready' \
		--signal '$(EPOCH_TB).m_last=Destination last' \
		--signal '$(EPOCH_TB).credit_due=Final transfer awaiting credit' \
		--signal '$(EPOCH_TB).source_free_slots=Free packet slots in source domain' \
		--signal '$(EPOCH_TB).published_frames=Source committed descriptors'
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(EPOCH_BUILD)/cdc.vcd docs/epoch-fence.svg \
		--start 9360 --end 9970 --title 'Day 10 · Destination-only flush invalidates old packets and fences the next epoch' \
		--signal '$(EPOCH_TB).dest_flush=Destination flush request' \
		--signal '$(EPOCH_TB).source_up=Source admission enabled' \
		--signal '$(EPOCH_TB).dest_epoch_valid=Destination epoch notice valid' \
		--signal '$(EPOCH_TB).dest_epoch_ready=Destination epoch notice ready' \
		--signal '$(EPOCH_TB).dest_epoch=Destination epoch' \
		--signal '$(EPOCH_TB).m_valid=Destination packet valid' \
		--signal '$(EPOCH_TB).m_epoch=Packet epoch'
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(EPOCH_BUILD)/cdc.vcd docs/epoch-stopped-peer.svg \
		--start 10635 --end 11020 --title 'Day 10 · Source reset waits for a stopped destination clock' \
		--signal '$(EPOCH_TB).source_flush=Source flush request' \
		--signal '$(EPOCH_TB).dest_running=Destination clock enabled' \
		--signal '$(EPOCH_TB).dest_clk=Destination clock' \
		--signal '$(EPOCH_TB).report_valid=Source diagnostic valid' \
		--signal '$(EPOCH_TB).source_up=Source admission enabled' \
		--signal '$(EPOCH_TB).dest_epoch_valid=Destination epoch notice valid' \
		--signal '$(EPOCH_TB).dest_epoch=Destination epoch'
