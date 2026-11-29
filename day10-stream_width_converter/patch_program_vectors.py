"""Independent transaction oracle for sparse compare-and-replace packet edits."""

from argparse import ArgumentParser
from dataclasses import dataclass
from pathlib import Path
from random import Random

from fcs_vectors import trailer
from splice_vectors import input_words, lane_word, rows_to

OK, FRAMING, LENGTH, TOO_LONG, BAD_EDIT, BAD_PATCH, BAD_FCS, PRECONDITION = range(8)


@dataclass(frozen=True)
class Patch:
    offset: int=0
    writes: int=0
    checks: int=0
    replacement: int=0
    expected: int=0

    def bytes_at(self, check):
        mask, word = (self.checks,self.expected) if check else (self.writes,self.replacement)
        return {self.offset+i: (word>>(8*i))&255 for i in range(4) if (mask>>i)&1}


@dataclass(frozen=True)
class Edit:
    tag: int
    length: int
    head: int
    tail: int
    prefix: bytes
    patches: tuple
    append: bool
    castagnoli: bool

    def words(self):
        packed = []
        for attr,width in (("offset",16),("writes",4),("checks",4),("replacement",32),("expected",32)):
            packed.append(sum(getattr(row,attr) << (n*width) for n,row in enumerate(self.patches)))
        return (self.tag,self.length,self.head,self.tail,len(self.prefix),lane_word(self.prefix),
                *packed,self.append,self.castagnoli)


def program(patches, keep_size):
    writes, checks = {}, {}
    for row in patches:
        selected = row.bytes_at(False)
        compares = row.bytes_at(True)
        if any(i>=keep_size for i in selected.keys()|compares.keys()):
            return None
        if selected.keys() & writes.keys():
            return None
        if any(checks[i]!=compares[i] for i in checks.keys() & compares.keys()):
            return None
        writes.update(selected)
        checks.update(compares)
    return writes, checks


def evaluate(edit, beats, iw, capacity, prefix_capacity, checked_fcs):
    raw_size = edit.length-(4 if checked_fcs else 0)
    keep_size = raw_size-edit.head-edit.tail
    wire_size = keep_size+len(edit.prefix)+4*edit.append
    status = OK
    checked = program(edit.patches,keep_size)
    if edit.length>capacity:
        status=TOO_LONG
    elif raw_size<(0 if checked_fcs else 1) or keep_size<0 or len(edit.prefix)>prefix_capacity or not 1<=wire_size<=65535:
        status=BAD_EDIT
    elif checked is None:
        status=BAD_PATCH

    observed=bytearray()
    for index,(word,keep,first,last) in enumerate(beats):
        lanes=[i for i in range(iw) if (keep>>i)&1]
        well_formed=(bool(lanes) and lanes==list(range(lanes[0],lanes[-1]+1))
                     and first==(index==0) and (first or lanes[0]==0) and (last or lanes[-1]==iw-1))
        observed.extend((word>>(8*i))&255 for i in lanes)
        if status==OK:
            if not well_formed:
                status=FRAMING
            elif len(observed)>min(capacity,65535):
                status=TOO_LONG
    if status==OK and len(observed)!=edit.length:
        status=LENGTH

    result=b""
    if status==OK and checked_fcs and trailer(observed[:-4],edit.castagnoli)!=observed[-4:]:
        status=BAD_FCS
    if status==OK:
        writes,checks=checked
        source=observed[edit.head:edit.head+keep_size]
        if any(source[pos]!=expected for pos,expected in checks.items()):
            status=PRECONDITION
        else:
            body=bytes(writes.get(pos,value) for pos,value in enumerate(source))
            result=edit.prefix+body
            if edit.append:
                result+=trailer(result,edit.castagnoli)
            assert len(result)==wire_size
    return (edit.tag,min(len(observed),65535),len(result),status),result


def build(folder, iw, ow, capacity, prefix_capacity, slots, checked_fcs, seed, amount):
    rng=Random(seed)
    commands, output, reports=[],[],[]

    def frame(body, tag, *, rows=(), head=0, tail=0, prefix=b"", append=False, castagnoli=False,
              offset=0, length=None, fault=None):
        selected=(tuple(rows)+(Patch(),)*slots)[:slots]
        wire=body+trailer(body,castagnoli) if checked_fcs else body
        if fault=="fcs":
            wire=wire[:-1]+bytes([wire[-1]^0x10])
        if fault=="long":
            wire+=bytes(max(0,capacity+1-len(wire)))
        edit=Edit(tag,len(wire) if length is None else length,head,tail,prefix,selected,append,castagnoli)
        words=list(input_words(wire,iw,offset))
        if not words:
            words=[(0,0,True,True)]
        if fault=="shape":
            word,keep,first,last=words[0]
            words[0]=(word,keep,not first,last)
        report,data=evaluate(edit,words,iw,capacity,prefix_capacity,checked_fcs)
        commands.append((*edit.words(),len(words)))
        commands.extend(words)
        reports.append(report)
        for word,keep,first,last in input_words(data,ow,0):
            mask=(1 << (8*bin(keep).count("1")))-1
            output.append((word&mask,keep,first,last,tag))
        return report[-1],data

    example=b"abcdefghi"
    valid_rows=(Patch(0,5,5,lane_word(b"B D "),lane_word(b"b d ")),
                Patch(1,9,10,lane_word(b"C  F"),lane_word(b" d f")),
                Patch(6,1,1,ord("H"),ord("h")))
    answer=frame(example,0x41,rows=valid_rows,head=1,tail=1,prefix=b"X",append=True,castagnoli=True,offset=iw-1)
    assert answer[0]==OK and answer[1][:-4]==(b"XBCDeFgH" if slots>=3 else b"XBCDeFgh")
    final_failure=(Patch(0,1,1,ord("Z"),ord("a")),Patch(8,1,1,ord("Y"),ord("?")))
    assert frame(example,0x42,rows=final_failure,offset=iw-1)[0]==PRECONDITION
    assert frame(example,0x43,rows=(Patch(0,4),Patch(2,1)))[0]==BAD_PATCH
    assert frame(example,0x44,rows=(Patch(0,0,4,0,ord("c")<<16),Patch(2,0,1,0,ord("x"))))[0]==BAD_PATCH
    assert frame(example,0x45,rows=(Patch(65535,8),))[0]==BAD_PATCH
    assert frame(example,0x46,rows=(Patch(65535,0,8),))[0]==BAD_PATCH
    assert frame(example,0x47,rows=(Patch(65535),),head=len(example),prefix=b"T")[0]==OK
    assert frame(example,0x48,rows=(Patch(5,0,1,0,ord("f")),),castagnoli=True)[0]==OK
    assert frame(example,0x49,head=len(example)+1)[0]==BAD_EDIT
    assert frame(example,0x4a,rows=final_failure,fault="shape")[0]==FRAMING
    assert frame(example,0x4b,rows=final_failure,length=len(example)+int(checked_fcs)*4+1)[0]==LENGTH
    assert frame(example,0x4c,fault="long",length=len(example)+int(checked_fcs)*4)[0]==TOO_LONG
    if checked_fcs:
        assert frame(example,0x4d,rows=final_failure,fault="fcs")[0]==BAD_FCS
    frame(example,0x41,rows=valid_rows,head=1,tail=1,prefix=b"R",castagnoli=False)
    frame(example,0x41,append=True)

    for index in range(amount):
        size=rng.randint(1,capacity-4*checked_fcs)
        data=rng.randbytes(size)
        head=rng.randrange(size+1)
        tail=rng.randrange(size-head+1)
        retained=data[head:size-tail]
        edits=[]
        for op in range(slots):
            base=rng.randrange(len(retained)) if retained else 0
            count=min(4,len(retained)-base)
            mask=rng.randrange(1<<count)
            checked=rng.randrange(1<<count)
            expect=lane_word(retained[base:base+count])
            if rng.randrange(7)==0:
                expect ^= 0x01010101
            edits.append(Patch(base,mask,checked,rng.getrandbits(32),expect))
        fault=None
        if index%31==0:
            fault="shape"
        elif index%31==1 and checked_fcs:
            fault="fcs"
        frame(data,rng.randrange(32),rows=edits,head=head,tail=tail,
              prefix=rng.randbytes(rng.randrange(prefix_capacity+1)),append=bool(rng.randrange(2)),
              castagnoli=bool(rng.randrange(2)),offset=rng.randrange(iw),fault=fault)
    folder.mkdir(parents=True,exist_ok=True)
    rows_to(folder/"commands.txt",commands)
    rows_to(folder/"reports.txt",reports)
    rows_to(folder/"packets.txt",output)
    rows_to(folder/"totals.txt",[(len(reports),len(output))])


def main():
    p=ArgumentParser(description=__doc__)
    p.add_argument("directory",type=Path)
    p.add_argument("--in-width",type=int,default=8)
    p.add_argument("--out-width",type=int,default=5)
    p.add_argument("--capacity",type=int,default=64)
    p.add_argument("--prefix",type=int,default=6)
    p.add_argument("--operations",type=int,default=3)
    p.add_argument("--checked-fcs",action="store_true")
    p.add_argument("--seed",type=int,default=10489)
    p.add_argument("--frames",type=int,default=300)
    args=p.parse_args()
    build(args.directory,args.in_width,args.out_width,args.capacity,args.prefix,args.operations,
          args.checked_fcs,args.seed,args.frames)


if __name__=="__main__":
    main()
