"""Check the native handover output against an independent dictionary book."""

from argparse import ArgumentParser
from collections import Counter, deque
from dataclasses import asdict, replace
import json
from pathlib import Path
from random import Random

from market_handover_image import (
    BAD_BANK, BAD_ID, CANCELLED, DELTA, DONE, FULL, HEADER, LOST_TAIL, OK, ROW, STALE_CONTEXT,
    UNAVAILABLE, WRONG_RUN, Frame, Geometry, HandoverConsumer, Identity, pack, unpack,
)
from market_handover_restore import commands as restore_commands, read_archive
from market_reference import Command, Config, CycleInput, Engine, MarketMode, Operation as Op, Status

BASE = Config(banks=2, levels=5, slots=5, quantity_width=6, sequence_width=5,
              epoch_width=3, idle_ticks=4)
PROFILES = {
    "main": Geometry(BASE, 4, 8, 5),
    "solo": Geometry(replace(BASE, banks=1, slots=1, levels=1, quantity_width=3,
                             sequence_width=3, epoch_width=2, idle_ticks=2), 2, 8, 1),
    "wide": Geometry(replace(BASE, banks=3, slots=7, levels=7, quantity_width=9,
                             sequence_width=6, epoch_width=2, idle_ticks=5), 3, 8, 7),
}


def native_widths(g):
    return (g.key_width,4,g.market.sequence_width,g.id_width,g.id_width,1,
            g.price_width,g.market.quantity_width)


def id_widths(g):
    return 32,g.key_width,g.run,g.market.epoch_width,g.generation


def word_command(g, cmd):
    return pack(*zip((cmd.instrument,cmd.op,cmd.sequence,cmd.order_id,cmd.new_id,cmd.side,
                      cmd.price,cmd.quantity),native_widths(g)))


def word_id(g, identity):
    return pack(*zip(identity,id_widths(g)))


def frame_from_word(g, word):
    kind,status,tag,bank,run,epoch,gen,seq,idx,row,tail,count,a,b,c = unpack(
        word,(2,4,*id_widths(g),g.market.sequence_width,g.id_width,g.row_width,
              g.delta_width,g.tail.bit_length(),32,32,32))
    return Frame(kind,status,Identity(tag,bank,run,epoch,gen),seq,idx,row,tail,count,a,b,c)


class Fixture:
    def __init__(self, g, seed):
        self.g = g
        self.rng = Random(seed)
        self.native = Engine(g.market)
        self.steps = []
        self.run_id = 0x51
        self.tx = 0
        self.done_goal = 0
        self.gens = [0]*g.market.banks

    def action(self, op, argument=0):
        self.steps.append(f"{op} {argument:x} 0 0 0")

    def request(self, op, bank=0, seq=None, **fields):
        native = self.native.instruments[bank]
        return Command(instrument=bank, op=op, sequence=native.expected if seq is None else seq, **fields)

    def edge(self, command=None, start=None, seal=None, tick=0, fault=0):
        flags = bool(command) | bool(start)<<1 | bool(seal)<<2 | tick<<3 | fault<<4
        nw = word_command(self.g,command) if command else 0
        bw = word_id(self.g,start) if start else 0
        sw = (seal[0]<<1)|seal[1] if seal else 0
        self.steps.append(f"0 {flags:x} {nw:x} {bw:x} {sw:x}")
        self.native.cycle(CycleInput(False,bool(tick),command,True,True))
        if command and command.op==Op.SNAP_BEGIN and self.native.response.status==Status.OK:
            bank=command.instrument
            self.gens[bank]=min(self.gens[bank]+1,(1<<self.g.generation)-1)
        if start:
            self.done_goal += 1

    def send(self, op, bank=0, seq=None, **fields):
        self.edge(self.request(op,bank,seq,**fields))

    def snap(self, bank=0, seq=7, seeded=True):
        self.send(Op.SNAP_BEGIN,bank,seq)
        if seeded:
            self.send(Op.SNAP_ADD,bank,order_id=0,price=min(1,self.g.market.levels-1),quantity=5)
        self.send(Op.SNAP_END,bank)

    def identity(self, bank=0, *, epoch=None, generation=None, run=None, reused=None):
        self.tx += 1
        return Identity(self.tx if reused is None else reused,bank,self.run_id if run is None else run,
                        self.native.instruments[bank].epoch if epoch is None and bank<self.g.market.banks else epoch or 0,
                        self.gens[bank] if generation is None and bank<self.g.market.banks else generation or 0)

    def barrier(self):
        self.action(3,self.done_goal)

    def reset(self, lost=False):
        if not lost:
            self.barrier()
        else:
            self.done_goal -= 1
        self.action(4)
        self.native.reset()
        self.gens = [0]*self.g.market.banks
        self.run_id += 1
        self.tx = 0

    def worked(self):
        g = self.g
        # Put wrap inside the captured tail, including for a one-entry FIFO.
        self.snap(seq=g.market.sequence_max-(4 if g.tail>1 else 3))
        if g.market.banks>1:
            self.snap(1,11 & g.market.sequence_max)
        tx=self.identity()
        self.action(2,0)
        if g.market.slots>1:
            born=self.request(Op.ADD,order_id=1,side=True,price=g.market.levels-1,quantity=6)
        else:
            born=self.request(Op.EXECUTE,order_id=0,quantity=1)
        self.edge(born,start=tx)
        self.edge(seal=(0,False))
        if g.market.banks>1:
            self.send(Op.EXECUTE,1,order_id=0,quantity=1)
        if g.tail>1:
            self.send(Op.EXECUTE,order_id=0,quantity=1)
            self.send(Op.REPLACE,order_id=1,new_id=2,price=g.market.levels-1,quantity=4)
            self.send(Op.CANCEL,order_id=0,quantity=1)
            self.edge(self.request(Op.DELETE,order_id=2),seal=(tx.transfer,False))
        else:
            self.edge(seal=(tx.transfer,False))
        # The seal's post-edge view is sampled while this rebase simultaneously starts.
        self.snap(seq=21 & g.market.sequence_max)
        self.action(1,8)
        self.action(2,1)
        self.barrier()

        fresh=self.identity()
        self.edge(start=fresh)
        self.edge(seal=(fresh.transfer,False))
        self.barrier()
        if g.market.banks>1:
            peer=self.identity(1)
            self.edge(start=peer)
            self.edge(self.request(Op.HEARTBEAT,1),seal=(peer.transfer,False))
            self.barrier()

    def faults(self):
        g=self.g
        self.reset()
        for bad in (self.identity(g.market.banks),self.identity(run=0),self.identity()):
            self.edge(start=bad)
            self.barrier()
        self.snap()
        for bad in (self.identity(epoch=0),self.identity(generation=0),self.identity(reused=2)):
            self.edge(start=bad)
            self.barrier()

        one=self.identity()
        self.edge(start=one)
        self.edge(self.request(Op.HEARTBEAT),fault=1)
        self.barrier()

        one=self.identity()
        self.edge(self.request(Op.HEARTBEAT),start=one,fault=2)
        self.edge(seal=(one.transfer,False))
        self.barrier()

        one=self.identity()
        self.action(2,0)
        self.edge(start=one)
        for _ in range(g.tail+1):
            self.send(Op.HEARTBEAT)
        self.action(2,1)
        self.barrier()

        one=self.identity()
        self.edge(start=one)
        self.edge(self.request(Op.HEARTBEAT),seal=(one.transfer,True))
        self.barrier()

        one=self.identity()
        self.edge(start=one)
        self.edge(self.request(Op.HEARTBEAT))
        for _ in range(g.market.idle_ticks-1):
            self.edge(tick=1)
        self.edge(tick=1,seal=(one.transfer,False))
        self.barrier()
        self.snap()

        self.action(2,0)
        self.edge(start=self.identity())
        self.action(5)
        self.reset(lost=True)
        self.action(2,1)
        self.snap()
        stale=self.identity(run=self.run_id-1)
        self.edge(start=stale)
        self.barrier()

    def exhaustion(self):
        genmax=(1<<self.g.generation)-1
        for _ in range(genmax+1):
            self.snap(seeded=False)
        stale=self.identity()
        self.edge(start=stale)
        self.barrier()
        self.reset()

    def random_sessions(self, amount):
        g=self.g
        for bank in range(g.market.banks):
            self.snap(bank)
        for _ in range(amount):
            bank=self.rng.randrange(g.market.banks)
            tx=self.identity(bank)
            if self.rng.randrange(3)==0:
                self.action(2,0)
            self.edge(start=tx)
            for i in range(self.rng.randrange(g.tail)):
                book=self.native.instruments[bank].book
                occupied=tuple(book.orders)
                free=tuple(set(range(g.market.slots))-set(occupied))
                if free and (not occupied or self.rng.randrange(2)):
                    cmd=self.request(Op.ADD,bank,order_id=self.rng.choice(free),
                                     price=self.rng.randrange(g.market.levels),side=bool(self.rng.randrange(2)),
                                     quantity=self.rng.randint(1,g.market.quantity_max))
                elif occupied:
                    cmd=self.request(Op.DELETE,bank,order_id=self.rng.choice(occupied))
                else:
                    cmd=self.request(Op.HEARTBEAT,bank)
                self.edge(cmd)
            self.edge(self.request(Op.HEARTBEAT,bank),seal=(tx.transfer,False))
            self.action(1,self.rng.randrange(5))
            self.action(2,1)
            self.barrier()


class Session:
    def __init__(self, identity, rows, sequence, recording):
        self.identity=identity
        self.rows=rows
        self.sequence=sequence
        self.recording=recording
        self.tail=[]


class Audit:
    def __init__(self,g):
        self.g=g
        self.native=Engine(g.market)
        self.reader=HandoverConsumer(g)
        self.stats=Counter()
        self.verified=[]
        self.expected=deque()
        self.reset()

    def reset(self):
        self.native.reset()
        self.reader.reset()
        self.expected.clear()
        self.run=self.highest=self.foreign=0
        self.gen=[0]*self.g.market.banks
        self.spent=[False]*self.g.market.banks
        self.session=self.held=None
        self.physical=[]

    def report(self,current):
        if self.held is not None and current!=self.held:
            raise ValueError("backpressured wire result changed")
        if current is not None and (not self.expected or current!=self.expected[0]):
            raise ValueError(f"wrong offered handover frame: expected {self.expected[0] if self.expected else None}, got {current}")

    def record(self,current):
        self.expected.popleft()
        checked=self.reader.accept(current)
        self.stats[("frames",current.kind)]+=1
        if current.kind==DONE:
            if checked:
                self.verified.append(checked)
            self.stats[("status",current.status)]+=1
            self.session=None

    def open(self,request,live):
        g=self.g
        slot=request.bank
        status=OK
        if slot>=g.market.banks:
            status=BAD_BANK
        elif request.transfer<=self.highest:
            status=BAD_ID
        elif not self.run or request.run!=self.run:
            status=WRONG_RUN
        elif not live[slot]:
            status=UNAVAILABLE
        elif (request.epoch,request.generation)!=(self.native.instruments[slot].epoch,self.gen[slot]):
            status=STALE_CONTEXT
        self.highest=max(self.highest,request.transfer)
        native=self.native.instruments[slot] if slot<g.market.banks else None
        rows=g.rows(native.book.orders) if status==OK else ()
        start=native.expected if status==OK else 0
        self.session=Session(request,rows,start,status==OK)
        if status:
            self.expected.append(Frame(DONE,status,request))
        else:
            self.expected.append(Frame(HEADER,OK,request,sequence=start))
            self.expected.extend(Frame(ROW,OK,request,index=idx,row=row) for idx,row in enumerate(rows))

    def finish(self,status):
        session=self.session
        g=self.g
        if status==OK:
            book=self.native.instruments[session.identity.bank]
            final=g.rows(book.book.orders)
            self.expected.extend(Frame(DELTA,OK,session.identity,delta=delta) for delta in session.tail)
            self.expected.append(Frame.terminal(session.identity,g,session.rows,OK,session.sequence,
                                                tuple(session.tail),final))
        else:
            self.expected.append(Frame.terminal(session.identity,g,session.rows,status))
        session.recording=False

    def step(self,columns):
        g=self.g
        epochs=g.market.epoch_width
        cycle=int(columns[0])
        ctl,nw,bw,sw,mw,mask,gens,foreign,run,book_rows,book_next=map(lambda word:int(word,16),columns[1:])
        rst,tick,sv,sr,bv,br,zv,zr,mv,mr,fault,commit,w_epoch,rv,rstatus=unpack(
            ctl,(1,1,1,1,1,1,1,1,1,1,2,1,epochs,1,4))
        self.stats["cycles"]+=1
        if rst:
            if any((sr,br,zr,mv,mask,gens,foreign)):
                raise ValueError("reset leaked active handover/native interface")
            if self.session:
                self.stats["abandoned"]+=1
            self.reset()
            return
        self.physical=[]
        for bank,native in enumerate(self.native.instruments):
            row_span=g.row_width*g.market.slots
            observed_rows=tuple(reversed(unpack((book_rows>>(bank*row_span))&((1<<row_span)-1),
                                                (g.row_width,)*g.market.slots)))
            cursor=(book_next>>(bank*g.market.sequence_width))&g.market.sequence_max
            if (observed_rows,cursor)!=(g.rows(native.book.orders),native.expected):
                raise ValueError("native physical order rows or next sequence differs from dictionary")
            self.physical.append((observed_rows,cursor))
        old_modes=[book.mode for book in self.native.instruments]
        old_epochs=[book.epoch for book in self.native.instruments]
        usable=[bool(self.run and gen and not spent and mode==MarketMode.LIVE)
                for gen,spent,mode in zip(self.gen,self.spent,old_modes)]
        want_mask=sum(value<<bank for bank,value in enumerate(usable))
        want_gen=sum(value<<(bank*g.generation) for bank,value in enumerate(self.gen))
        if (mask,gens,foreign)!=(want_mask,want_gen,self.foreign):
            raise ValueError("bank availability, generation or stale seal accounting disagrees")
        recording=bool(self.session and self.session.recording)
        if (br,zr)!=(self.session is None, recording):
            raise ValueError("begin/seal ownership diverged")
        frame=frame_from_word(g,mw) if mv else None
        self.report(frame)
        if mv and mr:
            self.record(frame)
        self.held=frame if mv and not mr else None
        self.stats["holds"]+=bool(self.held)

        if bv:
            self.open(Identity(*unpack(bw,id_widths(g))),usable)
        if zv:
            z_id,abort=unpack(sw,(32,1))
            own=recording and z_id==self.session.identity.transfer
            if not own:
                self.foreign+=1
        else:
            own=abort=False
        word=unpack(nw,native_widths(g)) if sv else None
        requested=Command(*word) if word else None
        pins=self.native.cycle(CycleInput(False,bool(tick),requested,True,True)).pins
        want_ack=pins.response is not None
        if (sr,rv,rstatus)!=(pins.source_ready,want_ack,pins.response.status if want_ack else 0):
            raise ValueError(f"native command/ACK diverged at cycle {cycle}")
        accepted=requested if requested and pins.source_ready else None
        got=bool(accepted and accepted.op<=Op.SNAP_END and self.native.response.status==Status.OK)
        actual_epoch=self.native.response.epoch if got else 0
        if (commit,w_epoch)!=(got,actual_epoch):
            raise ValueError("native witness differs from independently validated command")
        self.stats["native_commits"]+=got

        if self.session and self.session.recording:
            session=self.session
            slot=session.identity.bank
            local=got and fault!=2 and accepted.instrument==slot
            status=OK
            if own and abort:
                status=CANCELLED
            elif not usable[slot] or old_epochs[slot]!=session.identity.epoch or self.gen[slot]!=session.identity.generation:
                status=UNAVAILABLE
            elif local and (accepted.op>Op.HEARTBEAT or actual_epoch!=session.identity.epoch or
                            (accepted.sequence ^ int(fault==1))!=session.sequence):
                status=LOST_TAIL
            elif local and len(session.tail)==g.tail:
                status=FULL
            elif local:
                session.tail.append(g.delta(accepted,session.sequence))
                session.sequence=(session.sequence+1)&g.market.sequence_max
                self.stats["begin_deltas"]+=bv
                self.stats["seal_deltas"]+=own
            if own and not status:
                native=self.native.instruments[slot]
                if native.mode != MarketMode.LIVE or native.epoch!=session.identity.epoch:
                    status=UNAVAILABLE
                elif native.expected!=session.sequence:
                    status=LOST_TAIL
            if status or own:
                self.finish(status)

        if got and fault!=2 and accepted.op==Op.SNAP_BEGIN:
            bank=accepted.instrument
            if self.gen[bank]==(1<<g.generation)-1:
                self.spent[bank]=True
            else:
                self.gen[bank]+=1
        self.run=self.run or run


def main():
    parser=ArgumentParser(description=__doc__)
    parser.add_argument("action",choices=("params","build","check","prepare-replay","check-replay"))
    parser.add_argument("directory",nargs="?",type=Path)
    parser.add_argument("--profile",choices=PROFILES,default="main")
    parser.add_argument("--seed",type=int,default=93821)
    parser.add_argument("--sessions",type=int,default=90)
    parser.add_argument("--wave",action="store_true")
    args=parser.parse_args()
    g=PROFILES[args.profile]
    if args.action=="params":
        keys=dict(BANKS=g.market.banks,LEVELS=g.market.levels,SLOTS=g.market.slots,QTY_W=g.market.quantity_width,
                  SEQ_W=g.market.sequence_width,EPOCH_W=g.market.epoch_width,MAX_IDLE_TICKS=g.market.idle_ticks,
                  RUN_W=g.run,GEN_W=g.generation,TAIL_DEPTH=g.tail)
        print(" ".join(f"-Ptb_market_handover_native.{key}={value}" for key,value in keys.items()))
        return
    if args.action=="build":
        fixture=Fixture(g,args.seed)
        fixture.worked()
        fixture.faults()
        if not args.wave:
            fixture.exhaustion()
            fixture.random_sessions(args.sessions)
        args.directory.mkdir(parents=True,exist_ok=True)
        (args.directory/"stimulus.txt").write_text("\n".join(fixture.steps)+"\n",encoding="ascii")
    elif args.action=="prepare-replay":
        saved,cut=read_archive(args.directory/"verified.json")
        if saved!=g:
            raise ValueError("capture geometry does not match the replay profile")
        fixture=Fixture(g,args.seed)
        for command in restore_commands(g,cut,g.market.banks-1):
            fixture.edge(command)
        path=args.directory/"replay"
        path.mkdir(exist_ok=True)
        (path/"stimulus.txt").write_text("\n".join(fixture.steps)+"\n",encoding="ascii")
    else:
        matches=Audit(g)
        source=args.directory/"replay" if args.action=="check-replay" else args.directory
        with (source/"observed.txt").open() as infile:
            for line in infile:
                fields=line.split()
                try:
                    matches.step(fields)
                except (AssertionError,ValueError) as error:
                    raise ValueError(f"cycle {fields[0]}: {error}") from error
        if matches.expected or matches.session:
            raise ValueError("trace ended with an incomplete handover")
        if args.action=="check-replay":
            saved,cut=read_archive(args.directory/"verified.json")
            actual=matches.physical[g.market.banks-1]
            if saved!=g or actual!=(cut.final,cut.done.sequence):
                raise ValueError("the fresh native destination did not reach the claimed book/cursor")
            print(f"PASS native {args.profile} replay to bank {g.market.banks-1}: "
                  f"{len(cut.rows)} slot words and {len(cut.deltas)} deltas at next {actual[1]}")
            return
        if not matches.verified:
            raise ValueError("empty native handover trace")
        if not args.wave and any(("status",status) not in matches.stats for status in range(9)):
            raise ValueError("a directed terminal status was not observed")
        (args.directory/"verified.json").write_text(json.dumps(
            {"geometry":asdict(g),"cuts":[item.json() for item in matches.verified]},indent=2)+"\n")
        print(f"PASS {args.profile} native handover: "
              f"{dict(sorted((str(key),value) for key,value in matches.stats.items()))}")


if __name__=="__main__":
    main()
