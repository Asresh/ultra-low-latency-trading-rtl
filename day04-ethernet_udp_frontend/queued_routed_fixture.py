"""Create native Ethernet/UDP vectors and audit byte-exact class outcomes."""

import argparse
import json
from pathlib import Path

from ingress_queue_model import Configuration, Decision, Frame, Mode, Queues
from net_wire import Packet, Rule, Match, classify, parse_frame, to_beats, bit_fields


VOCABULARY = (
    Rule(dst_port=Match(2000, 65535), queue=0),
    Rule(dst_port=Match(2001, 65535), queue=1),
    Rule(dst_port=Match(2002, 65535), queue=2),
    Rule(dst_port=Match(2003, 65535), queue=7),
)


def udp(ident, port, length, *, extended=False):
    return Packet(
        0x02000000000A, 0x020000000017, 0xC0000217, 0xC000020A,
        30010+ident, port, bytes((31*ident + index*17) & 255 for index in range(length)),
        tags=((0x88A8, 141), (0x8100, 17)) if extended else (),
        options=b"\x01\x01\x01\x00" if extended else b"", ident=ident,
    )


class Fixture:
    def __init__(self):
        self.model = Queues(3, 2, 96)
        self.actions = []
        self.events = []
        self.metadata = [[] for _ in range(3)]
        self.bodies = [[] for _ in range(3)]
        self.frame_masks = {}

    def action(self, opcode, a=0, b=0, value=0):
        self.actions.append(f"{opcode} {a} {b} {value:x}\n")

    def configure(self, cfg, *, want=True, during_copy=False):
        result = self.model.configure(cfg)
        if result != want:
            raise AssertionError("configuration scenario has unexpected result")
        image = bit_fields((not want,1), (cfg.packets,16), (cfg.bytes,16),
                           (cfg.packet_refill,16), (cfg.byte_refill,16))
        self.action(12 if during_copy else 3, cfg.lane, cfg.mode, image)

    def frame(self, packet, expected, *, corrupt=False, during=None):
        image = bytearray(packet.serialize(fill=0xa5))
        if corrupt:
            image[len(packet.l2()) + len(packet.ip_header(len(packet.segment()))) + 6] ^= 0x80
        native = classify(parse_frame(image, max_frame=256), VOCABULARY, epoch=1)
        raw, mask = native.rx_info()
        frame = Frame(raw, packet.payload if not native.result else b"")
        result = self.model.result(frame)
        if result != expected:
            raise AssertionError(f"fixture id {packet.ident} produced {result.name}, expected {expected.name}")
        self.model.reserve(frame, result)
        self.model.complete(frame, result)
        self.frame_masks[raw] = mask
        self.events.append((int(result), raw, mask, self.model.generation(frame)))
        self.action(4, len(image), value=int.from_bytes(image,"little"))
        if during is not None:
            self.configure(during,during_copy=True)
        self.action(5, result)

    def deliver(self, lane):
        queue = self.model.lanes[lane]
        while queue.frames:
            frame = queue.frames[0]
            self.metadata[lane].append((frame.metadata,self.frame_masks[frame.metadata]))
            if frame.body:
                self.bodies[lane].extend((beat.data,beat.keep,int(beat.first),int(beat.last))
                                         for beat in to_beats(frame.body))
            queue.retire()
        self.action(9, lane, len(self.metadata[lane]), len(self.bodies[lane]))

    def snapshot(self):
        self.action(7)
        for lane, stats in enumerate(self.model.snapshot()):
            for index, value in enumerate(stats):
                self.action(8, lane, index, value)

    def worked(self):
        for row, rule in enumerate(VOCABULARY):
            self.action(1, row, value=rule.encode())
        self.action(2)
        self.configure(Configuration(1, Mode.METERED, 2, 13, 1, 9))
        self.configure(Configuration(2, Mode.CLOSED))
        self.frame(udp(10, 2000, 17, extended=True), Decision.QUEUED)
        self.frame(udp(11, 2000, 9), Decision.QUEUED)
        self.frame(udp(12, 2000, 33), Decision.FULL)
        self.action(6, 2, 2)
        self.frame(udp(13, 2001, 10, extended=True), Decision.QUEUED)
        self.deliver(1)
        self.frame(udp(14, 2001, 8), Decision.POLICY)
        self.frame(udp(15, 2001, 0), Decision.QUEUED)
        self.deliver(1)
        self.frame(udp(16, 2001, 0), Decision.POLICY)
        self.action(10, 1)
        self.model.refill()
        self.frame(udp(17, 2001, 8), Decision.QUEUED)
        self.deliver(1)
        self.snapshot()
        self.frame(udp(18, 2002, 7), Decision.POLICY)
        self.configure(Configuration(3, Mode.BYPASS), want=False)
        self.configure(Configuration(2, Mode.BYPASS))
        self.action(6, 6, 6)
        self.frame(udp(19, 2002, 31), Decision.QUEUED, during=Configuration(2, Mode.CLOSED))
        self.deliver(2)
        self.frame(udp(24, 2002, 12), Decision.POLICY)
        self.frame(udp(20, 2001, 8), Decision.NATIVE, corrupt=True)
        self.frame(udp(21, 2003, 7, extended=True), Decision.CLASS)
        self.frame(udp(22, 2000, 100), Decision.LENGTH)
        self.action(6, 7, 6)
        self.action(9, 0, 1, 0)
        self.frame(udp(23, 2000, 8), Decision.FULL)
        self.action(6, 7, 7)
        self.deliver(0)
        self.snapshot()
        return self

    def write(self, path):
        path.mkdir(parents=True, exist_ok=True)
        (path / "actions.txt").write_text("".join(self.actions), encoding="ascii")
        (path / "expected.json").write_text(
            json.dumps({"events": self.events, "metadata": self.metadata, "bodies": self.bodies}),
            encoding="ascii",
        )


def audit(path):
    expected = json.loads((path / "expected.json").read_text(encoding="ascii"))
    actual_events = []
    actual_meta = [[] for _ in range(3)]
    actual_bodies = [[] for _ in range(3)]
    for row in (path / "events.txt").read_text(encoding="ascii").splitlines():
        code, metadata, generation = row.split()
        actual_events.append((int(code), int(metadata,16), int(generation,16)))
    for row in (path / "metadata.txt").read_text(encoding="ascii").splitlines():
        lane, metadata = row.split()
        actual_meta[int(lane)].append(int(metadata,16))
    for row in (path / "payload.txt").read_text(encoding="ascii").splitlines():
        lane, *beat = row.split()
        actual_bodies[int(lane)].append([int(value,16) for value in beat])
    if len(actual_events) != len(expected["events"]):
        raise AssertionError("native admission event count differs")
    for (found_code, found_word, found_generation), (code, word, mask, generation) in zip(
        actual_events, expected["events"],
    ):
        if found_code != code or found_word & mask != word & mask or found_generation != generation:
            raise AssertionError(f"native admission mismatch: got {found_code} {found_word:x}, wanted {code} {word:x}")
    for lane, (actual, baseline) in enumerate(zip(actual_meta, expected["metadata"])):
        if len(actual) != len(baseline) or any(got & mask != word & mask for got,(word,mask) in zip(actual,baseline)):
            raise AssertionError(f"native class {lane} metadata differed")
    if actual_bodies != expected["bodies"]:
        raise AssertionError("native payload words or packet attribution differed")
    print(f"PASS queued routed binary audit: {len(actual_events)} admissions, "
          f"{sum(map(len, actual_meta))} egress metadata, {sum(map(len, actual_bodies))} payload beats")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("operation", choices=("generate","check"))
    parser.add_argument("directory", type=Path)
    args = parser.parse_args()
    if args.operation == "generate":
        Fixture().worked().write(args.directory)
    else:
        audit(args.directory)
