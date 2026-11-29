"""Build and audit an actual scheduled-auction to reserve-engine fixture."""

from argparse import ArgumentParser
from collections import Counter
from dataclasses import dataclass
from enum import IntEnum
from pathlib import Path
from random import Random

from auction_model import Auction, Command as AuctionCommand, Geometry as AuctionGeometry, Kind as AuctionKind, Op
from auction_model import pack
from reserve_model import Command, Geometry, ImportPart, Kind, Operation, ReserveMatcher, TimeInForce


class Act(IntEnum):
    RESET = 0
    START = 1
    AUCTION = 2
    AUCTION_RESULT = 3
    SCHEDULE = 4
    HOST = 5
    HOST_RESULT = 6
    DONE = 7
    AUDIT_ROW = 8
    HOLD = 9
    FAULT = 10
    WAIT = 11
    COVERED = 12
    OFFER_HELD = 13
    RELEASE_HELD = 14
    QUEUE_COHORT = 15
    DRAIN_COHORT = 16


class Status(IntEnum):
    OK = 0
    BANK = 1
    TIMEOUT = 2
    TRACE = 3
    LIMIT = 4
    NONEMPTY = 5
    REJECTED = 6
    PROTOCOL = 7
    UNCERTAIN = 8
    QUARANTINED = 9


@dataclass(frozen=True)
class Profile:
    auction: AuctionGeometry
    reserve: Geometry

    def bench_parameters(self):
        a, r = self.auction, self.reserve
        return {
            "BANKS": r.banks, "A_PRICES": a.prices, "A_SLOTS": a.slots,
            "R_PRICES": r.prices, "R_SLOTS": r.slots, "QTY_W": r.quantity_width,
            "OWNER_W": r.owner_width, "EPOCH_W": a.epoch_bits, "TAG_W": r.tag_width,
            "SEQ_W": r.sequence_width, "DEPTH": r.command_depth,
        }

    def host_reply(self, event):
        r = self.reserve
        word = event.result.payload(r)
        return pack(
            (event.bank,event.tag,event.command_sequence,event.event_sequence,event.order_id,word),
            (r.bank_width,r.tag_width,r.sequence_width,r.sequence_width,r.id_width,
             sum(width for _, width in r.result_layout()))
        )

    def carry_row(self, event):
        r = self.reserve
        return pack(
            (event.side,event.first,event.price,event.quantity,event.first_owner),
            (1,r.id_width,r.price_width,r.quantity_width,r.owner_width)
        )

    def completion(self, verdict, bank, epoch, tag, close_cmd=0, close_event=0, reserve_event=0,
                   tick=0, paired=0, trades=0, expires=0, carries=0, previous=0, reason=0, committed=0):
        a, r = self.auction, self.reserve
        return pack(
            (verdict,bank,epoch,tag,close_cmd,close_event,reserve_event,tick,paired,trades,expires,
             carries,previous,reason,committed),
            (4,r.bank_width,a.epoch_bits,r.tag_width,r.sequence_width,r.sequence_width,r.sequence_width,
             a.price_bits,a.sum_bits,a.order_bits,a.order_bits,r.id_width,r.id_width,4,1)
        )


PROFILES = {
    "default": Profile(AuctionGeometry(9,8,10,4,4,12), Geometry(2,8,6,10,3,3,5,4,12)),
    "wide": Profile(AuctionGeometry(16,13,24,8,6,16), Geometry(3,12,10,24,4,4,7,8,16)),
    "small": Profile(AuctionGeometry(7,5,8,4,3,12), Geometry(2,6,4,8,1,1,3,4,12)),
}


@dataclass(frozen=True)
class Transcript:
    bank: int
    epoch: int
    tag: int
    command_sequence: int
    event_sequence: int
    results: tuple

    @property
    def carry(self):
        return [event for event in self.results if event.kind == AuctionKind.CARRY]

    @property
    def clearing(self):
        return self.results[0]

    @property
    def done(self):
        return self.results[-1]


class Campaign:
    def __init__(self, profile, seed):
        self.profile = profile
        self.rng = Random(seed)
        self.plan = []
        self.trace = []
        self.verdicts = Counter()
        self.tag = 0

    def emit(self, act, *fields):
        assert len(fields) <= 8
        fields = (*fields,*([0] * (8-len(fields))))
        self.plan.append(f"{int(act)} " + " ".join(f"{int(value):x}" for value in fields))

    def reset(self):
        self.emit(Act.RESET)
        self.trace.append(("X",))
        a, r = self.profile.auction, self.profile.reserve
        self.auctions = [Auction(a) for _ in range(r.banks)]
        self.reserve = ReserveMatcher(r)
        self.auction_commands = [0] * r.banks
        self.auction_events = [0] * r.banks
        self.quarantine = 0
        self.tag = 0

    def next_tag(self):
        self.tag = (self.tag + 1) & ((1 << self.profile.reserve.tag_width)-1)
        return self.tag

    def auction(self, bank, order, scheduled=False, *, min_hold=0, cohort=False):
        a, r = self.profile.auction, self.profile.reserve
        if not scheduled:
            self.emit(Act.AUCTION,bank,order.pack(a))
        results = self.auctions[bank].execute(order)
        seq = self.auction_commands[bank]
        self.auction_commands[bank] = (seq+1) & r.sequence_mask
        for event in results:
            assert event.reason == 0
            event_seq = self.auction_events[bank]
            self.emit(Act.QUEUE_COHORT if cohort else Act.AUCTION_RESULT,
                      bank,seq,event_seq,int(scheduled),0,event.pack(a),
                      min_hold+self.rng.randrange(3))
            self.auction_events[bank] = (event_seq+1) & r.sequence_mask
        return Transcript(bank,order.epoch,order.tag,seq,event_seq,tuple(results))

    def begin_auction(self, bank, *, low=0, high=None, price=4, half=False):
        a = self.profile.auction
        epoch = (self.auctions[bank].epoch + 1) & a.epoch_mask
        self.auction(bank,AuctionCommand(
            Op.OPEN,epoch,self.next_tag(),price=price,low=low,
            high=a.prices-1 if high is None else high,reference_half=half
        ))
        return epoch

    def add(self, bank, epoch, ref, *, price=4, quantity=12, side=0, owner=1, carry=True, market=False):
        self.auction(bank,AuctionCommand(
            Op.ADD,epoch,self.next_tag(),id=ref,owner=owner,side=side,carry=carry,
            price=price,quantity=quantity,market=market
        ))

    def watch(self, bank, epoch, *, wait=0, tag=None):
        tag = self.next_tag() if tag is None else tag
        self.emit(Act.START,bank,epoch,tag,wait)
        return tag

    def schedule(self, bank, epoch, tag, *, stalls=0):
        self.emit(Act.SCHEDULE,1 << bank,epoch << (self.profile.auction.epoch_bits*bank),5,tag,0)
        close = self.auction(bank,AuctionCommand(Op.CLOSE,epoch,tag),scheduled=True,min_hold=stalls)
        assert close.clearing.kind == AuctionKind.CLEARING and close.done.kind == AuctionKind.DONE
        return close

    def record_command(self, order):
        g = self.profile.reserve
        self.trace.append(("C",order.bank,order.tag,order.payload(g)))
        responses = self.reserve.execute(order)
        for event in responses:
            self.trace.append(("R",event.bank,event.tag,event.command_sequence,event.event_sequence,
                               event.order_id,event.result.payload(g)))
        return responses

    def host(self, bank, operation, *, hold=False, offer=False, **kwargs):
        order = Command(bank=bank,tag=self.next_tag(),operation=operation,**kwargs)
        self.emit(Act.OFFER_HELD if offer else Act.HOST,bank,order.tag,order.payload(self.profile.reserve))
        if offer:
            return order
        responses = self.record_command(order)
        if not hold:
            self.read_host(responses)
        return responses

    def read_host(self, responses):
        for event in responses:
            self.emit(Act.HOST_RESULT,self.profile.host_reply(event),self.rng.randrange(4))

    def finish(self, verdict, bank, epoch, tag, *, held=True, **metadata):
        if verdict == Status.UNCERTAIN:
            self.quarantine |= 1 << bank
        self.verdicts[verdict] += 1
        lock = self.quarantine | ((1 << bank) if held else 0)
        self.emit(Act.DONE,self.profile.completion(verdict,bank,epoch,tag,**metadata),
                  self.rng.randrange(2,9),lock,self.quarantine)

    def audit_rows(self, rows):
        for index, row in enumerate(rows):
            self.emit(Act.AUDIT_ROW,index,1,self.profile.carry_row(row))
        self.emit(Act.AUDIT_ROW,len(rows),0,0)

    def features(self, close, rows):
        clearing, terminal = close.clearing, close.done
        return dict(close_cmd=close.command_sequence,close_event=close.event_sequence,
                    tick=clearing.price,paired=clearing.quantity,trades=terminal.count,
                    expires=terminal.expired,carries=len(rows))

    def handoff(self, close, *, bad_auction=0, bad_native=0):
        g = self.profile.reserve
        b, tag = close.bank, close.tag
        rows = [row for row in close.carry if row.first < g.slots and row.price < g.prices]
        metadata = self.features(close,rows)
        if bad_auction:
            if bad_auction == 1:
                # Only a singleton carry is used for this sequence-error fixture.
                assert len(rows) == 1
                rows.clear()
            elif bad_auction == 3:
                # The second residual is relabeled with the first one's ID.
                assert [row.first for row in rows] == [0,1]
                rows.pop()
            metadata["carries"] = len(rows)
            verdict = Status.TRACE
        elif len(rows) != len(close.carry):
            verdict = Status.LIMIT
        else:
            verdict, extra = self.match_import(close,rows,bad_native)
            metadata.update(extra)
        self.finish(verdict,b,close.epoch,tag,**metadata)
        self.audit_rows(rows)
        self.emit(Act.FAULT,0,0)
        return verdict

    def match_import(self, close, rows, bad_native):
        b, tag = close.bank, close.tag

        def use(operation=Operation.IMPORT, **fields):
            fields.setdefault("quantity",0)
            return self.record_command(Command(bank=b,tag=tag,operation=operation,**fields))[-1]

        prior = use(Operation.SNAPSHOT)
        if bad_native == 2:
            return Status.PROTOCOL,dict(reserve_event=prior.event_sequence)
        if prior.result.level_count:
            return Status.NONEMPTY,dict(reserve_event=prior.event_sequence,previous=prior.result.level_count)
        open_import = use(tif=ImportPart.BEGIN,order_id=len(rows))
        if open_import.result.kind == Kind.REJECT:
            return Status.REJECTED,dict(reserve_event=open_import.event_sequence,reason=open_import.result.reason)
        assert open_import.result.kind == Kind.IMPORT
        for row in rows:
            loaded = use(tif=ImportPart.ROW,side=row.side,order_id=row.first,price=row.price,
                         quantity=row.quantity,import_visible=row.quantity,owner=row.first_owner)
            if loaded.result.kind == Kind.REJECT:
                aborted = use(tif=ImportPart.ABORT)
                assert aborted.result.kind == Kind.IMPORT
                return Status.REJECTED,dict(reserve_event=aborted.event_sequence,reason=loaded.result.reason)
        committed = use(tif=ImportPart.COMMIT)
        assert committed.result.kind == Kind.IMPORT
        if bad_native == 1:
            return Status.UNCERTAIN,dict(reserve_event=committed.event_sequence)
        return Status.OK,dict(reserve_event=committed.event_sequence,committed=1)

    def directed_success(self):
        self.reset()
        epoch = self.begin_auction(0,half=True)
        self.add(0,epoch,2,quantity=13,owner=5)
        self.add(0,epoch,0,quantity=9,owner=4)
        self.add(0,epoch,1,quantity=5,side=1,owner=8,carry=False)
        self.add(0,epoch,3,price=1,quantity=4,carry=False)
        self.host(1,Operation.NEW,order_id=1,side=0,price=1,quantity=42,owner=2)
        inbox = self.host(0,Operation.LEVEL,side=0,price=4,hold=True)
        tag = self.watch(0,epoch)
        # The earlier ordinary response precedes the internal reserve probe.
        self.emit(Act.WAIT,4)
        close = self.schedule(0,epoch,tag,stalls=2)
        stuck = self.host(0,Operation.NEW,order_id=3,price=4,quantity=12,side=1,owner=7,
                          tif=TimeInForce.IOC,offer=True)
        self.emit(Act.HOLD,2,8,1)
        self.read_host(inbox)
        assert self.handoff(close) == Status.OK
        self.emit(Act.RELEASE_HELD)
        fills = self.record_command(stuck)
        assert [event.result.maker for event in fills] == [2,0]
        self.read_host(fills)
        self.host(0,Operation.SNAPSHOT)
        self.host(1,Operation.SNAPSHOT)
        # Show a busy unrelated bank completing while its peer is explicitly fenced.
        epoch = self.begin_auction(0)
        tag = self.watch(0,epoch)
        self.host(1,Operation.ORDER,order_id=1,owner=2)
        empty = self.schedule(0,epoch,tag)
        assert self.handoff(empty) == Status.NONEMPTY

    def directed_cohort(self):
        self.reset()
        epochs = []
        for bank in (0,1):
            epoch = self.begin_auction(bank)
            epochs.append(epoch)
            self.add(bank,epoch,bank,quantity=120+bank,owner=bank+2)
        tag = self.watch(0,epochs[0])
        packed_epochs = epochs[0] | (epochs[1] << self.profile.auction.epoch_bits)
        self.emit(Act.SCHEDULE,3,packed_epochs,6,tag,0)
        selected = self.auction(0,AuctionCommand(Op.CLOSE,epochs[0],tag),scheduled=True,cohort=True)
        self.auction(1,AuctionCommand(Op.CLOSE,epochs[1],tag),scheduled=True,cohort=True)
        self.emit(Act.DRAIN_COHORT)
        assert self.handoff(selected) == Status.OK
        assert self.host(0,Operation.ORDER,order_id=0,owner=2)[0].result.total == 120
        peer = self.host(1,Operation.SNAPSHOT)
        assert len(peer) == 1 and peer[0].result.level_count == 0

    def directed_faults(self):
        g = self.profile.reserve
        self.reset()
        tag = self.watch(g.banks,1)
        self.finish(Status.BANK,g.banks,1,tag,held=False)
        tag = self.watch(0,1,wait=7)
        self.finish(Status.TIMEOUT,0,1,tag)
        for fault in (1,2,3):
            epoch = self.begin_auction(0)
            self.add(0,epoch,0)
            if fault == 3:
                self.add(0,epoch,1)
            tag = self.watch(0,epoch)
            self.emit(Act.FAULT,fault,0)
            assert self.handoff(self.schedule(0,epoch,tag),bad_auction=fault) == Status.TRACE
        epoch = self.begin_auction(0)
        self.add(0,epoch,g.slots)
        tag = self.watch(0,epoch)
        assert self.handoff(self.schedule(0,epoch,tag)) == Status.LIMIT
        # A restrictive collar can leave crossed auction residuals outside the
        # clearing tick. Only the native reserve module decides that ROW failure.
        epoch = self.begin_auction(0,low=1,high=1,price=1)
        self.add(0,epoch,0,price=4)
        self.add(0,epoch,1,price=3,side=1)
        tag = self.watch(0,epoch)
        assert self.handoff(self.schedule(0,epoch,tag)) == Status.REJECTED
        after = self.host(0,Operation.SNAPSHOT)
        assert len(after) == 1 and not after[0].result.level_count
        # A previously opened manual restore owns its staged rows. A rejected
        # automatic BEGIN must not send ABORT against that unrelated writer.
        self.host(0,Operation.IMPORT,tif=ImportPart.BEGIN,order_id=1,quantity=0)
        self.host(0,Operation.IMPORT,tif=ImportPart.ROW,order_id=2,price=3,quantity=57,
                  import_visible=57,owner=3)
        epoch = self.begin_auction(0)
        self.add(0,epoch,0)
        tag = self.watch(0,epoch)
        assert self.handoff(self.schedule(0,epoch,tag)) == Status.REJECTED
        self.host(0,Operation.IMPORT,tif=ImportPart.COMMIT,quantity=0)
        restored = self.host(0,Operation.ORDER,order_id=2,owner=3)
        assert restored[0].result.total == 57
        self.host(0,Operation.CANCEL,order_id=2,owner=3,quantity=0)
        for fault, wanted in ((2,Status.PROTOCOL),(1,Status.UNCERTAIN)):
            epoch = self.begin_auction(0)
            self.add(0,epoch,0)
            tag = self.watch(0,epoch)
            self.emit(Act.FAULT,0,fault)
            assert self.handoff(self.schedule(0,epoch,tag),bad_native=fault) == wanted
        tag = self.watch(0,epoch)
        self.finish(Status.QUARANTINED,0,epoch,tag,held=False)
        self.host(1,Operation.SNAPSHOT)

    def randomize(self, trials):
        a, r = self.profile.auction, self.profile.reserve
        for iteration in range(trials):
            # Include wrap without reset across several failed reconciliations.
            if iteration % 6 == 0:
                self.reset()
            bank = self.rng.randrange(r.banks)
            half = bool(self.rng.getrandbits(1))
            tick = self.rng.randrange(1,min(a.prices,r.prices)-1)
            epoch = self.begin_auction(bank,price=tick,half=half)
            reference_ids = self.rng.sample(range(a.slots),self.rng.randrange(1,a.slots+1))
            for ref in reference_ids:
                market = self.rng.randrange(7)==0
                self.add(bank,epoch,ref,price=0 if market else self.rng.randrange(a.prices),
                         quantity=self.rng.randrange(1,min(a.quantity_max,100000)+1),
                         side=self.rng.randrange(2),owner=self.rng.randrange(1 << a.owner_bits),
                         carry=not market and bool(self.rng.getrandbits(1)),market=market)
            tag = self.watch(bank,epoch)
            close = self.schedule(bank,epoch,tag)
            self.handoff(close)
            self.host(bank,Operation.SNAPSHOT)

    def write(self, directory):
        self.emit(Act.COVERED,(1<<len(Status))-1)
        directory.mkdir(parents=True,exist_ok=True)
        (directory/"stimulus.txt").write_text("\n".join(self.plan)+"\n",encoding="ascii")
        expected = [" ".join((row[0],*(f"{field:x}" for field in row[1:]))) for row in self.trace]
        (directory/"expected.txt").write_text("\n".join(expected)+"\n",encoding="ascii")
        print("Planned verdicts",", ".join(f"{key.name}={self.verdicts[key]}" for key in Status))


def audit(directory):
    paths = [directory/"expected.txt",directory/"native.txt"]
    expected, actual = [
        [(tokens[0],*(int(token,16) for token in tokens[1:])) for tokens in
         (line.split() for line in path.read_text(encoding="ascii").splitlines())]
        for path in paths
    ]
    for index, (want, got) in enumerate(zip(expected,actual),1):
        if got != want:
            raise ValueError(f"native record {index} differs: expected {want}, got {got}")
    if len(expected) != len(actual):
        raise ValueError(f"native record count differs: expected {len(expected)}, got {len(actual)}")
    counts = Counter(row[0] for row in actual)
    print(f"Audited {counts['C']} exact native command words, {counts['R']} native receipts and {counts['X']} resets")


def main():
    parser=ArgumentParser(description=__doc__)
    parser.add_argument("action",choices=("generate","audit","parameters"))
    parser.add_argument("directory",nargs="?",type=Path)
    parser.add_argument("--profile",choices=sorted(PROFILES),default="default")
    parser.add_argument("--seed",type=int,default=79021)
    parser.add_argument("--trials",type=int,default=48)
    args=parser.parse_args()
    if args.trials < 0:
        parser.error("trials must be nonnegative")
    profile=PROFILES[args.profile]
    if args.action == "parameters":
        print(" ".join(f"-Ptb_auction_reserve_cutover.{key}={value}" for key,value in profile.bench_parameters().items()))
        return
    if args.directory is None:
        parser.error("directory is required")
    if args.action == "audit":
        audit(args.directory)
        return
    campaign=Campaign(profile,args.seed)
    campaign.directed_success()
    campaign.directed_cohort()
    campaign.directed_faults()
    campaign.randomize(args.trials)
    campaign.write(args.directory)


if __name__ == "__main__":
    main()
