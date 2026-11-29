PYTHON ?= python3
IVERILOG ?= iverilog
VVP ?= vvp
VERILATOR ?= verilator
YOSYS ?= yosys
SBY ?= sby
BUILD ?= build
CYCLES ?= 3500
SEED ?= 0x161cee
TOP := credit_order_scheduler
TB := tb_credit_order_scheduler
RUN := $(PYTHON) -B scheduler_regress.py --iverilog "$(IVERILOG)" --vvp "$(VVP)" --seed $(SEED)

.PHONY: all test lint synth formal waveform clean
all: test

test: lease-test causal-test
	$(PYTHON) -B -m unittest -v test_scheduler
	$(RUN) --build $(BUILD)/matrix --cycles $(CYCLES)

lint: lease-lint causal-lint
	$(VERILATOR) --lint-only -Wall --top-module $(TOP) -f rtl.f
	$(VERILATOR) --lint-only -Wall --top-module $(TOP) -GCLASSES=1 -GDEPTH=1 -GCREDIT_W=3 -f rtl.f
	$(VERILATOR) --lint-only -Wall --top-module $(TOP) -GCLASSES=5 -GDEPTH=3 -GCREDIT_W=6 -f rtl.f

synth: lease-synth causal-synth
	mkdir -p $(BUILD)
	$(YOSYS) -Q -m slang -l $(BUILD)/synth.log -q -p 'read_slang --top $(TOP) -F rtl.f; synth -top $(TOP); check -assert; stat; write_json $(BUILD)/scheduler.json'

formal: lease-formal causal-formal
	$(SBY) -f --prefix $(BUILD)/scheduler scheduler.sby

waveform: lease-waveform causal-waveform
	$(RUN) --build $(BUILD)/wave --profile default --cycles 0 --wave $(BUILD)/egress.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/egress.vcd waveform.svg \
		--start 20 --end 99 --title 'Credit scheduler · Held offer spends credit only on transfer' \
		--signal '$(TB).clk=Clock' \
		--signal '$(TB).s_valid=Ingress valid' \
		--signal '$(TB).s_tag=Ingress tag' \
		--signal '$(TB).m_class=Egress lane' \
		--signal '$(TB).m_valid=Egress valid' \
		--signal '$(TB).m_ready=Egress ready' \
		--signal '$(TB).m_tag=Egress tag' \
		--signal '$(TB).ctl_ready=Control ready' \
		--signal '$(TB).ctl_op=Control opcode' \
		--signal '$(TB).ctl_amount=Control amount' \
		--signal '$(TB).report_class=Report lane' \
		--signal '$(TB).report_status=Report status' \
		--signal '$(TB).report_available=Free credit' \
		--signal '$(TB).report_inflight=In-flight credit'

clean:
	rm -rf $(BUILD)

LEASE_RTL := leased_credit_scheduler.sv credit_order_scheduler.sv
LEASE_TB := tb_leased_credit_scheduler
.PHONY: lease-test lease-lint lease-synth lease-formal lease-waveform

$(BUILD)/leases.vvp: $(LEASE_TB).sv $(LEASE_RTL)
	mkdir -p $(BUILD)
	$(IVERILOG) -g2012 -s $(LEASE_TB) -o $@ $^

lease-test: $(BUILD)/leases.vvp
	$(VVP) $<

lease-lint:
	$(VERILATOR) --lint-only -Wall --top-module leased_credit_scheduler $(LEASE_RTL)
	$(VERILATOR) --lint-only -Wall --top-module leased_credit_scheduler -GCLASSES=1 -GLEASE_SLOTS=1 -GGEN_W=1 $(LEASE_RTL)

lease-synth:
	mkdir -p $(BUILD)
	$(YOSYS) -Q -q -l $(BUILD)/lease-synth.log -m slang -p 'read_slang --top leased_credit_scheduler $(LEASE_RTL); synth -top leased_credit_scheduler; check -assert; stat'

lease-formal:
	$(SBY) -f --prefix $(BUILD)/leases-formal leases.sby

lease-waveform: $(BUILD)/leases.vvp
	$(VVP) $< +wave=$(BUILD)/leases.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/leases.vcd lease-waveform.svg \
		--start 40 --end 220 --title 'Credit lease · An offered token becomes active on transfer' \
		--signal '$(LEASE_TB).clk=Clock' --signal '$(LEASE_TB).m_valid=Order valid' \
		--signal '$(LEASE_TB).m_ready=Order ready' --signal '$(LEASE_TB).m_lease=Offered token' \
		--signal '$(LEASE_TB).ctl_valid=Control valid' --signal '$(LEASE_TB).ctl_lease=Returned token' \
		--signal '$(LEASE_TB).report_valid=Report valid' --signal '$(LEASE_TB).report_status=Report status' \
		--signal '$(LEASE_TB).lease_active=Active slots'

CAUSAL_TB := tb_causal_order_gate
.PHONY: causal-test causal-lint causal-synth causal-formal causal-waveform

$(BUILD)/causal.vvp: $(CAUSAL_TB).sv causal_order_gate.sv
	mkdir -p $(BUILD)
	$(IVERILOG) -g2012 -s $(CAUSAL_TB) -o $@ $^

$(BUILD)/causal-handoff.vvp: tb_causal_credit_handoff.sv causal_order_gate.sv $(LEASE_RTL)
	mkdir -p $(BUILD)
	$(IVERILOG) -g2012 -s tb_causal_credit_handoff -o $@ $^

causal-test: $(BUILD)/causal.vvp $(BUILD)/causal-handoff.vvp
	$(VVP) $< +capture=$(BUILD)/causal.trace
	$(PYTHON) -B causal_trace.py $(BUILD)/causal.trace
	$(VVP) $(BUILD)/causal-handoff.vvp
	$(PYTHON) -B -m unittest -v test_causal_trace

causal-lint:
	$(VERILATOR) --lint-only -Wall --top-module causal_order_gate causal_order_gate.sv
	$(VERILATOR) --lint-only -Wall --top-module causal_order_gate -GSESSIONS=1 -GWINDOW=1 causal_order_gate.sv

causal-synth:
	mkdir -p $(BUILD)
	$(YOSYS) -Q -q -l $(BUILD)/causal-synth.log -m slang -p 'read_slang --top causal_order_gate causal_order_gate.sv; synth -top causal_order_gate; check -assert; stat'

causal-formal:
	$(SBY) -f --prefix $(BUILD)/causal-formal causal.sby

causal-waveform: $(BUILD)/causal.vvp
	$(VVP) $< +capture=$(BUILD)/causal-wave.trace +wave=$(BUILD)/causal.vcd
	$(PYTHON) -B causal_trace.py $(BUILD)/causal-wave.trace
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/causal.vcd causal-waveform.svg \
		--start 220 --end 635 --title 'Causal order gate · A venue acknowledgement unlocks a dependent order' \
		--signal '$(CAUSAL_TB).m_valid=Egress offer valid' --signal '$(CAUSAL_TB).m_ready=Egress ready' \
		--signal '$(CAUSAL_TB).m_applicable=Can dispatch' --signal '$(CAUSAL_TB).m_session=Offered session' \
		--signal '$(CAUSAL_TB).m_sequence=Offered sequence' --signal '$(CAUSAL_TB).ack_valid=Venue acknowledgment' \
		--signal '$(CAUSAL_TB).ack_sequence=Acknowledged sequence' --signal '$(CAUSAL_TB).d_valid=Terminal report' \
		--signal '$(CAUSAL_TB).d_sequence=Terminal sequence'

VECTOR_RTL := vector_credit_gate.sv
VECTOR_TB := tb_vector_credit_gate
.PHONY: test-vector lint-vector synth-vector formal-vector waveform-vector
test: test-vector
lint: lint-vector
synth: synth-vector
formal: formal-vector
waveform: waveform-vector

define vector_case
build/vector-$(1).vvp: $(VECTOR_RTL) $(VECTOR_TB).sv | build
	$(IVERILOG) -g2012 -s $(VECTOR_TB) -P$(VECTOR_TB).LANES=$(2) \
		-P$(VECTOR_TB).SLOTS=$(3) -o $$@ $$^
build/vector-$(1).hex: vector_credit_vectors.py vector_credit_model.py | build
	$(PYTHON) -B vector_credit_vectors.py $$@ --lanes $(2) --slots $(3) --seed $(4)
.PHONY: vector-$(1)
vector-$(1): build/vector-$(1).vvp build/vector-$(1).hex
	$(VVP) $$< +tape=build/vector-$(1).hex
endef

$(eval $(call vector_case,main,3,7,23319))
$(eval $(call vector_case,solo,1,4,71618))
$(eval $(call vector_case,wide,4,11,99991))

test-vector: vector-main vector-solo vector-wide

lint-vector:
	$(VERILATOR) --lint-only -Wall --top-module vector_credit_gate $(VECTOR_RTL)

synth-vector: | build
	$(YOSYS) -Q -q -m slang -l build/vector-synth.log -p 'read_slang --top vector_credit_gate $(VECTOR_RTL); synth -top vector_credit_gate -noabc; check -assert; stat'

formal-vector: | build
	$(SBY) -f --prefix build/vector-proof vector.sby

waveform-vector: build/vector-main.vvp build/vector-main.hex
	$(VVP) $< +tape=build/vector-main.hex +wave=build/vector-credit.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/vector-credit.vcd vector-waveform.svg \
		--start 30 --end 283 --title 'Credit vectors · Independent descriptor and byte returns' \
		--signal '$(VECTOR_TB).clk=Clock' --signal '$(VECTOR_TB).g_valid=Grant receipt' \
		--signal '$(VECTOR_TB).g_ready=Grant ready' --signal '$(VECTOR_TB).g_blocked=Blocked budget bits' \
		--signal '$(VECTOR_TB).r_valid=Return offer' --signal '$(VECTOR_TB).a_status=Return verdict' \
		--signal '$(VECTOR_TB).used_port_descriptors=Descriptors in flight' \
		--signal '$(VECTOR_TB).used_port_bytes=Bytes in flight' \
		--signal '$(VECTOR_TB).active_slots=Owned slots'

VECTOR_SCHEDULER_RTL := vector_credit_scheduler.sv $(VECTOR_RTL)
VECTOR_SCHEDULER_TB := tb_vector_credit_scheduler
VECTOR_SCHEDULER_MODEL := vector_scheduler_vectors.py vector_scheduler_model.py vector_credit_model.py
.PHONY: test-vector-scheduler lint-vector-scheduler synth-vector-scheduler formal-vector-scheduler waveform-vector-scheduler
test: test-vector-scheduler
lint: lint-vector-scheduler
synth: synth-vector-scheduler
formal: formal-vector-scheduler
waveform: waveform-vector-scheduler

define vector_scheduler_case
$(BUILD)/selector-$(1).vvp: $(VECTOR_SCHEDULER_RTL) $(VECTOR_SCHEDULER_TB).sv
	mkdir -p $(BUILD)
	$(IVERILOG) -g2012 -s $(VECTOR_SCHEDULER_TB) -P$(VECTOR_SCHEDULER_TB).LANES=$(2) \
		-P$(VECTOR_SCHEDULER_TB).DEPTH=$(3) -P$(VECTOR_SCHEDULER_TB).SLOTS=$(4) -o $$@ $$^
$(BUILD)/selector-$(1).hex: $(VECTOR_SCHEDULER_MODEL)
	mkdir -p $(BUILD)
	$(PYTHON) -B vector_scheduler_vectors.py $$@ --lanes $(2) --depth $(3) --slots $(4) --seed $(5)
.PHONY: selector-$(1)
selector-$(1): $(BUILD)/selector-$(1).vvp $(BUILD)/selector-$(1).hex
	$(VVP) $$< +tape=$(BUILD)/selector-$(1).hex
endef

$(eval $(call vector_scheduler_case,main,3,3,4,16093))
$(eval $(call vector_scheduler_case,solo,1,1,2,23987))
$(eval $(call vector_scheduler_case,wide,4,5,7,59599))

$(BUILD)/causal-vector-handoff.vvp: tb_causal_credit_handoff.sv causal_order_gate.sv $(VECTOR_SCHEDULER_RTL)
	mkdir -p $(BUILD)
	$(IVERILOG) -g2012 -s tb_causal_credit_handoff -Ptb_causal_credit_handoff.VECTOR=1 -o $@ $^

test-vector-scheduler: selector-main selector-solo selector-wide $(BUILD)/causal-vector-handoff.vvp
	$(VVP) $(BUILD)/causal-vector-handoff.vvp

lint-vector-scheduler:
	$(VERILATOR) --lint-only -Wall --top-module vector_credit_scheduler $(VECTOR_SCHEDULER_RTL)
	$(VERILATOR) --lint-only -Wall --top-module vector_credit_scheduler -GLANES=1 -GDEPTH=1 -GSLOTS=1 $(VECTOR_SCHEDULER_RTL)

synth-vector-scheduler:
	mkdir -p $(BUILD)
	$(YOSYS) -Q -q -m slang -l $(BUILD)/selector-synth.log -p 'read_slang --top vector_credit_scheduler $(VECTOR_SCHEDULER_RTL); synth -top vector_credit_scheduler -noabc; check -assert; stat'

formal-vector-scheduler:
	$(SBY) -f --prefix $(BUILD)/selector-proof vector_scheduler.sby

$(BUILD)/selector-wave.hex: $(VECTOR_SCHEDULER_MODEL)
	mkdir -p $(BUILD)
	$(PYTHON) -B vector_scheduler_vectors.py $@ --cycles 0

waveform-vector-scheduler: $(BUILD)/selector-main.vvp $(BUILD)/selector-wave.hex
	$(VVP) $< +tape=$(BUILD)/selector-wave.hex +wave=$(BUILD)/vector-scheduler.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/vector-scheduler.vcd vector-scheduler-waveform.svg \
		--start 6 --end 74 --title 'Vector scheduler · A blocked class holds its head while another class books' \
		--signal '$(VECTOR_SCHEDULER_TB).clk=Clock' \
		--signal '$(VECTOR_SCHEDULER_TB).queue_depth=FIFO depths (packed)' \
		--signal '$(VECTOR_SCHEDULER_TB).credit_eligible=Payable lanes (mask)' \
		--signal '$(VECTOR_SCHEDULER_TB).dut.issue=Native booking' \
		--signal '$(VECTOR_SCHEDULER_TB).advances=Virtual rounds charged' \
		--signal '$(VECTOR_SCHEDULER_TB).g_valid=Grant valid' \
		--signal '$(VECTOR_SCHEDULER_TB).g_ready=Grant ready' \
		--signal '$(VECTOR_SCHEDULER_TB).g_tag=Grant tag' \
		--signal '$(VECTOR_SCHEDULER_TB).r_valid=Return valid' \
		--signal '$(VECTOR_SCHEDULER_TB).a_valid=Return verdict valid' \
		--signal '$(VECTOR_SCHEDULER_TB).a_status=Return status (when valid)' \
		--signal '$(VECTOR_SCHEDULER_TB).used_port_bytes=Owned port bytes'

FAILOVER_RTL := vector_lease_failover.sv $(VECTOR_SCHEDULER_RTL)
FAILOVER_TB := tb_vector_lease_failover
FAILOVER_MODELS := vector_failover_vectors.py vector_failover_model.py $(VECTOR_SCHEDULER_MODEL)
.PHONY: test-failover lint-failover synth-failover formal-failover waveform-failover
test: test-failover
lint: lint-failover
synth: synth-failover
formal: formal-failover
waveform: waveform-failover

define failover_case
$(BUILD)/failover-$(1).vvp: $(FAILOVER_RTL) $(FAILOVER_TB).sv
	mkdir -p $(BUILD)
	$(IVERILOG) -g2012 -s $(FAILOVER_TB) -P$(FAILOVER_TB).LANES=$(2) -P$(FAILOVER_TB).PATHS=$(3) \
		-P$(FAILOVER_TB).DEPTH=$(4) -P$(FAILOVER_TB).SLOTS=$(5) -o $$@ $$^

$(BUILD)/failover-$(1).hex: $(FAILOVER_MODELS)
	mkdir -p $(BUILD)
	$(PYTHON) -B vector_failover_vectors.py $$@ --lanes $(2) --paths $(3) --depth $(4) --slots $(5) --seed $(6)

.PHONY: failover-$(1)
failover-$(1): $(BUILD)/failover-$(1).vvp $(BUILD)/failover-$(1).hex
	$(VVP) $$< +tape=$(BUILD)/failover-$(1).hex
endef

$(eval $(call failover_case,main,3,2,3,5,16131))
$(eval $(call failover_case,small,2,2,1,3,16761))
$(eval $(call failover_case,wide,5,3,4,7,19351))

test-failover: failover-main failover-small failover-wide

lint-failover:
	$(VERILATOR) --lint-only -Wall --top-module vector_lease_failover vector_lease_failover.sv
	$(VERILATOR) --lint-only -Wall --top-module vector_lease_failover -GLANES=1 -GPATHS=1 -GSLOTS=1 vector_lease_failover.sv

synth-failover:
	mkdir -p $(BUILD)
	$(YOSYS) -Q -q -m slang -l $(BUILD)/failover-synth.log -p 'read_slang --top vector_lease_failover vector_lease_failover.sv; synth -top vector_lease_failover -noabc; check -assert; stat'

formal-failover:
	$(SBY) -f --prefix $(BUILD)/failover-proof vector_failover.sby

$(BUILD)/failover-wave.hex: $(FAILOVER_MODELS)
	mkdir -p $(BUILD)
	$(PYTHON) -B vector_failover_vectors.py $@ --cycles 0

waveform-failover: $(BUILD)/failover-main.vvp $(BUILD)/failover-wave.hex
	$(VVP) $< +tape=$(BUILD)/failover-wave.hex +wave=$(BUILD)/vector-failover.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/vector-failover.vcd vector-failover-waveform.svg \
		--start 16 --end 113 --title 'Lease migration · Held order finishes on the old path while the next order moves' \
		--signal '$(FAILOVER_TB).m_ready=Adapter ready (mask)' \
		--signal '$(FAILOVER_TB).m_valid=Adapter valid (mask)' \
		--signal '$(FAILOVER_TB).m_tags=Adapter tags (packed)' \
		--signal '$(FAILOVER_TB).m_epochs=Offer epochs (packed)' \
		--signal '$(FAILOVER_TB).held_paths=Locked paths (mask)' \
		--signal '$(FAILOVER_TB).route_epochs=Lane epochs (packed)' \
		--signal '$(FAILOVER_TB).queued_counts=Staged orders (packed)' \
		--signal '$(FAILOVER_TB).nr_valid=Forwarded return' \
		--signal '$(FAILOVER_TB).a_valid=Return receipt' \
		--signal '$(FAILOVER_TB).a_status=Return status' \
		--signal '$(FAILOVER_TB).used_b=Bytes owned by ledger'

FRAME := vector_frame_adapter
FRAME_MUX := vector_frame_return_mux
FRAME_ARRAY := vector_frame_transport_array
FRAME_RTL := $(FRAME).sv $(FRAME_MUX).sv $(FRAME_ARRAY).sv
FRAME_TB := tb_vector_frame_link
FRAME_MUX_TB := tb_vector_frame_return_mux
FRAME_CASES := frame-main frame-solo frame-wide
FRAME_SEED ?= 6619
FRAME_GROUPS ?= 100
FRAME_MUX_CASES := frame-mux-single frame-mux-three frame-mux-five

.PHONY: test-frame lint-frame synth-frame formal-frame frame-waveform $(FRAME_CASES) $(FRAME_MUX_CASES)
test: test-frame
lint: lint-frame
synth: synth-frame
formal: formal-frame
waveform: frame-waveform

test-frame: $(FRAME_CASES) $(FRAME_MUX_CASES)

define frame_case
$(BUILD)/frame-$(1).vvp: vector_credit_gate.sv $(FRAME_RTL) $(FRAME_TB).sv
	mkdir -p $(BUILD)
	$(IVERILOG) -g2012 -s $(FRAME_TB) -P$(FRAME_TB).BUS_BYTES=$(2) \
		-P$(FRAME_TB).MAX_BYTES=$(3) -o $$@ $$^

frame-$(1): $(BUILD)/frame-$(1).vvp
	$(PYTHON) -B vector_frame_vectors.py $(BUILD)/frame-$(1).hex --width $(2) --maximum $(3) \
		--seed $(FRAME_SEED) --groups $(FRAME_GROUPS)
	$(VVP) $$< +vectors=$(BUILD)/frame-$(1).hex
endef

$(eval $(call frame_case,main,4,21))
$(eval $(call frame_case,solo,1,5))
$(eval $(call frame_case,wide,8,35))

define frame_mux_case
$(BUILD)/frame-mux-$(1).vvp: $(FRAME_MUX).sv $(FRAME_MUX_TB).sv
	mkdir -p $(BUILD)
	$(IVERILOG) -g2012 -s $(FRAME_MUX_TB) -P$(FRAME_MUX_TB).PATHS=$(2) -o $$@ $$^

frame-mux-$(1): $(BUILD)/frame-mux-$(1).vvp
	$(PYTHON) -B frame_return_mux_vectors.py $(BUILD)/frame-mux-$(1).hex --paths $(2) --seed $(FRAME_SEED)
	$(VVP) $$< +vectors=$(BUILD)/frame-mux-$(1).hex
endef

$(eval $(call frame_mux_case,single,1))
$(eval $(call frame_mux_case,three,3))
$(eval $(call frame_mux_case,five,5))

lint-frame:
	$(VERILATOR) --lint-only -Wall --top-module $(FRAME_ARRAY) $(FRAME_RTL)
	$(VERILATOR) --lint-only -Wall --top-module $(FRAME) $(FRAME).sv
	$(VERILATOR) --lint-only -Wall --top-module $(FRAME) -GBUS_BYTES=1 -GMAX_BYTES=1 -GIDLE_LIMIT=1 $(FRAME).sv
	$(VERILATOR) --lint-only -Wall --top-module $(FRAME_MUX) $(FRAME_MUX).sv

synth-frame:
	mkdir -p $(BUILD)
	$(YOSYS) -Q -q -m slang -l $(BUILD)/frame-array-synth.log -p 'read_slang --top $(FRAME_ARRAY) $(FRAME_RTL); synth -top $(FRAME_ARRAY) -noabc; check -assert; stat'
	$(YOSYS) -Q -q -m slang -l $(BUILD)/frame-synth.log -p 'read_slang --top $(FRAME) $(FRAME).sv; synth -top $(FRAME) -noabc; check -assert; stat'
	$(YOSYS) -Q -q -m slang -l $(BUILD)/frame-mux-synth.log -p 'read_slang --top $(FRAME_MUX) $(FRAME_MUX).sv; synth -top $(FRAME_MUX) -noabc; check -assert; stat'

formal-frame:
	$(SBY) -f --prefix $(BUILD)/frame-proof vector_frame.sby

frame-waveform: $(BUILD)/frame-main.vvp
	$(PYTHON) -B vector_frame_vectors.py $(BUILD)/frame-directed.hex --width 4 --maximum 21 --groups 0
	$(VVP) $< +vectors=$(BUILD)/frame-directed.hex +wave=$(BUILD)/frame-adapter.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/frame-adapter.vcd vector-frame-waveform.svg \
		--start 95 --end 302 --title 'A staged frame releases descriptors before its final wire beat' \
		--signal '$(FRAME_TB).clk=Clock' \
		--signal '$(FRAME_TB).q_valid=Private fetch request' \
		--signal '$(FRAME_TB).b_valid=Fetch beat valid' \
		--signal '$(FRAME_TB).m_valid=Physical output valid' \
		--signal '$(FRAME_TB).m_ready=Physical output ready' \
		--signal '$(FRAME_TB).m_last=Terminal beat' \
		--signal '$(FRAME_TB).r_valid=Native return valid' \
		--signal '$(FRAME_TB).r_mask=Native resource mask' \
		--signal '$(FRAME_TB).owned_descriptors=Owned descriptors' \
		--signal '$(FRAME_TB).owned_bytes=Owned bytes' \
		--signal '$(FRAME_TB).log_valid=Local outcome valid'

CHECKPOINT := vector_credit_checkpoint
CHECKPOINT_RTL := $(VECTOR_RTL) $(CHECKPOINT).sv vector_credit_checkpoint_gate.sv
CHECKPOINT_TB := tb_vector_credit_checkpoint
CHECKPOINT_NATIVE := tb_native_vector_checkpoint
CHECKPOINT_MODELS := vector_checkpoint_vectors.py vector_credit_model.py vector_credit_vectors.py
CHECKPOINT_CASES := checkpoint-main checkpoint-solo checkpoint-wide
.PHONY: test-checkpoint lint-checkpoint synth-checkpoint formal-checkpoint waveform-checkpoint $(CHECKPOINT_CASES)

test: test-checkpoint
lint: lint-checkpoint
synth: synth-checkpoint
formal: formal-checkpoint
waveform: waveform-checkpoint

define checkpoint_case
build/checkpoint-$(1).vvp: $(CHECKPOINT).sv $(CHECKPOINT_TB).sv vector_checkpoint_check.svh | build
	$(IVERILOG) -g2012 -I. -s $(CHECKPOINT_TB) -P$(CHECKPOINT_TB).LANES=$(2) \
		-P$(CHECKPOINT_TB).SLOTS=$(3) -o $$@ $$(filter %.sv,$$^)

build/checkpoint-$(1).hex: $(CHECKPOINT_MODELS) | build
	$(PYTHON) -B vector_checkpoint_vectors.py $$@ --lanes $(2) --slots $(3) --seed $(4)

checkpoint-$(1): build/checkpoint-$(1).vvp build/checkpoint-$(1).hex
	$(VVP) $$< +tape=build/checkpoint-$(1).hex
endef

$(eval $(call checkpoint_case,main,3,7,16383))
$(eval $(call checkpoint_case,solo,1,1,16517))
$(eval $(call checkpoint_case,wide,5,9,16829))

build/checkpoint-native.vvp: $(CHECKPOINT_RTL) $(CHECKPOINT_NATIVE).sv vector_checkpoint_check.svh | build
	$(IVERILOG) -g2012 -I. -s $(CHECKPOINT_NATIVE) -o $@ $(filter %.sv,$^)

build/checkpoint-native.hex: $(CHECKPOINT_MODELS) | build
	$(PYTHON) -B vector_checkpoint_vectors.py $@ --native

test-checkpoint: $(CHECKPOINT_CASES) build/checkpoint-native.vvp build/checkpoint-native.hex
	$(VVP) build/checkpoint-native.vvp +tape=build/checkpoint-native.hex

lint-checkpoint:
	$(VERILATOR) --lint-only -Wall --top-module vector_credit_checkpoint_gate $(CHECKPOINT_RTL)
	$(VERILATOR) --lint-only -Wall --top-module vector_credit_checkpoint_gate \
		-GLANES=1 -GSLOTS=1 -GDRAIN_MAX=1 -GID_W=1 $(CHECKPOINT_RTL)

synth-checkpoint: | build
	$(YOSYS) -Q -q -T -m slang -l build/credit-checkpoint-synth.log -p 'read_slang --top vector_credit_checkpoint_gate $(CHECKPOINT_RTL); synth -top vector_credit_checkpoint_gate -noabc; check -assert; stat'

formal-checkpoint:
	$(SBY) -f --prefix build/credit-checkpoint-proof vector_checkpoint.sby

waveform-checkpoint: build/checkpoint-native.vvp build/checkpoint-native.hex ../scripts/render_vcd_waveform.py
	$(VVP) $< +tape=build/checkpoint-native.hex +wave=build/credit-checkpoint-native.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/credit-checkpoint-native.vcd credit-checkpoint-waveform.svg \
		--start 40 --end 380 --title 'Credit checkpoint · The ledger resumes while the recorder holds a frozen image' \
		--signal '$(CHECKPOINT_NATIVE).cp_valid=Checkpoint request' \
		--signal '$(CHECKPOINT_NATIVE).checkpoint_paused=New booking and returns paused' \
		--signal '$(CHECKPOINT_NATIVE).g_valid=Native grant valid' \
		--signal '$(CHECKPOINT_NATIVE).g_ready=Native grant ready' \
		--signal '$(CHECKPOINT_NATIVE).image_valid=Frozen row valid' \
		--signal '$(CHECKPOINT_NATIVE).image_ready=Recorder ready' \
		--signal '$(CHECKPOINT_NATIVE).image_slot=Frozen row slot' \
		--signal '$(CHECKPOINT_NATIVE).used_port_bytes=Live port bytes' \
		--signal '$(CHECKPOINT_NATIVE).done_sum_b=Captured port bytes' \
		--signal '$(CHECKPOINT_NATIVE).done_valid=Checkpoint receipt valid'
	$(PYTHON) -B ../scripts/render_vcd_waveform.py build/credit-checkpoint-native.vcd credit-checkpoint-timeout.svg \
		--start 665 --end 875 --title 'Credit checkpoint · Bounded drain cannot discard a held return acknowledgment' \
		--signal '$(CHECKPOINT_NATIVE).cp_valid=Checkpoint request' \
		--signal '$(CHECKPOINT_NATIVE).cp_id=Checkpoint identifier' \
		--signal '$(CHECKPOINT_NATIVE).checkpoint_paused=New booking and returns paused' \
		--signal '$(CHECKPOINT_NATIVE).a_valid=Native return acknowledgment valid' \
		--signal '$(CHECKPOINT_NATIVE).a_ready=Native return acknowledgment ready' \
		--signal '$(CHECKPOINT_NATIVE).r_ready=Native return request ready' \
		--signal '$(CHECKPOINT_NATIVE).done_valid=Checkpoint receipt valid' \
		--signal '$(CHECKPOINT_NATIVE).done_status=Checkpoint status' \
		--signal '$(CHECKPOINT_NATIVE).image_valid=Frozen row valid'
