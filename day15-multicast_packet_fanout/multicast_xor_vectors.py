"""Independent byte-domain parity and CRC test for bounded native recovery."""

from argparse import ArgumentParser
from collections import Counter
from functools import reduce
from operator import xor
from pathlib import Path
from random import Random
from zlib import crc32

GEN_W,SEQ_W=5,12
OK,STALE,HEADER,DUPLICATE,SHAPE,CRC,ABORT,NO_LOSS,MANY,NO_PARITY,MISMATCH=range(11)


def xor_packet(members):
    maximum=max(map(len,members))
    padded=(member.ljust(maximum,b"\0") for member in members)
    return bytes(reduce(xor,position) for position in zip(*padded))


def packed(values,width):
    return sum(value<<(index*width) for index,value in enumerate(values))


class Fixture:
    def __init__(self,members,width,maximum,seed):
        self.members=members
        self.width=width
        self.maximum=maximum
        self.rng=Random(seed)
        self.lines=[]
        self.generation=self.tag=self.present=0
        self.first=0
        self.objects=[]
        self.frame_codes=Counter()
        self.rec_codes=Counter()
        self.delivered=0

    def word(self,op,*args):
        self.lines.append(" ".join(f"{int(x):x}" for x in (op,*args,*((0,)*(7-len(args))))))

    def new_tag(self):
        self.tag+=1
        return self.tag

    def beats(self,body):
        for index in range(0,len(body),self.width):
            part=body[index:index+self.width]
            yield (int.from_bytes(part,"little"),(1<<len(part))-1,
                   index==0,index+self.width>=len(body))

    def cfg(self,objects,first,epoch=None,status=0):
        wanted=self.generation if epoch is None else epoch
        sizes=packed(list(map(len,objects[:self.members])),self.maximum.bit_length())
        checks=packed(map(crc32,objects),32)
        if status==0:
            self.first,self.objects=first,objects
            self.generation+=1
            self.present=0
        self.word(0,wanted,first,sizes,checks,status,self.generation)

    def frame(self,index,status=OK,*,epoch=None,sequence=None,alter=None):
        tag=self.new_tag()
        seq=self.first+(0 if index==self.members else index) if sequence is None else sequence
        self.word(1,tag,index,seq,self.generation if epoch is None else epoch)
        expected_length=len(self.objects[index]) if index<len(self.objects) else 0
        if status in (OK,CRC,SHAPE,ABORT):
            if status==ABORT:
                self.word(7)
            elif status==SHAPE:
                self.word(2,0,0,1)
            else:
                body=self.objects[index] if alter is None else alter
                assert len(body)==expected_length
                for data,keep,_,last in self.beats(body):
                    self.word(2,data,keep,last)
            if status==OK:
                self.present|=1<<index
        self.frame_codes[status]+=1
        self.word(3,tag,index,status,self.present,self.rng.randrange(3))

    def recover(self,status,index=None,epoch=None):
        tag=self.new_tag()
        self.word(4,tag,self.generation if epoch is None else epoch)
        if status==OK:
            for data,keep,first,last in self.beats(self.objects[index]):
                self.word(5,self.first+index,self.generation,data,keep,last,self.rng.randrange(4),first)
            self.present|=1<<index
            self.delivered+=len(self.objects[index])
        self.rec_codes[status]+=1
        self.word(6,tag,self.members+1 if index is None else index,status,self.present,self.rng.randrange(3))

    def reset(self):
        self.word(8)
        self.generation=self.first=self.present=0
        self.objects=[]

    def trial(self,number,mismatch=False):
        if self.generation>20:
            self.reset()
        sizes=[self.rng.randint(1,self.maximum) for _ in range(self.members)]
        missing=number%self.members
        if mismatch:
            sizes[missing]=1
            sizes[(missing+1)%self.members]=self.maximum
        members=[self.rng.randbytes(size) for size in sizes]
        parity=xor_packet(members)
        if mismatch:
            damaged=bytearray(parity)
            damaged[-1 if number%2 else 0]^=0x80
            parity=bytes(damaged)
        objects=members+[parity]
        self.cfg(objects,16+(number*9)%3000)
        if number%5==0:
            self.frame(missing,STALE,epoch=self.generation-1)
            self.frame(missing,HEADER,sequence=self.first+7)
            self.frame(self.members+1,HEADER)
            self.frame(missing,SHAPE)
            self.frame(missing,ABORT)
            original=members[missing]
            changed=bytes((original[0]^1,))+original[1:]
            self.frame(missing,CRC,alter=changed)
            self.recover(MANY)
        selected=[i for i in range(self.members) if i!=missing]
        self.rng.shuffle(selected)
        for index in selected:
            self.frame(index)
        self.frame(selected[0],DUPLICATE)
        self.recover(NO_PARITY,missing)
        self.frame(self.members)
        self.recover(STALE,missing,epoch=self.generation-1)
        self.recover(MISMATCH if mismatch else OK,missing)
        if mismatch:
            self.frame(missing)
        self.recover(NO_LOSS)

    def run(self,groups):
        self.reset()
        self.recover(STALE)
        members=[bytes((i+1,)) for i in range(self.members)]
        objects=members+[xor_packet(members)]
        self.cfg(objects,4,epoch=1,status=1)
        self.cfg(objects,(1<<SEQ_W)-1,status=2)
        self.cfg([b"",*objects[1:]],4,status=2)
        for number in range(groups+4):
            self.trial(number,mismatch=number%7==2)
        while self.generation<(1<<GEN_W)-1:
            self.cfg(objects,2)
        self.cfg(objects,2,status=3)


def main():
    parser=ArgumentParser(description=__doc__)
    parser.add_argument("file",type=Path)
    parser.add_argument("--members",type=int,required=True)
    parser.add_argument("--width",type=int,required=True)
    parser.add_argument("--maximum",type=int,required=True)
    parser.add_argument("--groups",type=int,default=75)
    parser.add_argument("--seed",type=int,default=15339)
    args=parser.parse_args()
    tape=Fixture(args.members,args.width,args.maximum,args.seed)
    tape.run(args.groups)
    assert set(tape.frame_codes)=={OK,STALE,HEADER,DUPLICATE,SHAPE,CRC,ABORT}
    assert set(tape.rec_codes)=={OK,STALE,NO_LOSS,MANY,NO_PARITY,MISMATCH}
    args.file.write_text("\n".join(tape.lines)+"\n")
    print(f"Parity oracle: {sum(tape.frame_codes.values())} frame receipts, "
          f"{sum(tape.rec_codes.values())} repair requests and {tape.delivered} exact recovered bytes")


if __name__=="__main__":
    main()
