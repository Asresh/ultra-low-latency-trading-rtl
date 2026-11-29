PYTHON ?= python3
IVERILOG ?= iverilog
VVP ?= vvp
VERILATOR ?= verilator
YOSYS ?= yosys
SBY ?= sby
SEED ?= 4101
BURSTS ?= 72
BUILD := build
RTL := $(shell cat rtl.f)
HEADERS := frontend_codes.svh frontend_words.svh routed_codes.svh
FLAGS := -g2012 -Wall -I.
UNITS := $(addprefix $(BUILD)/,tb_frontend_pair_ram.vvp tb_eth_packet_arbiter.vvp tb_eth_counter_bank.vvp tb_eth_config_csr.vvp tb_eth_reset_recovery.vvp)

.PHONY: all test test-main test-strict test-default test-units test-python test-replay test-arp test-route lint synth clean waveform-arp
all: test

test: test-main test-strict test-default test-units test-python test-replay test-arp test-route test-routed test-next-hop

test-main: $(BUILD)/tb_ethernet_udp_frontend.vvp
	$(PYTHON) -B net_scenarios.py --directory $(BUILD)/standard --seed $(SEED) --bursts $(BURSTS)
	$(VVP) $< +vectors=$(BUILD)/standard
	$(PYTHON) -B net_scenarios.py --directory $(BUILD)/another --seed 9717 --bursts $(BURSTS) --fault-samples 90
	$(VVP) $< +vectors=$(BUILD)/another

test-strict: $(BUILD)/strict.vvp
	$(PYTHON) -B net_scenarios.py --directory $(BUILD)/strict --seed 4414 --bursts 40 --strict-udp
	$(VVP) $< +vectors=$(BUILD)/strict

test-default: $(BUILD)/default.vvp
	$(PYTHON) -B net_scenarios.py --directory $(BUILD)/default --seed 9017 --bursts 40 --default-geometry
	$(VVP) $< +vectors=$(BUILD)/default

test-replay: $(BUILD)/tb_eth_capture_replay.vvp $(BUILD)/replay-strict.vvp
	$(PYTHON) -B capture_replay.py --synthetic --directory $(BUILD)/replay
	$(VVP) $(BUILD)/tb_eth_capture_replay.vvp +vectors=$(BUILD)/replay
	$(PYTHON) -B capture_replay.py --synthetic --strict --directory $(BUILD)/replay-strict
	$(VVP) $(BUILD)/replay-strict.vvp +vectors=$(BUILD)/replay-strict

test-python:
	$(PYTHON) -B -m unittest discover -q

test-units: $(UNITS)
	@set -e; for test in $(UNITS); do $(VVP) $$test; done

test-arp: $(BUILD)/tb_eth_arp_endpoint.vvp $(BUILD)/tb_eth_arp_deadline.vvp
	$(VVP) $< +capture=$(BUILD)/arp-capture.hex
	$(PYTHON) -B arp_reference.py $(BUILD)/arp-capture.hex
	$(VVP) $(BUILD)/tb_eth_arp_deadline.vvp

test-route: $(BUILD)/route-8.vvp $(BUILD)/route-11.vvp
	@set -e; for rows in 8 11; do \
		$(PYTHON) -B route_vectors.py $(BUILD)/route-$$rows.hex --rows $$rows --seed $$((40402+rows)); \
		$(VVP) $(BUILD)/route-$$rows.vvp +tape=$(BUILD)/route-$$rows.hex; \
	done

$(BUILD)/route-%.vvp: tb_eth_ipv4_route.sv eth_ipv4_route.sv
	mkdir -p $(BUILD)
	$(IVERILOG) $(FLAGS) -s tb_eth_ipv4_route -Ptb_eth_ipv4_route.ROWS=$* -o $@ eth_ipv4_route.sv $<

$(BUILD)/tb_%.vvp: tb_%.sv $(RTL) $(HEADERS) rtl.f
	mkdir -p $(BUILD)
	$(IVERILOG) $(FLAGS) -s tb_$* -o $@ -f rtl.f $<

$(BUILD)/strict.vvp: tb_ethernet_udp_frontend.sv $(RTL) $(HEADERS) rtl.f
	mkdir -p $(BUILD)
	$(IVERILOG) $(FLAGS) -DSTRICT_UDP -s tb_ethernet_udp_frontend -o $@ -f rtl.f $<

$(BUILD)/replay-strict.vvp: tb_eth_capture_replay.sv $(RTL) $(HEADERS) rtl.f
	mkdir -p $(BUILD)
	$(IVERILOG) $(FLAGS) -DSTRICT_UDP -s tb_eth_capture_replay -o $@ -f rtl.f $<

$(BUILD)/default.vvp: tb_ethernet_udp_frontend.sv $(RTL) $(HEADERS) rtl.f
	mkdir -p $(BUILD)
	$(IVERILOG) $(FLAGS) -DDEFAULT_GEOMETRY -s tb_ethernet_udp_frontend -o $@ -f rtl.f $<

lint: lint-routed
	$(VERILATOR) --lint-only --Wall -I. --top-module ethernet_udp_frontend -f rtl.f
	$(VERILATOR) --lint-only --Wall -I. --top-module eth_config_csr -f rtl.f
	$(VERILATOR) --lint-only --Wall -I. --top-module eth_arp_endpoint -f rtl.f
	$(VERILATOR) --lint-only --Wall -I. --top-module eth_ipv4_route -f rtl.f

synth: synth-routed
	mkdir -p $(BUILD)
	$(YOSYS) -ql $(BUILD)/synth.log -p 'read_verilog -sv -I. $(RTL); synth -top ethernet_udp_frontend -noabc; check -assert; stat; write_json $(BUILD)/frontend.json'
	$(YOSYS) -ql $(BUILD)/csr-synth.log -p 'read_verilog -sv eth_config_csr.sv; synth -top eth_config_csr -noabc; check -assert; stat'
	$(YOSYS) -ql $(BUILD)/arp-synth.log -p 'read_verilog -sv eth_arp_resolver.sv eth_arp_wire.sv eth_arp_endpoint.sv; synth -top eth_arp_endpoint -noabc; check -assert; stat'
	$(YOSYS) -ql $(BUILD)/route-synth.log -p 'read_verilog -sv eth_ipv4_route.sv; synth -top eth_ipv4_route -noabc; check -assert; stat'
	tail -n 23 $(BUILD)/synth.log

clean:
	rm -rf $(BUILD) __pycache__ obj_dir

.PHONY: waveform
waveform: $(BUILD)/tb_eth_packet_arbiter.vvp waveform-arp waveform-routed
	$(VVP) $< +wave=$(BUILD)/packet-arbiter.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/packet-arbiter.vcd waveform.svg \
		--start 20 --end 155 --title 'Ethernet TX · Packet lock during output backpressure' \
		--signal 'tb_eth_packet_arbiter.clk=Clock' \
		--signal 'tb_eth_packet_arbiter.in_valid=Lane valid mask' \
		--signal 'tb_eth_packet_arbiter.in_ready=Lane ready mask' \
		--signal 'tb_eth_packet_arbiter.out_valid=MAC valid' \
		--signal 'tb_eth_packet_arbiter.out_ready=MAC ready' \
		--signal 'tb_eth_packet_arbiter.out_lane=Selected lane' \
		--signal 'tb_eth_packet_arbiter.dut.locked=Packet locked' \
		--signal 'tb_eth_packet_arbiter.out_data=MAC beat'

waveform-arp: $(BUILD)/tb_eth_arp_endpoint.vvp
	$(VVP) $< +capture=$(BUILD)/arp-wave.hex +wave=$(BUILD)/arp.vcd
	$(PYTHON) -B arp_reference.py $(BUILD)/arp-wave.hex
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/arp.vcd arp-waveform.svg \
		--start 1370 --end 1785 --title 'ARP · A transmitted probe completes two waiting lookups' \
		--signal 'tb_eth_arp_endpoint.clk=Clock' \
		--signal 'tb_eth_arp_endpoint.m_mac_valid=MAC TX valid' \
		--signal 'tb_eth_arp_endpoint.m_mac_ready=MAC TX ready' \
		--signal 'tb_eth_arp_endpoint.m_mac_last=MAC TX last' \
		--signal 'tb_eth_arp_endpoint.probes_sent=Transmitted probes' \
		--signal 'tb_eth_arp_endpoint.replies_learned=Accepted neighbors' \
		--signal 'tb_eth_arp_endpoint.m_valid=Lookup result valid' \
		--signal 'tb_eth_arp_endpoint.m_ready=Lookup result ready' \
		--signal 'tb_eth_arp_endpoint.m_cookie=Completed cookie'

.PHONY: test-routed test-next-hop lint-routed synth-routed formal-routed waveform-routed

ROUTED_TB := tb_eth_routed_udp_frontend
ROUTED_SCOPE := $(ROUTED_TB)
HOP_PROFILES := 1 3 5

$(BUILD)/routed/permit.rule: routed_link_fixture.py arp_reference.py net_wire.py
	$(PYTHON) -B routed_link_fixture.py build $(BUILD)/routed

test-routed: $(BUILD)/$(ROUTED_TB).vvp $(BUILD)/routed/permit.rule
	$(VVP) $< +vectors=$(BUILD)/routed +capture=$(BUILD)/routed.trace
	$(PYTHON) -B routed_link_fixture.py audit $(BUILD)/routed $(BUILD)/routed.trace

$(BUILD)/next-hop-%.vvp: tb_eth_next_hop_pipeline.sv eth_next_hop_pipeline.sv eth_ipv4_route.sv
	mkdir -p $(BUILD)
	$(IVERILOG) $(FLAGS) -s tb_eth_next_hop_pipeline -Ptb_eth_next_hop_pipeline.SLOTS=$* -o $@ $^

$(BUILD)/next-hop-%/requests.hex: next_hop_vectors.py routed_link_fixture.py net_wire.py
	$(PYTHON) -B next_hop_vectors.py $(BUILD)/next-hop-$* --seed $$((43941+$*))

test-next-hop: $(foreach size,$(HOP_PROFILES),$(BUILD)/next-hop-$(size).vvp $(BUILD)/next-hop-$(size)/requests.hex)
	@set -e; for slots in $(HOP_PROFILES); do \
		$(VVP) $(BUILD)/next-hop-$$slots.vvp +vectors=$(BUILD)/next-hop-$$slots; \
	done

lint-routed:
	$(VERILATOR) --lint-only -Wall -I. --top-module eth_routed_udp_frontend -f rtl.f
	$(VERILATOR) --lint-only -Wall -I. --top-module eth_next_hop_pipeline -GSLOTS=3 -f rtl.f

synth-routed:
	mkdir -p $(BUILD)
	$(YOSYS) -Q -q -l $(BUILD)/routed-synth.log -m slang -p 'read_slang -I. --top eth_routed_udp_frontend -F rtl.f; synth -top eth_routed_udp_frontend -noabc; check -assert; stat'

formal-routed:
	cd formal && $(SBY) -f --prefix ../$(BUILD)/formal-routed routed_link.sby

waveform-routed: $(BUILD)/$(ROUTED_TB).vvp $(BUILD)/routed/permit.rule
	$(VVP) $< +vectors=$(BUILD)/routed +capture=$(BUILD)/routed-wave.trace +wave=$(BUILD)/routed.vcd
	$(PYTHON) -B routed_link_fixture.py audit $(BUILD)/routed $(BUILD)/routed-wave.trace
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/routed.vcd routed-waveform.svg \
		--start 335 --end 1330 --title 'Routed UDP · Multicast leaves while unicast resolves its neighbor' \
		--signal '$(ROUTED_SCOPE).mac_tx_valid=Physical transmit valid' \
		--signal '$(ROUTED_SCOPE).mac_tx_ready=Physical transmit ready' \
		--signal '$(ROUTED_SCOPE).mac_tx_source=Physical source' \
		--signal '$(ROUTED_SCOPE).dut.link.probes_sent=ARP probes sent' \
		--signal '$(ROUTED_SCOPE).mac_rx_valid=Physical receive valid' \
		--signal '$(ROUTED_SCOPE).dut.link.replies_ignored=ARP replies ignored' \
		--signal '$(ROUTED_SCOPE).dut.link.replies_learned=ARP replies learned' \
		--signal '$(ROUTED_SCOPE).tx_payload_ready=App payload ready lanes' \
		--signal '$(ROUTED_SCOPE).tx_status_valid=Datagram completion valid'

GATE_RTL := eth_gate_scheduler.sv eth_packet_arbiter.sv
GATE_TB := tb_eth_gate_scheduler
.PHONY: test-gate lint-gate synth-gate formal-gate waveform-gate

define gate_profile
$(BUILD)/gate-$(1).vvp: $(GATE_TB).sv $(GATE_RTL)
	mkdir -p $(BUILD)
	$(IVERILOG) $(FLAGS) -s $(GATE_TB) -P$(GATE_TB).PHASE_W=$(2) \
		-P$(GATE_TB).HIGH_BURST=$(3) -o $$@ $(GATE_RTL) $$<
$(BUILD)/gate-$(1).hex: gate_vectors.py net_wire.py
	mkdir -p $(BUILD)
	$(PYTHON) -B gate_vectors.py $$@ --width $(2) --burst $(3) --seed $(4)
.PHONY: gate-$(1)
gate-$(1): $(BUILD)/gate-$(1).vvp $(BUILD)/gate-$(1).hex
	$(VVP) $$< +tape=$(BUILD)/gate-$(1).hex
endef

$(eval $(call gate_profile,main,6,3,22404))
$(eval $(call gate_profile,wide,9,1,16714))
$(eval $(call gate_profile,default,16,7,53781))

test: test-gate
lint: lint-gate
synth: synth-gate
waveform: waveform-gate

test-gate: gate-main gate-wide gate-default

lint-gate:
	$(VERILATOR) --lint-only --Wall --top-module eth_gate_scheduler $(GATE_RTL)

synth-gate:
	mkdir -p $(BUILD)
	$(YOSYS) -Q -q -l $(BUILD)/gate-synth.log -p 'read_verilog -sv $(GATE_RTL); synth -top eth_gate_scheduler -noabc; check -assert; stat'

formal-gate:
	mkdir -p $(BUILD)
	cd formal && $(SBY) -f --prefix ../$(BUILD)/formal-gate gate_scheduler.sby

waveform-gate: $(BUILD)/gate-main.vvp $(BUILD)/gate-main.hex
	$(VVP) $< +tape=$(BUILD)/gate-main.hex +wave=$(BUILD)/scheduled-gate.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/scheduled-gate.vcd gate-waveform.svg \
		--start 27 --end 342 --title 'Scheduled MAC · A stalled frame retains its launch window and lane' \
		--signal '$(GATE_TB).clk=Clock' --signal '$(GATE_TB).phase=Window phase' \
		--signal '$(GATE_TB).cfg_valid=Config offered' --signal '$(GATE_TB).cfg_ready=Config ready' \
		--signal '$(GATE_TB).cfg_error=Invalid schedule' \
		--signal '$(GATE_TB).s_valid=Input offers' --signal '$(GATE_TB).m_valid=MAC valid' \
		--signal '$(GATE_TB).m_ready=MAC ready' --signal '$(GATE_TB).m_lane=MAC owner' \
		--signal '$(GATE_TB).overrun=Late finish lane'

INGRESS_RTL := $(shell cat rtl_ingress.f)
INGRESS_BUILD := $(BUILD)/ingress
INGRESS_TB := tb_eth_queued_routed
.PHONY: test-ingress lint-ingress synth-ingress formal-ingress waveform-ingress
test: test-ingress
lint: lint-ingress
synth: synth-ingress
waveform: waveform-ingress

$(INGRESS_BUILD)/native.vvp: $(INGRESS_TB).sv $(RTL) $(INGRESS_RTL) $(HEADERS) rtl.f rtl_ingress.f
	mkdir -p $(INGRESS_BUILD)
	$(IVERILOG) $(FLAGS) -s $(INGRESS_TB) -o $@ -f rtl.f -f rtl_ingress.f $<

test-ingress: $(INGRESS_BUILD)/native.vvp
	$(PYTHON) -B queued_routed_fixture.py generate $(INGRESS_BUILD)/native
	$(VVP) $< +vectors=$(INGRESS_BUILD)/native
	$(PYTHON) -B queued_routed_fixture.py check $(INGRESS_BUILD)/native
	$(PYTHON) -B verify_ingress_cycles.py --build $(INGRESS_BUILD)/cycles --iverilog "$(IVERILOG)" --vvp "$(VVP)"

lint-ingress:
	$(VERILATOR) --lint-only --Wall -I. --top-module eth_queued_routed_frontend -f rtl.f -f rtl_ingress.f
	$(VERILATOR) --lint-only --Wall -I. --top-module eth_ingress_queues -GCLASSES=1 -GDEPTH=1 -GMAX_PAYLOAD=9 -GTOKEN_W=5 -GCOUNTER_W=5 -f rtl_ingress.f

synth-ingress:
	mkdir -p $(INGRESS_BUILD)
	$(YOSYS) -Q -q -T -m slang -l $(INGRESS_BUILD)/queued-synth.log -p 'read_slang -I. --top eth_queued_routed_frontend -G CLASSES=3 -G CLASS_DEPTH=2 -G MAX_FRAME=256 -G MAX_PAYLOAD=96 -G ROUTE_ROWS=3 $(RTL) $(INGRESS_RTL); synth -top eth_queued_routed_frontend -noabc; check -assert; stat'

formal-ingress:
	mkdir -p $(INGRESS_BUILD)
	$(YOSYS) -Q -q -T -m slang -l $(INGRESS_BUILD)/formal.log -p 'read_slang -I. --formal -D FORMAL_INGRESS_QUEUES --top eth_ingress_queues -G CLASSES=2 -G DEPTH=1 -G MAX_PAYLOAD=9 -G TOKEN_W=5 -G COUNTER_W=6 eth_ingress_class_fifo.sv eth_ingress_queues.sv; prep; memory_map; flatten; async2sync; chformal -lower; opt; sat -seq 12 -set-assumes -prove-asserts -verify'

waveform-ingress: $(INGRESS_BUILD)/native.vvp ../scripts/render_vcd_waveform.py
	$(PYTHON) -B queued_routed_fixture.py generate $(INGRESS_BUILD)/wave
	$(VVP) $< +vectors=$(INGRESS_BUILD)/wave +waves=$(INGRESS_BUILD)/wave/receive.vcd
	$(PYTHON) -B queued_routed_fixture.py check $(INGRESS_BUILD)/wave
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(INGRESS_BUILD)/wave/receive.vcd ingress-classes-waveform.svg \
		--start 550 --end 1900 --title 'Day 04 · Bulk overflow leaves a peer UDP class available' \
		--signal '$(INGRESS_TB).admission_event=Whole-frame disposition' \
		--signal '$(INGRESS_TB).observed_id=Completed IPv4 ID' \
		--signal '$(INGRESS_TB).admission_result=Admission result' \
		--signal '$(INGRESS_TB).bulk_occupancy=Bulk occupancy' \
		--signal '$(INGRESS_TB).rx_info_ready=Class metadata ready' \
		--signal '$(INGRESS_TB).rx_info_valid=Class metadata valid' \
		--signal '$(INGRESS_TB).rx_payload_valid=Class payload valid'
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(INGRESS_BUILD)/wave/receive.vcd ingress-meter-waveform.svg \
		--start 1740 --end 3250 --title 'Day 04 · Packet and byte credits meter validated UDP frames' \
		--signal '$(INGRESS_TB).admission_event=Whole-frame disposition' \
		--signal '$(INGRESS_TB).observed_id=Completed IPv4 ID' \
		--signal '$(INGRESS_TB).admission_result=Admission result' \
		--signal '$(INGRESS_TB).packet_credits=Packet credits' \
		--signal '$(INGRESS_TB).byte_credits=Byte credits' \
		--signal '$(INGRESS_TB).meter_tick=Refill tick' \
		--signal '$(INGRESS_TB).rx_payload_valid=Class payload valid'

IPV6_BUILD := $(BUILD)/ipv6
IPV6_TOP := eth_ipv6_udp_rx
IPV6_TB := tb_$(IPV6_TOP)
IPV6_RTL := $(shell cat rtl_ipv6.f)
IPV6_HEADERS := frontend_codes.svh frontend_words.svh ipv6_rx_codes.svh
.PHONY: test-ipv6 lint-ipv6 synth-ipv6 formal-ipv6 waveform-ipv6
test: test-ipv6
lint: lint-ipv6
synth: synth-ipv6

$(IPV6_BUILD)/tb.vvp: $(IPV6_TB).sv $(IPV6_RTL) $(IPV6_HEADERS) rtl_ipv6.f
	mkdir -p $(IPV6_BUILD)
	$(IVERILOG) $(FLAGS) -s $(IPV6_TB) -o $@ -f rtl_ipv6.f $<

$(IPV6_BUILD)/vectors.txt: ipv6_rx_vectors.py
	mkdir -p $(IPV6_BUILD)
	$(PYTHON) -B $< $@

test-ipv6: $(IPV6_BUILD)/tb.vvp $(IPV6_BUILD)/vectors.txt
	$(VVP) $(IPV6_BUILD)/tb.vvp +vectors=$(IPV6_BUILD)/vectors.txt

lint-ipv6:
	$(VERILATOR) --lint-only --Wall -I. --top-module $(IPV6_TOP) -f rtl_ipv6.f
	$(VERILATOR) --lint-only --Wall -I. --top-module $(IPV6_TOP) -GMAX_FRAME=64 -GMAX_EXT_BYTES=0 -f rtl_ipv6.f

synth-ipv6:
	mkdir -p $(IPV6_BUILD)
	$(YOSYS) -Q -q -T -m slang -l $(IPV6_BUILD)/synth.log -p 'read_slang -I. --top $(IPV6_TOP) $(IPV6_RTL); synth -top $(IPV6_TOP) -noabc; check -assert; stat'

formal-ipv6:
	mkdir -p $(IPV6_BUILD)
	$(YOSYS) -Q -q -T -m slang -l $(IPV6_BUILD)/formal.log -p 'read_slang --formal -D FORMAL_IPV6_RX -I. --top $(IPV6_TOP) -G MAX_FRAME=64 -G MAX_EXT_BYTES=16 $(IPV6_RTL); prep; memory_map; flatten; async2sync; chformal -lower; opt; sat -seq 24 -set-assumes -prove-asserts -verify'
	$(YOSYS) -Q -q -T -m slang -l $(IPV6_BUILD)/formal-parser.log -p 'read_slang --formal -D FORMAL_IPV6_RX -I. --top eth_ipv6_rx_bank -G MAX_FRAME=80 -G MAX_EXT_BYTES=16 frontend_pair_ram.sv eth_ipv6_rx_bank.sv; prep; memory_map; flatten; async2sync; chformal -lower; opt; sat -seq 30 -set-assumes -prove-asserts -verify'

waveform-ipv6: $(IPV6_BUILD)/tb.vvp $(IPV6_BUILD)/vectors.txt ../scripts/render_vcd_waveform.py
	$(VVP) $(IPV6_BUILD)/tb.vvp +vectors=$(IPV6_BUILD)/vectors.txt +waves=$(IPV6_BUILD)/native.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(IPV6_BUILD)/native.vcd ipv6-ownership-waveform.svg \
		--start 100 --end 1080 --title 'Day 04 · Two owned IPv6 frames wait for ordered retirement' \
		--signal '$(IPV6_TB).mac_last=MAC last beat' \
		--signal '$(IPV6_TB).mac_ready=MAC ready' \
		--signal '$(IPV6_TB).info_valid=Report valid' \
		--signal '$(IPV6_TB).info_ready=Report ready' \
		--signal '$(IPV6_TB).vlan_depth=VLAN depth' \
		--signal '$(IPV6_TB).extensions=Option header bytes' \
		--signal '$(IPV6_TB).payload_valid=Application valid' \
		--signal '$(IPV6_TB).payload_ready=Application ready'
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(IPV6_BUILD)/native.vcd ipv6-validation-waveform.svg \
		--start 1065 --end 1810 --title 'Day 04 · A bad UDP checksum never releases application bytes' \
		--signal '$(IPV6_TB).mac_last=MAC last beat' \
		--signal '$(IPV6_TB).extensions=Option header bytes' \
		--signal '$(IPV6_TB).reason=Report disposition' \
		--signal '$(IPV6_TB).info_valid=Report valid' \
		--signal '$(IPV6_TB).reported=Accepted reports' \
		--signal '$(IPV6_TB).payload_valid=Application valid' \
		--signal '$(IPV6_TB).payload_last=Application last'

DUAL_BUILD := $(BUILD)/dual
DUAL_TOP := eth_dual_udp_ingress
DUAL_RTL := $(shell cat rtl_dual.f)
DUAL_NATIVE := tb_$(DUAL_TOP)
DUAL_RULE_CASES := dual-rules-5 dual-rules-8
.PHONY: test-dual lint-dual synth-dual formal-dual waveform-dual $(DUAL_RULE_CASES)
test: test-dual
lint: lint-dual
synth: synth-dual

$(DUAL_BUILD)/native.vvp: $(DUAL_NATIVE).sv $(DUAL_RTL) $(IPV6_HEADERS) rtl_dual.f
	mkdir -p $(DUAL_BUILD)
	$(IVERILOG) $(FLAGS) -s $(DUAL_NATIVE) -o $@ -f rtl_dual.f $<

$(DUAL_BUILD)/macs.txt: dual_udp_vectors.py dual_flow_policy.py net_wire.py ipv6_rx_vectors.py
	mkdir -p $(DUAL_BUILD)
	$(PYTHON) -B $< $@

$(DUAL_BUILD)/rules-%.vvp: tb_eth_ip_flow_rules.sv eth_ip_flow_rules.sv
	mkdir -p $(DUAL_BUILD)
	$(IVERILOG) $(FLAGS) -s tb_eth_ip_flow_rules -Ptb_eth_ip_flow_rules.ROWS=$* \
		-Ptb_eth_ip_flow_rules.QUEUES=$(if $(filter 5,$*),7,8) -o $@ $^

$(DUAL_RULE_CASES): dual-rules-%: $(DUAL_BUILD)/rules-%.vvp
	$(PYTHON) -B dual_policy_cycles.py $(DUAL_BUILD)/rules-$*.txt --rows $* \
		--queues $(if $(filter 5,$*),7,8) --seed $$((4177+$*))
	$(VVP) $< +vectors=$(DUAL_BUILD)/rules-$*.txt

test-dual: $(DUAL_RULE_CASES) $(DUAL_BUILD)/native.vvp $(DUAL_BUILD)/macs.txt
	$(VVP) $(DUAL_BUILD)/native.vvp +vectors=$(DUAL_BUILD)/macs.txt

lint-dual:
	$(VERILATOR) --lint-only --Wall -I. --top-module $(DUAL_TOP) -f rtl_dual.f
	$(VERILATOR) --lint-only --Wall --top-module eth_ip_flow_rules -GROWS=1 -GQUEUES=16 -GEPOCH_W=1 eth_ip_flow_rules.sv

synth-dual:
	mkdir -p $(DUAL_BUILD)
	$(YOSYS) -Q -q -T -m slang -l $(DUAL_BUILD)/synth.log -p 'read_slang -I. --top $(DUAL_TOP) $(DUAL_RTL); synth -top $(DUAL_TOP) -noabc; check -assert; stat'

formal-dual:
	mkdir -p $(DUAL_BUILD)
	$(YOSYS) -Q -q -T -m slang -l $(DUAL_BUILD)/formal.log -p 'read_slang --formal -D FORMAL_DUAL_FLOW --top eth_ip_flow_rules -G ROWS=2 -G QUEUES=4 -G EPOCH_W=2 eth_ip_flow_rules.sv; prep; memory_map; flatten; async2sync; chformal -lower; opt; sat -seq 12 -set-assumes -prove-asserts -verify'

waveform-dual: $(DUAL_BUILD)/native.vvp $(DUAL_BUILD)/macs.txt ../scripts/render_vcd_waveform.py
	$(VVP) $(DUAL_BUILD)/native.vvp +vectors=$(DUAL_BUILD)/macs.txt +wave=$(DUAL_BUILD)/native.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(DUAL_BUILD)/native.vcd dual-policy-epoch-waveform.svg \
		--start 540 --end 1490 --title 'Day 04 · A held IPv4 report keeps its policy while IPv6 selects the next epoch' \
		--signal '$(DUAL_NATIVE).commit_valid=Policy commit valid' \
		--signal '$(DUAL_NATIVE).active_epoch=Active policy epoch' \
		--signal '$(DUAL_NATIVE).info_epoch=Held report epoch' \
		--signal '$(DUAL_NATIVE).info_ipv6=Selected report family' \
		--signal '$(DUAL_NATIVE).info_queue=Selected queue' \
		--signal '$(DUAL_NATIVE).info_valid=Report valid' \
		--signal '$(DUAL_NATIVE).info_ready=Report ready' \
		--signal '$(DUAL_NATIVE).payload_valid=Application payload valid'
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(DUAL_BUILD)/native.vcd dual-policy-drop-waveform.svg \
		--start 2380 --end 2980 --title 'Day 04 · A source-specific deny discards payload while the neighboring VLAN is admitted' \
		--signal '$(DUAL_NATIVE).info_reason=Ingress disposition' \
		--signal '$(DUAL_NATIVE).info_rule=Selected policy row' \
		--signal '$(DUAL_NATIVE).info_queue=Selected queue' \
		--signal '$(DUAL_NATIVE).info_valid=Report valid' \
		--signal '$(DUAL_NATIVE).info_ready=Report ready' \
		--signal '$(DUAL_NATIVE).denied_payload_drained=Denied payload consumed internally' \
		--signal '$(DUAL_NATIVE).payload_valid=Application payload valid'
