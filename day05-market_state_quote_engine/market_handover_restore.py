"""Revalidate a captured handover and compile native snapshot plus tail commands."""

from argparse import ArgumentParser
from dataclasses import asdict
import json
from pathlib import Path

from market_handover_image import DELTA, OK, ROW, Frame, Geometry, HandoverConsumer, Identity
from market_reference import Command, Config, Operation


def saved_frame(raw):
    if type(raw) is not dict:
        raise ValueError("invalid persisted handover frame")
    fields=dict(raw)
    fields["identity"]=Identity(*fields["identity"])
    return Frame(**fields)


def read_archive(path, index=0):
    raw=json.loads(path.read_text(encoding="ascii"))
    if set(raw)!={"geometry","cuts"}:
        raise ValueError("invalid handover archive envelope")
    fields=raw["geometry"]
    if set(fields)!={"market","generation","run","tail"}:
        raise ValueError("unrecognized archive geometry")
    cfg=Config(**fields["market"])
    g=Geometry(cfg,fields["generation"],fields["run"],fields["tail"])
    geometry=(cfg.banks,cfg.levels,cfg.slots,cfg.quantity_width,cfg.sequence_width,
              cfg.epoch_width,g.run,g.generation,g.tail)
    if any(type(x) is not int or not 1<=x<=4096 for x in geometry):
        raise ValueError("archive geometry outside supported bounds")
    if not 0<=index<len(raw["cuts"]):
        raise ValueError("requested cut is outside the archive")
    selected=raw["cuts"][index]
    if set(selected)!={"header","done","rows","deltas","cut_rows"}:
        raise ValueError("invalid persisted cut")
    header,done=saved_frame(selected["header"]),saved_frame(selected["done"])
    consumer=HandoverConsumer(g)
    consumer.accept(header)
    for slot,value in enumerate(selected["rows"]):
        consumer.accept(Frame(ROW,OK,header.identity,index=slot,row=value))
    for value in selected["deltas"]:
        consumer.accept(Frame(DELTA,OK,header.identity,delta=value))
    complete=consumer.accept(done)
    if not complete or complete.final!=tuple(selected["cut_rows"]):
        raise ValueError("persisted cut differs from validated replay")
    return g,complete


def commands(g, cut, dest):
    """Anchor the receiver at the old cursor before replaying the exact suffix."""
    if not 0<=dest<g.market.banks:
        raise ValueError("destination instrument is outside the native geometry")
    base=g.materialize_rows(cut.rows)
    mask=g.market.sequence_max
    first=(cut.header.sequence-len(base.orders)-2)&mask
    yield Command(dest,Operation.SNAP_BEGIN,first)
    cursor=(first+1)&mask
    for oid, row in base.orders.items():
        yield Command(dest,Operation.SNAP_ADD,cursor,order_id=oid,side=row.side,
                      price=row.price,quantity=row.size)
        cursor=(cursor+1)&mask
    yield Command(dest,Operation.SNAP_END,cursor)
    cursor=(cursor+1)&mask
    for delta in cut.deltas:
        yield g.decode_delta(delta,dest,cursor)
        cursor=(cursor+1)&mask
    if cursor!=cut.done.sequence:
        raise ValueError("compiled replay cursor diverged")


def main():
    parser=ArgumentParser(description=__doc__)
    parser.add_argument("archive",type=Path)
    parser.add_argument("--cut",type=int,default=0)
    parser.add_argument("--bank",type=int)
    args=parser.parse_args()
    try:
        geo,cut=read_archive(args.archive,args.cut)
        bank=cut.header.identity.bank if args.bank is None else args.bank
        commands_data=[asdict(item) for item in commands(geo,cut,bank)]
        print(json.dumps({"source":cut.header.identity._asdict(),"next_sequence":cut.done.sequence,
                          "destination":bank,"commands":commands_data},indent=2))
    except (ValueError,OSError,KeyError,AssertionError,TypeError) as error:
        parser.exit(2,f"{error}\n")


if __name__=="__main__":
    main()
