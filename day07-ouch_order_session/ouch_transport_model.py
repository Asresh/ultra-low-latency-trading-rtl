"""Independent socket-fence protocol over byte ranges and elastic queues."""

from dataclasses import dataclass


@dataclass(frozen=True)
class Beat:
    value: int
    keep: int

    @property
    def selected(self):
        raw = self.value.to_bytes(8, "little")
        return bytes(byte for index, byte in enumerate(raw) if (1 << index) & self.keep)

    @property
    def valid(self):
        count = len(self.selected)
        return count > 0 and self.keep == (1 << count) - 1

    @property
    def canonical(self):
        return Beat(int.from_bytes(self.selected, "little"), self.keep)


@dataclass(frozen=True)
class Transmit:
    beat: Beat
    last: bool


@dataclass(frozen=True)
class Chunk:
    generation: int
    offset: int
    beat: Beat

    @property
    def end(self):
        return self.offset + len(self.beat.selected)


class FenceModel:
    def __init__(self, generation_w, offset_w):
        self.max_generation = (1 << generation_w) - 1
        self.max_offset = (1 << offset_w) - 1
        self.reset()

    def reset(self):
        self.state = 0
        self.generation = 0
        self.rx_next = self.tx_next = 0
        self.received = self.sent = self.history = None
        self.control = self.report = self.closing = None
        self.close_sent = False
        self.reason = 0

    def command(self, op, gen, close_delivered, drained):
        if op > 2:
            return 1
        if gen != self.generation:
            return 2
        if (op, self.state) not in [(0,0), (1,1), (2,2)]:
            return 3
        if op == 0 and gen == self.max_generation:
            return 5
        if op == 2 and (not close_delivered or not drained):
            return 4
        return 0

    def validate(self, chunk, dormant):
        if chunk.generation == 0 or chunk.generation != self.generation:
            return 1, None
        if dormant:
            return 2, None
        if not chunk.beat.valid:
            return 4, 2
        if chunk.end > self.max_offset:
            return 7, 5
        prefix = range(self.rx_next)
        if chunk.offset == len(prefix):
            return 0, None
        if chunk.offset not in prefix:
            return 5, 3
        if chunk.end - 1 not in prefix:
            return 6, 4
        if self.history and chunk.offset == self.history.offset and chunk.beat.keep == self.history.beat.keep:
            return (8, None) if chunk.beat.selected == self.history.beat.selected else (9, 6)
        return 3, None

    def cycle(self, reset, control, ctl_ready, close_ready, chunk, report_ready,
              core_close, core_ready, core_tx, link_ready):
        if reset:
            self.reset()
            return (False,None,None,False,None,False,None,False,None,0,0,0,0,0), ()
        previous_ctl, previous_report = self.control, self.report
        incoming, sent, closing = self.received, self.sent, self.closing
        prior = self.state, self.generation, self.rx_next, self.tx_next, self.reason
        up = self.state == 1
        send_to_link = sent is not None and link_ready
        drained = sent is None or send_to_link
        close_complete = self.close_sent or (closing is not None and close_ready)
        control_ready = previous_ctl is None or ctl_ready
        cmd_code = self.command(*control, close_complete, drained) if control and control_ready else None
        cmd_change = control[0] if cmd_code == 0 else None

        cut = 0 if cmd_change == 1 else 1 if up and core_close and drained else None
        allowed_tx = up and not core_close and cmd_change != 1
        if allowed_tx and core_tx:
            if not core_tx.beat.valid:
                cut = 7
            elif self.tx_next + len(core_tx.beat.selected) > self.max_offset:
                cut = 8
        tx_ready = allowed_tx and cut not in (7,8) and drained
        accept_tx = core_tx is not None and tx_ready

        # Neutral pins are a generation-zero receive record when input valid is low.
        rx_value = chunk or Chunk(0,0,Beat(0,0))
        rx_status, fatal = self.validate(rx_value, not allowed_tx or cut in (7,8))
        rx_ready = (previous_report is None or report_ready) and (
            rx_status != 0 or incoming is None or core_ready)
        if report_ready:
            self.report = None
        if chunk and rx_ready:
            self.report = (rx_status,chunk)
            if fatal is not None:
                cut = fatal

        if close_complete:
            self.close_sent = True
            self.closing = None
        if send_to_link:
            self.sent = None
        if accept_tx:
            self.sent = (self.generation,self.tx_next,core_tx)
            self.tx_next += len(core_tx.beat.selected)
        if core_ready:
            self.received = None
        if chunk and rx_ready and rx_status == 0:
            self.received = chunk.beat.canonical
            self.history = chunk
            self.rx_next = chunk.end

        if cut is not None:
            self.state = 2
            self.received = None
            self.close_sent = False
            self.closing = (self.generation,cut)
            self.reason = cut
        elif cmd_change == 2:
            self.state = 0
            self.close_sent = False
        elif cmd_change == 0:
            self.state = 1
            self.generation += 1
            self.rx_next = self.tx_next = self.reason = 0
            self.history = None

        if ctl_ready:
            self.control = None
        if cmd_code is not None:
            self.control = (control[0], cmd_code, self.state, self.generation)
        return (control_ready,previous_ctl,closing,rx_ready,previous_report,up,
                incoming if up else None,tx_ready,sent,*prior), (cmd_code,rx_status if chunk and rx_ready else None,cut)


def pack(*fields):
    word = 0
    for value,width in fields:
        assert 0 <= int(value) < (1<<width), (value,width)
        word = word<<width | int(value)
    return word


def echo(value, fields):
    return pack((1,1),*fields(value)) if value is not None else 0


def input_wire(chunk, gw, ow):
    if chunk is None:
        return 0
    return pack((chunk.generation,gw),(chunk.offset,ow),(chunk.beat.value,64),(chunk.beat.keep,8))


def expected_wires(pins, gw, ow):
    cr,ctl,close,rr,reply,up,rx,tr,tx,*obs = pins
    return (cr,echo(ctl,lambda c: ((c[0],2),(c[1],3),(c[2],2),(c[3],gw))),
            echo(close,lambda c: ((c[0],gw),(c[1],4))),
            rr,echo(reply,lambda r: ((r[0],4),(len(r[1].beat.selected),4),(r[1].generation,gw),(r[1].offset,ow))),
            up,echo(rx,lambda b: ((b.value,64),(b.keep,8))),tr,
            echo(tx,lambda t: ((t[0],gw),(t[1],ow),(t[2].beat.value,64),(t[2].beat.keep,8),(t[2].last,1))),*obs)
