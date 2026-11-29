"""Generate exact stream-fence pin traces and a native OUCH integration tape."""

from argparse import ArgumentParser
from collections import Counter, deque
from pathlib import Path
from random import Random

from gen_ouch_vectors import DEFAULT_LOGIN, SESSION, Scenario
from ouch_model import pack_login
from ouch_protocol import VenueEvent, login_accepted
from ouch_transport_model import Beat, Chunk, FenceModel, Transmit, expected_wires, input_wire, pack


def beat(payload, dirty=0):
    return Beat(int.from_bytes(payload.ljust(8, bytes([dirty])), "little"), (1 << len(payload))-1)


def directed(edge, pending, rx, tx):
    actions = {1:(0,0), 8:(2,1), 10:(0,1), 14:(2,1), 16:(0,1), 22:(2,2),
               24:(0,2), 28:(2,3), 30:(0,3)}
    if edge in actions:
        pending.append(actions[edge])
    if edge == 2:
        rx.append(Chunk(1,0,beat(b"ABCD",0xa1)))
        tx.append(Transmit(beat(b"wirelead"),False))
    elif edge == 3:
        rx.append(Chunk(1,0,beat(b"ABCD",0xfe)))
    elif edge == 4:
        rx.append(Chunk(0,12,beat(b"old")))
    elif edge == 5:
        rx.append(Chunk(1,4,beat(b"EF")))
    elif edge == 7:
        rx.append(Chunk(1,4,beat(b"Ef")))
    elif edge == 17:
        rx.append(Chunk(1,6,beat(b"delayed")))
        rx.append(Chunk(2,0,beat(b"new")))
    elif edge == 19:
        rx.append(Chunk(2,4,beat(b"gap")))
    elif edge == 25:
        rx.append(Chunk(3,0,beat(b"pass")))
    elif edge == 26:
        rx.append(Chunk(3,2,beat(b"over")))
    return True, edge>=12, edge not in (3,4), False, edge>=6, edge>=13


def random_control(model, rng):
    want = model.state
    if rng.randrange(5) == 0:
        return rng.randrange(4),rng.randrange(model.max_generation+1)
    return want,model.generation


def random_rx(model, rng):
    if model.generation == 0 or rng.randrange(9) == 0:
        return Chunk(rng.randrange(model.max_generation+1),0,beat(b"stale"))
    seq = model.rx_next
    choice = rng.randrange(13)
    if choice == 0 and model.history:
        return Chunk(model.generation,model.history.offset,model.history.beat)
    if choice == 1 and model.history:
        return Chunk(model.generation,model.history.offset,
                     Beat(model.history.beat.value ^ 0xf,model.history.beat.keep))
    payload = rng.randbytes(rng.randrange(1,9))
    offered = beat(payload,rng.randrange(256))
    if choice == 2:
        seq = (seq+1) & model.max_offset
    elif choice == 3:
        offered = Beat(offered.value,0x81)
    elif choice == 4:
        seq = rng.randrange(seq+1)
    elif choice == 5:
        seq = model.max_offset
    return Chunk(model.generation,seq,offered)


def generate(path, gw, ow, steps, seed):
    model, rng, stats = FenceModel(gw,ow), Random(seed), Counter()
    pending, rx, tx = deque(),deque(),deque()
    with path.open("w") as out:
        for edge in range(50+steps):
            reset = edge==0 or edge>=50 and edge%197==0
            if reset:
                for queue in (pending,rx,tx):
                    queue.clear()
                ready = (False,)*6
            elif edge < 50:
                ready = directed(edge,pending,rx,tx)
            else:
                if not pending and rng.randrange(4)==0:
                    pending.append(random_control(model,rng))
                if not rx and rng.randrange(4)!=0:
                    rx.append(random_rx(model,rng))
                if not tx and model.state==1 and rng.randrange(3)!=0:
                    received = beat(rng.randbytes(rng.randrange(1,9)))
                    if rng.randrange(21)==0:
                        received = Beat(received.value,0x35)
                    tx.append(Transmit(received,rng.randrange(4)==0))
                ready = (rng.randrange(4)!=0,rng.randrange(4)!=0,rng.randrange(5)>1,
                         rng.randrange(65)==0,rng.randrange(4)!=0,rng.randrange(5)>1)
            ctl_rd,close_rd,report_rd,core_close,core_rd,link_rd = ready
            cmd = pending[0] if pending else None
            chunk = rx[0] if rx else None
            native_tx = tx[0] if tx else None
            pins, events = model.cycle(reset,cmd,ctl_rd,close_rd,chunk,report_rd,core_close,core_rd,native_tx,link_rd)
            if cmd and pins[0]:
                pending.popleft()
            if chunk and pins[3]:
                rx.popleft()
            if native_tx and pins[7]:
                tx.popleft()
            elif model.state!=1:
                tx.clear()
            for name,value in zip(("control","rx","cut"),events):
                if value is not None:
                    stats[name,value]+=1
            tx_word = pack((native_tx.beat.value,64),(native_tx.beat.keep,8),(native_tx.last,1)) if native_tx else 0
            fields = (reset, cmd is not None, pack((cmd[0],2),(cmd[1],gw)) if cmd else 0,
                      ctl_rd,close_rd,chunk is not None,input_wire(chunk,gw,ow),report_rd,core_close,
                      core_rd,native_tx is not None,tx_word,link_rd,*expected_wires(pins,gw,ow))
            out.write(" ".join(f"{int(value):x}" for value in fields)+"\n")
    print(f"Transport {gw}-bit generation/{ow}-bit offset {50+steps} cycles {dict(stats)}")


def native(directory):
    directory.mkdir(parents=True,exist_ok=True)
    from dataclasses import replace
    current = replace(DEFAULT_LOGIN,session=SESSION,sequence=1)
    # The order oracle supplies the original login and Enter bytes and states
    # independently of the link wrapper and its packetization.
    fixture = Scenario(2,replay_depth=3)
    fixture.link(True)
    fixture.login()
    fixture.rx(login_accepted(SESSION,1))
    open_event = VenueEvent("S",100,reason=ord("S"))
    opening = open_event.frame()
    fixture.rx(opening)
    fixture.enter(0,ref=1)
    login1, enter = fixture.packets
    req_enter = next(action.payload for action in fixture.actions if action.action == 3)
    peer_accept = login_accepted(SESSION,1)
    checkpoint = fixture.device.checkpoint
    assert checkpoint == 2 and len(enter) >= 8
    replay = opening
    next_event = VenueEvent("S",200,reason=ord("S")).frame()
    login2 = current.encode()
    final = replace(current,sequence=3)
    fixed = [pack_login(DEFAULT_LOGIN), pack_login(current), req_enter,
             int.from_bytes(login1,"little"),int.from_bytes(login2,"little"),int.from_bytes(enter[:8],"little"),
             int.from_bytes(peer_accept,"little"),int.from_bytes(opening,"little"),
             int.from_bytes(replay,"little"),int.from_bytes(next_event,"little"),
             pack_login(final),int.from_bytes(final.encode(),"little"),
             int.from_bytes(login_accepted(SESSION,3),"little")]
    (directory/"native.hex").write_text("\n".join(f"{row:x}" for row in fixed)+"\n")


def main():
    p = ArgumentParser(description=__doc__)
    p.add_argument("output",type=Path)
    p.add_argument("--generation-width",type=int,default=3)
    p.add_argument("--offset-width",type=int,default=8)
    p.add_argument("--cycles",type=int,default=3300)
    p.add_argument("--seed",type=int,default=703119)
    p.add_argument("--native",action="store_true")
    args=p.parse_args()
    if args.native:
        native(args.output)
    else:
        generate(args.output,args.generation_width,args.offset_width,args.cycles,args.seed)


if __name__=="__main__":
    main()
