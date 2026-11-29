"""Generate native cash carry pin vectors against exact, arbitrarily wide sums."""

import argparse
from collections import Counter
from fractions import Fraction
from pathlib import Path
from random import Random
import subprocess

from cash_carry_model import Geometry, Ledger, Op, Request, Status, packed


PROFILES = {
    "single": Geometry(1,7,1,5,6),
    "odd": Geometry(5,32,8,8,8),
    "wide": Geometry(3,64,31,16,16),
    "edge": Geometry(2,13,12,6,7),
}
WORKED = Geometry(3,16,3,5,6)


class Fixture:
    def __init__(self, geometry):
        self.g = geometry
        self.model = Ledger(geometry)
        self.held = None
        self.rows = []
        self.metrics = Counter()

    def edge(self, request=None, *, reset=False, ready=True):
        observed = self.held if not reset else None
        can_take = not reset and (observed is None or ready)
        body = packed(observed.fields(self.g),self.g.response_widths) if observed else 0
        response = (int(can_take) << (1+sum(self.g.response_widths)) |
                    int(observed is not None) << sum(self.g.response_widths) | body)
        req = request or Request(0)
        encoded = packed(req.fields(),self.g.request_widths)
        self.rows.append((reset, request is not None, ready, encoded, response))
        self.metrics["cycles"] += 1
        self.metrics["held"] += observed is not None and not ready
        if observed and ready:
            self.metrics["transfers"] += 1
        reply = None
        if reset:
            self.metrics["reset_held"] += self.held is not None
            self.held = None
            self.model.reset()
        elif can_take:
            if request is not None:
                states = self.model.accounts
                previous = states[request.account] if request.account < len(states) else None
                reply = self.model.feed(request)
                self.observe(reply,previous,request)
            self.held = reply
        return can_take, reply

    def observe(self, reply, previous, request):
        self.metrics[Status(reply.status).name] += 1
        if reply.status != Status.OK or request.op != Op.POST:
            if reply.status == Status.OK and request.op == Op.RESTORE:
                self.metrics["restores"] += 1
            return
        self.metrics["post"] += 1
        state = reply.state
        g = self.g
        assert previous.paid+reply.delta == state.paid
        assert previous.remainder(g.scale)+request.raw == reply.delta*g.scale+state.remainder(g.scale)
        self.metrics["positive_half"] += state.raw_total > 0 and 2*abs(state.remainder(g.scale)) == g.scale
        self.metrics["negative_half"] += state.raw_total < 0 and 2*abs(state.remainder(g.scale)) == g.scale
        self.metrics["zero_cross"] += (previous.raw_total < 0 < state.raw_total or
                                       state.raw_total < 0 < previous.raw_total)

    def issue(self, request, expected=Status.OK, *, hold=0):
        allowed, reply = self.edge(request)
        if not allowed or reply.status != expected:
            raise AssertionError(f"unexpected response {reply} to {request}")
        for _ in range(hold):
            self.edge(ready=False)
        return reply

    def command(self, opcode, account=0, **fields):
        fields.setdefault("tag",len(self.rows) & ((1 << self.g.tag_width)-1))
        return Request(opcode,account,**fields)

    def post(self, raw, account=0, *, epoch=None, sequence=None, expected=Status.OK, hold=0):
        state = self.model.accounts[account]
        return self.issue(
            self.command(Op.POST,account,epoch=state.epoch if epoch is None else epoch,
                         sequence=state.next if sequence is None else sequence,raw=raw),
            expected,hold=hold,
        )

    def worked(self):
        g = self.g
        half = g.scale//2
        lo, hi = g.amount_limits
        self.edge(reset=True)
        self.edge()
        self.issue(self.command(Op.OPEN,epoch=1,sequence=1))
        if g.accounts > 1:
            self.issue(self.command(Op.OPEN,1,epoch=1,sequence=9))
        self.post(half,hold=3)
        if g.accounts > 1:
            self.post(-half,1)
        self.post(min(hi,g.scale))
        self.post(-g.scale)
        self.post(-g.scale)
        self.post(-g.scale,hold=2)
        self.post(min(hi,2*g.scale+half))
        self.post(hi)
        self.post(lo)
        account = self.model.accounts[0]
        self.post(half,sequence=account.next-1,expected=Status.SEQUENCE)
        self.post(-half,epoch=0,expected=Status.EPOCH)
        self.issue(self.command(Op.READ,epoch=1,raw=1),Status.FIELDS)
        self.issue(self.command(Op.OPEN,epoch=2),Status.BUSY)
        self.issue(self.command(7,epoch=1),Status.OP)
        self.issue(self.command(Op.OPEN,g.accounts,epoch=1),Status.ACCOUNT)
        sealed = self.issue(self.command(Op.SEAL,epoch=1,sequence=account.next)).state
        self.post(-half,expected=Status.INACTIVE)
        self.issue(self.command(Op.RESTORE,epoch=1),Status.EPOCH)
        for residue, parity in ((-g.scale,False),(half,True),(-half,True)):
            self.issue(self.command(Op.RESTORE,epoch=2,seed_residual=residue,seed_parity=parity),Status.CHECKPOINT)
        self.issue(self.command(
            Op.RESTORE,epoch=2,sequence=g.max_sequence-1,
            seed_residual=sealed.remainder(g.scale),seed_parity=bool(sealed.paid & 1),
        ))
        continued = sealed.raw_total
        previously_paid = sealed.paid
        for raw in (half,-g.scale):
            delta = self.post(raw).delta
            continued += raw
            corrected = round(Fraction(continued,g.scale))
            assert delta == corrected-previously_paid, "restore changed absolute nearest-even total"
            previously_paid = corrected
        self.post(0,expected=Status.EXHAUSTED)
        self.issue(self.command(Op.SEAL,epoch=2,sequence=g.max_sequence))
        self.issue(self.command(Op.READ,epoch=2),hold=2)
        self.issue(self.command(Op.OPEN,epoch=g.max_epoch))
        self.issue(self.command(Op.SEAL,epoch=g.max_epoch,sequence=0))
        self.issue(self.command(Op.OPEN,epoch=0),Status.EPOCH)
        self.edge()
        return self

    def random_request(self, rng):
        g = self.g
        request_account = rng.randrange(g.accounts)
        account = self.model.accounts[request_account]
        raw_min, raw_max = g.amount_limits
        half = g.scale//2
        full_raw = rng.randint(raw_min,raw_max)
        raw = rng.choice((0,half,-half,min(raw_max,half+1),-half-1,raw_min,raw_max,full_raw))
        if rng.randrange(13) == 0:
            return self.command(Op.READ,g.accounts,epoch=account.epoch)
        if rng.randrange(11) == 0:
            return self.command(Op.READ,request_account,epoch=account.epoch or 1)
        if not account.active and account.epoch < g.max_epoch:
            use_restore = account.epoch != 0 and rng.randrange(3) != 0
            sequence = rng.choice((0,1,g.max_sequence-1,0,rng.randrange(g.max_sequence+1)))
            return self.command(Op.RESTORE if use_restore else Op.OPEN,request_account,
                                epoch=account.epoch+1,sequence=sequence,
                                seed_residual=account.remainder(g.scale) if use_restore else 0,
                                seed_parity=bool(account.paid & 1) if use_restore else False)
        if account.exhausted or rng.randrange(20) == 0:
            return self.command(Op.SEAL,request_account,epoch=account.epoch,sequence=account.next)
        epoch = account.epoch if rng.randrange(13) else 0
        sequence = account.next if rng.randrange(12) else (account.next-1) & g.max_sequence
        return self.command(Op.POST,request_account,epoch=epoch,sequence=sequence,raw=raw)

    def randomize(self, cycles, seed):
        rng = Random(seed)
        pending = None
        for edge in range(cycles):
            if edge % 887 == 886:
                self.edge(pending,reset=True,ready=False)
                pending = None
                continue
            if pending is None and rng.randrange(5):
                pending = self.random_request(rng)
            take,_ = self.edge(pending,ready=rng.randrange(4)!=0)
            if take:
                pending = None
        self.edge(pending)
        self.edge()
        return self

    def write(self, directory):
        directory.mkdir(parents=True,exist_ok=True)
        stimulus = directory / "cycles.hex"
        with stimulus.open("w",encoding="ascii") as stream:
            for row in self.rows:
                print(*(f"{int(value):x}" for value in row),file=stream)
        return stimulus


def simulate(args):
    profiles = {"worked": WORKED} if args.example else PROFILES
    for name,g in profiles.items():
        work = Fixture(g).worked()
        if not args.example:
            work.randomize(args.cycles,args.seed+g.accounts)
        if args.cycles >= 3000 and not args.example and (
            work.metrics["post"] < 600 or not work.metrics["held"] or not work.metrics["zero_cross"]
        ):
            raise AssertionError(f"did not reach expected streaming cases in {name}")
        directory = args.build / name
        stimulus = work.write(directory)
        binary = directory / "carry.vvp"
        top = "tb_cash_carry_quantizer"
        params = {"ACCOUNTS": g.accounts, "RAW_W": g.raw_width, "FRACTION_BITS": g.fraction,
                  "EPOCH_W": g.epoch_width, "SEQ_W": g.sequence_width, "TAG_W": g.tag_width}
        subprocess.run([
            args.iverilog,"-g2012","-I.","-s",top,*(f"-P{top}.{key}={num}" for key,num in params.items()),
            "-o",str(binary),"cash_carry_quantizer.sv",f"{top}.sv",
        ],check=True)
        wave = [f"+waves={directory / 'carry.vcd'}"] if args.example else []
        subprocess.run([args.vvp,str(binary),f"+vectors={stimulus}",*wave],check=True)
        print(f"{name}: {dict(work.metrics)}",flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--iverilog",default="iverilog")
    parser.add_argument("--vvp",default="vvp")
    parser.add_argument("--build",type=Path,default=Path("build/carry"))
    parser.add_argument("--seed",type=int,default=147203)
    parser.add_argument("--cycles",type=int,default=4000)
    parser.add_argument("--example",action="store_true")
    args = parser.parse_args()
    if args.cycles < 1:
        parser.error("cycles must be positive")
    simulate(args)
