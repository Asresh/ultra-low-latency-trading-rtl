"""Independent execution lifecycle oracle and pin traces for paired settlement."""

from argparse import ArgumentParser
from collections import Counter
from pathlib import Path
from random import Random

from settlement_model import MATCH, RESTART, Diagnostic, Settlement, execution, payload



def pack(fields):
    word = 0
    for value,width in fields:
        word = (word << width) | (int(value) & ((1 << width)-1))
    return word


def join(values,width):
    return pack((n,width) for n in reversed(tuple(values)))


def trace(path,namespaces,slots,cycles,seed):
    rng=Random(seed)
    ns_w,cw=namespaces.bit_length(),slots.bit_length()
    pos_w,cash_w=25+cw,57+cw
    current=None
    pending=None
    count, held, ignored=Counter(),0,0
    settlement=Settlement(namespaces,slots)
    buy=payload(3,11,25,0)
    sell=payload(18,3,17,1)
    change=payload(3,12,25,0)

    def match(ns,epoch,identity,bust,body):
        return Diagnostic(ns,MATCH,identity & 1,execution(epoch,identity,bust),body,body)

    template={
        1:match(0,0,1,False,buy),
        3:match(0,0,1,False,buy),
        5:match(0,0,1,True,change),
        7:match(0,3,1,True,buy),
        9:Diagnostic(0,RESTART,3,2 << 58,0,0),
        11:match(0,0,1,False,buy),
        13:match(0,2,1,False,buy),
        18:match(0,2,1,True,buy),
        20:match(0,2,2,True,sell),
        22:match(0,2,2,False,sell),
        24:match(0,2,3,False,sell),
        26:Diagnostic(0,MATCH,0,execution(2,2,False),buy,sell,8),
        28:Diagnostic(0,2,0,execution(2,6,False),buy,sell,4),
        30:match(namespaces,0,1,False,buy)
    }
    with path.open("w") as output:
        for cycle in range(cycles):
            phase=cycle%320
            reset=phase==0
            if reset:
                current=pending=None
                settlement=Settlement(namespaces,slots)
            if phase<40:
                ready=not 13<=phase<=16
                if current is None:
                    current=template.get(phase)
            else:
                ready=rng.randrange(4)!=0
                if current is None and rng.randrange(4):
                    namespace=rng.randrange(namespaces)
                    ns_epoch=settlement.epochs[namespace]
                    identity=rng.randrange(1,8)
                    if rng.randrange(13)==0:
                        current=Diagnostic(namespace,RESTART,3,(ns_epoch+1)<<58,0,0)
                    elif rng.randrange(8)==0:
                        current=Diagnostic(namespace,7,0,execution(ns_epoch,identity,0),buy,buy)
                    else:
                        body=(buy,sell,change)[identity % 3]
                        if rng.randrange(15)==0:
                            body=payload(5,0xffffff,0xffffffff,1)
                        epoch=ns_epoch if rng.randrange(6) else max(0,ns_epoch-1)
                        current=match(namespace,epoch,identity,bool(rng.randrange(2)),body)
            relevant=current is not None and current.status in (RESTART,MATCH)
            s_ready=not reset and (not relevant or pending is None or ready)
            s_word=0 if current is None else pack((
                (1,1),(current.namespace,ns_w),(current.status,4),(current.source,2),
                (current.key,74),(current.expected,89),(current.observed,89),(current.difference,4)))
            result=0
            if pending:
                event, fields = pending
                status,state,epoch,position,cash,opened=fields
                result=pack(((1,1),(status,4),(event.namespace,ns_w),(event.key,74),(epoch,16),
                             (state,2),(position,pos_w),(cash,cash_w),(opened,cw)))
            totals=[settlement.balance(bank) for bank in settlement.banks]
            row=(reset,ready,s_word,s_ready,result,
                 join((x[0] for x in totals),pos_w),join((x[1] for x in totals),cash_w),
                 join((x[2] for x in totals),cw),join(settlement.epochs,16),
                 sum(len(bank) for bank in settlement.banks))
            output.write(" ".join(f"{int(x):x}" for x in row)+"\n")
            if reset:
                continue
            if pending:
                if ready:
                    count[pending[1][0]]+=1
                    pending=None
                else:
                    held+=1
            if current and s_ready:
                if relevant:
                    pending=(current,settlement.event(current))
                else:
                    ignored+=1
                current=None
    if set(count)!=set(range(10)) or not (held and ignored):
        raise AssertionError(f"incomplete settlement test {count=} {held=} {ignored=}")
    print(f"Settlement oracle: {cycles} cycles; {sum(count.values())} receipts, "
          f"{held} held, {ignored} ignored, verdicts={dict(count)}")


if __name__=="__main__":
    client=ArgumentParser(description=__doc__)
    client.add_argument("path",type=Path)
    client.add_argument("--namespaces",type=int,required=True)
    client.add_argument("--slots",type=int,required=True)
    client.add_argument("--cycles",type=int,default=4800)
    client.add_argument("--seed",type=int,required=True)
    args=client.parse_args()
    trace(args.path,args.namespaces,args.slots,args.cycles,args.seed)
