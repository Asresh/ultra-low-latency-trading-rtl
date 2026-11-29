"""Independent rotating request and physical acknowledgement checker."""

from argparse import ArgumentParser
from collections import deque
from pathlib import Path
from random import Random


def make_vectors(filename, paths, count, seed):
    rng=Random(seed)
    order=deque(range(paths))
    offered=[None]*paths
    held=None
    pending=None
    receipt=None
    received=0
    corrupt=0
    cycles=[]
    for tick in range(count):
        for adapter in order:
            if offered[adapter] is None and rng.randrange(3):
                offered[adapter]=rng.getrandbits(12)
        mask=sum((word is not None)<<i for i,word in enumerate(offered))
        buses=sum((0 if word is None else word)<<(12*i) for i,word in enumerate(offered))
        can_return=rng.randrange(4)>0
        sinks=[rng.randrange(4)>0 for _ in range(paths)]
        accept=sum(ready<<i for i,ready in enumerate(sinks))
        if pending is not None and receipt is None and rng.randrange(3):
            actual,identifier=pending
            receipt=(actual if rng.randrange(8) else (actual+1)%(paths+1),identifier ^ 0x58d9)
        candidate=held
        if pending is None and candidate is None:
            candidate=next((i for i in order if offered[i] is not None),None)
        return_valid=pending is None and candidate is not None
        returned=offered[candidate] if return_valid else 0
        can_receive=pending is not None and sinks[pending[0]]
        req_ready=(1<<candidate) if return_valid and can_return else 0
        data_ready=receipt is not None and pending is not None
        chosen_path=receipt[0] if receipt else 0
        reply=receipt[1] if receipt else 0
        routed=(1<<pending[0]) if data_ready else 0
        error=data_ready and chosen_path!=pending[0]
        row=(int(tick==0),mask,buses,can_return,receipt is not None,chosen_path,reply,accept,
             return_valid,0 if candidate is None else candidate,returned,req_ready,can_receive,routed,error)
        cycles.append(" ".join(f"{int(value):x}" for value in row))
        if tick==0:
            held=pending=receipt=None
            continue
        if return_valid:
            if can_return:
                pending=(candidate,offered[candidate])
                offered[candidate]=None
                held=None
                order.rotate(-(order.index(candidate)+1))
            else:
                held=candidate
        if data_ready and can_receive:
            pending=receipt=None
            received+=1
            corrupt+=error
    filename.write_text("\n".join(cycles)+"\n")
    print(f"Return oracle: {len(cycles)} clocks, {received} owned acknowledgements, {corrupt} address mismatches")


def main():
    parser=ArgumentParser(description=__doc__)
    parser.add_argument("filename",type=Path)
    parser.add_argument("--paths",type=int,required=True)
    parser.add_argument("--cycles",type=int,default=2000)
    parser.add_argument("--seed",type=int,default=16189)
    args=parser.parse_args()
    make_vectors(args.filename,args.paths,args.cycles,args.seed)


if __name__=="__main__":
    main()
