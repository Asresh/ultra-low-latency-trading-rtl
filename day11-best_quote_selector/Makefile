PYTHON ?= python3
IVERILOG ?= iverilog
VVP ?= vvp
VERILATOR ?= verilator
YOSYS ?= yosys
SBY ?= sby
TOP = best_quote_selector
SOURCES = $(shell cat rtl.f)
BBO_SOURCES = quote_store_engine.sv quote_store.sv quote_reduce_side.sv quote_bbo.sv best_quote_selector.sv
PROFILES = default solo odd wide
IMAGES = $(addprefix build/,$(addsuffix .vvp,$(PROFILES)))

.PHONY: test test-rtl test-python lint synth clean

test: test-python test-rtl

test-python:
	$(PYTHON) -B -m unittest discover -v

build:
	mkdir -p $@

build/%.vvp: $(SOURCES) quote_codes.svh tb_best_quote_selector.sv quote_schema.py quote_tool.py | build
	$(IVERILOG) -g2012 -s tb_best_quote_selector `$(PYTHON) -B quote_tool.py parameters --profile $*` -o $@ -c rtl.f tb_best_quote_selector.sv

build/rank.vvp: quote_reduce_side.sv tb_quote_reduce_side.sv | build
	$(IVERILOG) -g2012 -s tb_quote_reduce_side -o $@ $^

test-rtl: $(IMAGES) build/rank.vvp
	$(VVP) build/rank.vvp
	@set -e; for profile in $(PROFILES); do \
		$(PYTHON) -B quote_tool.py regress --profile "$$profile" --image "build/$$profile.vvp" --vvp "$(VVP)" --output "build/regression/$$profile"; \
	done

lint:
	$(VERILATOR) --lint-only -Wall --top-module $(TOP) -f rtl.f
	$(VERILATOR) --lint-only -Wall --top-module $(TOP) -GINSTRUMENTS=1 -GVENUES=1 -f rtl.f

synth: | build
	$(YOSYS) -Q -l build/synth.log -p 'read_verilog -sv $(BBO_SOURCES); hierarchy -check -top $(TOP); synth -top $(TOP) -noabc; check -assert; stat'

clean:
	rm -rf build obj_dir

.PHONY: formal

formal: | build
	$(YOSYS) -Q -q -l build/formal-rank.log -p 'read_verilog -formal -sv quote_reduce_side.sv tb_quote_rank_formal.sv; hierarchy -check -top formal_quote_rank; proc; flatten; chformal -lower; opt; sat -prove-asserts -verify'
	$(YOSYS) -Q -q -l build/formal-flow.log -p 'read_verilog -formal -sv $(BBO_SOURCES) tb_quote_flow_formal.sv; hierarchy -check -top formal_quote_flow; proc; flatten; memory_map; async2sync; chformal -lower; opt; sat -seq 7 -set-at 1 rst 1 -prove-asserts -verify'

.PHONY: demo

test: demo

demo: build/default.vvp
	$(PYTHON) -B quote_demo.py --image build/default.vvp --vvp "$(VVP)"

.PHONY: waveform

waveform: build/default.vvp ../scripts/render_vcd_waveform.py
	$(PYTHON) -B quote_demo.py --image $< --output build/waveform --vvp "$(VVP)" --waveform build/best_quote_selector.vcd
	mkdir -p docs
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/best_quote_selector.vcd docs/waveform.svg \
		--start 8 --end 49 --title 'Day 11 · Quote updates and a crossed market' \
		--signal 'tb_best_quote_selector.clk=Clock' \
		--signal 'tb_best_quote_selector.cmd_valid=Update valid' \
		--signal 'tb_best_quote_selector.query_valid=Query valid' \
		--signal 'tb_best_quote_selector.result_valid=Result valid' \
		--signal 'tb_best_quote_selector.result_tag=Query tag' \
		--signal 'tb_best_quote_selector.result_state=Market state' \
		--signal 'tb_best_quote_selector.result_bid_price=Best bid' \
		--signal 'tb_best_quote_selector.result_ask_price=Best ask' \
		--signal 'tb_best_quote_selector.result_spread=Signed spread bits'

.PHONY: test-sweep lint-sweep synth-sweep sweep-waveform

SWEEP_SOURCES = quote_store_engine.sv quote_store.sv quote_fee_policy.sv quote_sweep_plan.sv quote_sweep_selector.sv
SWEEP_IMAGES = $(addprefix build/sweep-,$(addsuffix .vvp,$(PROFILES)))
SWEEP_TESTS = $(addprefix test-sweep-,$(PROFILES))
.PHONY: $(SWEEP_TESTS)

test: test-sweep
lint: lint-sweep
synth: synth-sweep
waveform: sweep-waveform

test-sweep: $(SWEEP_TESTS)

$(SWEEP_TESTS): test-sweep-%: build/sweep-%.vvp
	$(PYTHON) -B quote_sweep_vectors.py --profile $* --image $< --output build/sweep-$* --vvp "$(VVP)"

$(SWEEP_IMAGES): build/sweep-%.vvp: $(SWEEP_SOURCES) quote_codes.svh quote_sweep_codes.svh tb_quote_sweep_selector.sv | build
	@set -e; params=$$($(PYTHON) -B quote_tool.py parameters --profile $*); \
	params=$$(printf '%s\n' "$$params" | sed 's/tb_best_quote_selector/tb_quote_sweep_selector/g'); \
	$(IVERILOG) -g2012 -s tb_quote_sweep_selector $$params -o $@ $(SWEEP_SOURCES) tb_quote_sweep_selector.sv

lint-sweep:
	$(VERILATOR) --lint-only -Wall --top-module quote_sweep_selector $(SWEEP_SOURCES)
	$(VERILATOR) --lint-only -Wall --top-module quote_sweep_selector -GINSTRUMENTS=1 -GVENUES=1 $(SWEEP_SOURCES)

synth-sweep: | build
	$(YOSYS) -Q -q -l build/sweep-synth.log -p 'read_verilog -sv $(SWEEP_SOURCES); hierarchy -check -top quote_sweep_selector; synth -top quote_sweep_selector -noabc; check -assert; stat'

sweep-waveform: build/sweep-default.vvp ../scripts/render_vcd_waveform.py
	$(PYTHON) -B quote_sweep_vectors.py --profile default --image $< --output build/sweep-demo --vvp "$(VVP)" --demo --waveform build/sweep-demo.vcd
	mkdir -p docs
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/sweep-demo.vcd docs/sweep-waveform.svg \
		--start 14 --end 113 --title 'Fee-aware sweep captures quotes and policy before the commit edge' \
		--signal 'tb_quote_sweep_selector.commit_valid=Policy commit' \
		--signal 'tb_quote_sweep_selector.policy_epoch=Active policy epoch' \
		--signal 'tb_quote_sweep_selector.query_valid=Query valid' \
		--signal 'tb_quote_sweep_selector.result_ready=Result ready' \
		--signal 'tb_quote_sweep_selector.result_valid=Result valid' \
		--signal 'tb_quote_sweep_selector.result_epoch=Sampled epoch' \
		--signal 'tb_quote_sweep_selector.result_status=Outcome' \
		--signal 'tb_quote_sweep_selector.first_venue=First child venue' \
		--signal 'tb_quote_sweep_selector.result_quantity=Planned quantity'

.PHONY: test-reservation lint-reservation synth-reservation formal-reservation reservation-waveform

RESERVATION_TOP := quote_reserved_sweep
RESERVATION_TB := tb_quote_reserved_sweep
RESERVATION_TESTS := $(addprefix test-reservation-,$(PROFILES))
RESERVATION_IMAGES := $(addprefix build/reservation-,$(addsuffix .vvp,$(PROFILES)))
RESERVATION_SLOTS_default := 3
RESERVATION_SLOTS_solo := 1
RESERVATION_SLOTS_odd := 3
RESERVATION_SLOTS_wide := 5
RESERVATION_EDGES ?= 2200

.PHONY: $(RESERVATION_TESTS)

test: test-reservation
lint: lint-reservation
synth: synth-reservation
formal: formal-reservation
waveform: reservation-waveform

test-reservation: $(RESERVATION_TESTS)

$(RESERVATION_TESTS): test-reservation-%: build/reservation-%.vvp
	$(PYTHON) -B quote_reservation_vectors.py --profile $* --image $< \
		--output build/reservation-$* --vvp "$(VVP)" --cycles $(RESERVATION_EDGES)

$(RESERVATION_IMAGES): build/reservation-%.vvp: $(SOURCES) quote_codes.svh quote_sweep_codes.svh $(RESERVATION_TB).sv | build
	@set -e; params=$$($(PYTHON) -B quote_tool.py parameters --profile $*); \
	params=$$(printf '%s\n' "$$params" | sed 's/tb_best_quote_selector/tb_quote_reserved_sweep/g'); \
	$(IVERILOG) -g2012 -s $(RESERVATION_TB) $$params -P$(RESERVATION_TB).RES_SLOTS=$(RESERVATION_SLOTS_$*) \
		-o $@ -c rtl.f $(RESERVATION_TB).sv

lint-reservation:
	$(VERILATOR) --lint-only -Wall --top-module $(RESERVATION_TOP) -f rtl.f
	$(VERILATOR) --lint-only -Wall --top-module $(RESERVATION_TOP) -GINSTRUMENTS=1 -GVENUES=1 -GRES_SLOTS=1 -f rtl.f

synth-reservation: | build
	$(YOSYS) -Q -q -m slang -l build/reservation-synth.log -p 'read_slang --top $(RESERVATION_TOP) $(SOURCES); synth -top $(RESERVATION_TOP) -noabc; check -assert; stat'

formal-reservation: | build
	$(YOSYS) -Q -q -m slang -l build/reservation-formal.log -p 'read_slang --formal -D FORMAL --top quote_reservation_ledger -G SLOTS=2 -G INSTRUMENTS=1 -G VENUES=2 -G QTY_W=3 -G TIME_W=4 -G TAG_W=2 -G TOKEN_W=2 -G CHILD_W=3 quote_reservation_ledger.sv; prep; memory_map; flatten; async2sync; chformal -lower; opt; sat -seq 12 -set-at 1 rst 1 -prove-asserts -verify'

reservation-waveform: build/reservation-default.vvp ../scripts/render_vcd_waveform.py
	$(PYTHON) -B quote_reservation_vectors.py --profile default --image $< --output build/reservation-demo \
		--vvp "$(VVP)" --demo --waveform build/reservation-demo/dispatch.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/reservation-demo/dispatch.vcd docs/reservation-waveform.svg \
		--start 18 --end 126 --title 'A same-edge quote replacement revokes a whole reserved dispatch' \
		--signal 'tb_quote_reserved_sweep.result_valid=Reservation result' \
		--signal 'tb_quote_reserved_sweep.result_quantity=Reserved shares' \
		--signal 'tb_quote_reserved_sweep.reservation_count=Live tokens' \
		--signal 'tb_quote_reserved_sweep.cmd_valid=Quote update' \
		--signal 'tb_quote_reserved_sweep.grant_valid=Grant valid' \
		--signal 'tb_quote_reserved_sweep.grant_ready=Dispatch ready' \
		--signal 'tb_quote_reserved_sweep.grant_applicable=Grant applicable' \
		--signal 'tb_quote_reserved_sweep.dispatched_total=Dispatched bundles' \
		--signal 'tb_quote_reserved_sweep.revoked_grants=Revoked grants'

CHILD_TOP := quote_child_coordinator
CHILD_TB := tb_quote_child_coordinator
CHILD_PROFILES := child-1 child-3 child-4
.PHONY: test-child lint-child synth-child formal-child child-waveform $(CHILD_PROFILES)

test: test-child
lint: lint-child
synth: synth-child
formal: formal-child
waveform: child-waveform

define child_case
build/child-$(1).vvp: $(CHILD_TOP).sv $(CHILD_TB).sv | build
	$(IVERILOG) -g2012 -s $(CHILD_TB) -P$(CHILD_TB).VENUES=$(1) -P$(CHILD_TB).BUNDLES=$(2) -o $$@ $$^

child-$(1): build/child-$(1).vvp
	$(PYTHON) -B quote_child_vectors.py build/child-$(1).txt --venues $(1) --bundles $(2) --seed $(3)
	$(VVP) $$< +vectors=build/child-$(1).txt
endef

$(eval $(call child_case,1,2,11711))
$(eval $(call child_case,3,3,11431))
$(eval $(call child_case,4,4,11361))

build/child-link.vvp: tb_quote_child_link.sv $(SOURCES) rtl.f | build
	$(IVERILOG) -g2012 -I. -s tb_quote_child_link -o $@ -f rtl.f tb_quote_child_link.sv

test-child: $(CHILD_PROFILES) build/child-link.vvp
	$(VVP) build/child-link.vvp

lint-child:
	$(VERILATOR) --lint-only -Wall --top-module $(CHILD_TOP) $(CHILD_TOP).sv
	$(VERILATOR) --lint-only -Wall --top-module $(CHILD_TOP) -GVENUES=1 -GBUNDLES=1 -GRES_SLOTS=1 $(CHILD_TOP).sv

synth-child: | build
	$(YOSYS) -Q -q -m slang -l build/child-synth.log -p 'read_slang --top $(CHILD_TOP) $(CHILD_TOP).sv; synth -top $(CHILD_TOP) -noabc; check -assert; stat'

formal-child: | build
	$(SBY) -f --prefix build/child-formal child.sby

child-waveform: build/child-3.vvp
	$(PYTHON) -B quote_child_vectors.py build/child-wave.txt --cycles 0
	$(VVP) $< +vectors=build/child-wave.txt +waves=build/child-wave.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/child-wave.vcd docs/child-waveform.svg \
		--start 7 --end 53 --title 'A late venue proof resolves one child while a held sibling expires' \
		--signal '$(CHILD_TB).clk=Reference clock' \
		--signal '$(CHILD_TB).grant_valid=Grant valid' --signal '$(CHILD_TB).tx_valid=Venue offers' \
		--signal '$(CHILD_TB).tx_applicable=Applicable offers' --signal '$(CHILD_TB).tx_fire=Venue handoffs' \
		--signal '$(CHILD_TB).e_valid=Venue proof' --signal '$(CHILD_TB).e_operation=Proof operation' \
		--signal '$(CHILD_TB).venue_uncertain=Uncertain venues' --signal '$(CHILD_TB).parent_valid=Parent result' \
		--signal '$(CHILD_TB).parent_ready=Parent ready' \
		--signal '$(CHILD_TB).parent_filled=Parent filled' --signal '$(CHILD_TB).parent_expired=Parent expired'

VENUE_EPOCH := quote_venue_epoch_selector
VENUE_EPOCH_TB := tb_quote_venue_epoch_selector
VENUE_EPOCH_RTL := quote_venue_epoch_store.sv quote_reduce_side.sv quote_bbo.sv $(VENUE_EPOCH).sv
VENUE_EPOCH_CASES := epoch-default epoch-solo epoch-odd
VENUE_EPOCH_SEED ?= 211117
VENUE_EPOCH_CYCLES ?= 1800

.PHONY: test-venue-epoch lint-venue-epoch synth-venue-epoch formal-venue-epoch venue-epoch-waveform $(VENUE_EPOCH_CASES)
test: test-venue-epoch
lint: lint-venue-epoch
synth: synth-venue-epoch
formal: formal-venue-epoch
waveform: venue-epoch-waveform

test-venue-epoch: $(VENUE_EPOCH_CASES)

define venue_epoch_case
build/epoch-$(1).vvp: $(VENUE_EPOCH_RTL) $(VENUE_EPOCH_TB).sv quote_codes.svh | build
	$(IVERILOG) -g2012 -I. -s $(VENUE_EPOCH_TB) -P$(VENUE_EPOCH_TB).INSTRUMENTS=$(2) \
		-P$(VENUE_EPOCH_TB).VENUES=$(3) -o $$@ $(VENUE_EPOCH_RTL) $(VENUE_EPOCH_TB).sv

epoch-$(1): build/epoch-$(1).vvp
	$(PYTHON) -B quote_venue_epoch_vectors.py build/epoch-$(1).hex --instruments $(2) --venues $(3) \
		--seed $(VENUE_EPOCH_SEED) --cycles $(VENUE_EPOCH_CYCLES)
	$(VVP) $$< +vectors=build/epoch-$(1).hex
endef

$(eval $(call venue_epoch_case,default,4,4))
$(eval $(call venue_epoch_case,solo,1,1))
$(eval $(call venue_epoch_case,odd,3,5))

lint-venue-epoch:
	$(VERILATOR) --lint-only -Wall --top-module $(VENUE_EPOCH) $(VENUE_EPOCH_RTL)
	$(VERILATOR) --lint-only -Wall --top-module $(VENUE_EPOCH) -GINSTRUMENTS=1 -GVENUES=1 $(VENUE_EPOCH_RTL)

synth-venue-epoch: | build
	$(YOSYS) -Q -q -m slang -l build/venue-epoch-synth.log -p 'read_slang --top $(VENUE_EPOCH) $(VENUE_EPOCH_RTL); synth -top $(VENUE_EPOCH) -noabc; check -assert; stat'

formal-venue-epoch: | build
	$(SBY) -f --prefix build/venue-epoch-formal venue_epoch.sby

venue-epoch-waveform: build/epoch-default.vvp
	$(PYTHON) -B quote_venue_epoch_vectors.py build/epoch-wave.hex --instruments 4 --venues 4 --cycles 0
	$(VVP) $< +vectors=build/epoch-wave.hex +wave=build/venue-epoch.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/venue-epoch.vcd docs/venue-epoch.svg \
		--start 205 --end 370 --title 'A sequence fault fences one venue until its complete image publishes' \
		--signal '$(VENUE_EPOCH_TB).clk=Clock' \
		--signal '$(VENUE_EPOCH_TB).cmd_op=Command operation' \
		--signal '$(VENUE_EPOCH_TB).cmd_venue=Command venue' \
		--signal '$(VENUE_EPOCH_TB).ack_code=Acknowledgement' \
		--signal '$(VENUE_EPOCH_TB).venue_healthy=Live venue mask' \
		--signal '$(VENUE_EPOCH_TB).venue_epochs=Live venue epochs' \
		--signal '$(VENUE_EPOCH_TB).query_valid=Query valid' \
		--signal '$(VENUE_EPOCH_TB).result_valid=Result valid' \
		--signal '$(VENUE_EPOCH_TB).result_venue_healthy=Sampled live mask' \
		--signal '$(VENUE_EPOCH_TB).result_ask_price=Best ask'

CONSENSUS := quote_consensus_selector
CONSENSUS_TB := tb_quote_consensus_selector
CONSENSUS_RTL := quote_store_engine.sv quote_store.sv quote_weighted_quantiles.sv quote_midpoint_consensus.sv $(CONSENSUS).sv
CONSENSUS_CASES := consensus-main consensus-solo consensus-odd
CONSENSUS_SEED ?= 73217
CONSENSUS_CYCLES ?= 1600

.PHONY: test-consensus lint-consensus synth-consensus formal-consensus consensus-waveform $(CONSENSUS_CASES)
test: test-consensus
lint: lint-consensus
synth: synth-consensus
formal: formal-consensus
waveform: consensus-waveform

test-consensus: $(CONSENSUS_CASES)

define consensus_case
build/consensus-$(1).vvp: $(CONSENSUS_RTL) $(CONSENSUS_TB).sv quote_codes.svh | build
	$(IVERILOG) -g2012 -I. -s $(CONSENSUS_TB) -P$(CONSENSUS_TB).INSTRUMENTS=$(2) \
		-P$(CONSENSUS_TB).VENUES=$(3) -o $$@ $(CONSENSUS_RTL) $(CONSENSUS_TB).sv

consensus-$(1): build/consensus-$(1).vvp
	$(PYTHON) -B quote_consensus_vectors.py build/consensus-$(1).hex --instruments $(2) --venues $(3) \
		--seed $(CONSENSUS_SEED) --cycles $(CONSENSUS_CYCLES)
	$(VVP) $$< +fixture=build/consensus-$(1).hex
endef

$(eval $(call consensus_case,main,4,4))
$(eval $(call consensus_case,solo,1,1))
$(eval $(call consensus_case,odd,3,5))

lint-consensus:
	$(VERILATOR) --lint-only -Wall --top-module $(CONSENSUS) $(CONSENSUS_RTL)
	$(VERILATOR) --lint-only -Wall --top-module $(CONSENSUS) -GINSTRUMENTS=1 -GVENUES=1 $(CONSENSUS_RTL)

synth-consensus: | build
	$(YOSYS) -Q -q -T -m slang -l build/consensus-synth.log -p 'read_slang --top $(CONSENSUS) $(CONSENSUS_RTL); synth -top $(CONSENSUS) -noabc; check -assert; stat'

formal-consensus: | build
	$(SBY) -f --prefix build/consensus-formal quote_consensus.sby

consensus-waveform: build/consensus-main.vvp
	$(PYTHON) -B quote_consensus_vectors.py build/consensus-wave.hex --instruments 4 --venues 4 --cycles 0
	$(VVP) $< +fixture=build/consensus-wave.hex +wave=build/consensus.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/consensus.vcd docs/consensus.svg \
		--start 110 --end 265 --title 'A held weighted reference keeps the sampled quote and trust policy' \
		--signal '$(CONSENSUS_TB).clk=Clock' \
		--signal '$(CONSENSUS_TB).query_valid=Query valid' \
		--signal '$(CONSENSUS_TB).query_ready=Query ready' \
		--signal '$(CONSENSUS_TB).query_policy=Input trust policy' \
		--signal '$(CONSENSUS_TB).cmd_valid=Quote replacement' \
		--signal '$(CONSENSUS_TB).result_valid=Reference valid' \
		--signal '$(CONSENSUS_TB).result_ready=Reference ready' \
		--signal '$(CONSENSUS_TB).result_policy=Sampled trust policy' \
		--signal '$(CONSENSUS_TB).result_inliers=Inlier venues' \
		--signal '$(CONSENSUS_TB).result_status=Qualification' \
		--signal '$(CONSENSUS_TB).result_median=Raw median in half ticks' \
		--signal '$(CONSENSUS_TB).result_reference=Qualified half ticks'
