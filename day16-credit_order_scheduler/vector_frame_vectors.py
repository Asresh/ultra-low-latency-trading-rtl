"""Generate input ownership and payload cases for the native credit-linked adapter."""

from argparse import ArgumentParser
from pathlib import Path
from random import Random

SENT, _, TOO_LARGE, BAD_KEEP, BAD_LENGTH, FAILED, TIMEOUT, CREDIT_FAULT = range(8)


def build(output, width, maximum, seed, groups):
    rng=Random(seed)
    records=[]
    counts={}
    valid_bytes=0

    def chunk(data, terminal=True):
        result=[]
        for offset in range(0,len(data),width):
            part=data[offset:offset+width]
            payload=part+bytes([0xdf])*(width-len(part))
            result.append((int.from_bytes(payload,"little"),(1<<len(part))-1,
                           terminal and offset+width>=len(data),False,False))
        return result

    def payload(size):
        return rng.randbytes(size)

    def transaction(kind, size, salt):
        nonlocal valid_bytes
        missing_end=kind==BAD_LENGTH and salt%3==0 and size>=width
        if missing_end:
            size-=size%width
        data=payload(min(size,maximum))
        sequence=[]
        captured=0
        send=b""
        fault=False
        if kind==SENT or kind==CREDIT_FAULT:
            sequence=chunk(data)
            captured=len(data)
            send=data
            fault=kind==CREDIT_FAULT
        elif kind==BAD_KEEP:
            prefix=payload(width) if size>width else b""
            sequence=chunk(prefix,False)
            if width>2 and salt%3==1:
                sequence.append((0x99,0b101,True,False,False))
            elif width>1 and salt%3==2:
                sequence.append((0x99,1,False,False,False))
            else:
                sequence.append((0x99,0,True,False,False))
            captured=len(prefix)
        elif kind==BAD_LENGTH:
            remaining=size%width
            if missing_end:
                sequence=chunk(data,False)
                captured=size-width
            elif remaining and salt%3==1:
                prefix=data[:size-remaining]
                sequence=chunk(prefix,False)
                sequence.append((0x45,(1<<(remaining+1))-1,True,False,False))
                captured=len(prefix)
            else:
                prefix=payload(width) if size>width+1 else b""
                sequence=chunk(prefix,False)
                sequence.append((0x45,1,True,False,False))
                captured=len(prefix)
        elif kind==FAILED:
            sequence=[(0,0,False,True,False)]
        elif kind==TIMEOUT:
            sequence=[(0x73,1,True,False,True)]
        if sequence and kind!=TIMEOUT and salt%3==0:
            sequence.insert(0,(0x99,1,True,False,True))
        expected=chunk(send)
        expected=[(word & ((1<<(8*keep.bit_length()))-1),keep,last)
                  for word,keep,last,_,_ in expected]
        descriptors=1+salt%5
        pointer=(0xb000+41*salt) & 0xffff
        records.append((size,descriptors,pointer,kind,captured,len(sequence),len(expected),
                        rng.randrange(4),fault))
        records.extend(sequence)
        records.extend(expected)
        valid_bytes+=len(send)
        counts[kind]=counts.get(kind,0)+1

    cases=[
        (SENT,min(maximum,width+2)), (BAD_KEEP,1), (BAD_LENGTH,2), (FAILED,min(maximum,width)),
        (TIMEOUT,1), (TOO_LARGE,maximum+1), (SENT,maximum)
    ]
    for index in range(groups):
        kind=rng.choice([SENT,SENT,SENT,SENT,BAD_KEEP,BAD_LENGTH,FAILED,TIMEOUT])
        count=rng.randrange(2 if kind==BAD_LENGTH else 1,maximum+1)
        cases.append((kind,count))
    cases.append((CREDIT_FAULT,min(maximum,width+2)))
    for salt,(kind,size) in enumerate(cases):
        transaction(kind,size,salt)
    output.write_text("\n".join(" ".join(f"{int(value):x}" for value in row) for row in records)+"\n")
    print(f"Adapter oracle: {len(cases)} logical frames, {valid_bytes} exact output bytes, status={counts}")


def main():
    parser=ArgumentParser(description=__doc__)
    parser.add_argument("output",type=Path)
    parser.add_argument("--width",type=int,required=True)
    parser.add_argument("--maximum",type=int,required=True)
    parser.add_argument("--seed",type=int,default=6619)
    parser.add_argument("--groups",type=int,default=100)
    args=parser.parse_args()
    build(args.output,args.width,args.maximum,args.seed,args.groups)


if __name__=="__main__":
    main()
