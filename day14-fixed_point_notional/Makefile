PYTHON ?= python3
IVERILOG ?= iverilog
VVP ?= vvp
VERILATOR ?= verilator
YOSYS ?= yosys
SBY ?= sby
BUILD := build
TOP := fixed_point_notional
RTL := $(shell cat rtl.f)
HEADERS := notional_codes.svh position_basis_fields.svh
PROFILES := 0 8 31

.PHONY: all test lint synth formal demo waveform clean
all: test

$(BUILD):
	mkdir -p $@

$(BUILD)/q%.vvp: tb_fixed_point_notional.sv $(RTL) $(HEADERS) rtl.f | $(BUILD)
	$(IVERILOG) -g2012 -I. -s tb_fixed_point_notional -Ptb_fixed_point_notional.PRICE_FRAC=$* -o $@ -f rtl.f $<

$(BUILD)/divide-small.vvp: tb_notional_divide.sv notional_divide.sv | $(BUILD)
	$(IVERILOG) -g2012 -s tb_notional_divide -Ptb_notional_divide.NUM_W=9 -Ptb_notional_divide.DIVISOR=13 -o $@ notional_divide.sv $<

$(BUILD)/divide-wide.vvp: tb_notional_divide.sv notional_divide.sv | $(BUILD)
	$(IVERILOG) -g2012 -s tb_notional_divide -o $@ notional_divide.sv $<

$(BUILD)/pair.vvp: tb_notional_pair.sv $(RTL) $(HEADERS) rtl.f | $(BUILD)
	$(IVERILOG) -g2012 -I. -s tb_notional_pair -o $@ -f rtl.f $<

test: basket-test fee-tier-test fx-test $(BUILD)/pair.vvp $(foreach frac,$(PROFILES),$(BUILD)/q$(frac).vvp) $(BUILD)/divide-small.vvp $(BUILD)/divide-wide.vvp
	$(PYTHON) -B -m unittest discover -v
	$(VVP) $(BUILD)/divide-small.vvp
	$(VVP) $(BUILD)/divide-wide.vvp
	$(PYTHON) -B notional_workload.py $(BUILD)
	@set -e; for frac in $(PROFILES); do $(VVP) $(BUILD)/q$$frac.vvp +source=$(BUILD)/q$$frac.txt +trace=$(BUILD)/q$$frac.trace; done
	$(PYTHON) -B notional_capture.py $(BUILD)
	$(VVP) $(BUILD)/pair.vvp +source=$(BUILD)/q8.txt
	$(PYTHON) -B notional_pair_campaign.py --iverilog "$(IVERILOG)" --vvp "$(VVP)"
	$(MAKE) demo

demo: $(BUILD)/q8.vvp
	$(PYTHON) -B notional_batch.py fixtures/first_orders.csv $(BUILD)/lesson.csv $(BUILD)/lesson-from-csv.txt
	$(PYTHON) -B notional_wire.py pack fixtures/first_orders.csv $(BUILD)/lesson.nom1
	$(PYTHON) -B notional_wire.py tape $(BUILD)/lesson.nom1 $(BUILD)/lesson.txt
	cmp $(BUILD)/lesson-from-csv.txt $(BUILD)/lesson.txt
	$(VVP) $(BUILD)/q8.vvp +small +source=$(BUILD)/lesson.txt +trace=$(BUILD)/lesson.trace $(DEMO_WAVEFORM)
	$(PYTHON) -B notional_reconcile.py $(BUILD)/lesson.nom1 $(BUILD)/lesson.trace --output $(BUILD)/lesson-audit.json

WAVE_SCOPE := tb_fixed_point_notional
waveform: DEMO_WAVEFORM := +waveform=$(BUILD)/notional-demo.vcd
waveform: demo basket-waveform fee-tier-waveform fx-waveform
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/notional-demo.vcd waveform.svg \
		--start 2130 --end 2250 --title "Rounded notional response waits for the consumer" \
		--signal '$(WAVE_SCOPE).clk=Clock' --signal '$(WAVE_SCOPE).req_ready=Request ready' \
		--signal '$(WAVE_SCOPE).req_valid=Request valid' --signal '$(WAVE_SCOPE).rsp_valid=Response valid' \
		--signal '$(WAVE_SCOPE).rsp_ready=Response ready' --signal '$(WAVE_SCOPE).rsp_tag=Response tag' \
		--signal '$(WAVE_SCOPE).rsp_gross=Gross' --signal '$(WAVE_SCOPE).rsp_fee=Fee' \
		--signal '$(WAVE_SCOPE).rsp_cash=Cash debit'

lint: basket-lint fee-tier-lint fx-lint
	$(VERILATOR) --lint-only -Wall -I. --top-module $(TOP) -f rtl.f
	$(VERILATOR) --lint-only -Wall -I. --top-module notional_pair -f rtl.f

synth: basket-synth fee-tier-synth fx-synth | $(BUILD)
	$(YOSYS) -Q -q -l $(BUILD)/synth.log -m slang -p 'read_slang -I. --top $(TOP) $(RTL); synth -top $(TOP) -noabc; check -assert; stat'
	$(YOSYS) -Q -q -l $(BUILD)/pair-synth.log -m slang -p 'read_slang -I. --top notional_pair $(RTL); synth -top notional_pair -noabc; check -assert; stat'
	tail -n 20 $(BUILD)/synth.log
	tail -n 20 $(BUILD)/pair-synth.log

formal: fx-formal | $(BUILD)
	cd formal && $(SBY) -f --prefix ../$(BUILD)/division divide.sby prove cover

clean:
	rm -rf $(BUILD)

BASKET_RTL := notional_basket.sv fixed_point_notional.sv notional_divide.sv
BASKET_TB := tb_notional_basket
BASKET_SCOPE := $(BASKET_TB)
.PHONY: basket-test basket-lint basket-synth basket-waveform

define basket
$(BUILD)/basket-$(1).vvp: $(BASKET_TB).sv $(BASKET_RTL) $(HEADERS) | $(BUILD)
	$(IVERILOG) -g2012 -I. -s $(BASKET_TB) -P$(BASKET_TB).MAX_LEGS=$(2) \
		-P$(BASKET_TB).PRICE_FRAC=$(3) -o $$@ $$(filter %.sv,$$^)

$(BUILD)/basket-$(1).txt: notional_basket_vectors.py notional_model.py | $(BUILD)
	$(PYTHON) -B notional_basket_vectors.py $$@ --maximum $(2) --fraction $(3) --seed $(4)

.PHONY: basket-$(1)
basket-$(1): $(BUILD)/basket-$(1).vvp $(BUILD)/basket-$(1).txt
	$(VVP) $$< +tape=$(BUILD)/basket-$(1).txt
endef

$(eval $(call basket,main,8,8,440601))
$(eval $(call basket,odd,3,0,77237))
$(eval $(call basket,tiny,1,31,48112))

basket-test: basket-main basket-odd basket-tiny

basket-lint:
	$(VERILATOR) --lint-only -Wall -I. --top-module notional_basket $(BASKET_RTL)

basket-synth: | $(BUILD)
	$(YOSYS) -Q -q -l $(BUILD)/basket-synth.log -m slang -p 'read_slang -I. --top notional_basket $(BASKET_RTL); synth -top notional_basket -noabc; check -assert; stat'

$(BUILD)/basket-lesson.txt: notional_basket_vectors.py notional_model.py | $(BUILD)
	$(PYTHON) -B notional_basket_vectors.py $@ --maximum 8 --fraction 8 --count 0

basket-waveform: $(BUILD)/basket-main.vvp $(BUILD)/basket-lesson.txt
	$(VVP) $< +tape=$(BUILD)/basket-lesson.txt +wave=$(BUILD)/basket.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/basket.vcd basket-waveform.svg \
		--start 20 --end 660 --title 'Notional basket · Opposing legs offset before final cash check' \
		--signal '$(BASKET_SCOPE).clk=Clock' --signal '$(BASKET_SCOPE).req_valid=Basket header' \
		--signal '$(BASKET_SCOPE).leg_valid=Leg valid' --signal '$(BASKET_SCOPE).leg_ready=Leg ready' \
		--signal '$(BASKET_SCOPE).leg_sell=Sell leg' --signal '$(BASKET_SCOPE).rsp_gross=Rounded gross sum' \
		--signal '$(BASKET_SCOPE).rsp_net_cash=Signed net debit' \
		--signal '$(BASKET_SCOPE).rsp_valid=Result valid' --signal '$(BASKET_SCOPE).rsp_ready=Result ready'

FEE_RTL := tiered_fee_settlement.sv notional_divide.sv
FEE_TB := tb_tiered_fee_settlement
.PHONY: fee-tier-test fee-tier-lint fee-tier-synth fee-tier-waveform

define fee_case
$(BUILD)/fee-$(1).vvp: $(FEE_TB).sv $(FEE_RTL) | $(BUILD)
	$(IVERILOG) -g2012 -s $(FEE_TB) -P$(FEE_TB).VENUES=$(2) -P$(FEE_TB).TIERS=$(3) \
		-P$(FEE_TB).PRICE_FRAC=$(4) -o $$@ $$^

$(BUILD)/fee-$(1).hex: fee_tier_vectors.py notional_model.py | $(BUILD)
	$(PYTHON) -B fee_tier_vectors.py $$@ --venues $(2) --tiers $(3) --fraction $(4) --seed $(5)

.PHONY: fee-tier-$(1)
fee-tier-$(1): $(BUILD)/fee-$(1).vvp $(BUILD)/fee-$(1).hex
	$(VVP) $$< +vectors=$(BUILD)/fee-$(1).hex
endef

$(eval $(call fee_case,main,3,4,8,57013))
$(eval $(call fee_case,wide,1,3,0,72042))
$(eval $(call fee_case,tiny,2,1,31,15067))

fee-tier-test: fee-tier-main fee-tier-wide fee-tier-tiny

fee-tier-lint:
	$(VERILATOR) --lint-only -Wall --top-module tiered_fee_settlement $(FEE_RTL)

fee-tier-synth: | $(BUILD)
	$(YOSYS) -Q -q -l $(BUILD)/fee-tier-synth.log -m slang -p 'read_slang --top tiered_fee_settlement $(FEE_RTL); synth -top tiered_fee_settlement -noabc; check -assert; stat'

fee-tier-waveform: $(BUILD)/fee-main.vvp $(BUILD)/fee-main.hex
	$(VVP) $< +vectors=$(BUILD)/fee-main.hex +wave=$(BUILD)/fee.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/fee.vcd fee-tier-waveform.svg \
		--start 55 --end 1510 --title 'Tiered fees · Split turnover across rate bands before rounding' \
		--signal '$(FEE_TB).s_valid=Fill request' --signal '$(FEE_TB).s_ready=Fill ready' \
		--signal '$(FEE_TB).dut.tier_index=Tier index' --signal '$(FEE_TB).dut.slice=Gross allocated to tier' \
		--signal '$(FEE_TB).m_gross=Gross notional' --signal '$(FEE_TB).m_fee=Net signed fee' \
		--signal '$(FEE_TB).m_cash=Cash amount' --signal '$(FEE_TB).m_tiers=Tiers touched' \
		--signal '$(FEE_TB).m_valid=Settlement valid' --signal '$(FEE_TB).m_ready=Settlement ready'

FX_TB := tb_fx_cash_converter
.PHONY: fx-test fx-lint fx-synth fx-formal fx-waveform

define fx_case
$(BUILD)/fx-$(1).vvp: $(FX_TB).sv fx_cash_converter.sv | $(BUILD)
	$(IVERILOG) -g2012 -s $(FX_TB) -P$(FX_TB).CURRENCIES=$(2) -P$(FX_TB).ROWS=$(3) \
		-P$(FX_TB).RATE_W=$(4) -P$(FX_TB).RATE_FRAC=$(5) -o $$@ $$^

$(BUILD)/fx-$(1).hex: fx_cash_vectors.py notional_model.py | $(BUILD)
	$(PYTHON) -B fx_cash_vectors.py $$@ --ccys $(2) --rows $(3) --rate $(4) --fraction $(5) --seed $(6)

.PHONY: fx-$(1)
fx-$(1): $(BUILD)/fx-$(1).vvp $(BUILD)/fx-$(1).hex
	$(VVP) $$< +vectors=$(BUILD)/fx-$(1).hex
endef

$(eval $(call fx_case,main,5,7,32,24,61330))
$(eval $(call fx_case,narrow,3,5,16,8,8782))
$(eval $(call fx_case,odd,7,9,19,12,90862))

fx-test: fx-main fx-narrow fx-odd

fx-lint:
	$(VERILATOR) --lint-only -Wall --top-module fx_cash_converter fx_cash_converter.sv

fx-synth: | $(BUILD)
	$(YOSYS) -Q -q -l $(BUILD)/fx-synth.log -m slang -p 'read_slang --top fx_cash_converter fx_cash_converter.sv; synth -top fx_cash_converter -noabc; check -assert; stat'

fx-formal: | $(BUILD)
	cd formal && $(SBY) -f --prefix ../$(BUILD)/fx-formal fx_cash.sby

fx-waveform: $(BUILD)/fx-main.vvp $(BUILD)/fx-main.hex
	$(VVP) $< +vectors=$(BUILD)/fx-main.hex +wave=$(BUILD)/fx.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/fx.vcd fx-waveform.svg \
		--start 65 --end 270 --title 'FX cash · Hold the request epoch while a new rate sheet commits' \
		--signal '$(FX_TB).commit_valid=Commit rate sheet' --signal '$(FX_TB).active_epoch=Active epoch' \
		--signal '$(FX_TB).s_valid=Cash request valid' --signal '$(FX_TB).m_valid=Result valid' \
		--signal '$(FX_TB).m_tag=Result tag' --signal '$(FX_TB).m_epoch=Pinned result epoch' \
		--signal '$(FX_TB).m_status=Conversion status' --signal '$(FX_TB).m_hops=Route hops' \
		--signal '$(FX_TB).m_amount=Signed cash amount'

SPLIT_RTL := cash_variable_divider.sv cash_split_allocator.sv
SPLIT_TB := tb_cash_split_allocator
.PHONY: split-test split-lint split-synth split-formal split-waveform
test: split-test
lint: split-lint
synth: split-synth
formal: split-formal
waveform: split-waveform

define split_case
$(BUILD)/cash-$(1).vvp: $(SPLIT_TB).sv $(SPLIT_RTL) | $(BUILD)
	$(IVERILOG) -g2012 -s $(SPLIT_TB) -P$(SPLIT_TB).ROWS=$(2) \
		-P$(SPLIT_TB).AMOUNT_W=$(3) -P$(SPLIT_TB).WEIGHT_W=$(4) -o $$@ $$^
$(BUILD)/cash-$(1).txt: cash_split_vectors.py cash_split_model.py | $(BUILD)
	$(PYTHON) -B cash_split_vectors.py $$@ --rows $(2) --amount $(3) --weight $(4) --seed $(5)
.PHONY: cash-$(1)
cash-$(1): $(BUILD)/cash-$(1).vvp $(BUILD)/cash-$(1).txt
	$(VVP) $$< +tape=$(BUILD)/cash-$(1).txt
endef

$(eval $(call split_case,main,8,65,16,70331))
$(eval $(call split_case,solo,1,17,9,71921))
$(eval $(call split_case,odd,5,65,8,32931))

split-test: cash-main cash-solo cash-odd

split-lint:
	$(VERILATOR) --lint-only -Wall --top-module cash_split_allocator $(SPLIT_RTL)

split-synth: | $(BUILD)
	$(YOSYS) -q -Q -m slang -l $(BUILD)/cash-split-synth.log -p 'read_slang --top cash_split_allocator $(SPLIT_RTL); synth -top cash_split_allocator -noabc; check -assert; stat'

split-formal: | $(BUILD)
	cd formal && $(SBY) -f --prefix ../$(BUILD)/cash-split-proof cash_split.sby

split-waveform: $(BUILD)/cash-main.vvp
	$(PYTHON) -B cash_split_vectors.py $(BUILD)/cash-wave.txt --rows 8 --amount 65 --weight 16 --cases 0 --seed 70331
	$(VVP) $< +tape=$(BUILD)/cash-wave.txt +wave=$(BUILD)/cash-split.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/cash-split.vcd cash-split-waveform.svg \
		--start 2500 --end 2920 --title 'Cash allocation · Stable row transfers conserve the signed total' \
		--signal '$(SPLIT_TB).m_valid=Allocation valid' --signal '$(SPLIT_TB).m_ready=Allocation ready' \
		--signal '$(SPLIT_TB).m_index=Beneficiary row' --signal '$(SPLIT_TB).m_remainder=Exact remainder' \
		--signal '$(SPLIT_TB).m_rounding_unit=Residual share awarded' \
		--signal '$(SPLIT_TB).m_allocation=Signed allocation (two’s complement)' \
		--signal '$(SPLIT_TB).m_last=Last allocation' --signal '$(SPLIT_TB).done_valid=Audit result'

$(BUILD)/cash-link.vvp: $(SPLIT_RTL) fx_cash_converter.sv tb_fx_cash_split_link.sv | $(BUILD)
	$(IVERILOG) -g2012 -s tb_fx_cash_split_link -o $@ $^

.PHONY: split-test-link
split-test: split-test-link

split-test-link: $(BUILD)/cash-link.vvp
	$(VVP) $<

CARRY_RTL := cash_carry_quantizer.sv
CARRY_HEADER := cash_carry_codes.svh
CARRY_TB := tb_cash_carry_quantizer
CARRY_BUILD := $(BUILD)/carry
.PHONY: carry-test carry-lint carry-synth carry-formal carry-waveform
test: carry-test
lint: carry-lint
synth: carry-synth
formal: carry-formal
waveform: carry-waveform

$(CARRY_BUILD)/fill-link.vvp: tb_cash_carry_fills.sv $(CARRY_RTL) $(CARRY_HEADER) fixed_point_notional.sv notional_divide.sv
	mkdir -p $(CARRY_BUILD)
	$(IVERILOG) -g2012 -I. -s tb_cash_carry_fills -o $@ $(filter %.sv,$^)

carry-test: $(CARRY_BUILD)/fill-link.vvp
	$(VVP) $<
	$(PYTHON) -B verify_cash_carry.py --build $(CARRY_BUILD) --iverilog "$(IVERILOG)" --vvp "$(VVP)"

carry-lint:
	$(VERILATOR) --lint-only -Wall -I. --top-module cash_carry_quantizer $(CARRY_RTL)
	$(VERILATOR) --lint-only -Wall -I. --top-module cash_carry_quantizer -GACCOUNTS=1 -GRAW_W=2 -GFRACTION_BITS=1 -GEPOCH_W=1 -GSEQ_W=1 -GTAG_W=1 $(CARRY_RTL)

carry-synth:
	mkdir -p $(CARRY_BUILD)
	$(YOSYS) -Q -q -T -m slang -l $(CARRY_BUILD)/synth.log -p 'read_slang -I. --top cash_carry_quantizer $(CARRY_RTL); synth -top cash_carry_quantizer -noabc; check -assert; stat'

carry-formal:
	mkdir -p $(CARRY_BUILD)
	$(YOSYS) -Q -q -T -m slang -l $(CARRY_BUILD)/shadow-proof.log -p 'read_slang -I. --formal -D FORMAL_CASH_CARRY --top cash_carry_quantizer -G ACCOUNTS=2 -G RAW_W=7 -G FRACTION_BITS=3 -G EPOCH_W=3 -G SEQ_W=3 -G TAG_W=3 $(CARRY_RTL); prep; memory_map; flatten; async2sync; chformal -lower; opt; sat -seq 12 -set-assumes -prove-asserts -verify'
	$(YOSYS) -Q -q -T -m slang -l $(CARRY_BUILD)/edge-proof.log -p 'read_slang -I. --formal -D FORMAL_CASH_CARRY --top cash_carry_quantizer -G ACCOUNTS=1 -G RAW_W=2 -G FRACTION_BITS=1 -G EPOCH_W=2 -G SEQ_W=2 -G TAG_W=2 $(CARRY_RTL); prep; memory_map; flatten; async2sync; chformal -lower; opt; sat -seq 12 -set-assumes -prove-asserts -verify'

carry-waveform: ../scripts/render_vcd_waveform.py
	$(PYTHON) -B verify_cash_carry.py --example --build $(CARRY_BUILD) --iverilog "$(IVERILOG)" --vvp "$(VVP)"
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(CARRY_BUILD)/worked/carry.vcd cash-carry-waveform.svg \
		--start 55 --end 190 --title 'Cash carry · Cumulative nearest-even settlement across both signs' \
		--signal '$(CARRY_TB).s_valid=Cash request valid' \
		--signal '$(CARRY_TB).s_raw=Signed raw input' \
		--signal '$(CARRY_TB).m_ready=Result sink ready' \
		--signal '$(CARRY_TB).m_account=Result account' \
		--signal '$(CARRY_TB).m_delta=Signed whole-unit delta' \
		--signal '$(CARRY_TB).m_residual=Signed fractional residual' \
		--signal '$(CARRY_TB).m_parity=Cumulative parity'
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(CARRY_BUILD)/worked/carry.vcd cash-carry-restore-waveform.svg \
		--start 250 --end 445 --title 'Cash carry · Preserve residue and parity while fencing old posts' \
		--signal '$(CARRY_TB).m_op=Result operation' \
		--signal '$(CARRY_TB).m_status=Result status' \
		--signal '$(CARRY_TB).m_epoch=Result account epoch' \
		--signal '$(CARRY_TB).m_next_sequence=Next expected sequence' \
		--signal '$(CARRY_TB).m_active=Account active' \
		--signal '$(CARRY_TB).m_exhausted=Sequence exhausted' \
		--signal '$(CARRY_TB).m_parity=Cumulative parity' \
		--signal '$(CARRY_TB).m_residual=Signed residual'

POSITION_TB := tb_position_basis
POSITION_TOOLS := position_basis_verify.py position_basis_model.py
POSITION_PROFILES := main tiny extreme linked
POSITION_TARGETS := $(addprefix position-case-,$(POSITION_PROFILES))
POSITION_SEED ?= 7189
POSITION_EVENTS ?= 180
POSITION_BUILD := $(BUILD)/position

.PHONY: position-test $(POSITION_TARGETS) position-lint position-synth position-formal position-waveform

test: position-test
lint: position-lint
synth: position-synth
formal: position-formal
waveform: position-waveform

$(POSITION_BUILD)/%.vvp: $(POSITION_TB).sv $(RTL) $(HEADERS) $(POSITION_TOOLS) rtl.f
	mkdir -p $(dir $@)
	$(IVERILOG) -g2012 -I. -s $(POSITION_TB) \
		$$($(PYTHON) -B position_basis_verify.py params --profile $*) \
		-o $@ -f rtl.f $<

$(POSITION_TARGETS): position-case-%: $(POSITION_BUILD)/%.vvp
	$(PYTHON) -B position_basis_verify.py build $(POSITION_BUILD)/$*.txt --profile $* \
		--events $(POSITION_EVENTS) --seed $(POSITION_SEED)
	$(VVP) $< +vectors=$(POSITION_BUILD)/$*.txt +capture=$(POSITION_BUILD)/$*.hex

position-test: $(POSITION_TARGETS)
	$(PYTHON) -B -m unittest test_position_checkpoint
	$(PYTHON) -B position_checkpoint.py capture $(POSITION_BUILD)/linked.hex \
		$(POSITION_BUILD)/sealed.json --profile linked

position-lint:
	$(VERILATOR) --lint-only -Wall -I. --top-module position_basis_ledger cash_variable_divider.sv position_basis_ledger.sv
	$(VERILATOR) --lint-only -Wall -I. --top-module position_basis_ledger -GBOOKS=1 -GPRICE_W=1 \
		-GPOS_W=1 -GQTY_W=1 -GPNL_W=2 cash_variable_divider.sv position_basis_ledger.sv
	$(VERILATOR) --lint-only -Wall -I. --top-module position_settlement_link -f rtl.f

position-synth:
	mkdir -p $(POSITION_BUILD)
	$(YOSYS) -Q -q -T -m slang -l $(POSITION_BUILD)/synth.log -p 'read_slang -I. --top position_settlement_link $(RTL); synth -top position_settlement_link -noabc; check -assert; stat'

position-formal:
	mkdir -p $(POSITION_BUILD)
	cd formal && $(SBY) -f --prefix "$(abspath $(POSITION_BUILD)/formal)" position_basis.sby

position-waveform: $(POSITION_BUILD)/main.vvp $(POSITION_BUILD)/linked.vvp
	$(PYTHON) -B position_basis_verify.py build $(POSITION_BUILD)/wave.txt --wave
	$(VVP) $(POSITION_BUILD)/main.vvp +vectors=$(POSITION_BUILD)/wave.txt +wave=$(POSITION_BUILD)/direct.vcd
	$(PYTHON) -B position_basis_verify.py build $(POSITION_BUILD)/wave-linked.txt --profile linked --wave
	$(VVP) $(POSITION_BUILD)/linked.vvp +vectors=$(POSITION_BUILD)/wave-linked.txt +wave=$(POSITION_BUILD)/linked.vcd +capture=$(POSITION_BUILD)/wave-linked.hex
	$(PYTHON) -B position_checkpoint.py capture $(POSITION_BUILD)/wave-linked.hex $(POSITION_BUILD)/wave-sealed.json --profile linked
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(POSITION_BUILD)/direct.vcd position-cost-basis.svg \
		--start 630 --end 1115 --title 'Average cost preserves the allocation residual through a signed reversal' \
		--signal '$(POSITION_TB).m_valid=Accounting Result Valid' \
		--signal '$(POSITION_TB).m_ready=Accounting Result Ready' \
		--signal '$(POSITION_TB).m_op=Accounting Operation' \
		--signal '$(POSITION_TB).m_status=Result Status' \
		--signal '$(POSITION_TB).held_qty=Held Quantity' \
		--signal '$(POSITION_TB).held_short=Short Position' \
		--signal '$(POSITION_TB).held_basis=Remaining Basis' \
		--signal '$(POSITION_TB).allocation_remainder=Allocation Remainder' \
		--signal '$(POSITION_TB).m_released=Released Basis' \
		--signal '$(POSITION_TB).m_opened=New Basis' \
		--signal '$(POSITION_TB).m_realized_delta=Signed Gross Realized Delta' \
		--signal '$(POSITION_TB).m_unrealized=Signed Mark P&L'
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(POSITION_BUILD)/linked.vcd position-native-link.svg \
		--start 50 --end 2020 --title 'Native calculator receipts stay associated across concurrent fills and stalls' \
		--signal '$(POSITION_TB).s_valid=Command Valid' \
		--signal '$(POSITION_TB).s_ready=Command Ready' \
		--signal '$(POSITION_TB).waiting_trades=Paired Native Trades' \
		--signal '$(POSITION_TB).m_valid=Accounting Result Valid' \
		--signal '$(POSITION_TB).m_ready=Accounting Result Ready' \
		--signal '$(POSITION_TB).m_book=Result Book' \
		--signal '$(POSITION_TB).m_tag=Original Caller Tag' \
		--signal '$(POSITION_TB).m_status=Accounting Status' \
		--signal '$(POSITION_TB).m_native_status=Native Status' \
		--signal '$(POSITION_TB).held_basis=Exact Raw Basis'

CASH_NET := cash_net_settlement
CASH_NET_TB := tb_cash_net_settlement
CASH_NET_CASES := cash-net-main cash-net-small cash-net-odd
CASH_NET_SEED ?= 14807
CASH_NET_GROUPS ?= 105

.PHONY: test-cash-net lint-cash-net synth-cash-net formal-cash-net cash-net-waveform $(CASH_NET_CASES)
test: test-cash-net
lint: lint-cash-net
synth: synth-cash-net
formal: formal-cash-net
waveform: cash-net-waveform

test-cash-net: $(CASH_NET_CASES) $(BUILD)/cash-net-link.vvp
	$(VVP) $(BUILD)/cash-net-link.vvp

define cash_net_case
$(BUILD)/cash-net-$(1).vvp: $(CASH_NET).sv $(CASH_NET_TB).sv | $(BUILD)
	$(IVERILOG) -g2012 -s $(CASH_NET_TB) -P$(CASH_NET_TB).ACCOUNTS=$(2) \
		-P$(CASH_NET_TB).CURRENCIES=$(3) -P$(CASH_NET_TB).MAX_ROWS=$(4) -o $$@ $$^

cash-net-$(1): $(BUILD)/cash-net-$(1).vvp
	$(PYTHON) -B cash_net_vectors.py $(BUILD)/cash-net-$(1).hex --accounts $(2) --currencies $(3) \
		--rows $(4) --seed $(CASH_NET_SEED) --groups $(CASH_NET_GROUPS)
	$(VVP) $$< +vectors=$(BUILD)/cash-net-$(1).hex
endef

$(eval $(call cash_net_case,main,5,3,7))
$(eval $(call cash_net_case,small,2,1,2))
$(eval $(call cash_net_case,odd,3,2,5))

$(BUILD)/cash-net-link.vvp: fx_cash_converter.sv $(CASH_NET).sv tb_fx_cash_net_link.sv | $(BUILD)
	$(IVERILOG) -g2012 -s tb_fx_cash_net_link -o $@ $^

lint-cash-net:
	$(VERILATOR) --lint-only -Wall --top-module $(CASH_NET) $(CASH_NET).sv
	$(VERILATOR) --lint-only -Wall --top-module $(CASH_NET) -GACCOUNTS=1 -GCURRENCIES=1 -GMAX_ROWS=1 $(CASH_NET).sv

synth-cash-net: | $(BUILD)
	$(YOSYS) -Q -q -T -m slang -l $(BUILD)/cash-net-synth.log -p 'read_slang --top $(CASH_NET) $(CASH_NET).sv; synth -top $(CASH_NET) -noabc; check -assert; stat'

formal-cash-net: | $(BUILD)
	cd formal && $(SBY) -f --prefix ../$(BUILD)/cash-net-proof cash_net.sby

cash-net-waveform: $(BUILD)/cash-net-link.vvp
	$(VVP) $< +wave=$(BUILD)/cash-net-link.vcd
	$(PYTHON) -B ../scripts/render_vcd_waveform.py $(BUILD)/cash-net-link.vcd cash-net-waveform.svg \
		--start 90 --end 334 --title 'Signed FX observations produce an atomic multi-party payment plan' \
		--signal 'tb_fx_cash_net_link.clk=Clock' \
		--signal 'tb_fx_cash_net_link.fx_reply=FX result valid' \
		--signal 'tb_fx_cash_net_link.fx_status=FX verdict' \
		--signal 'tb_fx_cash_net_link.take_fx=FX result transfer' \
		--signal 'tb_fx_cash_net_link.plan_valid=Provisional payment' \
		--signal 'tb_fx_cash_net_link.plan_ready=Payment plan ready' \
		--signal 'tb_fx_cash_net_link.plan_amount=Payment amount' \
		--signal 'tb_fx_cash_net_link.plan_last=Last plan row' \
		--signal 'tb_fx_cash_net_link.decision_valid=Commit decision' \
		--signal 'tb_fx_cash_net_link.done_valid=Terminal receipt' \
		--signal 'tb_fx_cash_net_link.query_next_sequence=Published cursor'
