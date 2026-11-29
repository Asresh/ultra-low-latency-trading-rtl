"""Operation attribution reference using logical rows and ordered intervals."""

from dataclasses import dataclass, field


MASK=(1<<64)-1
HALF=1<<63


def pack(*fields):
    result=0
    for value,width in fields:
        assert 0 <= value < 1<<width, (value,width)
        result=result<<width | int(value)
    return result


def lanes(values,width):
    return sum(n << (width*index) for index,n in enumerate(values))


def elapsed(later,earlier):
    return (later-earlier)&MASK


@dataclass(frozen=True)
class Geometry:
    stages: int=3
    depth: int=5
    epoch_w: int=4
    window: int=24
    history: int=10
    seam: int=8

    @property
    def index_w(self):
        return max(1,(self.stages-1).bit_length())


@dataclass(frozen=True)
class Observation:
    stage: int
    tag: int
    epoch: int
    start: int
    stop: int
    duration: int
    reported: int
    native_status: int=1
    reserved: int=0

    def payload(self):
        source,target=self.stage,self.stage+1
        return pack((self.native_status,3),(self.stage+1,8),(self.tag,16),(source,8),(target,8),
                    (self.reserved,21),(self.start,64),(self.stop,64),(self.duration,64),(self.reported,64))

    @property
    def interval(self):
        return self.start,self.stop,self.duration

    def valid(self,now):
        return (not self.reserved and self.duration==elapsed(self.stop,self.start) and self.duration<HALF
                and elapsed(now,self.reported)<HALF and elapsed(self.reported,self.stop)<HALF)


@dataclass
class Operation:
    epoch: int
    tag: int
    born: int
    stages: dict=field(default_factory=dict)
    status: int=None
    closed: int=0
    reported: bool=False
    summary: tuple=(0,0,0,0,0)


class Attribution:
    def __init__(self,g):
        self.g=g
        self.reset()

    def reset(self):
        self.rows=[None]*self.g.depth
        self.cursor=0
        self.held=None
        self.census=[0]*8

    def finalize(self,record,now):
        path=[record.stages[stage] for stage in range(self.g.stages)]
        transitions=[elapsed(right.start,left.stop) for left,right in zip(path,path[1:])]
        work=sum(report.duration for report in path)
        seams=sum(transitions)
        span=elapsed(path[-1].stop,path[0].start)
        okay=all(t<=self.g.seam for t in transitions) and work+seams==span and span<HALF
        record.status=0 if okay else 4
        record.closed=now
        if okay:
            stage=max(range(self.g.stages),key=lambda item:path[item].duration)
            record.summary=span,work,seams,path[stage].duration,stage

    def payload(self,r):
        present=sum(1<<j for j in r.stages)
        data=[r.stages.get(i) for i in range(self.g.stages)]
        starts=lanes((item.start if item else 0 for item in data),64)
        stops=lanes((item.stop if item else 0 for item in data),64)
        durations=lanes((item.duration if item else 0 for item in data),64)
        ready=[left is not None and right is not None for left,right in zip(data,data[1:])]
        seams=lanes((elapsed(right.start,left.stop) if ok else 0
                     for ok,left,right in zip(ready,data,data[1:])),64)
        span,work,bridges,peak,stage=r.summary
        n=self.g.stages
        return pack((r.status,3),(r.epoch,self.g.epoch_w),(r.tag,16),(present,n),(r.closed,64),
                    (span,64),(work,64),(bridges,64),(peak,64),(stage,self.g.index_w),
                    (starts,64*n),(stops,64*n),(durations,64*n),(seams,64*(n-1)),(lanes(ready,1),n-1))

    def cycle(self,reset,now,enabled,epoch,report,sink):
        if reset:
            self.reset()
            return (0,0,0,0,0),{}
        def invalidated(row):
            return not enabled or row.epoch!=epoch

        def timed_out(row):
            return elapsed(now,row.born)>=self.g.window

        slot=next((index for index,row in enumerate(self.rows) if row is not None and report is not None
                   and (row.epoch,row.tag)==(report.epoch,report.tag)),None)
        spare=next((index for index,row in enumerate(self.rows) if row is None),None)
        row=None if slot is None else self.rows[slot]
        code=0
        if report and report.native_status==1 and report.stage<self.g.stages:
            if not enabled or report.epoch!=epoch:
                code=5
            elif not report.valid(now):
                code=4
            elif row is not None and (row.status is not None or timed_out(row)):
                code=7
            elif row is not None and report.stage in row.stages:
                code=2 if report.interval==row.stages[report.stage].interval else 3
            elif row is None and spare is None:
                code=6
            else:
                code=1
        selected=self.held
        if selected is None:
            for offset in range(self.g.depth):
                index=(self.cursor+offset)%self.g.depth
                selected_row=self.rows[index]
                if selected_row and selected_row.status is not None and not selected_row.reported:
                    selected=index
                    break
        sampled=(code,sum(item is not None for item in self.rows),lanes(self.census,32),
                 int(selected is not None),0 if selected is None else self.payload(self.rows[selected]))
        counts={}
        if report is not None:
            self.census[code]=min((1<<32)-1,self.census[code]+1)
            counts[f"input-{code}"]=1

        for index, operation in enumerate(self.rows):
            if operation is not None:
                if operation.reported and (invalidated(operation) or elapsed(now,operation.closed)>=self.g.history):
                    self.rows[index]=None
                elif operation.status is None and (invalidated(operation) or timed_out(operation) or
                                                    (code==3 and index==slot)):
                    operation.status=2 if invalidated(operation) else 1 if timed_out(operation) else 3
                    operation.closed=now
        if selected is not None:
            if sink:
                counts[f"result-{self.rows[selected].status}"]=1
                self.rows[selected].reported=True
                self.cursor=(selected+1)%self.g.depth
                self.held=None
            else:
                self.held=selected
        if code==1:
            if row is None:
                row=Operation(report.epoch,report.tag,now)
                self.rows[spare]=row
            row.stages[report.stage]=report
            if len(row.stages)==self.g.stages:
                self.finalize(row,now)
        return sampled,counts
