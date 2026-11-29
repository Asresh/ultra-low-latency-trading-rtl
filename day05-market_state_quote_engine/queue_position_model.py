"""Logical price-time model with explicit unordered snapshot cohorts."""

from dataclasses import dataclass, field


ADD,CANCEL,EXECUTE,DELETE,REPLACE,HEARTBEAT,BEGIN,SNAP_ADD,END=range(9)


def bits(*fields):
    result=0
    for value,width in fields:
        assert 0<=value<1<<width, (value,width)
        result=(result<<width)|int(value)
    return result


def lanes(values,width):
    return sum(int(value)<<(i*width) for i,value in enumerate(values))


@dataclass(frozen=True)
class Geometry:
    banks: int=2
    slots: int=5
    levels: int=16
    qty: int=6
    seq: int=5
    epoch: int=3
    gen: int=4
    run: int=8
    tag: int=8

    @property
    def bw(self):
        return self.banks.bit_length()

    @property
    def iw(self):
        return self.slots.bit_length()

    @property
    def pw(self):
        return self.levels.bit_length()


@dataclass(frozen=True)
class Witness:
    bank: int
    op: int
    sequence: int
    epoch: int
    identity: int=0
    replacement: int=0
    side: int=0
    price: int=0
    quantity: int=0
    ordered: bool=False

    def wire(self,g):
        return bits((self.bank,g.bw),(self.op,4),(self.sequence,g.seq),(self.epoch,g.epoch),
                    (self.identity,g.iw),(self.replacement,g.iw),(self.side,1),
                    (self.price,g.pw),(self.quantity,g.qty),(self.ordered,1))


@dataclass(frozen=True)
class Query:
    bank: int
    run: int
    epoch: int
    identity: int
    generation: int
    tag: int

    def wire(self,g):
        return bits((self.bank,g.bw),(self.run,g.run),(self.epoch,g.epoch),
                    (self.identity,g.iw),(self.generation,g.gen),(self.tag,g.tag))


@dataclass
class Order:
    side: int
    price: int
    leaves: int
    generation: int
    ordinal: int
    uncertain_snapshot: bool
    state: int=0
    own_traded: int=0
    own_canceled: int=0
    removed: list=field(default_factory=lambda:[0]*6)
    final_position: tuple=(0,0,0,0)

    def compare(self,earlier):
        if self is earlier or (self.side,self.price)!=(earlier.side,earlier.price):
            return False,False
        if self.uncertain_snapshot and earlier.uncertain_snapshot:
            return False,True
        older=earlier.ordinal<self.ordinal
        return older,older


class Book:
    def __init__(self,g):
        self.generations=[0]*g.slots
        self.mode="cold"
        self.epoch=0
        self.last=0
        self.ordinal=0
        self.ordered=False
        self.orders={}

    def working(self):
        return {i:o for i,o in self.orders.items() if o.state==0}

    def position(self,order):
        if order.state:
            return order.final_position
        lower,upper=[],[]
        for other in self.working().values():
            definite,possible=order.compare(other)
            if definite:
                lower.append(other.leaves)
            if possible:
                upper.append(other.leaves)
        return sum(lower),sum(upper),len(lower),len(upper)

    def execute(self,w,g):
        if w.op==BEGIN:
            self.orders.clear()
            self.mode="snapshot"
            self.epoch=w.epoch
            self.last=w.sequence
            self.ordered=w.ordered
            self.ordinal=0
            return True
        expected=(self.last+1)%(1<<g.seq)
        good=(self.mode=="snapshot" and w.op in (SNAP_ADD,END) or
              self.mode=="live" and w.op<=HEARTBEAT)
        live=self.working()
        source=live.get(w.identity)
        inserts=w.op in (ADD,SNAP_ADD,REPLACE)
        mutates=w.op in (EXECUTE,CANCEL,DELETE,REPLACE)
        target=w.replacement if w.op==REPLACE else w.identity
        if inserts:
            good=good and w.identity<g.slots and target<g.slots and target not in live
            good=good and w.price<g.levels and w.quantity>0
            if target<g.slots:
                good=good and self.generations[target]<(1<<g.gen)-1
        if mutates:
            good=good and source is not None
        if source is not None and w.op==CANCEL:
            good=good and 0<w.quantity<source.leaves
        if source is not None and w.op==EXECUTE:
            good=good and 0<w.quantity<=source.leaves
        if not good or w.sequence!=expected or w.epoch!=self.epoch:
            self.mode="cold"
            return False

        self.last=w.sequence
        if w.op==END:
            self.mode="live"
        if mutates:
            final_position=self.position(source)
            delta=source.leaves if w.op in (DELETE,REPLACE) else w.quantity
            offset=0 if w.op==EXECUTE else 4 if w.op==REPLACE else 2
            for other in live.values():
                certain,possible=other.compare(source)
                other.removed[offset]+=delta*int(certain)
                other.removed[offset+1]+=delta*int(possible)
            source.leaves-=delta
            if w.op==EXECUTE:
                source.own_traded+=delta
            if w.op in (CANCEL,DELETE):
                source.own_canceled+=delta
            if source.leaves==0:
                source.state=1 if w.op==EXECUTE else 3 if w.op==REPLACE else 2
                source.final_position=final_position
        if inserts:
            self.ordinal+=1
            self.generations[target]+=1
            self.orders[target]=Order(source.side if w.op==REPLACE else w.side,w.price,w.quantity,
                                      self.generations[target],self.ordinal,w.op==SNAP_ADD and not self.ordered)
        return True


class QueueTracker:
    def __init__(self,g):
        self.g=g
        self.reset(0)

    def reset(self,run):
        self.run=run
        self.books=[Book(self.g) for _ in range(self.g.banks)]
        self.reply=None
        self.lost=0

    def query(self,q,valid_books):
        g=self.g
        book=self.books[q.bank] if q.bank<g.banks else None
        row=book.orders.get(q.identity) if book else None
        status=0
        if book is None or q.identity>=g.slots:
            status=1
        elif not self.run or q.run!=self.run:
            status=2
        elif not valid_books & (1<<q.bank):
            status=3
        elif q.epoch!=book.epoch:
            status=4
        elif row is None:
            status=5
        elif q.generation not in (0,row.generation):
            status=6
        amount_width=g.qty+g.iw
        head=((status,3),(q.bank,g.bw),(self.run,g.run),(book.epoch if book else 0,g.epoch),
              (q.identity,g.iw),(row.generation if status==0 else 0,g.gen),(q.tag,g.tag))
        if status:
            tail_width=g.seq+3+g.pw+3*g.qty+8*amount_width+2*g.iw
            return status,bits(*head,(0,tail_width))
        v0,v1,n0,n1=book.position(row)
        return status,bits(*head,(book.last,g.seq),(row.state,2),(row.side,1),(row.price,g.pw),
            (row.leaves,g.qty),(row.own_traded,g.qty),(row.own_canceled,g.qty),
            (v0,amount_width),(v1,amount_width),(n0,g.iw),(n1,g.iw),
            *((amount,amount_width) for amount in row.removed))

    def edge(self,reset,run,live,epochs,witness,query,ready):
        if reset:
            self.reset(run)
            return (0,0,0,0,0),{}
        synchronized=sum(1<<i for i,book in enumerate(self.books)
                         if self.run and live & (1<<i) and book.mode=="live" and book.epoch==epochs[i])
        q_ready=self.reply is None or ready
        output=(int(q_ready),int(self.reply is not None),self.reply or 0,self.lost,synchronized)
        stats={}
        if q_ready:
            self.reply=None
            if query is not None:
                status,self.reply=self.query(query,synchronized)
                stats[f"query-{status}"]=1
        if witness is not None:
            applied=self.run and witness.bank<self.g.banks and self.books[witness.bank].execute(witness,self.g)
            if not applied:
                self.lost=min((1<<32)-1,self.lost+1)
            stats["committed" if applied else "dropped"]=1
        return output,stats
