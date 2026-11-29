"""Encode, audit, and compare fixed-layout DCS1 settlement checkpoints."""

import argparse
import json
import struct
import sys
import zlib
from dataclasses import dataclass
from pathlib import Path

from drop_copy_audit import AuditError, decode_key, decode_payload
from settlement_model import execution, payload


HEADER = struct.Struct("<4sBBHHIHI")
ROW_BYTES = 19
WORD_MASK = (1 << 147) - 1
IDENTITY_MASK = (1 << 56) - 1
PAYLOAD_MASK = (1 << 89) - 1
STATES = ("FREE", "LIVE", "BUST_FIRST", "CLOSED")


@dataclass(frozen=True)
class Image:
    namespaces: int
    slots: int
    revision: int
    words: tuple

    def __post_init__(self):
        if (not 0 < self.namespaces <= self.slots or self.namespaces+self.slots > 65535 or
                not 0 <= self.revision < 1 << 32 or len(self.words) != self.namespaces+self.slots):
            raise AuditError("invalid checkpoint dimensions or revision")
        if any(not 0 <= word <= WORD_MASK for word in self.words):
            raise AuditError("checkpoint word exceeds canonical packed width")
        if any(epoch >= 1 << 16 for epoch in self.words[:self.namespaces]):
            raise AuditError("invalid epoch row padding")
        seen = set()
        for index, word in enumerate(self.words[self.namespaces:]):
            state, identity, fingerprint = word >> 145, (word >> 89) & IDENTITY_MASK, word & PAYLOAD_MASK
            namespace = index % self.namespaces
            if state == 0:
                if word != 0:
                    raise AuditError("free checkpoint word must be zero")
                continue
            if not identity & 0xffffffff or not (fingerprint >> 33) & 0xffffff:
                raise AuditError("occupied checkpoint row requires an execution and quantity")
            key = (namespace, identity)
            if key in seen:
                raise AuditError("duplicate checkpoint execution in one namespace")
            seen.add(key)

    @property
    def raw(self):
        return b"".join(word.to_bytes(ROW_BYTES, "little") for word in self.words)

    @property
    def crc(self):
        return zlib.crc32(self.raw)

    def encode(self):
        return HEADER.pack(b"DCS1",1,0,self.namespaces,self.slots,self.revision,
                           len(self.words),self.crc) + self.raw

    @classmethod
    def decode(cls, binary):
        if len(binary) < HEADER.size:
            raise AuditError("truncated checkpoint header")
        magic,version,reserved,namespaces,slots,revision,length,crc=HEADER.unpack_from(binary)
        raw=binary[HEADER.size:]
        if magic!=b"DCS1" or version!=1 or reserved:
            raise AuditError("invalid checkpoint header")
        if length!=namespaces+slots or len(raw)!=length*ROW_BYTES:
            raise AuditError("invalid checkpoint body size")
        if zlib.crc32(raw)!=crc:
            raise AuditError("invalid checkpoint CRC")
        words=tuple(int.from_bytes(raw[offset:offset+ROW_BYTES],"little")
                    for offset in range(0,len(raw),ROW_BYTES))
        return cls(namespaces,slots,revision,words)

    def balances(self):
        output=[{"epoch":self.words[i],"position":0,"cash_debit":0,"open":0,"rows":[]}
                for i in range(self.namespaces)]
        for index,word in enumerate(self.words[self.namespaces:]):
            if not word:
                continue
            namespace=index % self.namespaces
            body=decode_payload(word & PAYLOAD_MASK)
            key=decode_key(((word >> 89) & IDENTITY_MASK) << 2)
            state=STATES[word >> 145]
            row={"slot":index,"state":state,"venue":key.venue,"session":key.session,
                 "execution":key.execution,"order":body.order,"quantity":body.quantity,
                 "price":body.price,"side":body.side}
            output[namespace]["rows"].append(row)
            if state=="LIVE":
                signed=(-1 if body.side else 1)*body.quantity
                output[namespace]["position"]+=signed
                output[namespace]["cash_debit"]+=signed*body.price
                output[namespace]["open"]+=1
        return output


def example():
    def occupied(state, identity, fingerprint):
        return (state << 145) | ((identity >> 2) << 89) | fingerprint

    words=(2,0,
           occupied(1,execution(0,15,0),payload(22,4,7,0)),
           occupied(1,execution(0,14,0),payload(23,3,17,1)),
           occupied(2,execution(0,16,1),payload(24,6,19,1)),
           0)
    return Image(2,4,4,words)


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    sub=parser.add_subparsers(dest="command",required=True)
    fixture=sub.add_parser("fixture")
    fixture.add_argument("vector",type=Path)
    check=sub.add_parser("check")
    check.add_argument("actual",type=Path)
    check.add_argument("image",type=Path)
    read=sub.add_parser("read")
    read.add_argument("image",type=Path)
    args=parser.parse_args()
    try:
        if args.command=="fixture":
            image=example()
            args.vector.write_text(f"{image.crc:08x}\n"+"".join(f"{word:037x}\n" for word in image.words))
        elif args.command=="check":
            image=example()
            captured=tuple(int(line,16) for line in args.actual.read_text().splitlines())
            if captured!=(image.crc,*image.words):
                raise AuditError("native checkpoint export differs from independent words or CRC")
            args.image.write_bytes(image.encode())
            assert Image.decode(args.image.read_bytes())==image
            print(json.dumps({"revision":image.revision,"crc":image.crc,"namespaces":image.balances()},indent=2))
        else:
            image=Image.decode(args.image.read_bytes())
            print(json.dumps({"revision":image.revision,"crc":image.crc,"namespaces":image.balances()},indent=2))
        return 0
    except (OSError, ValueError, struct.error) as error:
        print(f"DCS1: {error}",file=sys.stderr)
        return 1


if __name__=="__main__":
    raise SystemExit(main())
