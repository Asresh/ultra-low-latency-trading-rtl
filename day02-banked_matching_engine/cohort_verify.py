"""Check a hardware cohort export, protected restore and subsequent native matching."""

from argparse import ArgumentParser
from collections import Counter
from dataclasses import dataclass, replace
from enum import IntEnum
from pathlib import Path
from random import Random

from cohort_checkpoint import BANK, ORDER, SEAL, BankImage, Cohort, Record, packed_values, row_bits, with_seal
from reserve_checkpoint import ImageOrder, row_layout
from reserve_model import Command, Geometry, ImportPart, Kind, Operation, Reject, ReserveMatcher, TimeInForce, pack


class Act(IntEnum):
    RESET=0
    HOST=1
    RECEIPT=2
    START=3
    EXPORT=4
    RECORD=5
    DECISION=6
    DONE=7
    HOLD=8
    STATE=9
    CLEAR_ARCHIVE=10
    REPLAY_ARCHIVE=11
    BAD_BEGIN_ACK=12
    COVERAGE=13
    BAD_IMPORT_LAST=14


class Status(IntEnum):
    OK=0
    BAD_ID=1
    BAD_MASK=2
    BAD_IMAGE=3
    BAD_CRC=4
    REVISION=5
    NATIVE=6
    PROTOCOL=7
    CANCELED=8


@dataclass(frozen=True)
class Profile:
    geometry: Geometry
    revisions: int

    def parameters(self):
        return {**self.geometry.arguments(),"REV_W":self.revisions}

    def version_bits(self, values):
        return sum(value << (bank*self.revisions) for bank,value in enumerate(values))

    def count_bits(self, values):
        return sum(value << (bank*self.geometry.id_width) for bank,value in enumerate(values))

    def frame(self, record):
        g=self.geometry
        values=record.kind,record.bank,record.index,record.revision,record.row,record.checksum
        widths=2,g.bank_width,g.id_width,self.revisions,row_bits(g),32
        return packed_values(values,widths)

    def reply(self, event):
        g=self.geometry
        widths=g.bank_width,g.tag_width,g.sequence_width,g.sequence_width,g.id_width,(
            sum(width for _,width in g.result_layout())
        )
        values=event.bank,event.tag,event.command_sequence,event.event_sequence,event.order_id,event.result.payload(g)
        return packed_values(values,widths)


PROFILES={
    "normal":Profile(Geometry(3,8,4,8,2,2,5,4,12),8),
    "small":Profile(Geometry(3,6,3,6,1,1,3,3,9),4),
    "wide":Profile(Geometry(4,10,7,20,4,3,6,7,16),32),
}


class Campaign:
    def __init__(self,profile,seed):
        self.p=profile
        self.g=profile.geometry
        self.rng=Random(seed)
        self.steps=[]
        self.cover=Counter()

    def emit(self, op, *values):
        self.steps.append(f"{int(op)} "+" ".join(f"{int(value):x}" for value in
                          (*values,*([0]*(6-len(values))))))

    def reset(self):
        self.emit(Act.RESET)
        self.matcher=ReserveMatcher(self.g)
        self.rev=[0]*self.g.banks
        self.ticket=0
        self.tag=0
        self.foreign_records=0
        self.foreign_decisions=0

    def host(self, bank, op, *, wait=False, **fields):
        self.tag=(self.tag+1)&((1<<self.g.tag_width)-1)
        c=Command(bank=bank,tag=self.tag,operation=op,**fields)
        self.emit(Act.HOST,bank,c.tag,c.payload(self.g))
        if op not in (Operation.SNAPSHOT,Operation.LEVEL,Operation.ORDER):
            self.rev[bank]=min(self.rev[bank]+1,(1<<self.p.revisions)-1)
        results=self.matcher.execute(c)
        if not wait:
            self.read(results)
        return results

    def read(self, results):
        for item in results:
            self.emit(Act.RECEIPT,self.p.reply(item),self.rng.randrange(3))

    def start(self, restore, mask, *, wanted=None, identity=None):
        if identity is None:
            self.ticket+=1
            identity=self.ticket
        if wanted is None:
            wanted=self.rev
        self.emit(Act.START,identity,int(restore),mask,self.p.version_bits(wanted))
        return identity

    def end(self, status, number, mask, *, restore, bank=None, crc=0, rows=0, reason=0,frozen=None):
        g=self.g
        values=number,mask,int(restore),status,reason,g.banks if bank is None else bank,rows,crc
        widths=16,g.banks,1,4,4,g.bank_width,(g.banks*g.slots).bit_length(),32
        self.emit(Act.DONE,packed_values(values,widths),self.rng.randrange(3,9),
                  mask if frozen is None else frozen,self.foreign_records,self.foreign_decisions)
        self.cover[status]+=1

    def state(self):
        self.emit(Act.STATE,self.p.version_bits(self.rev),
                  self.p.count_bits(len(book.orders) for book in self.matcher.books))

    def image(self, mask, number):
        banks=[]
        for bank in range(self.g.banks):
            if mask&(1<<bank):
                native=self.matcher.execute(Command(bank=bank,tag=number,operation=Operation.SNAPSHOT,quantity=0))
                rows=tuple(ImageOrder.from_result(event.result) for event in native[:-1])
                banks.append(BankImage(bank,self.rev[bank],rows))
        return Cohort(self.g,self.p.revisions,tuple(banks))

    def export(self, mask, older=None):
        number=self.start(False,mask)
        if older:
            self.emit(Act.HOLD,2,9,mask)
            self.read(older)
        image=self.image(mask,number)
        self.emit(Act.CLEAR_ARCHIVE)
        for record in image.records():
            self.emit(Act.EXPORT,number,self.p.frame(record),self.rng.randrange(2,6))
        self.end(Status.OK,number,mask,restore=False,crc=image.records()[-1].checksum,
                 rows=sum(len(bank.rows) for bank in image.banks))
        return image

    def upload(self, number, records, *, native_capture=False, foreign=False):
        if foreign:
            self.emit(Act.RECORD,number+1,self.p.frame(records[0]))
            self.foreign_records+=1
        if native_capture:
            self.emit(Act.REPLAY_ARCHIVE,number)
        else:
            for record in records:
                self.emit(Act.RECORD,number,self.p.frame(record))

    def staged(self, number, banks, *, fault=None):
        owned=[]
        for b in banks:
            bank=b.bank
            model=self.matcher.books[bank]
            opened=self.matcher.execute(Command(bank=bank,tag=number,operation=Operation.IMPORT,
                                                tif=ImportPart.BEGIN,order_id=len(b.rows),quantity=0))
            assert opened[0].result.kind==Kind.IMPORT
            owned.append(bank)
            if fault==("begin-tag",bank):
                self.emit(Act.BAD_BEGIN_ACK,bank)
                self.abort(owned,number)
                return Status.PROTOCOL,bank,0
            if fault==("begin-last",bank):
                self.emit(Act.BAD_IMPORT_LAST,bank,1)
                self.abort(owned,number)
                return Status.PROTOCOL,bank,0
            for row in b.rows:
                result=self.matcher.execute(Command(
                    bank=bank,tag=number,operation=Operation.IMPORT,tif=ImportPart.ROW,
                    order_id=row.order_id,side=row.side,price=row.price,quantity=row.total,display=row.peak,
                    owner=row.owner,import_visible=row.visible
                ))
                if fault==("row-last",bank):
                    self.emit(Act.BAD_IMPORT_LAST,bank,2)
                    self.abort(owned,number)
                    return Status.PROTOCOL,bank,0
                if result[0].result.kind==Kind.REJECT:
                    self.abort(owned,number)
                    return Status.NATIVE,bank,result[0].result.reason
            assert len(model.staged)==len(b.rows)
        return Status.OK,self.g.banks,0

    def abort(self, banks, number):
        for bank in banks:
            result=self.matcher.books[bank].execute(Command(
                bank=bank,tag=number,operation=Operation.IMPORT,tif=ImportPart.ABORT,quantity=0
            ))
            assert result[0].kind==Kind.IMPORT

    def decide(self, number, image, *, publish, foreign=False):
        if foreign:
            self.emit(Act.DECISION,number+1,1,0)
            self.foreign_decisions+=1
        self.state()
        for b in image.banks:
            result=self.matcher.books[b.bank].execute(Command(
                bank=b.bank,tag=number,operation=Operation.IMPORT,
                tif=ImportPart.COMMIT if publish else ImportPart.ABORT,quantity=0
            ))
            assert result[0].kind==Kind.IMPORT
            if publish:
                self.rev[b.bank]+=1
        after=self.p.count_bits(len(book.orders) for book in self.matcher.books)
        self.emit(Act.DECISION,number,int(publish),int(publish),after,self.p.version_bits(self.rev))
        self.end(Status.OK if publish else Status.CANCELED,number,image.mask,restore=True,
                 crc=image.records()[-1].checksum,rows=sum(len(b.rows) for b in image.banks))
        self.state()

    def restore(self, image, *, native_capture=False, publish=True, fault=None, other_work=False):
        number=self.start(True,image.mask)
        records=image.records()
        rows=sum(len(b.rows) for b in image.banks)
        self.upload(number,records,native_capture=native_capture,foreign=other_work)
        verdict,bank,reason=self.staged(number,image.banks,fault=fault)
        if verdict!=Status.OK:
            self.end(verdict,number,image.mask,restore=True,bank=bank,
                     crc=records[-1].checksum,rows=rows,reason=reason)
            return
        self.emit(Act.HOLD,6,13,image.mask)
        if other_work:
            self.host(1,Operation.NEW,order_id=0,side=1,price=4,quantity=7,owner=2)
        self.decide(number,image,publish=publish,foreign=other_work)

    def worked(self):
        self.reset()
        other=self.g.banks-1
        self.host(0,Operation.NEW,order_id=0,side=0,price=4,quantity=11,display=3,owner=1)
        self.host(0,Operation.NEW,order_id=1,side=0,price=4,quantity=9,display=4,owner=2)
        self.host(other,Operation.NEW,order_id=0,side=1,price=5,quantity=8,display=4,owner=3)
        self.host(0,Operation.NEW,order_id=2,side=1,price=4,quantity=3,tif=TimeInForce.IOC,owner=6)
        self.host(other,Operation.NEW,order_id=2,side=0,price=5,quantity=2,tif=TimeInForce.IOC,owner=5)
        old=self.host(0,Operation.LEVEL,price=4,wait=True)
        mask=1|(1<<other)
        original=self.export(mask,old)
        first,second=original.banks
        assert [row.order_id for row in first.rows]==[1,0]
        assert first.rows[1].peak==3 and first.rows[1].visible==3 and first.rows[1].total==8
        assert second.rows[0].visible==2 and second.rows[0].total==6
        self.host(0,Operation.CANCEL,order_id=1,owner=2)
        self.host(0,Operation.CANCEL,order_id=0,owner=1)
        self.host(other,Operation.NEW,order_id=1,side=1,price=5,quantity=5,owner=1)
        self.restore(original,native_capture=True,publish=False)
        self.restore(original,native_capture=True,other_work=True)
        after=self.export(mask)
        assert [b.rows for b in after.banks]==[b.rows for b in original.banks]
        fills=self.host(0,Operation.NEW,order_id=2,side=1,price=4,quantity=5,
                        tif=TimeInForce.IOC,owner=6)
        assert [item.result.maker for item in fills]==[1,0]

    def failures(self):
        self.reset()
        other=self.g.banks-1
        mask=1|(1<<other)
        self.host(0,Operation.NEW,order_id=0,price=2,quantity=3,owner=3)
        self.host(other,Operation.NEW,order_id=0,side=1,price=5,quantity=4,owner=1)
        acceptable=Cohort(self.g,self.p.revisions,(
            BankImage(0,0,(ImageOrder(1,0,2,5,3,3,1),)),
            BankImage(other,0,(ImageOrder(1,1,5,7,7,0,2),))
        ))
        records=acceptable.records()
        num=self.start(False,mask,identity=0)
        self.end(Status.BAD_ID,num,mask,restore=False,bank=0,frozen=0)
        num=self.start(False,0)
        self.end(Status.BAD_MASK,num,0,restore=False,bank=0,frozen=0)
        num=self.start(True,mask)
        self.upload(num,[records[1]])
        self.end(Status.BAD_IMAGE,num,mask,restore=True,bank=0,frozen=0)
        num=self.start(True,mask)
        self.upload(num,(*records[:-1],replace(records[-1],checksum=records[-1].checksum^1)))
        self.end(Status.BAD_CRC,num,mask,restore=True,crc=records[-1].checksum,rows=2,frozen=0)
        wanted=list(self.rev)
        wanted[other]+=1
        num=self.start(True,mask,wanted=wanted)
        self.upload(num,records)
        self.end(Status.REVISION,num,mask,restore=True,bank=other,crc=records[-1].checksum,rows=2)

        crossed=BankImage(other,0,(ImageOrder(0,0,4,5,5,0,3),ImageOrder(1,1,3,5,5,0,4)))
        dumped=list(records[:2])+[Record(BANK,other,2,0,0)]
        for index,row in enumerate(crossed.rows):
            dumped.append(Record(ORDER,other,index,0,pack(row,row_layout(self.g))))
        bad=with_seal(self.g,self.p.revisions,dumped)
        num=self.start(True,mask)
        self.upload(num,bad)
        verdict,bank,reason=self.staged(num,(acceptable.banks[0],crossed))
        assert (verdict,bank,reason)==(Status.NATIVE,other,Reject.CROSSED)
        self.end(verdict,num,mask,restore=True,bank=bank,crc=bad[-1].checksum,rows=3,reason=reason)
        self.state()

        for fault in ("begin-tag","begin-last","row-last"):
            self.restore(acceptable,fault=(fault,other))
            self.state()
        self.host(other,Operation.IMPORT,tif=ImportPart.BEGIN,order_id=0,quantity=0)
        num=self.start(True,mask)
        self.upload(num,records)
        self.end(Status.NATIVE,num,mask,restore=True,bank=other,crc=records[-1].checksum,rows=2,
                 reason=Reject.IMPORT)
        self.host(other,Operation.IMPORT,tif=ImportPart.ABORT,quantity=0)
        self.host(0,Operation.SNAPSHOT)
        self.host(other,Operation.SNAPSHOT)

    def randomize(self, trials):
        for i in range(trials):
            if i%6==0:
                self.reset()
            bank=self.rng.randrange(self.g.banks)
            for order_id in range(self.g.slots):
                if self.rng.randrange(3)==0:
                    self.host(bank,Operation.CANCEL,order_id=order_id,owner=1)
                elif self.rng.randrange(3)==0:
                    self.host(bank,Operation.NEW,order_id=order_id,price=3,quantity=3+i%9,
                              display=1+i%3,owner=1)
            mask=1<<bank | 1<<self.rng.randrange(self.g.banks)
            if i%5==0:
                mask=(1<<self.g.banks)-1
            image=self.export(mask)
            if all(self.rev[b.bank]<(1<<self.p.revisions)-1 for b in image.banks):
                self.restore(image,native_capture=True,publish=i%4!=0)

    def saturation(self):
        if self.p.revisions>4:
            return
        self.reset()
        # A rejected ordinary mutation still consumes an admission revision.
        for _ in range(1<<self.p.revisions):
            self.host(0,Operation.CANCEL,order_id=0,owner=1)
        assert self.rev[0]==(1<<self.p.revisions)-1
        empty=Cohort(self.g,self.p.revisions,(BankImage(0,0,()),))
        num=self.start(True,1)
        records=empty.records()
        self.upload(num,records)
        self.end(Status.REVISION,num,1,restore=True,bank=0,crc=records[-1].checksum)
        self.state()

    def save(self, directory):
        self.emit(Act.COVERAGE)
        directory.mkdir(parents=True,exist_ok=True)
        (directory/"vectors.txt").write_text("\n".join(self.steps)+"\n",encoding="ascii")
        print("Planned cohort verdicts",", ".join(f"{v.name}={self.cover[v]}" for v in Status))


def audit(profile,directory):
    g=profile.geometry
    groups=[]
    pending=[]
    active_id=None
    for line in (directory/"native.txt").read_text(encoding="ascii").splitlines():
        op,*payload=line.split()
        if op=="X":
            if pending:
                raise ValueError("reset interrupted the expected completed archive")
            active_id=None
            continue
        identity,*fields=(int(item,16) for item in payload)
        if active_id not in (None,identity):
            raise ValueError("archive transaction ID changed before the seal")
        active_id=identity
        record=Record(*fields)
        pending.append(record)
        if record.kind==SEAL:
            decoded=Cohort.from_records(g,profile.revisions,pending)
            data=decoded.to_bytes()
            if Cohort.from_bytes(data)!=decoded:
                raise ValueError("native capture failed image round-trip")
            groups.append(decoded)
            pending=[]
            active_id=None
    if pending or not groups:
        raise ValueError("incomplete native archive")
    (directory/"captured.rsc").write_bytes(groups[0].to_bytes())
    print(f"Audited {len(groups)} native cohort images with {sum(len(x.banks) for x in groups)} bank headers")


def main():
    parser=ArgumentParser(description=__doc__)
    parser.add_argument("command",choices=("generate","audit","parameters"))
    parser.add_argument("directory",nargs="?",type=Path)
    parser.add_argument("--profile",choices=PROFILES,default="normal")
    parser.add_argument("--seed",type=int,default=30813)
    parser.add_argument("--trials",type=int,default=28)
    args=parser.parse_args()
    p=PROFILES[args.profile]
    if args.command=="parameters":
        print(" ".join(f"-Ptb_reserve_cohort_checkpoint.{name}={value}" for name,value in p.parameters().items()))
    elif args.directory is None or args.trials<0:
        parser.error("specify a destination and a nonnegative trial count")
    elif args.command=="audit":
        audit(p,args.directory)
    else:
        s=Campaign(p,args.seed)
        s.worked()
        s.failures()
        s.saturation()
        s.randomize(args.trials)
        s.save(args.directory)


if __name__=="__main__":
    main()
