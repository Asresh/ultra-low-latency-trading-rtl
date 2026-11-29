"""Compile independent multi-instrument scenario and policy boundary vectors."""

from argparse import ArgumentParser
from collections import Counter
from pathlib import Path
from random import Random


def generate(path, accounts, instruments, scenarios, rows, seed, groups):
    rng=Random(seed)
    raw_width,shock_width=10,7
    output_width=raw_width+shock_width+instruments.bit_length()
    signed_max=(1 << (raw_width-1))-1
    signed_min=-(1 << (raw_width-1))
    outputs=[]
    banks=[dict(),dict()]
    limits=[dict(),dict()]
    positions=[[0 for _ in range(instruments)] for _ in range(accounts)]
    current,epoch,tag=0,0,0
    recorded=Counter()
    score_count=0

    def word(op,*fields):
        contents=(op,*fields,*((0,)*(8-len(fields))))
        outputs.append(" ".join(f"{int(value):x}" for value in contents))

    def raw(value,width):
        return value & ((1<<width)-1)

    def cfg(op,case=0,symbol=0,weight=0,cap=0,wanted=None,verdict=0):
        nonlocal current,epoch
        wanted=epoch if wanted is None else wanted
        if verdict==0:
            if op==0:
                banks[current^1][(case,symbol)]=weight
            if op==1:
                limits[current^1][case]=cap
            if op==2:
                current^=1
                epoch+=1
            if op==3:
                banks[current^1].clear()
                limits[current^1].clear()
        word(0,op,case,symbol,raw(weight,shock_width),cap,wanted,verdict,epoch)

    def stage_profile(multiplier):
        for case in range(scenarios):
            cfg(1,case,cap=65+case*27)
            for instrument in range(instruments):
                value=multiplier*(4+case+instrument)*(-1 if (case+instrument)%2 else 1)
                cfg(0,case,instrument,weight=value)

    def header(account,count,header_epoch=None):
        nonlocal tag
        tag+=1
        word(1,tag,account,count,epoch if header_epoch is None else header_epoch)

    def position_row(instrument, delta,last,when=None):
        word(2,tag if when is None else when,instrument,raw(delta,raw_width),last)

    def finish(outcome, snapshot_epoch, failed=0):
        recorded[outcome]+=1
        word(5,tag,outcome,snapshot_epoch,failed,rng.randrange(4))

    def query(account,instrument):
        word(6,account,instrument,raw(positions[account][instrument],raw_width))

    def project(account, changes, decision="commit"):
        nonlocal score_count,current,epoch
        captured=epoch
        header(account,len(changes))
        trial=list(positions[account])
        for index,(instrument,delta) in enumerate(changes):
            position_row(instrument,delta,index+1==len(changes))
            trial[instrument]+=delta
            if not signed_min<=trial[instrument]<=signed_max:
                finish(5,captured)
                return
        for instr in range(instruments):
            query(account,instr)
        failed=0
        for case in range(scenarios):
            stress=sum(value*banks[current][(case,i)] for i,value in enumerate(trial))
            cap=limits[current][case]
            allowed=abs(stress)<=cap
            failed |= (not allowed) << case
            score_count+=1
            word(3,tag,case,raw(stress,output_width),cap,allowed,case+1==scenarios,rng.randrange(5))
        if failed:
            finish(6,captured,failed)
        elif decision=="flip":
            word(7,tag,epoch,epoch+1)
            current^=1
            epoch+=1
            finish(3,captured)
        elif decision=="wrong":
            word(4,tag+1,1)
            finish(8,captured)
        elif decision=="cancel":
            word(4,tag,0)
            finish(7,captured)
        else:
            word(4,tag,1)
            positions[account]=trial
            finish(0,captured)
        for instr in range(instruments):
            query(account,instr)

    cfg(2, verdict=3)
    header(0,1)
    finish(2,0)
    stage_profile(1)
    cfg(2)
    cfg(0,scenarios,0,weight=1,verdict=1)
    cfg(2,wanted=0,verdict=2)
    header(accounts,1)
    finish(1,epoch)
    header(0,1,0)
    finish(3,epoch)
    header(0,1)
    position_row(0,1,True,tag+1)
    finish(4,epoch)
    header(0,2)
    position_row(0,signed_max,False)
    position_row(0,1,True)
    finish(5,epoch)

    project(0,[(0,6),(min(1,instruments-1),-4)])
    project(0,[(0,25)])
    project(0,[(0,1)],"cancel")
    project(0,[(0,1)],"wrong")
    stage_profile(2)
    project(0,[(0,0)],"flip")
    captured=epoch
    header(0,2)
    position_row(0,1,False)
    cfg(2)
    position_row(0,1,True)
    finish(3,captured)
    query(0,0)

    header(0,2)
    position_row(0,-1,True)
    finish(4,epoch)
    header(0,1)
    position_row(instruments,-1,True)
    finish(4,epoch)
    word(8,accounts,0)
    word(8,0,instruments)

    for i in range(groups):
        if i and i%47==0:
            stage_profile(rng.choice((1,2,3)))
            cfg(2)
        account=rng.randrange(accounts)
        changes=[(rng.randrange(instruments),rng.choice((0,1,-1,-3,4,-15,18)))
                 for _ in range(rng.randint(1,rows))]
        project(account,changes,rng.choice(("commit","commit","commit","cancel","wrong")))
    # The published bank remains usable after the last generation, while
    # attempts to wrap or install an incomplete replacement are distinguishable.
    cfg(3)
    cfg(2,verdict=3)
    stage_profile(1)
    while epoch<31:
        cfg(2)
    cfg(2,verdict=4)
    project(0,[(0,0)],"cancel")

    if set(recorded)!=set(range(9)):
        raise AssertionError(f"incomplete scenario coverage {recorded=}")
    path.write_text("\n".join(outputs)+"\n")
    print(f"Scenario oracle: {sum(recorded.values())} complete transactions, {score_count} score words, {dict(recorded)}")


if __name__=="__main__":
    cli=ArgumentParser(description=__doc__)
    cli.add_argument("path",type=Path)
    cli.add_argument("--accounts",type=int,required=True)
    cli.add_argument("--instruments",type=int,required=True)
    cli.add_argument("--scenarios",type=int,required=True)
    cli.add_argument("--rows",type=int,required=True)
    cli.add_argument("--seed",type=int,required=True)
    cli.add_argument("--groups",type=int,default=120)
    args=cli.parse_args()
    generate(args.path,args.accounts,args.instruments,args.scenarios,args.rows,args.seed,args.groups)
