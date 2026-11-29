"""Persist and compile exact Day 02 multi-bank checkpoint records."""

from argparse import ArgumentParser
from dataclasses import asdict, dataclass, fields
import json
from pathlib import Path
from struct import Struct
from zlib import crc32

from reserve_checkpoint import BadCheckpoint, ImageOrder, row_layout, validate_rows
from reserve_model import Geometry, check_unsigned, pack, unpack


MAGIC = b"RSC1"
VERSION = 1
HEADER = Struct("<4sBB" + "H"*len(fields(Geometry)) + "I")
TRAILER = Struct("<II")
BANK, ORDER, SEAL = range(3)


def row_bits(geometry):
    return sum(width for _,width in row_layout(geometry))


def payload_widths(geometry, revision_width):
    return 2,geometry.bank_width,geometry.id_width,revision_width,row_bits(geometry)


def record_size(geometry, revision_width):
    return (sum(payload_widths(geometry,revision_width))+7)//8


def packed_values(values, widths):
    data=0
    for value,width in zip(values,widths):
        check_unsigned(value,width,"record field")
        data=(data<<width)|value
    return data


def unpack_values(data, widths):
    output=[]
    for width in reversed(widths):
        output.append(data&((1<<width)-1))
        data >>= width
    if data:
        raise BadCheckpoint("record has nonzero byte padding")
    return tuple(reversed(output))


@dataclass(frozen=True)
class Record:
    kind: int
    bank: int
    index: int
    revision: int
    row: int
    checksum: int = 0

    def bytes(self, geometry, revision_width):
        if self.checksum:
            raise BadCheckpoint("a data record must have zero checksum")
        values=self.kind,self.bank,self.index,self.revision,self.row
        value=packed_values(values,payload_widths(geometry,revision_width))
        return value.to_bytes(record_size(geometry,revision_width),"little")


@dataclass(frozen=True)
class BankImage:
    bank: int
    revision: int
    rows: tuple


def with_seal(geometry, revision_width, records):
    """Output the exact sequence expected by the hardware upload port."""
    crc=0
    result=tuple(records)
    for record in result:
        crc=crc32(record.bytes(geometry,revision_width),crc)
    return (*result,Record(SEAL,0,0,0,0,crc))


@dataclass(frozen=True)
class Cohort:
    geometry: Geometry
    revision_width: int
    banks: tuple

    def __post_init__(self):
        if not 1<=self.revision_width<=64:
            raise BadCheckpoint("revision width must be in 1..64")
        if not self.banks:
            raise BadCheckpoint("checkpoint must select at least one bank")
        prior=-1
        for bank in self.banks:
            if not prior<bank.bank<self.geometry.banks:
                raise BadCheckpoint("bank images must be present once in increasing order")
            check_unsigned(bank.revision,self.revision_width,"source revision")
            validate_rows(self.geometry,bank.rows)
            prior=bank.bank

    @property
    def mask(self):
        return sum(1<<bank.bank for bank in self.banks)

    def records(self):
        contents=[]
        for bank in self.banks:
            contents.append(Record(BANK,bank.bank,len(bank.rows),bank.revision,0))
            for rank,row in enumerate(bank.rows):
                contents.append(Record(ORDER,bank.bank,rank,0,pack(row,row_layout(self.geometry))))
        return with_seal(self.geometry,self.revision_width,contents)

    def to_bytes(self):
        dimensions=[getattr(self.geometry,item.name) for item in fields(Geometry)]
        for dimension in dimensions:
            check_unsigned(dimension,16,"geometry option")
        records=self.records()
        header=HEADER.pack(MAGIC,VERSION,self.revision_width,*dimensions,len(records)-1)
        contents=b"".join(record.bytes(self.geometry,self.revision_width) for record in records[:-1])
        wire_crc=records[-1].checksum
        file_crc=crc32(header+contents+wire_crc.to_bytes(4,"little"))
        return header+contents+TRAILER.pack(wire_crc,file_crc)

    @classmethod
    def from_records(cls, geometry, revision_width, records):
        image=list(records)
        if not image or image[-1].kind!=SEAL:
            raise BadCheckpoint("cohort has no terminal seal")
        if tuple(image)!=with_seal(geometry,revision_width,image[:-1]):
            raise BadCheckpoint("cohort record checksum or seal is invalid")
        banks=[]
        cursor=0
        while cursor<len(image)-1:
            header=image[cursor]
            cursor+=1
            if header.kind!=BANK or header.row or not 0<=header.index<=geometry.slots:
                raise BadCheckpoint("expected a canonical bank header")
            rows=[]
            for rank in range(header.index):
                if cursor>=len(image)-1:
                    raise BadCheckpoint("bank ends before its advertised number of rows")
                record=image[cursor]
                cursor+=1
                if (record.kind,record.bank,record.index,record.revision)!=(ORDER,header.bank,rank,0):
                    raise BadCheckpoint("order row breaks the bank or rank sequence")
                try:
                    rows.append(ImageOrder(**unpack(record.row,row_layout(geometry))))
                except ValueError as error:
                    raise BadCheckpoint(str(error)) from error
            banks.append(BankImage(header.bank,header.revision,tuple(rows)))
        return cls(geometry,revision_width,tuple(banks))

    @classmethod
    def from_bytes(cls, data):
        if len(data)<HEADER.size+TRAILER.size:
            raise BadCheckpoint("truncated cohort")
        magic,version,revision_width,*words=HEADER.unpack_from(data)
        if magic!=MAGIC or version!=VERSION or not 1<=revision_width<=64:
            raise BadCheckpoint("unsupported cohort header")
        try:
            geometry=Geometry(*words[:-1])
        except ValueError as invalid:
            raise BadCheckpoint(str(invalid)) from invalid
        count=words[-1]
        if not 0<count<=geometry.banks*(geometry.slots+1):
            raise BadCheckpoint("invalid maximum record count")
        size=record_size(geometry,revision_width)
        if len(data)!=HEADER.size+count*size+TRAILER.size:
            raise BadCheckpoint("cohort length differs from declared shape")
        wire_crc,file_crc=TRAILER.unpack_from(data,len(data)-TRAILER.size)
        if crc32(data[:-4])!=file_crc:
            raise BadCheckpoint("file checksum mismatch")
        records=[]
        for index in range(count):
            offset=HEADER.size+index*size
            packed=int.from_bytes(data[offset:offset+size],"little")
            values=unpack_values(packed,payload_widths(geometry,revision_width))
            records.append(Record(*values))
        return cls.from_records(geometry,revision_width,(*records,Record(SEAL,0,0,0,0,wire_crc)))

    def restore_plan(self, identity, expected_revisions):
        if identity<=0 or identity>=1<<16:
            raise BadCheckpoint("identity must be in 1..65535 for the default interface")
        if set(expected_revisions)!={bank.bank for bank in self.banks}:
            raise BadCheckpoint("supply an expected current revision for each selected bank")
        packed=0
        for bank,revision in expected_revisions.items():
            check_unsigned(revision,self.revision_width,"destination revision")
            if revision==(1<<self.revision_width)-1:
                raise BadCheckpoint("destination revision namespace has saturated")
            packed |= revision << (self.revision_width*bank)
        return {
            "start":{"restore":1,"identity":identity,"mask":self.mask,"expected_revisions":hex(packed)},
            "records":[{"identity":identity,**asdict(record)} for record in self.records()],
            "decision":{"identity":identity,"publish":1},
        }


def main():
    parser=ArgumentParser(description=__doc__)
    parser.add_argument("operation",choices=("inspect","restore"))
    parser.add_argument("image",type=Path)
    parser.add_argument("--identity",type=int,default=1)
    parser.add_argument("--expect",action="append",default=[],metavar="BANK=REV")
    args=parser.parse_args()
    try:
        cohort=Cohort.from_bytes(args.image.read_bytes())
        if args.operation=="inspect":
            result=asdict(cohort)
            result["mask"]=cohort.mask
            result["wire_crc32"]=f"{cohort.records()[-1].checksum:08x}"
        else:
            expected={}
            for arg in args.expect:
                fields=arg.split("=")
                if len(fields)!=2 or int(fields[0],0) in expected:
                    raise BadCheckpoint("provide each expected revision once as BANK=REV")
                expected[int(fields[0],0)]=int(fields[1],0)
            result=cohort.restore_plan(args.identity,expected)
        print(json.dumps(result,indent=2))
    except (BadCheckpoint,ValueError,OSError) as error:
        parser.exit(2,f"{error}\n")


if __name__=="__main__":
    main()
