"""Independent mapping-based driver for atomic profile and retained-debt tests."""
from dataclasses import dataclass
from pathlib import Path
import argparse
import random


BEGIN,STAGE,COMMIT,ABORT=range(4)
OK,STALE,IN_USE,BAD_ROW,BAD_FIELDS,POISON,TOPOLOGY,LIVE_DEBT,EXHAUSTED,BAD_TIME=range(10)
PASS,LIMITED,DISABLED,INVALID,TIME_FAULT=range(5)


@dataclass(frozen=True)
class Shape:
    enabled: bool=False
    group: int=0
    critical: bool=False
    capacity: int=0
    rate: int=0
    floor: int=0

    def fields(self):
        return self.enabled,self.group,self.critical,self.capacity,self.rate,self.floor


@dataclass(frozen=True)
class Command:
    op: int
    epoch: int=0
    token: int=0
    tag: int=0
    row: int=0
    shape: Shape=Shape()

    def fields(self):
        return self.op,self.epoch,self.token,self.tag,self.row,*self.shape.fields()


@dataclass(frozen=True)
class Offer:
    session: int=0
    cost: int=0
    tag: int=0
    data: int=0

    def fields(self):
        return self.session,self.cost,self.tag,self.data


@dataclass(frozen=True)
class Debt:
    shape: Shape=Shape()
    remaining: int=0
    anchor: int=0

    def at(self,tick):
        return max(0,self.remaining-(tick-self.anchor)*self.shape.rate) if self.shape.enabled else self.remaining


class Oracle:
    def __init__(self, groups=2, sessions=3, tokens=8, epochs=4, owners=6):
        self.groups,self.sessions,self.tokens=groups,sessions,tokens
        self.rows=1+groups+sessions
        self.first_session=1+groups
        self.max_epoch,self.max_owner=(1<<epochs)-1,(1<<owners)-1
        self.clear()

    def clear(self):
        self.active={row:Debt() for row in range(self.rows)}
        self.staging=None
        self.poison=False
        self.epoch=self.owner=0
        self.reply=self.audit=self.tx=None
        self.tick=None
        self.fault=False

    def owns(self,command):
        return self.staging is not None and (command.epoch,command.token)==(self.epoch,self.owner)

    def output(self, config_ready, data_ready):
        return (config_ready,data_ready,self.epoch,self.staging is not None,self.poison,self.fault,
                self.reply is not None,*(self.reply or (0,)*5),
                self.audit is not None,*(self.audit or (0,)*9),
                self.tx is not None,*(self.tx or (0,)*3))

    def check_shape(self, command):
        value=command.shape
        if not value.enabled:
            return value==Shape()
        if not value.capacity or max(value.rate,value.floor)>value.capacity:
            return False
        if command.row>=self.first_session:
            return value.group<self.groups and not value.floor
        return not (value.group or value.critical)

    def control(self, command, time, invalid_time):
        tag,row=command.tag,0
        empty=not command.row and command.shape==Shape()
        status=OK
        if command.op==BEGIN:
            if not empty or command.token:
                status=BAD_FIELDS
            elif command.epoch!=self.epoch:
                status=STALE
            elif self.staging is not None:
                status=IN_USE
            elif self.owner==self.max_owner or self.epoch==self.max_epoch:
                status=EXHAUSTED
            elif invalid_time:
                status=BAD_TIME
            else:
                self.owner+=1
                self.staging={}
                self.poison=False
        elif not self.owns(command):
            status=STALE
        elif command.op==STAGE:
            row=command.row
            if self.poison:
                status=POISON
            elif invalid_time:
                status=BAD_TIME
            elif row>=self.rows:
                status=BAD_ROW
            elif not self.check_shape(command):
                status=BAD_FIELDS
            else:
                proposed=command.shape
                if not proposed.enabled:
                    proposed=Shape(group=self.active[row].shape.group)
                self.staging[row]=proposed
            self.poison |= status in (BAD_ROW,BAD_FIELDS)
        elif not empty:
            status=BAD_FIELDS
        else:
            if command.op==COMMIT:
                status,row=self.install(time,invalid_time)
            self.staging=None
            self.poison=False
        self.reply=(status,self.epoch,self.owner,tag,row)

    def install(self, time, invalid_time):
        if self.poison:
            return POISON,0
        if invalid_time:
            return BAD_TIME,0
        if self.epoch==self.max_epoch:
            return EXHAUSTED,0
        image={row:self.staging.get(row,old.shape) for row,old in self.active.items()}
        sessions={row:shape for row,shape in image.items() if row>=self.first_session and shape.enabled}
        for row,shape in sessions.items():
            if not image[0].enabled or not image[1+shape.group].enabled:
                return TOPOLOGY,row
        for row,shape in sessions.items():
            old=self.active[row]
            if shape.group!=old.shape.group and old.at(time):
                return LIVE_DEBT,row
        for row,shape in self.staging.items():
            self.active[row]=Debt(shape,self.active[row].at(time),time)
        self.epoch+=1
        return OK,0

    def admit(self, offer, time, invalid_time):
        valid_session=offer.session<self.sessions
        row=self.first_session+offer.session if valid_session else 0
        session=self.active[row].shape
        group=session.group
        path=(0,1+group,row)
        rows=[self.active[key] for key in path]
        before=[(entry.remaining if invalid_time else entry.at(time)) if valid_session else 0
                for entry in rows]
        deficit=0
        if not valid_session or not offer.cost:
            status=INVALID
        elif invalid_time:
            status=TIME_FAULT
        elif not all(entry.shape.enabled for entry in rows):
            status=DISABLED
            deficit=sum(1<<index for index,entry in enumerate(rows) if not entry.shape.enabled)
        else:
            deficit=sum(1<<index for index,entry in enumerate(rows)
                        if before[index]+offer.cost+(0 if session.critical else entry.shape.floor)>entry.shape.capacity)
            status=LIMITED if deficit else PASS
        after=before.copy()
        if status==PASS:
            after=[value+offer.cost for value in before]
            for key,value in zip(path,after):
                self.active[key]=Debt(self.active[key].shape,value,time)
        def packed(values):
            return sum(value << (self.tokens*i) for i,value in enumerate(values))
        self.audit=status,deficit,offer.session,group,self.epoch,time,offer.tag,packed(before),packed(after)
        self.tx=(offer.data,offer.tag,self.epoch) if status==PASS else None

    def step(self,time,command=None,offer=None,*,cr=True,ar=True,tr=True,reset=False):
        if reset:
            self.clear()
            return (0,)*26
        valid_control=self.reply is None or cr
        fence=(valid_control and command and command.op==COMMIT and self.owns(command)
               and not command.row and command.shape==Shape())
        valid_data=not fence and (self.audit is None or ar) and (self.tx is None or tr)
        output=self.output(valid_control,valid_data)
        invalid_time=self.fault or (self.tick is not None and time<self.tick)
        if valid_control:
            self.reply=None
            if command:
                self.control(command,time,invalid_time)
        if ar:
            self.audit=None
        if tr:
            self.tx=None
        if offer and valid_data:
            self.admit(offer,time,invalid_time)
        if invalid_time:
            self.fault=True
        else:
            self.tick=time
        return output


def generate(seed, cycles, epochs, owners, tokens):
    rng=random.Random(seed)
    model=Oracle(tokens=tokens,epochs=epochs,owners=owners)
    time=0
    tag=1
    def sample(command=None, offer=None, *, cr=True,ar=True,tr=True,reset=False,advance=0):
        nonlocal time
        time+=advance
        automatic=model.step(time,command,offer,cr=cr,ar=ar,tr=tr,reset=reset)
        if reset:
            automatic=(0,)*26
        pins=(reset,time,command is not None,*(command or Command(0)).fields(),cr,
              offer is not None,*(offer or Offer()).fields(),ar,tr)
        return " ".join(f"{field:x}" for field in (*pins,*automatic))

    def cmd(op,row=0,shape=Shape()):
        nonlocal tag
        tag+=1
        return Command(op,model.epoch,0 if op==BEGIN else model.owner,tag,row,shape)

    def message(lane,cost):
        nonlocal tag
        tag+=1
        return Offer(lane,cost,tag,(0xabae<<40) | (tag<<16) | (lane<<8) | cost)

    yield sample(reset=True)
    yield sample(cmd(BEGIN))
    yield sample(cmd(BEGIN))
    yield sample(Command(STAGE,0,0,row=0,shape=Shape(True,capacity=7)))
    profile={
        0:Shape(True,capacity=20,rate=1,floor=2),
        1:Shape(True,capacity=15,rate=1,floor=1),
        2:Shape(True,capacity=17,rate=1),
        3:Shape(True,0,False,12,1),
        4:Shape(True,0,True,12,1),
        5:Shape(True,1,False,12,1)
    }
    for row,shape in profile.items():
        yield sample(cmd(STAGE,row,shape))
    yield sample(cmd(COMMIT),message(0,6))
    yield sample(offer=message(0,8))
    yield sample(offer=message(1,4))
    yield sample(offer=message(2,3))
    yield sample(cmd(BEGIN),offer=message(2,2))
    for row,shape in ((0,Shape(True,capacity=6,rate=1)),(1,Shape(True,capacity=5,rate=1)),
                      (3,Shape(True,0,False,4,0))):
        yield sample(cmd(STAGE,row,shape),ar=False,tr=False)
    yield sample(cmd(COMMIT),message(0,1),ar=False,tr=False)
    for _ in range(3):
        yield sample(cr=False,ar=False,tr=False)
    yield sample(offer=message(2,1),cr=False)
    yield sample(offer=message(0,1))
    yield sample(cmd(BEGIN))
    yield sample(cmd(STAGE,0,profile[0]))
    yield sample(cmd(STAGE,2,Shape(True,capacity=5,rate=1,floor=6)))
    yield sample(cmd(STAGE,1,profile[1]))
    yield sample(cmd(COMMIT))
    yield sample(offer=message(1,1))
    yield sample(cmd(BEGIN))
    yield sample(cmd(STAGE,0,Shape()))
    yield sample(cmd(COMMIT))
    yield sample(cmd(BEGIN))
    for row in (0,3,4,5):
        yield sample(cmd(STAGE,row,Shape()))
    yield sample(cmd(COMMIT))
    yield sample(offer=message(0,1),advance=40)
    yield sample(cmd(BEGIN))
    yield sample(cmd(STAGE,0,profile[0]))
    yield sample(cmd(STAGE,3,Shape(True,1,False,12,1)))
    yield sample(cmd(COMMIT))
    yield sample(cmd(BEGIN))
    yield sample(cmd(STAGE,0,profile[0]))
    yield sample(cmd(STAGE,3,profile[3]))
    yield sample(cmd(COMMIT))
    yield sample(offer=message(0,1))
    yield sample(cmd(BEGIN))
    yield sample(cmd(STAGE,3,Shape(True,1,False,12,1)))
    yield sample(cmd(COMMIT),advance=50)
    yield sample(offer=message(0,1))
    yield sample(offer=message(0,1),advance=-1)
    yield sample(cmd(BEGIN))
    yield sample()

    time=0
    yield sample(reset=True)
    for _ in range(model.max_epoch):
        yield sample(cmd(BEGIN))
        yield sample(cmd(COMMIT))
    yield sample(cmd(BEGIN))
    yield sample()
    yield sample(reset=True)
    for _ in range(model.max_owner):
        yield sample(cmd(BEGIN))
        yield sample(cmd(ABORT))
    yield sample(cmd(BEGIN))
    yield sample()
    def bootstrap():
        yield sample(reset=True)
        yield sample(cmd(BEGIN))
        for row,shape in profile.items():
            yield sample(cmd(STAGE,row,shape))
        yield sample(cmd(COMMIT))

    yield from bootstrap()
    for _ in range(cycles):
        if rng.randrange(121)==0:
            time=0
            yield from bootstrap()
        offer=None if rng.randrange(3)==0 else message(rng.randrange(4),rng.randrange(20))
        request=None
        if rng.randrange(3)==0:
            if model.staging is None:
                request=cmd(BEGIN)
            else:
                op=rng.choice((STAGE,STAGE,STAGE,COMMIT,ABORT))
                row=rng.randrange(8) if op==STAGE else 0
                shape=rng.choice(tuple(profile.values())+(Shape(),)) if op==STAGE else Shape()
                request=cmd(op,row,shape)
                if rng.randrange(13)==0:
                    request=Command(op,(model.epoch+1)&model.max_epoch,model.owner,row=row,shape=shape)
        yield sample(request,offer,advance=rng.randrange(5),cr=rng.randrange(4)!=0,
                     ar=rng.randrange(3)!=0,tr=rng.randrange(3)!=0)
    yield sample()


if __name__=="__main__":
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output",type=Path)
    parser.add_argument("--cycles",type=int,default=3600)
    parser.add_argument("--seed",type=int,default=12342)
    parser.add_argument("--epochs",type=int,default=4)
    parser.add_argument("--owners",type=int,default=6)
    parser.add_argument("--tokens",type=int,default=8)
    args=parser.parse_args()
    vectors=list(generate(args.seed,args.cycles,args.epochs,args.owners,args.tokens))
    args.output.write_text("\n".join(vectors)+"\n",encoding="ascii")
    print(f"Atomic limiter oracle generated {len(vectors)} command/message edges")
