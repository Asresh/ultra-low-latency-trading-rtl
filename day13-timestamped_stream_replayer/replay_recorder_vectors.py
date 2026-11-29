"""Check the live recorder with packet lists and the existing TRP1 codec."""

from argparse import ArgumentParser
from dataclasses import dataclass
from pathlib import Path
from random import Random

from replay_format import decode_tape, encode_tape
from replay_program import Beat, Command, Cycle, ReplayError, Tape, U32
from replay_vectors import write_cyclestream

ARM, SEAL, EXPORT, RELEASE, ABORT, INSPECT = range(6)
FREE, RECORDING, SEALED, READING = range(4)
OK, BAD_FIELDS, STALE, BUSY, INACTIVE, EXHAUSTED = range(6)
GEN_W, LOSS_W = 3, 3
MAX_GEN, MAX_LOSS = (1 << GEN_W)-1, (1 << LOSS_W)-1


@dataclass(frozen=True)
class Management:
    operation: int
    slot: int
    token: int
    tag: int
    selector: int = 0
    mask: int = 0
    origin: int = 0


@dataclass(frozen=True)
class Observation:
    tick: int
    data: int
    tag: int
    keep: int
    first: bool
    last: bool


class Bank:
    def __init__(self):
        self.generation = 0
        self.clear()

    def clear(self):
        self.mode = FREE
        self.saved = []
        self.dropped = self.filtered = self.unframed = 0

    def blob(self):
        return encode_tape(Tape(tuple(self.saved)))

    def fields(self):
        checksum = int.from_bytes(self.blob()[12:16], "little")
        return (self.mode, self.generation, len(self.saved), self.dropped,
                self.filtered, self.unframed, checksum)


class Recorder:
    def __init__(self, depth):
        self.depth = depth
        self.clear()

    def clear(self):
        self.banks = [Bank(), Bank()]
        self.arm = None
        self.reader = None
        self.reply = None
        self.draft = None
        self.packet_open = False

    def management_status(self, command):
        bank = self.banks[command.slot]
        op = command.operation
        if op > INSPECT:
            return BAD_FIELDS
        if op!=ARM and (command.origin or command.selector or command.mask):
            return BAD_FIELDS
        if op == ARM and command.selector & ~command.mask:
            return BAD_FIELDS
        if command.token != bank.generation:
            return STALE
        if op == ARM:
            if self.arm is not None or bank.mode != FREE:
                return BUSY
            return EXHAUSTED if command.token == MAX_GEN else OK
        if op in (SEAL, ABORT):
            return OK if bank.mode == RECORDING else INACTIVE
        if op == EXPORT:
            if self.reader is not None:
                return BUSY
            return OK if bank.mode == SEALED else INACTIVE
        if op == RELEASE:
            if bank.mode == READING:
                return BUSY
            return OK if bank.mode == SEALED else INACTIVE
        return OK

    def command(self, request, status):
        bank = self.banks[request.slot]
        if status == OK:
            op = request.operation
            if op == ARM:
                bank.clear()
                bank.generation += 1
                bank.mode = RECORDING
                self.arm = request
                self.packet_open = False
                self.draft = None
            elif op in (SEAL, ABORT):
                if self.draft:
                    bank.dropped = min(MAX_LOSS, bank.dropped+1)
                self.arm = self.draft = None
                self.packet_open = False
                bank.mode = SEALED if op == SEAL else FREE
            elif op == EXPORT:
                blob = bank.blob()
                self.reader = (request.slot, tuple(blob[i:i+16] for i in range(0,len(blob),16)), 0)
                bank.mode = READING
            elif op == RELEASE:
                bank.mode = FREE
        self.reply = (request.tag, request.slot, status, *bank.fields())

    def observe(self, item):
        command = self.arm
        bank = self.banks[command.slot]
        if item.first:
            if self.draft:
                bank.dropped = min(MAX_LOSS, bank.dropped+1)
            if (item.tag & command.mask) == command.selector:
                self.draft = []
            else:
                self.draft = None
                bank.filtered = min(MAX_LOSS, bank.filtered+1)
        elif not self.packet_open:
            bank.unframed = min(MAX_LOSS, bank.unframed+1)
            return
        self.packet_open = not item.last
        if self.draft is not None:
            try:
                beat = Beat(item.tick-command.origin, item.data, item.keep, item.last, item.tag)
                prior = self.draft[-1] if self.draft else bank.saved[-1] if bank.saved else None
                if prior is not None and beat.tick < prior.tick:
                    raise ReplayError("regressing observation")
                if self.draft and beat.tag != self.draft[0].tag:
                    raise ReplayError("changed packet identity")
                if len(self.draft)+len(bank.saved)==self.depth:
                    raise ReplayError("whole packet does not fit")
            except ReplayError:
                self.draft=None
                bank.dropped=min(MAX_LOSS,bank.dropped+1)
            else:
                self.draft.append(beat)
                if item.last:
                    bank.saved.extend(self.draft)
                    self.draft = None

    def image(self):
        if self.reader is None:
            return None
        slot, entries, index = self.reader
        return (slot,self.banks[slot].generation,index==0,index==len(entries)-1,
                int.from_bytes(entries[index],"little"))

    def consume(self):
        slot, entries, index = self.reader
        if index+1==len(entries):
            self.reader = None
            self.banks[slot].mode=SEALED
        else:
            self.reader=(slot,entries,index+1)


def pack(values,widths):
    result=0
    for value,width in zip(values,widths):
        result=(result<<width)|(int(value)&((1<<width)-1))
    return result


class TapeDriver:
    def __init__(self,depth,seed):
        self.model=Recorder(depth)
        self.depth=depth
        self.rng=Random(seed)
        self.clock_rows=[]
        self.amount=0
        self.next=0
        self.replies=set()
        self.exports=0
        self.physical_words=0

    def request(self,opcode,bank,*,owner=None,**extra):
        self.next+=1
        token=self.model.banks[bank].generation if owner is None else owner
        return Management(opcode,bank,token,self.next,**extra)

    def word(self,*,first=True,last=True,tag=0x29,keep=0x1f,tick=None):
        self.amount+=1
        return Observation(1000+self.amount if tick is None else tick,
                           self.rng.getrandbits(64),tag,keep,first,last)

    def clock(self,cmd=None,sample=None,*,ready=True,drain=True,reset=False):
        m=self.model
        room=m.reply is None or ready
        status=m.management_status(cmd) if cmd is not None and room else None
        image=m.image()
        control=pack((room,m.reply is not None,image is not None),(1,1,1))
        readout=pack(image,(1,GEN_W,1,1,128)) if image else 0
        reply=pack(m.reply,(16,1,3,2,GEN_W,self.depth.bit_length(),
                           LOSS_W,LOSS_W,LOSS_W,32)) if m.reply else 0
        present=sample is not None
        sample=sample or Observation(0,0,0,0,False,False)
        command=cmd or Management(0,0,0,0)
        drive=pack((reset,cmd is not None,ready,command.operation,command.slot,command.token,
                    command.tag,command.selector,command.mask,command.origin,
                    present,sample.tick,sample.data,sample.tag,sample.keep,sample.first,sample.last,drain),
                   (1,1,1,3,1,GEN_W,16,16,16,64,1,64,64,16,8,1,1,1))
        self.clock_rows.append(f"{drive:x} {control:x} {reply:x} {readout:x}")
        if reset:
            m.clear()
            return False
        if ready:
            m.reply=None
        original_arm=m.arm
        ends=status==OK and cmd.operation in (SEAL,ABORT)
        original_reader=m.reader
        if status is not None:
            m.command(cmd,status)
            self.replies.add(status)
        if present and original_arm is not None and not ends:
            m.observe(sample)
        if original_reader is not None and drain:
            m.consume()
            self.physical_words+=1
            self.exports+=image[3]
        return room

    def command(self,opcode,bank,*,sample=None,drain=True,**fields):
        assert self.clock(self.request(opcode,bank,**fields),sample,drain=drain)

    def directed(self):
        self.clock(reset=True)
        self.command(SEAL,0)
        self.command(ARM,1,selector=1,mask=0)
        self.command(ARM,0,owner=1)
        self.command(ARM,0,origin=1000,selector=0x20,mask=0xf0)
        self.command(ARM,1)
        self.clock(sample=self.word(first=False))
        self.clock(sample=self.word(tag=0x41))
        self.clock(sample=self.word(keep=0b101))
        self.clock(sample=self.word(first=True,last=False,keep=3))
        self.clock(sample=self.word(first=True,last=False,keep=0xff))
        self.clock(sample=self.word(first=False,last=True,tag=0x20))
        self.clock(sample=self.word(first=True,last=False,keep=0xff))
        self.clock(sample=self.word(first=True,keep=0,tick=1000))
        self.clock(sample=self.word(tick=1000+U32+1))
        self.clock(sample=self.word(tick=999))
        self.clock(sample=self.word())
        if self.depth>=3:
            self.clock(sample=self.word(first=True,last=False,keep=0xff))
            self.clock(sample=self.word(first=False))
        self.clock(sample=self.word(first=True,last=False,keep=0xff))
        self.command(SEAL,0,sample=self.word(first=False))
        self.command(EXPORT,0,drain=False)
        self.command(RELEASE,0,drain=False)
        self.command(ARM,1,origin=1000,drain=False)
        self.clock(sample=self.word(),drain=False)
        self.command(SEAL,1,drain=False)
        self.command(EXPORT,1,drain=False)
        while self.model.reader:
            self.clock()
        self.command(EXPORT,1)
        while self.model.reader:
            self.clock()
        self.command(RELEASE,1)
        self.command(RELEASE,0)
        for _ in range(1,MAX_GEN):
            self.command(ARM,1)
            self.command(ABORT,1)
        self.command(ARM,1)
        self.command(ARM,0,origin=2000)
        for _ in range(MAX_LOSS+4):
            self.clock(sample=self.word(first=False))
        self.clock(sample=self.word(tick=2000+U32))
        self.clock(sample=self.word(tick=2000+U32-1))
        self.command(SEAL,0)
        self.command(EXPORT,0)
        while self.model.reader:
            self.clock()
        self.clock(reset=True)

    def exercise(self,cycles):
        pending=None
        for step in range(cycles):
            if step and step%131==0:
                self.clock(reset=True)
                pending=None
            bank=self.rng.randrange(2)
            if pending is None and self.rng.randrange(3):
                op=self.rng.choice((ARM,ARM,SEAL,EXPORT,EXPORT,RELEASE,ABORT,INSPECT))
                pending=self.request(op,bank,origin=1000 if op==ARM else 0)
            sample=None
            if self.rng.randrange(4):
                first=self.rng.randrange(4)>0
                last=self.rng.randrange(3)>0
                keep=self.rng.choice((0xff,0xff,7,0)) if last else 0xff
                sample=self.word(first=first,last=last,keep=keep)
            room=self.clock(pending,sample,ready=self.rng.randrange(4)>0,drain=self.rng.randrange(4)>0)
            if room:
                pending=None
        if pending:
            self.clock(pending)
        while self.model.reader:
            self.clock()
        self.clock()


def build_replay(captured, output, image_path):
    """Rebuild standard native replay input from the recorder's transferred bytes."""
    images=[]
    packet=[]
    for line in captured.read_text().splitlines():
        first,last,word=(int(part,16) for part in line.split())
        if first:
            packet=[]
        packet.append(word.to_bytes(16,"little"))
        if last:
            images.append(decode_tape(b"".join(packet)))
    candidates = [tape for tape in images if tape.events and tape.duration<4096]
    if not candidates:
        raise ReplayError("no bounded nonempty exported tape from the native recorder")
    tape=max(candidates,key=lambda x: (any(not event.last for event in x.events),len(x.events)))
    image_path.write_bytes(encode_tape(tape))
    configuration=[Cycle(reset=True),*(Cycle(cfg=Command.append(event)) for event in tape.events),
                   Cycle(cfg=Command.start(repeats=2,gap=2))]
    configuration.extend(Cycle(ready=(i%5!=0)) for i in range(2*tape.duration+len(tape.events)*3+30))
    write_cyclestream(output,configuration)
    print(f"Verified {len(images)} native TRP1 images and replayed {len(tape.events)} captured words")


def main():
    parser=ArgumentParser(description=__doc__)
    commands=parser.add_subparsers(dest="operation",required=True)
    generate=commands.add_parser("generate")
    generate.add_argument("path",type=Path)
    generate.add_argument("--depth",type=int,required=True)
    generate.add_argument("--cycles",type=int,default=1400)
    generate.add_argument("--seed",type=int,default=131983)
    replay=commands.add_parser("replay")
    replay.add_argument("capture",type=Path)
    replay.add_argument("stimulus",type=Path)
    replay.add_argument("image",type=Path)
    args=parser.parse_args()
    if args.operation=="replay":
        build_replay(args.capture,args.stimulus,args.image)
    else:
        tape=TapeDriver(args.depth,args.seed)
        tape.directed()
        tape.exercise(args.cycles)
        if tape.replies!=set(range(6)) or not tape.exports:
            raise AssertionError("directed cases did not close the expected image and command coverage")
        args.path.write_text("\n".join(tape.clock_rows)+"\n")
        print(f"Recorder oracle: {len(tape.clock_rows)} edges, {tape.exports} complete images, "
              f"{tape.physical_words} accepted 128-bit data records")


if __name__=="__main__":
    main()
