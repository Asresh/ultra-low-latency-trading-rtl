"""Generate source beat tapes and independent packet-byte/diagnostic oracles."""
from dataclasses import dataclass, replace
from pathlib import Path
import argparse
import random


@dataclass(frozen=True)
class Beat:
    word: int
    keep: int
    last: bool
    tag: int


def packet(body, width, tag):
    output = []
    for offset in range(0,len(body),width):
        chunk=body[offset:offset+width]
        output.append(Beat(int.from_bytes(chunk.ljust(width,b"\xc7"),"little"),
                           (1<<len(chunk))-1,offset+width>=len(body),tag))
    return output


def evaluate(beats, in_width, out_width, capacity):
    tag=beats[0].tag
    selected=bytearray()
    status=0
    for beat in beats:
        lanes=[(beat.word>>(8*i))&255 for i in range(in_width) if beat.keep&(1<<i)]
        selected.extend(lanes)
        if not status:
            if not beat.keep or beat.keep&(beat.keep+1) or (not beat.last and len(lanes)!=in_width):
                status=1
            elif beat.tag!=tag:
                status=2
            elif len(selected)>capacity:
                status=3
    result=[]
    if not status:
        for offset in range(0,len(selected),out_width):
            data=selected[offset:offset+out_width]
            result.append((int.from_bytes(data,"little"),(1<<len(data))-1))
    return tag,len(selected),status,result


def fixture(in_width,out_width,capacity,seed,count):
    rng=random.Random(seed)
    supplied=[]
    # Abort/reuse probes use the same tag and visibly different full payloads.
    supplied.append(packet(bytes((3*i+1)&255 for i in range(capacity)),in_width,0x42))
    supplied.append(packet(bytes((5*i+0x50)&255 for i in range(capacity)),in_width,0x42))
    supplied.append(packet(bytes((7*i+0x80)&255 for i in range(capacity)),in_width,0x63))
    for idx in range(count):
        kind=idx%7
        length=capacity+1 if kind==3 else rng.randint(1,capacity)
        if kind==2:
            length=max(length,in_width+1)
        beats=packet(rng.randbytes(length),in_width,0x1240+idx)
        if kind==1:
            beats[-1]=replace(beats[-1],keep=0)
        if kind==2:
            beats[-1]=replace(beats[-1],tag=beats[-1].tag^0x40)
        supplied.append(beats)
    return supplied


def write_tape(path,in_width,out_width,capacity,seed,count):
    frames=fixture(in_width,out_width,capacity,seed,count)
    with path.open("w",encoding="ascii") as output:
        output.write(f"{len(frames)}\n")
        for beats in frames:
            tag,length,status,converted=evaluate(beats,in_width,out_width,capacity)
            output.write(f"{len(beats)} {len(converted)} {tag:x} {length} {status}\n")
            for beat in beats:
                output.write(f"{beat.word:x} {beat.keep:x} {int(beat.last)} {beat.tag:x}\n")
            for word,keep in converted:
                output.write(f"{word:x} {keep:x}\n")
    print(f"Packet-epoch oracle wrote {len(frames)} independent frame records, {in_width}→{out_width}")


if __name__=="__main__":
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output",type=Path)
    parser.add_argument("--input",type=int,default=3)
    parser.add_argument("--width",type=int,default=5)
    parser.add_argument("--capacity",type=int,default=47)
    parser.add_argument("--count",type=int,default=72)
    parser.add_argument("--seed",type=int,default=10927)
    a=parser.parse_args()
    write_tape(a.output,a.input,a.width,a.capacity,a.seed,a.count)
