"""Generate and verify independently netted clearing-batch transactions."""

from argparse import ArgumentParser
from collections import Counter
from pathlib import Path
from random import Random

AMOUNT_W,BALANCE_W,EPOCH_W,BATCH_W=9,10,6,5
MAX_AMOUNT=(1<<AMOUNT_W)-1
MAX_BALANCE=(1<<(BALANCE_W-1))-1
MIN_BALANCE=-(1<<(BALANCE_W-1))
MAX_EPOCH=(1<<EPOCH_W)-1
MAX_BATCH=(1<<BATCH_W)-1

OK,HEADER,STALE,ROW,ABORT,OVERFLOW,LIMIT,WRONG_TAG,HALT,SEQUENCE,EXHAUSTED=range(11)


class ClearingOracle:
    def __init__(self,accounts,currencies,rows,seed):
        self.a,self.c,self.n=accounts,currencies,rows
        self.rng=Random(seed)
        self.balance=[[0]*accounts for _ in range(currencies)]
        self.limits=[[0]*accounts for _ in range(currencies)]
        self.next=[0]*currencies
        self.exhausted=[False]*currencies
        self.epoch=self.tag=0
        self.output=[]
        self.counts=Counter()
        self.payments=0

    def wire(self,operation,*args):
        fields=(operation,*args,*((0,)*(9-len(args))))
        self.output.append(" ".join(f"{int(value):x}" for value in fields))

    def config(self,account,currency,limit,epoch=None):
        wanted=self.epoch if epoch is None else epoch
        if account>=self.a or currency>=self.c:
            status=1
        elif wanted!=self.epoch:
            status=2
        elif self.epoch==MAX_EPOCH:
            status=3
        else:
            status=0
            self.epoch+=1
            self.limits[currency][account]=limit
        self.wire(0,account,currency,limit,wanted,status,self.epoch)

    def begin(self,ccy,count,epoch=None,sequence=None):
        wanted=self.epoch if epoch is None else epoch
        sequence=self.next[ccy] if sequence is None and ccy<self.c else sequence or 0
        self.tag+=1
        self.wire(1,self.tag,ccy,count,wanted,sequence)
        return sequence

    def done(self,currency,status,sequence,blocked=0,number=0):
        self.counts[status]+=1
        expected=self.next[currency] if currency<self.c else 0
        wait=self.rng.randrange(4)
        self.wire(5,self.tag,currency,status,self.epoch,sequence,expected,blocked,number,wait)

    def query(self,account,currency):
        legal=account<self.a and currency<self.c
        if legal:
            fields=(self.balance[currency][account] & ((1<<BALANCE_W)-1),
                    self.limits[currency][account],self.next[currency],self.exhausted[currency])
        else:
            fields=(0,0,0,0)
        self.wire(6,account,currency,legal,*fields)

    def batch(self,currency,transfers,decision="commit"):
        sequence=self.begin(currency,len(transfers))
        original=self.balance[currency]
        for index,transfer in enumerate(transfers):
            self.wire(2,self.tag,*transfer,index+1==len(transfers))
        net=[
            sum(amount for payer,_,amount in transfers if payer==account)-
            sum(amount for _,payee,amount in transfers if payee==account)
            for account in range(self.a)
        ]
        assert sum(net)==0
        proposed=[old+change for old,change in zip(original,net)]
        blocked=sum((change>0 and value>self.limits[currency][account])<<account
                    for account,(value,change) in enumerate(zip(proposed,net)))
        if any(not MIN_BALANCE<=value<=MAX_BALANCE for value in proposed):
            self.done(currency,OVERFLOW,sequence,blocked)
            return
        if blocked:
            self.done(currency,LIMIT,sequence,blocked)
            return

        # Match opposing signed claims in case-independent account order.
        payers=[[account,value] for account,value in enumerate(net) if value>0]
        payees=[[account,-value] for account,value in enumerate(net) if value<0]
        plan=[]
        payer=payee=0
        while payer<len(payers) and payee<len(payees):
            a,debit=payers[payer]
            b,credit=payees[payee]
            send=min(debit,credit)
            plan.append((a,b,send))
            payers[payer][1]-=send
            payees[payee][1]-=send
            payer+=debit==send
            payee+=credit==send
        assert payer==len(payers) and payee==len(payees)
        assert sum(row[2] for row in plan)==sum(change for change in net if change>0)
        for index,record in enumerate(plan):
            self.wire(3,self.tag,currency,*record,index+1==len(plan),self.rng.randrange(4))
            if index+1==len(plan):
                self.query(0,currency)
        self.payments+=len(plan)
        commit=decision!="abort"
        self.wire(4,self.tag+(decision=="wrong"),commit,decision=="halt")
        if decision=="commit":
            self.balance[currency]=proposed
            if sequence==MAX_BATCH:
                self.exhausted[currency]=True
            else:
                self.next[currency]+=1
            status=OK
        else:
            status={"abort":ABORT,"wrong":WRONG_TAG,"halt":HALT}[decision]
        self.done(currency,status,sequence,number=len(plan))
        for account in range(self.a):
            self.query(account,currency)

    def run(self,groups):
        self.config(0,0,12,epoch=1)
        self.config(self.a,0,100)
        for currency in range(self.c):
            for account in range(self.a):
                self.config(account,currency,150)
        sequence=self.begin(self.c,1)
        self.done(self.c,HEADER,sequence)
        sequence=self.begin(0,1,epoch=0)
        self.done(0,STALE,sequence)
        sequence=self.begin(0,2)
        self.wire(2,self.tag,0,1,2,True)
        self.done(0,ROW,sequence)
        sequence=self.begin(0,2)
        self.wire(2,self.tag,0,1,2,False)
        self.wire(7)
        self.done(0,ABORT,sequence)

        directed=[(0,1,9),(1,2,6),(2,0,2)] if self.a>=3 and self.n>=3 else [(0,1,9),(1,0,2)]
        self.batch(0,directed)
        sequence=self.begin(0,1,sequence=0)
        self.done(0,SEQUENCE,sequence)
        self.batch(0,[(0,1,MAX_AMOUNT),(0,1,MAX_AMOUNT)])
        self.batch(0,[(0,1,200)])
        self.config(0,0,0)
        self.batch(0,[(1,0,3)])
        self.query(self.a,0)
        self.query(0,self.c)
        self.config(0,0,240)
        self.batch(0,[(0,1,1)],"halt")
        self.batch(0,[(0,1,1)],"wrong")
        self.batch(0,[(0,1,1)],"abort")

        for _ in range(groups):
            currency=self.rng.randrange(self.c)
            if self.exhausted[currency]:
                sequence=self.begin(currency,1)
                self.done(currency,EXHAUSTED,sequence)
                continue
            rows=[]
            for _ in range(self.rng.randrange(1,self.n+1)):
                payer,payee=self.rng.sample(range(self.a),2)
                rows.append((payer,payee,self.rng.randrange(1,40)))
            self.batch(currency,rows,self.rng.choice(("commit","commit","commit","abort","halt","wrong")))

        while not self.exhausted[0]:
            self.batch(0,[(0,1,3),(1,0,3)])
        sequence=self.begin(0,1)
        self.done(0,EXHAUSTED,sequence)
        while self.epoch<MAX_EPOCH:
            self.config(0,0,150)
        self.config(0,0,1)


def main():
    parser=ArgumentParser(description=__doc__)
    parser.add_argument("output",type=Path)
    parser.add_argument("--accounts",type=int,required=True)
    parser.add_argument("--currencies",type=int,required=True)
    parser.add_argument("--rows",type=int,required=True)
    parser.add_argument("--seed",type=int,default=14807)
    parser.add_argument("--groups",type=int,default=105)
    args=parser.parse_args()
    model=ClearingOracle(args.accounts,args.currencies,args.rows,args.seed)
    model.run(args.groups)
    assert set(model.counts)==set(range(11)),model.counts
    args.output.write_text("\n".join(model.output)+"\n")
    print(f"Netting oracle: {sum(model.counts.values())} batches and {model.payments} exact payments, "
          f"status={dict(model.counts)}")


if __name__=="__main__":
    main()
