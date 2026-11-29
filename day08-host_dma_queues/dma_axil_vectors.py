"""Independent byte-oriented register oracle for the AXI-Lite DMA front door."""

import argparse
import random
from pathlib import Path


BANKS = 3
RING_LOG = 3
AGE_BITS = EPOCH_BITS = 16
OKAY, SLVERR, DECERR = 0, 2, 3

# The command phases that forward requests to the DMA and policy broker are
# exercised by the separate real-queue fixture, with no stub acknowledgements.
STAGE_FIELDS = {
    0x00: 0xFFFFFFFF, 0x04: 0xFFFFFFFF,
    0x08: 0xFFFFFFFF, 0x0C: 0xFFFFFFFF,
    0x10: 0xFFFFFFFF, 0x14: 0xFFFFFFFF,
    0x18: 0xFFFFFFFF, 0x1C: 0xFFFFFFFF,
    0x20: 0xFFFFFFFF, 0x24: 0xFF, 0x28: 0xFFFFFFFF,
    0x30: 0xFFFFFFFF, 0x34: 0xFFFFFFFF,
    0x3C: 0xFFFF0003,
    0x40: (2 << RING_LOG) - 1, 0x44: (2 << RING_LOG) - 1,
    0x48: (1 << AGE_BITS) - 1,
}
COMMANDS = (0x2C, 0x38, 0x4C, 0x50, 0x98)
READ_ONLY = tuple(range(0x54, 0x98, 4))
GLOBALS = {
    0x10000: int.from_bytes(b"8AMD", "little"),
    0x10004: EPOCH_BITS * (1 << 24) + AGE_BITS * (1 << 16) + RING_LOG * (1 << 12) + BANKS,
}


class RegisterFile:
    def __init__(self):
        self.reset()

    def reset(self):
        self.pages = [bytearray(256) for _ in range(BANKS)]

    def read(self, address):
        if address in GLOBALS:
            return OKAY, GLOBALS[address]
        bank, offset = divmod(address, 256)
        if bank >= BANKS or offset % 4:
            return DECERR, 0
        if offset in COMMANDS:
            return SLVERR, 0
        if offset in STAGE_FIELDS or offset in READ_ONLY:
            return OKAY, int.from_bytes(self.pages[bank][offset:offset + 4], "little")
        return DECERR, 0

    def write(self, address, value, strobes):
        if address in GLOBALS:
            return SLVERR
        bank, offset = divmod(address, 256)
        if bank >= BANKS or offset % 4:
            return DECERR
        if offset not in STAGE_FIELDS:
            if offset in COMMANDS or offset in READ_ONLY:
                return SLVERR
            return DECERR
        current = self.pages[bank][offset:offset + 4]
        payload = value.to_bytes(4, "little")
        for lane, byte in enumerate(payload):
            if strobes & (1 << lane):
                current[lane] = byte
        if int.from_bytes(current, "little") & ~STAGE_FIELDS[offset]:
            return SLVERR
        self.pages[bank][offset:offset + 4] = current
        return OKAY


def generate(seed, operations):
    rng = random.Random(seed)
    oracle = RegisterFile()

    def write(address, value, strobes):
        resp = oracle.write(address, value, strobes)
        return f"0 {address:05x} {value:08x} {strobes:x} {resp:x} {rng.randrange(-6, 7)} {rng.randrange(4)}"

    def read(address):
        resp, value = oracle.read(address)
        return f"1 {address:05x} {value:08x} 0 {resp:x} 0 {rng.randrange(5)}"

    byte_offsets = tuple(STAGE_FIELDS) + COMMANDS + READ_ONLY
    valid_addresses = [256 * bank + offset for bank in range(BANKS) for offset in byte_offsets]
    addresses = valid_addresses + [0x300 + offset for offset in byte_offsets]
    addresses.extend((0x10000, 0x10001, 0x10004, 0x10008, 0xFFFF, 0x1FFFF))

    # Visit every legal staging register in every bank and verify no aliasing.
    for bank in range(BANKS):
        for offset, mask in STAGE_FIELDS.items():
            address = 256 * bank + offset
            for strobes in (0xF, 0, 1, 4, 0xA):
                yield write(address, rng.getrandbits(32) & mask, strobes)
                yield read(address)
                yield read(256 * ((bank + 1) % BANKS) + offset)
        for offset in COMMANDS:
            yield write(256 * bank + offset, 1, 0xE)
            yield read(256 * bank + offset)

    for index in range(operations):
        if index % 73 == 0:
            oracle.reset()
            yield "2 0 0 0 0 0 0"
        addr = rng.choice(addresses)
        if rng.randrange(7) == 0:
            addr |= rng.randrange(1, 4)
        if rng.randrange(5) == 0:
            yield read(addr)
            continue
        value = rng.getrandbits(32)
        strobe = rng.randrange(16)
        # Never forward native operations in the register-model run.
        if addr < 256 * BANKS and addr % 256 in COMMANDS:
            strobe &= 7
        yield write(addr, value, strobe)
        yield read(addr)

    for addr in valid_addresses:
        yield read(addr)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--seed", type=int, default=80408)
    parser.add_argument("--operations", type=int, default=400)
    args = parser.parse_args()
    vectors = list(generate(args.seed, args.operations))
    args.output.write_text("\n".join(vectors) + "\n", encoding="ascii")
    print(f"AXI-Lite register oracle wrote {len(vectors)} vector rows")


if __name__ == "__main__":
    main()
