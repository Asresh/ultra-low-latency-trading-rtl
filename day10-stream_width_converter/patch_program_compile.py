"""Compile retained-payload byte assertions and edits into one hardware descriptor."""

from argparse import ArgumentParser
from dataclasses import asdict, dataclass
import json
from pathlib import Path

from patch_program_vectors import Edit, Patch, evaluate
from splice_vectors import input_words


def uint(value, maximum, label):
    if type(value) is not int or not 0<=value<=maximum:
        raise ValueError(f"{label} must be an unsigned integer no greater than {maximum}")
    return value


def hex_bytes(value, label):
    if not isinstance(value,str):
        raise ValueError(f"{label} must contain hexadecimal bytes")
    try:
        return bytes.fromhex(value)
    except ValueError as exc:
        raise ValueError(f"invalid hexadecimal bytes in {label}") from exc


def read_spans(spans, limit, role, equal_overlap):
    if not isinstance(spans,list):
        raise ValueError(f"{role} must be an array of offset and bytes objects")
    result = {}
    for span in spans:
        if not isinstance(span,dict) or set(span)!={"offset","bytes"}:
            raise ValueError(f"{role} requires offset and bytes in every row")
        offset = uint(span["offset"],65535,f"{role} offset")
        body = hex_bytes(span["bytes"],role)
        if not body or offset+len(body)>limit:
            raise ValueError(f"{role} span exceeds the retained payload")
        for index,value in enumerate(body,offset):
            if index in result and (not equal_overlap or value!=result[index]):
                raise ValueError(f"conflicting {role} at offset {index}")
            result[index] = value
    return result


def sparse_rows(checks, writes, operations):
    remaining = sorted(checks.keys()|writes.keys())
    rows = []
    index = 0
    while index<len(remaining):
        base = remaining[index]
        if len(rows)==operations:
            raise ValueError("descriptor does not fit the configured patch operation count")
        write_mask = check_mask = changes = expected = 0
        while index<len(remaining) and remaining[index]-base<4:
            address = remaining[index]
            lane = address-base
            if address in writes:
                write_mask |= 1<<lane
                changes |= writes[address]<<(8*lane)
            if address in checks:
                check_mask |= 1<<lane
                expected |= checks[address]<<(8*lane)
            index += 1
        rows.append(Patch(base,write_mask,check_mask,changes,expected))
    return tuple(rows + [Patch()]*(operations-len(rows)))


@dataclass(frozen=True)
class Target:
    capacity: int
    max_prefix: int
    operations: int
    input_fcs: bool


def compile_edit(document,target):
    if not isinstance(document,dict):
        raise ValueError("patch program must be a JSON object")
    known={"tag","wire_length","trim_head","trim_tail","prefix","expect","replace","append_crc","crc_mode"}
    unknown=set(document)-known
    if unknown:
        raise ValueError(f"unknown descriptor fields: {', '.join(sorted(unknown))}")
    capacity=uint(target.capacity,65535,"capture capacity")
    max_prefix=uint(target.max_prefix,65535,"prefix capacity")
    operations=target.operations
    if not capacity or not max_prefix or type(operations) is not int or operations<=0:
        raise ValueError("target geometry must be positive")
    tag=uint(document.get("tag",0),65535,"tag")
    wire_length=uint(document.get("wire_length"),capacity,"wire length")
    head=uint(document.get("trim_head",0),65535,"head trim")
    tail=uint(document.get("trim_tail",0),65535,"tail trim")
    prefix=hex_bytes(document.get("prefix",""),"prefix")
    append=document.get("append_crc",False)
    mode=document.get("crc_mode","ieee")
    if type(append) is not bool or mode not in ("ieee","castagnoli"):
        raise ValueError("invalid append_crc or crc_mode")
    payload=wire_length-(4 if target.input_fcs else 0)
    retained=payload-head-tail
    if payload<(0 if target.input_fcs else 1) or retained<0 or len(prefix)>max_prefix:
        raise ValueError("wire length, trims or prefix cannot fit the descriptor")
    total=retained+len(prefix)+(4 if append else 0)
    if not 1<=total<=65535:
        raise ValueError("edited wire length is outside 1..65535")
    checks=read_spans(document.get("expect",[]),retained,"expect",True)
    writes=read_spans(document.get("replace",[]),retained,"replace",False)
    return Edit(tag,wire_length,head,tail,prefix,sparse_rows(checks,writes,operations),append,mode=="castagnoli")


def main():
    p=ArgumentParser(description=__doc__)
    p.add_argument("program",type=Path)
    p.add_argument("--packet",type=Path,help="optionally compare and edit this captured wire frame in software")
    p.add_argument("--capacity",type=int,default=128)
    p.add_argument("--max-prefix",type=int,default=8)
    p.add_argument("--operations",type=int,default=3)
    p.add_argument("--input-fcs",action="store_true")
    args=p.parse_args()
    target=Target(args.capacity,args.max_prefix,args.operations,args.input_fcs)
    try:
        edit=compile_edit(json.loads(args.program.read_text(encoding="utf-8")),target)
        descriptor=asdict(edit)
        descriptor["prefix"]=edit.prefix.hex()
        descriptor["native_words_hex"]=[f"{int(value):x}" for value in edit.words()]
        result={"geometry":asdict(target),"descriptor":descriptor}
        if args.packet:
            wire=args.packet.read_bytes()
            if not wire:
                raise ValueError("preview contains no incoming packet")
            report,data=evaluate(edit,list(input_words(wire,8,0)),8,target.capacity,target.max_prefix,target.input_fcs)
            result["preview"]={"status":report[-1],"reported_input_bytes":report[1],"output_hex":data.hex()}
    except (ValueError,OSError) as exc:
        p.exit(2,f"patch program: {exc}\n")
    print(json.dumps(result,indent=2))


if __name__=="__main__":
    main()
