"""Native OCO campaign and end-to-end archive replay."""

import argparse
from collections import Counter
from dataclasses import replace
from pathlib import Path
from random import Random
import subprocess

from oco_checkpoint import OcoCheckpoint, snapshots
from reserve_checkpoint import BadCheckpoint, extract, write_tape
from reserve_model import Command, ImportPart, Kind, Management, Operation, Prevention, Reject, TimeInForce
from reserve_oco_model import OCO_PROFILES, OcoMatcher, PairCommand, PairResult, pair_command, strict_begin
from reserve_verify import Scoreboard, parse_trace

CAPTURE_TAG = 0x5A20


class Fixture:
    def __init__(self, g, seed):
        self.g = g
        self.rng = Random(seed)
        self.reference = OcoMatcher(g)
        self.actions = []
        self.next_tag = 0
        self.near = min(1,g.prices-1)
        self.far = g.prices-1

    def pause(self, cycles, *, stall=False):
        self.actions.append(f"{3 if stall else 1} 0 0 {cycles:x}")

    def reset(self):
        self.actions.append("2 0 0 0")
        self.reference.reset()

    def add(self, command, explicit_tag=False):
        if not explicit_tag:
            self.next_tag += 1
            command = replace(command, tag=self.next_tag & ((1 << self.g.tag_width)-1))
        self.actions.append(f"0 {command.bank:x} {command.tag:x} {command.payload(self.g):x}")
        return [event.result for event in self.reference.execute(command)]

    def order(self, oid, *, qty=1, peak=0, owner=1, side=1, price=None, bank=0,
              tif=TimeInForce.GTC, stp=Prevention.NONE):
        return self.add(Command(bank=bank, order_id=oid, price=self.near if price is None else price,
                                quantity=qty, display=peak, owner=owner, side=side, tif=tif, stp=stp))

    def pair(self, key, peer=0, *, bank=0, owner=1, action=PairCommand.LINK, cancel=False):
        return self.add(pair_command(self.g,key,peer,bank=bank,owner=owner,action=action,cancel=cancel))

    def native(self, op, oid=0, *, bank=0, owner=1, **fields):
        return self.add(Command(bank=bank,operation=op,order_id=oid,owner=owner,**fields))

    def snapshot(self, tag=None, bank=0):
        cmd = Command(bank=bank,operation=Operation.SNAPSHOT,tag=tag or 0)
        return self.add(cmd, explicit_tag=tag is not None)

    def reset_between_cases(self):
        self.pause(22)
        self.reset()

    def trigger(self):
        g = self.g
        a, b = min(3,g.max_quantity-1), min(5,g.max_quantity)
        self.order(0, qty=a, peak=1)
        self.order(1, qty=b)
        assert self.pair(0,1,owner=2)[0].reason == Reject.OWNER
        assert self.pair(0,0)[0].reason == Reject.ID
        assert self.pair(0,1)[0].reason == PairResult.LINKED
        assert self.pair(0,1)[0].reason == Reject.POLICY
        assert self.pair(1,action=PairCommand.QUERY)[0].refreshed
        self.snapshot(CAPTURE_TAG)
        failed = self.order(2,qty=a+1,side=0,owner=2,tif=TimeInForce.FOK)
        assert failed[0].reason == Reject.FOK
        same = self.order(2,side=0,owner=1,tif=TimeInForce.IOC,stp=Prevention.CANCEL_TAKER)
        assert same[0].kind == Kind.STP_TAKER
        self.pause(12,stall=True)
        traded = self.order(2,qty=a,side=0,owner=2,tif=TimeInForce.FOK)
        assert [event.kind for event in traded][:2] == [Kind.FILL,Kind.OCO]
        assert traded[1].maker == 1 and traded[1].quantity == b and not traded[1].last
        if g.banks > 1:
            self.order(1,bank=1,owner=2)
            self.native(Operation.ORDER,1,bank=1,owner=2)
        self.native(Operation.ORDER,1)
        self.snapshot()
        self.pause(10)
        self.order(0)
        self.order(1)
        self.pair(0,1)
        terminal = self.order(2,side=0,owner=2,tif=TimeInForce.IOC)
        assert [event.last for event in terminal] == [False,True]
        assert terminal[-1].reason == PairResult.TRIGGERED
        self.order(1)
        assert not self.pair(1,action=PairCommand.QUERY)[0].refreshed

    def lifecycle(self):
        self.reset_between_cases()
        high = self.g.slots-1  # Narrow profile encodes the peer across size fields.
        self.order(0,qty=2)
        self.order(high)
        self.pair(0,high)
        self.native(Operation.REDUCE,0,quantity=1)
        assert self.pair(0,action=PairCommand.QUERY)[0].level_count == high
        self.native(Operation.MANAGE,0,side=1,price=self.far,quantity=2,tif=Management.REPLACE)
        assert self.pair(high,action=PairCommand.QUERY)[0].level_count == 0
        event = self.order(1,side=0,price=self.far,owner=2,tif=TimeInForce.FOK)
        assert event[0].maker == high and event[1].maker == 0

        self.order(0)
        self.order(high)
        self.pair(0,high)
        self.native(Operation.CANCEL,0)
        assert not self.pair(high,action=PairCommand.QUERY)[0].refreshed
        self.order(0)
        self.pair(0,high)
        self.pair(0,action=PairCommand.REMOVE)
        assert not self.pair(high,action=PairCommand.QUERY)[0].refreshed
        self.pair(0,high)
        self.pause(8,stall=True)
        removed = self.pair(high,action=PairCommand.REMOVE,cancel=True)
        assert removed[0].kind == Kind.OCO and removed[0].reason == PairResult.CANCELLED
        self.snapshot()
        self.order(0)
        self.order(high)
        self.pair(0,high)
        events = self.order(1,side=0,price=self.far,owner=1,tif=TimeInForce.IOC,stp=Prevention.CANCEL_MAKER)
        assert [e.kind for e in events] == [Kind.STP_MAKER,Kind.STP_MAKER,Kind.EXPIRE]
        self.snapshot()

        self.order(0)
        self.order(high)
        self.pair(0,high)
        self.native(Operation.MANAGE,owner=1,tif=Management.CANCEL,quantity=0)
        self.order(0)
        assert not self.pair(0,action=PairCommand.QUERY)[0].refreshed
        self.native(Operation.CANCEL,0)

        self.order(0,side=0,price=0)
        if self.g.prices>1:
            self.order(high,price=self.far)
            self.pair(0,high)
            taken = self.order(1,side=0,price=self.far,owner=2,tif=TimeInForce.FOK)
            assert taken[0].maker==high and taken[-1].maker==0
        self.snapshot()

    def staging(self):
        self.reset_between_cases()
        row = dict(tif=ImportPart.ROW,quantity=2,display=1,import_visible=1,price=self.near,side=1)
        self.order(0)
        self.order(1)
        self.pair(0,1)
        self.native(Operation.IMPORT,2,tif=ImportPart.BEGIN)
        assert self.pair(1,0,action=PairCommand.STAGE)[0].reason == Reject.ABSENT
        self.native(Operation.IMPORT,1,**row)
        self.native(Operation.IMPORT,0,**row)
        assert self.pair(1,0,action=PairCommand.STAGE)[0].reason == PairResult.STAGED
        assert self.pair(0,action=PairCommand.QUERY)[0].reason == Reject.IMPORT
        self.native(Operation.IMPORT,tif=ImportPart.ABORT)
        assert self.pair(0,action=PairCommand.QUERY)[0].level_count == 1
        assert self.pair(0,1,action=PairCommand.STAGE)[0].reason == Reject.IMPORT
        begin = Command(operation=Operation.IMPORT,tif=ImportPart.BEGIN,order_id=2)
        assert self.add(strict_begin(self.g,begin,2))[0].reason == Reject.IMPORT
        self.add(strict_begin(self.g,begin,1))
        self.native(Operation.IMPORT,1,**row)
        self.native(Operation.IMPORT,0,**row)
        missing_pair = self.native(Operation.IMPORT,tif=ImportPart.COMMIT)
        assert missing_pair[0].reason == Reject.IMPORT
        self.pair(1,0,action=PairCommand.STAGE)
        assert self.pair(0,1,action=PairCommand.STAGE)[0].reason == Reject.IMPORT
        self.native(Operation.IMPORT,tif=ImportPart.COMMIT)
        self.snapshot()
        events = self.order(2,side=0,owner=2,tif=TimeInForce.IOC)
        assert events[0].maker == 1 and events[1].maker == 0

    def random(self, amount):
        rnd,g = self.rng,self.g
        for index in range(amount):
            if index and index % 193 == 0:
                self.reset()
            if index % 79 == 0:
                self.pause(8,stall=True)
            bank = rnd.randrange(g.banks)
            book = self.reference.books[bank]
            live = tuple(book.orders)
            vacant = tuple(set(range(g.slots))-set(live))
            possible = [(a,b) for a in live for b in live if a<b and a not in book.pairs and
                        b not in book.pairs and book.orders[a].owner==book.orders[b].owner]
            choice = rnd.randrange(15)
            if possible and choice<4:
                a,b = rnd.choice(possible)
                self.pair(a,b,bank=bank,owner=book.orders[a].owner)
            elif live and choice in (4,5,6,7):
                a = rnd.choice(live)
                owner = book.orders[a].owner
                if choice==4:
                    self.pair(a,bank=bank,owner=owner,action=PairCommand.QUERY)
                elif choice==5 and a in book.pairs:
                    self.pair(a,bank=bank,owner=owner,action=PairCommand.REMOVE,cancel=bool(rnd.getrandbits(1)))
                elif choice==6:
                    self.native(Operation.CANCEL,a,bank=bank,owner=owner)
                else:
                    self.native(Operation.REDUCE,a,bank=bank,owner=owner,quantity=max(0,book.orders[a].total-1))
            elif choice==8:
                self.snapshot(bank=bank)
            elif vacant:
                qty = rnd.randint(1,min(g.max_quantity,12))
                self.order(rnd.choice(vacant),qty=qty,peak=rnd.randrange(qty+1),owner=rnd.randrange(3),
                           side=rnd.randrange(2),price=rnd.randrange(g.prices),bank=bank,
                           tif=TimeInForce(rnd.randrange(4)),stp=Prevention(rnd.randrange(3)))
            else:
                a = rnd.choice(live)
                self.native(Operation.ORDER,a,bank=bank,owner=book.orders[a].owner)


def audit(trace, geometry):
    check = Scoreboard(geometry,OcoMatcher)
    actions = Counter()
    for sample in parse_trace(trace,geometry):
        check.step(sample)
        if sample.output_valid and sample.output_ready and sample.output.result.kind==Kind.OCO:
            actions[PairResult(sample.output.result.reason).name] += 1
    result = check.summary()
    return result["coverage"], actions, result["rejections"]


def simulate(args, tape, trace, wave=None):
    command = [args.vvp, str(args.sim), f"+tape={tape}", f"+trace={trace}"]
    if wave:
        command.append(f"+waveform={args.build / wave}")
    subprocess.run(command,check=True)


def check_replay(args, g, trace):
    selected = next((archive for tag,archive in snapshots(trace,g) if tag==CAPTURE_TAG),None)
    if selected is None or selected.pairs != ((0,1),):
        raise ValueError("the native snapshot did not record the seeded pair")
    try:
        list(extract(parse_trace(trace,g),g))
    except BadCheckpoint as error:
        if "paired snapshot" not in str(error):
            raise
    else:
        raise ValueError("legacy extraction silently discarded a paired snapshot")
    name = args.build / "paired.oco"
    name.write_bytes(selected.to_bytes())
    archive = OcoCheckpoint.from_bytes(name.read_bytes())
    if archive != selected:
        raise ValueError("the original native OCO fields did not round-trip")
    destination = g.banks-1
    regenerated = list(archive.restore(100,bank=destination,capture_after=True))
    snapshot_tag = regenerated[-1].tag
    regenerated.append(Command(bank=destination,tag=150,order_id=2,price=min(1,g.prices-1),
                               quantity=1,owner=2,side=0,tif=TimeInForce.IOC))
    path, observed = args.build / "restore.txt", args.build / "restored.trace"
    write_tape(regenerated,g,path)
    simulate(args,path,observed,'restore.vcd' if args.wave else None)
    _, pair_actions, _ = audit(observed,g)
    replay = next(image for tag,image in snapshots(observed,g) if tag==snapshot_tag)
    if pair_actions["TRIGGERED"]!=1 or replay.pairs!=archive.pairs or replay.base.orders!=archive.base.orders:
        raise ValueError("restored orders or pair priority did not survive native import")
    print(f"PASS native OCO archive: {len(archive.base.orders)} orders, {archive.pairs}, bank {destination}, triggered once")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("params","run"))
    parser.add_argument("--profile",choices=OCO_PROFILES,default="default")
    parser.add_argument("--sim",type=Path)
    parser.add_argument("--build",type=Path)
    parser.add_argument("--vvp",default="vvp")
    parser.add_argument("--seed",type=int,default=87336)
    parser.add_argument("--count",type=int,default=420)
    parser.add_argument("--wave",action="store_true")
    args = parser.parse_args()
    g=OCO_PROFILES[args.profile]
    if args.action=="params":
        print(" ".join(f"-Ptb_reserve_matching_engine.{key}={value}"
                       for key,value in dict(g.arguments(),ENABLE_OCO=1).items()))
        return
    args.build.mkdir(parents=True,exist_ok=True)
    fixture=Fixture(g,args.seed)
    fixture.trigger()
    if not args.wave:
        fixture.lifecycle()
        fixture.staging()
        fixture.random(args.count)
    tape, trace = args.build / "commands.txt", args.build / "native.trace"
    tape.write_text("\n".join(fixture.actions)+"\n",encoding="ascii")
    simulate(args,tape,trace,'native.vcd' if args.wave else None)
    coverage,pairs,rejects=audit(trace,g)
    if not pairs["TRIGGERED"] or not rejects["FOK"]:
        raise ValueError("the native scenario lost the OCO trigger or exact FOK rejection")
    if not args.wave and set(pairs)!=set(code.name for code in PairResult):
        raise ValueError("missing pair operation coverage")
    print(f"PASS {args.profile} OCO: {coverage}; pairs {dict(pairs)}; rejects {rejects}")
    check_replay(args,g,trace)


if __name__=="__main__":
    main()
