"""Generate and verify independent synthetic and native MoldUDP comparison cases."""

from argparse import ArgumentParser
from collections import Counter
from pathlib import Path
from random import Random

from copy_integrity_model import A, B, REPAIR, MASK64, STORE, RESIDENT, LATE
from copy_integrity_model import Candidate, Geometry, Integrity, Vectors
from wire_codec import COMMON, decode_itch, make_packet, words


PURE_PROFILES = {
    "normal": Geometry(),
    "single": Geometry(19,2,1,2,7,1),
    "wide": Geometry(64,8,16,6,12,5),
}
NATIVE = Geometry(32,4,3,3,12,3)
SESSIONS = (b"INTGRITYA1", b"INTGRITYB1", b"INTGRITYA2")


def delete(ref):
    return b"D"+COMMON.pack(15,901,b"\x00\x01\x02\x03\x04\x05",ref)


class ReceiverScenario:
    """Predict the admitted copies independently from the real packet fixture."""

    def __init__(self):
        self.source = Random(149)
        self.vectors = []
        self.tapped = []
        self.market = []
        self.epoch = [0,0]
        self.sessions = [None,None]
        self.expected = [None,None]
        self.pending = [{},{}]

    def emit(self, act, *values):
        fields = [f"{value:x}" for value in values]
        self.vectors.append(f"{act} " + " ".join(fields+["0"]*(6-len(fields))))

    def install(self, slot, session, sequence):
        self.emit(0,slot,self.epoch[slot],int.from_bytes(session,"big"),sequence)
        self.epoch[slot] += 1
        self.sessions[slot] = session
        self.expected[slot] = sequence
        self.pending[slot].clear()

    def send(self, source, slot, session, first, *messages, bad=False):
        packet = make_packet(session,first,messages,declared_count=len(messages)+int(bad))
        for body, keep, sop, eop in words(packet,self.source):
            self.emit(1,source,slot,body,keep,int(sop)*2+int(eop))
        self.emit(2,32)
        if bad or session != self.sessions[slot]:
            return
        for index, body in enumerate(messages):
            self.classify(slot,source,(first+index)&MASK64,body)

    def classify(self, slot, source, sequence, body):
        relative = (sequence-self.expected[slot])&MASK64
        disposition = LATE if relative>>63 else RESIDENT if sequence in self.pending[slot] else STORE
        assert relative<NATIVE.window or disposition==LATE
        self.tapped.append((slot,self.epoch[slot],disposition,source,sequence,body))
        if disposition==STORE:
            self.pending[slot][sequence] = body
            while self.expected[slot] in self.pending[slot]:
                released = self.expected[slot]
                event = decode_itch(released,self.pending[slot].pop(released)).bits()
                self.market.append((slot,self.epoch[slot],event))
                self.expected[slot] = (released+1)&MASK64

    def check_counters(self, slot):
        for index in range(16):
            self.emit(4,slot,index)

    def build(self):
        a, b, updated = SESSIONS
        start = MASK64-1
        self.install(0,a,start)
        self.install(1,b,100)
        self.send(A,0,a,MASK64,delete(109))
        self.send(B,0,a,MASK64,delete(110))
        self.send(REPAIR,0,a,start,delete(200))
        self.send(A,0,a,start,delete(201))
        self.send(B,0,a,start,delete(202))
        self.send(B,1,b,100,delete(301))
        self.send(A,1,b,100,delete(301))
        self.send(B,0,a,0,delete(401))
        self.send(A,0,a,0,delete(401))
        self.send(A,0,a,1,delete(402),delete(403))
        self.send(B,0,a,MASK64,delete(109))
        self.send(B,0,a,2,delete(403)+b"\x00")
        self.send(A,0,a,3,delete(404),bad=True)
        self.emit(3,0,1)
        for source in (B,A,REPAIR,A,B,A,B):
            self.send(source,0,a,2,delete(403))
        self.send(A,1,b,101,delete(302))
        self.send(B,1,b,101,delete(303))
        self.check_counters(0)
        self.check_counters(1)
        self.install(0,updated,2)
        self.check_counters(0)
        self.emit(3,1,1)
        self.emit(2,8)
        self.send(A,0,updated,2,delete(500))
        self.send(B,0,updated,2,delete(500))
        self.send(B,0,a,3,delete(501))
        self.check_counters(0)
        self.check_counters(1)
        self.emit(2,12)
        return self

    def write(self, folder):
        (folder/"native-vectors.txt").write_text("\n".join(self.vectors)+"\n",encoding="ascii")


class NativeTrace:
    def __init__(self, folder):
        self.clock = {}
        self.copies = {}
        self.ranges = {}
        self.market = []
        self.snapshots = {}
        for line in (folder/"native-trace.txt").read_text(encoding="ascii").splitlines():
            op, tick, *fields = line.split()
            cycle = int(tick)
            if op=="I":
                ready, valid, slot = (int(v,16) for v in fields[:3])
                self.clock[cycle] = (bool(ready),(slot,int(fields[3],16)) if valid else None)
            elif op=="T":
                slot, epoch, clear, expected, mode = (int(v,16) for v in fields[:5])
                copy = None
                if mode:
                    source, sequence, length, body = (int(v,16) for v in fields[5:])
                    copy = Candidate(source,sequence,body.to_bytes(NATIVE.size,"little")[:length],mode)
                    self.copies[cycle,slot] = (epoch,copy)
                self.ranges.setdefault(cycle,{})[slot] = (epoch,bool(clear),expected,copy)
            elif op=="S":
                self.snapshots[cycle] = [int(v,16) for v in fields]
            elif op=="E":
                self.market.append(tuple(int(v,16) for v in fields))
            else:
                raise ValueError(f"unknown observation {op!r}")

    def checked_candidates(self, fixture):
        actual = [(slot,epoch,c.disposition,c.source,c.sequence,c.data)
                  for (_,slot),(epoch,c) in sorted(self.copies.items())]
        if actual != fixture.tapped:
            raise ValueError("native receipt/candidate provenance or block bytes differ from the exact wire plan")
        if self.market != fixture.market:
            raise ValueError("native market-data output differs from the exact feed plan")
        return Counter(c[2] for c in actual)

    def checked_evidence(self):
        slots = [Integrity(NATIVE) for _ in range(2)]
        held = None
        priority = 0
        consumed = Counter()
        replaced_while_held = False
        held_cycles = 0
        statistics = 0
        for cycle, (ready, observed) in sorted(self.clock.items()):
            if observed != held:
                raise ValueError(f"clock {cycle} evidence expected {held!r}, got {observed!r}")
            if cycle in self.snapshots:
                slot, index, stat, suspect = self.snapshots[cycle]
                ledger = slots[slot]
                if (stat,suspect)!=(ledger.stat(index),ledger.interfeed_conflict):
                    raise ValueError(f"clock {cycle} integral statistics mismatch for slot {slot} index {index}")
                statistics += 1
            retired = None
            if held and ready:
                lane, word = held
                epoch = word >> (156+2*NATIVE.tick_width+2*NATIVE.offset_width)
                consumed[lane,epoch] += 1
            if held and not ready:
                held_cycles += 1
                if any(clear for _,clear,_,_ in self.ranges.get(cycle,{}).values()):
                    replaced_while_held = True
            if held is None or ready:
                held = None
                for lane in (priority,1-priority):
                    if slots[lane].reports:
                        retired = lane
                        held = (lane,slots[lane].reports[0])
                        priority = 1-lane
                        break
            for lane, ledger in enumerate(slots):
                epoch, clear, expected, candidate = self.ranges.get(cycle,{}).get(lane,(0,False,0,None))
                ledger.step(epoch=epoch,expected=expected,clear=clear,candidate=candidate,ready=lane==retired)
        if any(not consumed[key] for key in ((0,1),(0,2),(1,1))) or not replaced_while_held:
            raise ValueError("fixture missed cross-epoch or cross-slot evidence")
        if not slots[0].dropped or slots[1].dropped or not slots[1].interfeed_conflict:
            raise ValueError("fixture missed isolated overflow or peer mismatch")
        print(f"Checked {sum(consumed.values())} native receipts, {held_cycles} held cycles, "
              f"{statistics} exact statistic reads and a reconfiguration while an old receipt was held")


def main():
    p = ArgumentParser(description=__doc__)
    p.add_argument("action",choices=("unit","parameters","native","check"))
    p.add_argument("destination",nargs="?",type=Path)
    p.add_argument("--profile",choices=PURE_PROFILES,default="normal")
    p.add_argument("--seed",type=int,default=76801)
    p.add_argument("--edges",type=int,default=2600)
    args = p.parse_args()
    shape = PURE_PROFILES[args.profile]
    if args.action=="parameters":
        print(" ".join(f"-Ptb_mold_copy_integrity.{key}={v}" for key,v in shape.parameters().items()))
    elif args.destination is None:
        p.error("destination is required")
    elif args.action=="unit":
        stimulus = Vectors(shape,args.seed)
        stimulus.directed()
        stimulus.randomize(args.edges)
        args.destination.parent.mkdir(parents=True,exist_ok=True)
        args.destination.write_text("\n".join(stimulus.lines)+"\n",encoding="ascii")
    else:
        fixture = ReceiverScenario().build()
        if args.action=="native":
            args.destination.mkdir(parents=True,exist_ok=True)
            fixture.write(args.destination)
        else:
            trace = NativeTrace(args.destination)
            modes = trace.checked_candidates(fixture)
            trace.checked_evidence()
            print(f"Audited native wire admission: {modes[STORE]} stored, "
                  f"{modes[RESIDENT]} resident, {modes[LATE]} late, {len(trace.market)} normalized events")


if __name__=="__main__":
    main()
