"""Drive an exact tick-calendar and two independent valid/ready reply channels."""

from argparse import ArgumentParser
from collections import Counter
from dataclasses import dataclass
from pathlib import Path
from random import Random

COST_W, TICK_W, GEN_W, POLICY_W, TAG_W = 6, 8, 3, 4, 16
MAX_TICK = (1 << TICK_W) - 1
MAX_GENERATION = (1 << GEN_W) - 1
MAX_POLICY = (1 << POLICY_W) - 1
SET_PORT, SET_SESSION, RESERVE, CANCEL, VIEW, VIEW_PORT, VIEW_SESSION = range(7)
EMPTY, LIVE, SENT, RELEASED, EXPIRED = range(5)
OK, BAD_KEY, BAD_FIELDS, STALE, TIME_FAULT, BUSY, EXHAUSTED, NO_PROFILE, LIMIT = range(9)
EARLY, LATE, NOT_RESERVED = range(9, 12)


@dataclass(frozen=True)
class Request:
    tag: int
    operation: int
    session: int = 0
    slot: int = 0
    generation: int = 0
    policy: int = 0
    due: int = 0
    cost: int = 0
    width: int = 0


@dataclass(frozen=True)
class Claim:
    tag: int
    slot: int = 0
    generation: int = 0
    session: int = 0


@dataclass
class Permit:
    generation: int = 0
    owner: int = 0
    due: int = 0
    cost: int = 0
    phase: int = EMPTY

    def state(self, now):
        return EXPIRED if self.phase == LIVE and self.due < now else self.phase


def bits(values, widths):
    packed = 0
    for value, width in zip(values, widths):
        packed = packed << width | (int(value) & ((1 << width) - 1))
    return packed


class Calendar:
    def __init__(self, sessions, tickets, span):
        self.sessions = sessions
        self.tickets = tickets
        self.span = span
        self.clear()

    def clear(self):
        self.profiles = [(0, 0)] * (1 + self.sessions)
        self.reservations = [Permit() for _ in range(self.tickets)]
        self.sent = Counter()
        self.epoch = 0
        self.raw_tick = None
        self.fault = False
        self.m_control = self.m_claim = None

    def occupied(self, now):
        outstanding = any(ticket.state(now) == LIVE for ticket in self.reservations)
        recent = any(now-self.span < moment <= now for moment, _ in self.sent)
        return outstanding or recent

    def pressure(self, now, tick, session, wanted):
        # Enumerate complete windows over a readable absolute-time ledger. Out
        # of horizon data is naturally excluded by the half-open window.
        events = list(self.sent.items())
        events += [((p.due, p.owner), p.cost) for p in self.reservations if p.state(now)==LIVE]
        peaks = []
        for key in (None, session):
            profile = self.profiles[0 if key is None else key+1]
            window = profile[0]
            sums = [
                sum(cost for (moment, owner), cost in events
                    if end-window < moment <= end and (key is None or owner == key))
                for end in range(tick, tick+window)
            ]
            peaks.append(wanted + max(sums, default=0))
        capped = int(peaks[0] > self.profiles[0][1]) | (int(peaks[1] > self.profiles[session+1][1]) << 1)
        return capped, *peaks

    def control(self, now, request, fault):
        op = request.operation
        config = op in (SET_PORT, SET_SESSION)
        profile = config or op in (VIEW_PORT, VIEW_SESSION)
        named = op in (SET_SESSION, VIEW_SESSION, RESERVE)
        s_valid = request.session < self.sessions
        slot_valid = request.slot < self.tickets
        row = request.session + 1 if named and s_valid else 0
        window, ceiling = self.profiles[row]
        ticket = self.reservations[request.slot] if slot_valid else Permit()
        phase = ticket.state(now)
        blocked, port, session = 0, 0, 0
        extra = request.width or request.cost or request.due or request.policy
        status = OK
        if fault:
            status = TIME_FAULT
        elif (named and not s_valid) or (not profile and not slot_valid):
            status = BAD_KEY
        elif profile:
            if request.slot or request.generation or request.due or (not named and request.session):
                status = BAD_FIELDS
            elif config:
                if bool(request.width) != bool(request.cost) or request.width > self.span:
                    status = BAD_FIELDS
                elif request.policy != self.epoch:
                    status = STALE
                elif self.epoch == MAX_POLICY:
                    status = EXHAUSTED
                elif self.occupied(now):
                    status = BUSY
                else:
                    self.epoch += 1
                    window, ceiling = self.profiles[row] = (request.width, request.cost)
            elif extra:
                status = BAD_FIELDS
        elif op == RESERVE:
            if request.width or not request.cost or not now <= request.due < now+self.span:
                status = BAD_FIELDS
            elif request.generation != ticket.generation or request.policy != self.epoch:
                status = STALE
            elif phase == LIVE:
                status = BUSY
            elif ticket.generation == MAX_GENERATION:
                status = EXHAUSTED
            elif not self.profiles[0][1] or not self.profiles[row][1]:
                status = NO_PROFILE
            else:
                blocked, port, session = self.pressure(now, request.due, request.session, request.cost)
                if blocked:
                    status = LIMIT
                else:
                    ticket.phase = phase = LIVE
                    ticket.generation += 1
                    ticket.owner, ticket.due, ticket.cost = request.session, request.due, request.cost
        elif op in (CANCEL, VIEW):
            if extra or request.session:
                status = BAD_FIELDS
            elif request.generation != ticket.generation:
                status = STALE
            elif op == CANCEL:
                if phase == EXPIRED:
                    status = LATE
                elif phase != LIVE:
                    status = NOT_RESERVED
                else:
                    ticket.phase = phase = RELEASED
        else:
            status = BAD_FIELDS

        record = (0, request.session, 0, ceiling, window, EMPTY) if profile else (
            ticket.generation,ticket.owner,ticket.due,ticket.cost,0,phase)
        return (request.tag, status, request.slot, self.epoch, *record,
                blocked, port, session)

    def claimant_status(self, now, attempt, fault):
        if fault:
            return TIME_FAULT
        if attempt.slot >= self.tickets or attempt.session >= self.sessions:
            return BAD_KEY
        ticket = self.reservations[attempt.slot]
        if (attempt.generation, attempt.session) != (ticket.generation, ticket.owner):
            return STALE
        if ticket.phase != LIVE:
            return NOT_RESERVED
        return EARLY if now < ticket.due else LATE if now > ticket.due else OK

    def consume(self, now, attempt, status):
        charged = 0
        if status == OK:
            ticket = self.reservations[attempt.slot]
            ticket.phase = SENT
            self.sent[now, attempt.session] += ticket.cost
            charged = ticket.cost
        return (attempt.tag, status, attempt.slot, attempt.generation, attempt.session, now, charged)


class Stimulus:
    def __init__(self, sessions, tickets, span, seed):
        self.model = Calendar(sessions, tickets, span)
        self.rng = Random(seed)
        self.k = sessions.bit_length()
        self.i = tickets.bit_length()
        self.w = span.bit_length()
        self.total_w = COST_W + (span+tickets+1).bit_length()
        self.tick = 0
        self.tag = 0
        self.rows = []
        self.ctl_codes = Counter()
        self.claim_codes = Counter()
        self.xfers = Counter()

    def next_tag(self):
        self.tag += 1
        return self.tag

    def clock(self, admin=None, attempt=None, *, ctl_ready=True, claim_ready=True, tick=None, reset=False):
        if tick is not None:
            self.tick = tick
        m, now = self.model, self.tick
        bad_time = m.fault or (m.raw_tick is not None and now < m.raw_tick)
        claim_room = m.m_claim is None or claim_ready
        claim_edge = attempt is not None and claim_room
        admin_room = (m.m_control is None or ctl_ready) and not claim_edge
        status = m.claimant_status(now, attempt, bad_time) if claim_edge else None
        cv, tv = admin is not None, attempt is not None
        c, t = admin or Request(0,0), attempt or Claim(0)
        drive = bits(
            (reset, now, cv, ctl_ready, c.operation, c.tag, c.session, c.slot, c.generation,
             c.policy, c.due, c.cost, c.width, tv, claim_ready, t.tag, t.slot, t.generation, t.session),
            (1, TICK_W, 1, 1, 3, TAG_W, self.k, self.i, GEN_W, POLICY_W, TICK_W,
             COST_W, self.w, 1, 1, TAG_W, self.i, GEN_W, self.k))
        control = bits((m.fault, m.epoch, admin_room, m.m_control is not None,
                        claim_room, status == OK, m.m_claim is not None),
                       (1, POLICY_W, 1, 1, 1, 1, 1))
        receipt = bits(m.m_control, (TAG_W, 4, self.i, POLICY_W, GEN_W, self.k,
                                     TICK_W, COST_W, self.w, 3, 2, self.total_w, self.total_w)) if m.m_control else 0
        response = bits(m.m_claim, (TAG_W, 4, self.i, GEN_W, self.k,
                                    TICK_W, COST_W)) if m.m_claim else 0
        self.rows.append(f"{drive:x} {control:x} {receipt:x} {response:x}")
        if reset:
            m.clear()
            return False, False
        self.xfers["admin_ack"] += m.m_control is not None and ctl_ready
        self.xfers["claim_ack"] += m.m_claim is not None and claim_ready
        if claim_ready:
            m.m_claim = None
        if ctl_ready:
            m.m_control = None
        if claim_edge:
            m.m_claim = m.consume(now, t, status)
            self.claim_codes[status] += 1
            self.xfers["fires"] += status == OK
        if admin is not None and admin_room:
            m.m_control = m.control(now, c, bad_time)
            self.ctl_codes[m.m_control[1]] += 1
        if bad_time:
            m.fault = True
        else:
            m.raw_tick = now
        return admin_room, claim_room

    def admin(self, operation, *, tick=None, **fields):
        ticket = Request(self.next_tag(), operation, **fields)
        assert self.clock(ticket, tick=tick)[0]
        return self.model.m_control[1]

    def claim(self, *, tick=None, **fields):
        attempt = Claim(self.next_tag(), **fields)
        assert self.clock(attempt=attempt,tick=tick)[1]
        return self.model.m_claim[1]

    def configure(self):
        model = self.model
        self.admin(SET_PORT, policy=model.epoch, width=min(3,model.span), cost=10)
        for session in range(model.sessions):
            self.admin(SET_SESSION, policy=model.epoch, session=session, width=min(2,model.span), cost=7)

    def directed(self):
        m=self.model
        self.clock(tick=8, reset=True)
        self.admin(VIEW, slot=m.tickets)
        self.admin(RESERVE, slot=0, due=8, cost=1)
        self.admin(SET_PORT, width=1, cost=0)
        self.admin(SET_PORT, width=1, cost=2, policy=7)
        self.configure()
        self.admin(RESERVE, slot=0, policy=m.epoch, due=11, cost=5)
        overlap = 0 if m.sessions==1 else 1
        self.admin(RESERVE, slot=1, session=overlap, policy=m.epoch, due=10, cost=6)
        self.admin(RESERVE, slot=1, policy=m.epoch, due=10, cost=2)
        self.admin(SET_PORT, policy=m.epoch, width=2, cost=8)
        self.admin(VIEW, slot=1, generation=1)
        self.claim(slot=1, generation=1, tick=9)
        admin=Request(self.next_tag(),CANCEL,slot=1,generation=1)
        attempt=Claim(self.next_tag(),slot=1,generation=1)
        assert self.clock(admin,attempt,tick=10)==(False,True)
        assert self.clock(admin,claim_ready=False)==(True,False)
        self.clock(ctl_ready=False, claim_ready=False)
        self.claim(slot=1,generation=1)
        self.claim(slot=0,generation=1,tick=11)
        self.admin(RESERVE,slot=1,generation=1,policy=m.epoch,due=12,cost=5)
        self.admin(RESERVE,slot=1,generation=1,policy=m.epoch,due=13,cost=5,tick=12)
        self.claim(slot=1,generation=2,tick=14)
        self.admin(CANCEL,slot=1,generation=2)
        self.admin(VIEW,slot=0,generation=0)
        self.claim(slot=0,generation=0)
        self.claim(slot=m.tickets)
        self.admin(RESERVE, slot=0, generation=1, policy=m.epoch, due=16, cost=1)
        self.admin(CANCEL, slot=0, generation=2)
        for generation in range(2,MAX_GENERATION):
            self.admin(RESERVE, slot=0, generation=generation, policy=m.epoch, due=16, cost=1)
            self.admin(CANCEL, slot=0, generation=generation+1)
        self.admin(RESERVE, slot=0, generation=MAX_GENERATION, policy=m.epoch, due=16, cost=1)
        self.admin(VIEW,slot=1,generation=2,tick=13)
        self.claim(slot=1,generation=2,tick=25)
        self.admin(VIEW_PORT, tick=MAX_TICK)
        self.clock(reset=True,tick=MAX_TICK-2)
        self.configure()
        self.admin(RESERVE, policy=m.epoch, due=MAX_TICK, cost=6)
        self.admin(RESERVE, slot=1, policy=m.epoch, due=MAX_TICK-1, cost=2)
        self.admin(RESERVE, slot=1, policy=m.epoch, due=MAX_TICK-1, cost=1)
        self.claim(slot=1,generation=1,tick=MAX_TICK-1)
        self.claim(slot=0,generation=1,tick=MAX_TICK)
        self.admin(VIEW_PORT,tick=0)
        self.clock(reset=True,tick=0)
        for _ in range(MAX_POLICY):
            self.admin(SET_PORT, policy=m.epoch, width=2, cost=14)
        self.admin(SET_PORT, policy=m.epoch, width=1, cost=9)
        self.clock(reset=True,tick=0)
        self.configure()

    def random_admin(self):
        m, rng, now = self.model, self.rng, self.tick
        slot = rng.randrange(m.tickets)
        permit = m.reservations[slot]
        tag, generation = self.next_tag(), permit.generation
        choice = rng.randrange(14)
        session=rng.randrange(m.sessions)
        if choice<2:
            return Request(tag,VIEW,slot=slot,generation=generation)
        if choice<4:
            return Request(tag,CANCEL,slot=slot,generation=generation)
        if choice==4:
            return Request(tag,VIEW_SESSION,session=session)
        if choice==5:
            return Request(tag,SET_SESSION,session=session,policy=m.epoch,
                           cost=rng.randint(5,30),width=rng.randint(1,m.span))
        return Request(tag,RESERVE,session,slot,generation,m.epoch,
                       min(MAX_TICK,now+rng.randrange(m.span)),rng.randrange(1,12))

    def random_claim(self):
        m,rng=self.model,self.rng
        due = [i for i,p in enumerate(m.reservations) if p.state(self.tick)==LIVE and p.due==self.tick]
        slot = rng.choice(due) if due and rng.randrange(5) else rng.randrange(m.tickets)
        ticket=m.reservations[slot]
        return Claim(self.next_tag(),slot,ticket.generation,ticket.owner)

    def exercise(self, cycles):
        admin=claim=None
        for index in range(cycles):
            if index and index % 137 == 0:
                self.clock(reset=True,tick=0)
                self.configure()
                admin=claim=None
            if self.tick<MAX_TICK and not self.rng.randrange(4):
                self.tick += 1
            if admin is None and self.rng.randrange(5):
                admin=self.random_admin()
            if claim is None and not self.rng.randrange(3):
                claim=self.random_claim()
            admin_room,claim_room=self.clock(admin,claim,ctl_ready=bool(self.rng.randrange(4)),
                                             claim_ready=bool(self.rng.randrange(4)))
            if admin_room:
                admin=None
            if claim_room:
                claim=None
        self.clock(admin,claim)
        self.clock(admin if claim is not None else None)
        self.clock()


def main():
    parser=ArgumentParser(description=__doc__)
    parser.add_argument("output",type=Path)
    parser.add_argument("--sessions",type=int,required=True)
    parser.add_argument("--tickets",type=int,required=True)
    parser.add_argument("--span",type=int,required=True)
    parser.add_argument("--seed",type=int,default=36919)
    parser.add_argument("--cycles",type=int,default=1800)
    args=parser.parse_args()
    bench=Stimulus(args.sessions,args.tickets,args.span,args.seed)
    bench.directed()
    bench.exercise(args.cycles)
    if not set(range(9)) <= bench.ctl_codes.keys() or not {OK,EARLY,LATE,TIME_FAULT} <= bench.claim_codes.keys():
        raise AssertionError(f"missing calendar coverage {bench.ctl_codes=} {bench.claim_codes=}")
    args.output.write_text("\n".join(bench.rows)+"\n")
    print(f"Calendar oracle: {len(bench.rows)} clocks, {dict(bench.xfers)}, "
          f"control={dict(bench.ctl_codes)}, claim={dict(bench.claim_codes)}")


if __name__ == "__main__":
    main()
