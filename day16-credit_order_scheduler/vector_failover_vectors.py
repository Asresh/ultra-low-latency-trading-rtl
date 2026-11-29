"""Drive and compare a vector scheduler and per-path failover as one pipeline."""

from argparse import ArgumentParser
from collections import Counter, deque
from pathlib import Path
from random import Random

from vector_credit_model import Progress
from vector_failover_model import Completion, Failover, Migration
from vector_scheduler_model import Geometry, Order, Scheduler, lanes


def historical(front, tag, update_tag, path=None, epoch=None, partial=False):
    for slot, (row, generation) in front.occupied.items():
        if row.tag == tag and slot in front.sent:
            actual_path, actual_epoch = front.sent[slot]
            amount = 0 if partial else row.descriptors
            size = 3 if partial else row.size
            return Completion(actual_path if path is None else path, actual_epoch if epoch is None else epoch,
                              Progress(slot, row.run, generation, 2 if partial else 3, amount, size, update_tag))
    raise AssertionError(f"missing expected published order {tag:x}")


def directed(edge, front, orders, commands, completions):
    run = front.run
    if edge == 1:
        orders[0].append(Order(2, 8, 0x51, 0x8051))
    if edge == 2:
        orders[0].append(Order(1, 5, 0x52, 0x8052))
    if edge == 3:
        orders[1].append(Order(1, 4, 0x61, 0x8061))
    if edge == 8:
        commands.append(Migration(0, run, 1, True, 1))
    if edge == 9:
        commands.append(Migration(0, run, 1, True, 0))
    if edge == 11:
        completions.append(Completion(0, 1, Progress(0, run, 1, 3, 2, 8, 0x91)))
    if edge == 17:
        completions.append(historical(front, 0x51, 0x92, path=1, epoch=2))
    if edge == 21:
        completions.append(historical(front, 0x51, 0x93, partial=True))
    if edge == 24:
        completions.append(historical(front, 0x51, 0x94))
    if edge == 27:
        commands.append(Migration(0, run, 2, False, 0))
    if edge == 29:
        orders[0].append(Order(1, 6, 0x53, 0x8053))
    if edge == 34:
        completions.append(historical(front, 0x52, 0x95))
    if edge == 38:
        commands.append(Migration(0, run, 3, True, 1))
    if edge == 42:
        completions.append(historical(front, 0x61, 0x96))
    if edge == 46:
        completions.append(historical(front, 0x53, 0x97))
    tx_ready = (1 << front.paths) - 1
    if edge < 15:
        tx_ready &= ~1
    return tx_ready, edge not in (9, 10, 28, 29, 30), edge not in (18, 19, 20, 25, 26, 27)


def random_return(front, rng, edge):
    if not front.occupied or rng.randrange(10) == 0:
        return Completion(rng.randrange(front.paths + 1), rng.randrange(1 << front.epoch_width),
                          Progress(rng.randrange(front.g.slots + 1), front.run ^ 1, 1, 3, 1, 1, edge))
    index = rng.choice(tuple(front.sent or front.occupied))
    row, generation = front.occupied[index]
    path, epoch = front.sent.get(index, (front.route[row.lane], front.epoch[row.lane]))
    choice = rng.randrange(9)
    d, b, mask = row.descriptors, row.size, 3
    if choice == 1:
        epoch = epoch % ((1 << front.epoch_width) - 1) + 1
    if choice == 2:
        path = (path + 1) % front.paths
    if choice == 3:
        d += 1
    if choice == 4:
        d, b = 0, rng.randrange(row.size + 1)
        mask = 2
    if choice == 5:
        d, b, mask = 0, 0, 0
    return Completion(path, epoch, Progress(index, row.run, generation, mask, d, b, edge))


def randomized(edge, front, orders, commands, completions, rng):
    if not commands and rng.randrange(5) == 0:
        lane = rng.randrange(front.g.lanes + int(rng.randrange(13) == 0))
        epoch = front.epoch[lane] if lane < front.g.lanes else 1
        if rng.randrange(5) == 0:
            epoch ^= 1
        enabled = rng.randrange(7) != 0
        path = rng.randrange(front.paths + int(rng.randrange(13) == 0)) if enabled else 0
        commands.append(Migration(lane, front.run, epoch, enabled, path))
    for lane, queue in enumerate(orders):
        if not queue and rng.randrange(6) == 0:
            max_d, max_b = front.g.local
            queue.append(Order(rng.randrange(1, max_d + 1), rng.randrange(1, max_b + 1),
                               edge * 7 + lane, rng.getrandbits(front.g.payload_w)))
    if not completions and rng.randrange(5) != 0:
        completions.append(random_return(front, rng, edge))
    tx_ready = sum((1 << p) for p in range(front.paths) if rng.randrange(7) and (edge + p * 7) % 27 >= 8)
    return tx_ready, rng.randrange(4) != 0, rng.randrange(5) >= 2


def build(path, g, paths, epoch_width, seed, count):
    rng = Random(seed)
    scheduler = Scheduler(g)
    front = Failover(g, paths, epoch_width)
    orders = [deque() for _ in range(g.lanes)]
    cmds, returns = deque(), deque()
    stats = Counter()
    run = 12
    with path.open("w") as out:
        for edge in range(65 + count):
            reset = edge == 0 or (edge >= 65 and edge % 467 == 0)
            if reset:
                run = run % 31 + 1
                for queue in (*orders, cmds, returns):
                    queue.clear()
                front.reset(run)
                schedule = (0, False, False)
            elif edge < 65:
                schedule = directed(edge, front, orders, cmds, returns)
            else:
                schedule = randomized(edge, front, orders, cmds, returns, rng)
            tx_ready, cfg_ready, ack_ready = schedule
            offers = [queue[0] if queue else None for queue in orders]
            cmd = cmds[0] if cmds else None
            completion = returns[0] if returns else None
            grant_ready, cmd_ready, cfg, tx, ret_ready, ack, native_ack, forwarded, notes, observed = front.pins(
                reset, scheduler.grant, scheduler.ack, cmd, cfg_ready, tx_ready, completion, ack_ready)
            native, _ = scheduler.cycle(reset, run, offers, grant_ready, forwarded, native_ack)
            if cmd and cmd_ready:
                cmds.popleft()
            if completion and ret_ready:
                returns.popleft()
            for lane, order in enumerate(offers):
                if order is not None and native[0] & (1 << lane):
                    orders[lane].popleft()
            stats.update(notes)
            fields = (
                reset, run, sum(1 << lane for lane, row in enumerate(offers) if row is not None),
                lanes((row.wire(g) if row else 0 for row in offers), g.dw + g.bw + 16 + g.payload_w),
                cmd is not None, front.command_wire(cmd), cfg_ready, tx_ready, completion is not None,
                front.completion_wire(completion), ack_ready,
                native[0], native[1], cmd_ready, front.cfg_wire(cfg), front.offers_wire(tx), ret_ready,
                front.ack_wire(ack), native[7], native[8], native[11], *(() if observed is None else observed),
            )
            if observed is None:
                fields += (0,) * 7
            out.write(" ".join(f"{int(value):x}" for value in fields) + "\n")
    print(f"Failover {g.lanes} lanes, {paths} paths, {g.slots} leases, {65+count} cycles {dict(stats)}")


def main():
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("out", type=Path)
    parser.add_argument("--lanes", type=int, default=3)
    parser.add_argument("--paths", type=int, default=2)
    parser.add_argument("--depth", type=int, default=3)
    parser.add_argument("--slots", type=int, default=5)
    parser.add_argument("--epoch-width", type=int, default=4)
    parser.add_argument("--cycles", type=int, default=3450)
    parser.add_argument("--seed", type=int, default=16131)
    args = parser.parse_args()
    build(args.out, Geometry(args.lanes, args.depth, args.slots), args.paths,
          args.epoch_width, args.seed, args.cycles)


if __name__ == "__main__":
    main()
