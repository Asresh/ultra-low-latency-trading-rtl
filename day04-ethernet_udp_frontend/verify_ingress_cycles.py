"""Compare all class ingress pins and snapshot selections with an independent oracle."""

import argparse
from pathlib import Path
import subprocess

from ingress_cycle_model import Machine, Traffic
from net_wire import bit_fields


PROFILES = {
    "tiny": (1, 1, 9, 5, 5),
    "medium": (3, 2, 31, 8, 8),
    "odd": (5, 3, 63, 10, 12),
}


def vectors(directory, geometry, cycles, seed):
    classes, depth, payload, token_width, counters = geometry
    class_width = max(1, (classes-1).bit_length())
    traffic = Traffic(classes,payload,token_width,seed)
    model = Machine(classes,depth,payload,counters)
    widths = (1,1,1,1,1,3,384,16,classes,384*classes,classes,64*classes,8*classes,classes,classes,64,32)
    stimulus, golden = directory / "input.hex",directory / "expected.hex"
    with stimulus.open("w") as inputs,golden.open("w") as outputs:
        for edge in range(cycles):
            offer = traffic.inputs(edge,class_width=class_width)
            pins = model.step(offer)
            traffic.consume(offer,pins)
            print(*(f"{int(value):x}" for value in offer.words()),file=inputs)
            print(f"{bit_fields(*zip(pins.words(),widths)):x}",file=outputs)
    required = ("QUEUED","NATIVE","CLASS","LENGTH","POLICY","FULL","COPY","metadata","bodies","snapshots")
    if cycles >= 3500 and any(not traffic.metrics[key] for key in required):
        raise AssertionError(f"an ingress cycle outcome was not reached: {traffic.metrics}")
    return stimulus, golden, dict(traffic.metrics)


def validate(args):
    for name, geometry in PROFILES.items():
        directory = args.build / name
        directory.mkdir(parents=True,exist_ok=True)
        inputs,expected,observations = vectors(directory,geometry,args.cycles,args.seed+geometry[0])
        binary = directory / "ingress.vvp"
        top = "tb_eth_ingress_queues"
        options = ("CLASSES","DEPTH","MAX_PAYLOAD","TOKEN_W","COUNTER_W")
        subprocess.run([
            args.iverilog,"-g2012","-I.","-s",top,
            *(f"-P{top}.{key}={value}" for key,value in zip(options,geometry)),
            "-o",str(binary),"eth_ingress_class_fifo.sv","eth_ingress_queues.sv",f"{top}.sv",
        ],check=True)
        subprocess.run([args.vvp,str(binary),f"+input={inputs}",f"+expected={expected}"],check=True)
        print(f"{name}: {observations}",flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--iverilog",default="iverilog")
    parser.add_argument("--vvp",default="vvp")
    parser.add_argument("--build",type=Path,default=Path("build/ingress/cycles"))
    parser.add_argument("--seed",type=int,default=40454)
    parser.add_argument("--cycles",type=int,default=5000)
    args = parser.parse_args()
    if args.cycles <= 0:
        parser.error("the cycle count must be positive")
    validate(args)
