"""Drive the Icarus banked AXI mux against independent cycle-level traffic."""

import argparse
from pathlib import Path
import subprocess

from dma_fabric_model import Oracle, Traffic


def concatenate(values, widths):
    if len(values) != len(widths):
        raise ValueError("pin fields and widths differ")
    result = 0
    for value, width in zip(values, widths):
        if not 0 <= value < 1 << width:
            raise ValueError(f"field {value} exceeds {width} bits")
        result = (result << width) | value
    return result


def vectors(directory, banks, cycles, seed):
    rng = Traffic(banks, seed)
    oracle = Oracle(banks)
    input_path, expected_path = directory / "input.hex", directory / "expected.hex"
    widths = [banks] * 5 + [1,64,8,1,1,64,8,1,64,8,1,1,1,1]
    faults = (None, "rlast", "b", "r")
    with input_path.open("w") as inputs, expected_path.open("w") as outputs:
        for edge in range(cycles):
            block, position = divmod(edge, 353)
            fault = faults[block % len(faults)] if position >= 280 else None
            offer = rng.offer(reset=position == 0, fault=fault)
            state = oracle.step(offer)
            rng.observe(offer, state)
            rng.metrics["read_quarantine_cycles"] += state.read_quarantine
            rng.metrics["write_quarantine_cycles"] += state.write_quarantine
            print(*(f"{value:x}" for value in offer.words()), file=inputs)
            print(f"{concatenate(state.words(), widths):x}", file=outputs)
    needed = ("reads", "writes", "read_beats", "write_beats", "responses", "duplex",
              "read_hold", "write_hold", "read_quarantine_cycles", "write_quarantine_cycles")
    missing = [key for key in needed if not rng.metrics[key]]
    if cycles >= 1500 and missing:
        raise AssertionError(f"traffic missed required events: {missing}")
    return input_path, expected_path, rng.metrics


def simulate(args):
    for banks in args.banks:
        directory = args.build / f"fabric-{banks}"
        directory.mkdir(parents=True, exist_ok=True)
        inputs, expected, summary = vectors(directory, banks, args.cycles, args.seed + banks)
        simulator = directory / "fabric.vvp"
        subprocess.run([
            args.iverilog, "-g2012", "-I.", "-s", "tb_dma_fabric", f"-Ptb_dma_fabric.BANKS={banks}",
            "-o", str(simulator), "dma_fabric_arbiter.sv", "dma_axi_bank_mux.sv", "tb_dma_fabric.sv",
        ], check=True)
        subprocess.run([args.vvp, str(simulator), f"+input={inputs}", f"+expected={expected}"], check=True)
        print(f"{banks} banks fabric traffic: {dict(summary)}", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--banks", nargs="+", type=int, default=[1, 2, 3, 5])
    parser.add_argument("--cycles", type=int, default=4200)
    parser.add_argument("--seed", type=int, default=0xBD84)
    parser.add_argument("--iverilog", default="iverilog")
    parser.add_argument("--vvp", default="vvp")
    parser.add_argument("--build", type=Path, default=Path("build/banked"))
    args = parser.parse_args()
    if args.cycles < 1 or any(banks < 1 for banks in args.banks):
        parser.error("bank and cycle counts must be positive")
    simulate(args)
