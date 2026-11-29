"""Compare packed RTL broker pins to the independent cursor/record oracle."""

import argparse
from pathlib import Path
import subprocess

from cq_notification_model import Broker, Traffic


PROFILES = {"one": (1,1,4,3), "banked": (3,3,8,5), "odd": (5,2,3,4)}


def concatenate(values, widths):
    if len(values) != len(widths):
        raise ValueError("pin fields and widths differ")
    result = 0
    for value,width in zip(values,widths):
        if not 0 <= value < 1 << width:
            raise ValueError(f"field {value} cannot fit in {width} bits")
        result = (result << width) | value
    return result


def vectors(out, geometry, cycles, seed):
    banks, ring_log, age, epoch = geometry
    depth = 1 << ring_log
    bank_width, count_width = max(1,(banks-1).bit_length()), ring_log+1
    model = Broker(banks,depth,age,epoch)
    traffic = Traffic(banks,depth,age,bank_width,seed)
    inputs, expected = out / "input.hex", out / "expected.hex"
    widths = (1,1,1,bank_width,epoch,16,3,32,32,32,count_width,count_width,age,count_width,
              banks*epoch,banks,banks)
    with inputs.open("w",encoding="ascii") as stimulus, expected.open("w",encoding="ascii") as predictions:
        for edge in range(cycles):
            offered = traffic.offer(edge)
            observed = model.step(offered)
            traffic.observe(offered,observed)
            print(*(f"{value:x}" for value in offered.words()),file=stimulus)
            print(f"{concatenate(observed.words(),widths):x}",file=predictions)
    required = ("batch","timer","full","held_cycles","faulted_cycles","exhausted_cycles",
                "cfg_errors","tail_wraps","release_rows","epoch_steps")
    if cycles >= 3000 and any(not traffic.metrics[name] for name in required):
        raise AssertionError(f"a required notification scenario was missed: {traffic.metrics}")
    return inputs,expected,dict(traffic.metrics)


def run(args):
    for name,geometry in PROFILES.items():
        out = args.build / name
        out.mkdir(parents=True,exist_ok=True)
        inputs,expected,summary = vectors(out,geometry,args.cycles,args.seed+geometry[0])
        binary = out / "broker.vvp"
        bench = "tb_dma_cq_notifications"
        parameters = ("BANKS","RING_LOG","AGE_W","EPOCH_W")
        subprocess.run(
            [args.iverilog,"-g2012","-s",bench,
             *(f"-P{bench}.{key}={value}" for key,value in zip(parameters,geometry)),
             "-o",str(binary),"dma_cq_notifications.sv",f"{bench}.sv"],
            check=True,
        )
        subprocess.run([args.vvp,str(binary),f"+input={inputs}",f"+expected={expected}"],check=True)
        print(f"{name}: {summary}",flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--iverilog",default="iverilog")
    parser.add_argument("--vvp",default="vvp")
    parser.add_argument("--build",type=Path,default=Path("build/notify/cycles"))
    parser.add_argument("--cycles",type=int,default=5000)
    parser.add_argument("--seed",type=int,default=0x80823)
    args = parser.parse_args()
    if args.cycles < 1:
        parser.error("cycles must be positive")
    run(args)
