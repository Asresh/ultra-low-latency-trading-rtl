"""Independent execution lifecycle oracle and pin traces for paired settlement."""

from argparse import ArgumentParser
from collections import Counter
from dataclasses import dataclass
from pathlib import Path
from random import Random


MATCH, RESTART = 1, 11


@dataclass(frozen=True)
class Diagnostic:
    namespace: int
    status: int
    source: int
    key: int
    expected: int
    observed: int
    difference: int = 0


def execution(epoch, identity, bust, venue=5, session=71):
    return (epoch << 58) | (venue << 50) | (session << 34) | (identity << 2) | int(bust)


def payload(order, quantity, price, sale):
    return (order << 57) | (quantity << 33) | (price << 1) | sale


class Settlement:
    def __init__(self, namespaces, slots):
        self.namespaces = namespaces
        self.banks = [dict() for _ in range(namespaces)]
        self.capacities = [len(range(ns,slots,namespaces)) for ns in range(namespaces)]
        self.epochs = [0]*namespaces

    @staticmethod
    def balance(rows):
        position, cash, count = 0, 0, 0
        for state, fingerprint in rows.values():
            if state == "live":
                sign = -1 if fingerprint & 1 else 1
                quantity = (fingerprint >> 33) & 0xffffff
                price = (fingerprint >> 1) & 0xffffffff
                position += sign*quantity
                cash += sign*quantity*price
                count += 1
        return position,cash,count

    def event(self, diagnosis):
        epoch, kind = diagnosis.key >> 58, diagnosis.key & 3
        identity = (diagnosis.key >> 2) & ((1 << 56)-1)
        namespace = diagnosis.namespace
        if namespace >= self.namespaces:
            return 8,0,0,0,0,0
        rows = self.banks[namespace]
        original, saved = rows.get(identity,("free",None))
        if diagnosis.status == RESTART:
            flags = diagnosis.key & ((1 << 58)-1)
            if diagnosis.source != 3 or flags or diagnosis.expected or diagnosis.observed or diagnosis.difference:
                verdict = 8
            elif self.epochs[namespace] >= epoch:
                verdict = 7
            else:
                self.epochs[namespace] = epoch
                verdict = 9
            new_state = "free"
        else:
            record = diagnosis.observed
            quantity = (record >> 33) & 0xffffff
            original_id = identity & 0xffffffff
            if (diagnosis.source >= 2 or diagnosis.difference or diagnosis.expected != record or
                    not quantity or not original_id or kind >= 2):
                verdict = 8
            elif self.epochs[namespace] != epoch:
                verdict = 7
            elif saved is not None and record != saved:
                verdict = 5
            elif original == "free":
                if len(rows) == self.capacities[namespace]:
                    verdict = 6
                else:
                    rows[identity] = ("waiting" if kind else "live",record)
                    verdict = 2 if kind else 0
            elif (kind and original == "live") or (not kind and original == "waiting"):
                rows[identity] = ("closed",saved)
                verdict = 1 if kind else 3
            else:
                verdict = 4
            new_state = rows.get(identity,("free",None))[0]
        state = {"free":0,"live":1,"waiting":2,"closed":3}[new_state]
        return verdict,state,self.epochs[namespace],*self.balance(rows)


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
