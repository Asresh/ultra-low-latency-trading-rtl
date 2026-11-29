"""Create exact cash allocation scenarios, including failed transactions and held outputs."""

from argparse import ArgumentParser
from pathlib import Path
from random import Random

from cash_split_model import allocate


def build(path, rows, amount_width, weight_width, cases, seed):
    rng = Random(seed)
    amount_max = (1 << (amount_width - 1)) - 1
    amount_mask = (1 << amount_width) - 1
    weight_max = (1 << weight_width) - 1
    row_mask = (1 << rows.bit_length()) - 1
    lines = []
    generated = portions = 0

    def line(op, *fields):
        columns = (op, *fields, *(0 for _ in range(8 - len(fields))))
        lines.append(" ".join(f"{int(v):x}" for v in columns))

    def start(count, amount):
        nonlocal generated
        generated += 1
        line(0, generated, count, amount & amount_mask)
        return generated

    def end(tag, status, count=0, units=0, total=0):
        line(4, tag, status, count, units, total & amount_mask, rng.randrange(0, 7))

    def valid(amount, beneficiaries):
        nonlocal portions
        tag = start(len(beneficiaries), amount)
        for i, (identity, weight) in enumerate(beneficiaries):
            line(1, tag, identity, weight, i + 1 == len(beneficiaries))
        result = allocate(amount, beneficiaries)
        for i, entry in enumerate(result):
            portions += 1
            line(3, tag, i, entry.beneficiary, entry.weight, entry.amount & amount_mask,
                 entry.remainder, (2 * entry.awarded_unit) + (i + 1 == len(result)),
                 rng.randrange(0, 6))
        assert sum(x.amount for x in result) == amount
        end(tag, 0, len(result), sum(x.awarded_unit for x in result), amount)

    valid(-min(amount_max, 17), [(3,2),(1,2),(2,3)] if rows >= 3 else [(3,2)])
    valid(-amount_max - 1, [(1, weight_max)])
    valid(amount_max, [(i + 1, weight_max - i) for i in range(min(rows, weight_max))])
    valid(0, [(i + 1, 1) for i in range(rows)])
    if rows > 1:
        valid(1, [(i + 1, 1) for i in range(rows)])

    end(start(0, 100), 1)
    if row_mask > rows:
        end(start(row_mask, 100), 1)
    tag = start(1, 2)
    line(1, tag + 1, 3, 1, 1)
    end(tag, 2)
    tag = start(1, 3)
    line(1, tag, 0, 1, 1)
    end(tag, 3)
    if rows > 1:
        tag = start(2, 17)
        line(1, tag, 1, 2, 0)
        line(1, tag, 1, 1, 1)
        end(tag, 3)
    tag = start(1, 1)
    line(1, tag, 1, 0, 1)
    end(tag, 4)
    tag = start(1, 100)
    line(1, tag, 1, 1, 0)
    end(tag, 5)
    tag = start(1, 10)
    line(2)
    end(tag, 6)

    for run in range(cases):
        count = rng.randint(1, rows)
        magnitude = rng.choice([0, 1, 3, 5, 17, amount_max, rng.randrange(amount_max+1)])
        amount = magnitude if rng.randrange(2) else -magnitude
        weights = [rng.choice((1,2,weight_max,rng.randint(1,weight_max))) for _ in range(count)]
        identities = rng.sample(range(1, 252), count)
        valid(amount, list(zip(identities, weights)))
        if run and run % 37 == 0:
            tag = start(count, 9)
            line(2)
            end(tag, 6)
    path.write_text("\n".join(lines) + "\n")
    print(f"Cash split oracle: {generated} transactions, {portions} exact allocations")


if __name__=="__main__":
    cli = ArgumentParser(description=__doc__)
    cli.add_argument("path",type=Path)
    cli.add_argument("--rows",type=int,required=True)
    cli.add_argument("--amount",type=int,required=True)
    cli.add_argument("--weight",type=int,required=True)
    cli.add_argument("--cases",type=int,default=75)
    cli.add_argument("--seed",type=int,required=True)
    args=cli.parse_args()
    build(args.path,args.rows,args.amount,args.weight,args.cases,args.seed)
