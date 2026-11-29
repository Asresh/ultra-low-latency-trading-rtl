"""Produce an exact ready/valid trace for the rolling quota guard."""

from argparse import ArgumentParser
from collections import Counter
from pathlib import Path
from random import Random

from sliding_quota_model import Admission, Configuration, Ledger, Request, RowWrite


def bits(*fields):
    value = 0
    for field, width in fields:
        if not 0 <= int(field) < 1 << width:
            raise ValueError(f"{field} does not fit {width} bits")
        value = (value << width) | int(field)
    return value


def write_word(config, key_width, window_width, cost_width, epoch_width):
    if config is None:
        return 0
    return bits((1, 1), (config.private, 1), (config.session, key_width), (config.enable, 1),
                (config.span, window_width), (config.limit, cost_width), (config.epoch, epoch_width))


def request_word(request, key_width, tick_width, cost_width):
    if request is None:
        return 0
    return bits((1, 1), (request.session, key_width), (request.tick, tick_width),
                (request.cost, cost_width), (request.tag, 16))


def admission_word(result, key_width, tick_width, epoch_width, sum_width):
    if result is None:
        return 0
    return bits((1, 1), (result.status, 3), (result.session, key_width), (result.tag, 16),
                (result.tick, tick_width), (result.epoch, epoch_width),
                (result.port_used, sum_width), (result.session_used, sum_width),
                (result.blocked, 2), (result.retry is not None, 1), (result.retry or 0, tick_width))


def generate(path, count, sessions, history_log, cost_width, tick_width, seed):
    rng = Random(seed)
    span = 1 << history_log
    key_width, epoch_width = sessions.bit_length(), 5
    window_width = history_log + 1
    sum_width = cost_width + window_width
    tick_max = (1 << tick_width) - 1
    epoch_max = (1 << epoch_width) - 1
    max_cost = (1 << cost_width) - 1
    ledger = Ledger(sessions, span, tick_max, epoch_max)
    query = config = pending_reply = config_reply = evaluating = None
    stale_cost = max_cost
    admissions, cfg_events = Counter(), Counter()
    held_admit = held_config = 0
    tick = 0

    with path.open("w") as output:
        for cycle in range(count):
            phase = cycle % 160
            reset = phase == 0
            if reset:
                ledger.reset()
                query = config = pending_reply = config_reply = evaluating = None
                tick = 0
            if phase <= 34:
                writes = {
                    1: RowWrite(False, 0, True, span, 5, 0),
                    2: RowWrite(True, 0, True, span, 4, 1),
                    12: RowWrite(True, 0, False, 0, 0, 2),
                    18: RowWrite(True, 0, True, span, 4, 3),
                    27: RowWrite(True, 0, True, span, 3, 0),
                    29: RowWrite(False, 1, True, span, 5, 4),
                }
                requests = {
                    3: (0, 1, 3),
                    6: (0, 1, 2),
                    9: (0, 1, 1),
                    15: (0, 2, 1),
                    24: (0, 1, 1),
                    32: (0, 2, stale_cost),
                }
                if config is None:
                    config = writes.get(phase)
                if query is None and phase in requests:
                    query = Request(*requests[phase], cycle)
                ready = not 7 <= phase <= 10
                cfg_reply_ready = not 18 <= phase <= 21
            elif phase >= 148:
                ready = cfg_reply_ready = True
                if query is None:
                    terminal = {149: 4, 152: 2, 155: 1, 158: 0}
                    if phase in terminal:
                        query = Request(0, tick_max, terminal[phase], cycle)
            elif phase >= 112:
                ready = cfg_reply_ready = True
                if config is None:
                    config = RowWrite(phase != 112, 0, True, span, 4, ledger.epoch)
            else:
                ready = rng.randrange(4) != 0
                cfg_reply_ready = rng.randrange(4) != 0
                if config is None and rng.randrange(5) == 0:
                    private = rng.randrange(5) != 0
                    key = rng.randrange(sessions) if private else 0
                    enable = rng.randrange(7) != 0
                    replace_span = rng.randrange(1, span + 1) if enable else 0
                    limit = rng.randrange(1, max_cost + 1) if enable else 0
                    epoch = ledger.epoch if rng.randrange(9) else (ledger.epoch + 1) % (epoch_max + 1)
                    config = RowWrite(private, key, enable, replace_span, limit, epoch)
                if query is None and rng.randrange(3):
                    tick = min(tick_max - 10, tick + rng.choice((0, 0, 1, 2, 5, span + 1)))
                    sampled = max(0, tick - rng.choice((0, 0, 0, 0, 1, span)))
                    key = rng.randrange(sessions) if rng.randrange(9) else (1 << key_width) - 1
                    cost = rng.randrange(min(max_cost + 1, 12))
                    query = Request(key, sampled, cost, cycle)

            cfg_ready = not reset and evaluating is None and (config_reply is None or cfg_reply_ready)
            cfg_take = cfg_ready and config is not None
            input_ready = (not reset and evaluating is None and not cfg_take and
                           (pending_reply is None or ready))
            cfg_result = bits((1, 1), (config_reply[0], 2), (config_reply[1], epoch_width)) if config_reply else 0
            results = (reset, ready, cfg_reply_ready, write_word(config, key_width, window_width, cost_width,
                       epoch_width), request_word(query, key_width, tick_width, cost_width), cfg_ready,
                       input_ready, ledger.epoch, cfg_result,
                       admission_word(pending_reply, key_width, tick_width, epoch_width, sum_width))
            output.write(" ".join(f"{int(value):x}" for value in results) + "\n")
            if reset:
                continue
            if config_reply is not None:
                if cfg_reply_ready:
                    cfg_events[config_reply[0]] += 1
                    config_reply = None
                else:
                    held_config += 1
            if cfg_take:
                config_reply = ledger.configure(config)
                config = None

            if pending_reply is not None:
                if ready:
                    admissions[pending_reply.status] += 1
                    pending_reply = None
                else:
                    held_admit += 1
            if evaluating:
                pending_reply = ledger.admit(evaluating)
                evaluating = None
            if input_ready and query is not None:
                evaluating = query
                query = None
    if set(admissions) != set(Admission) or set(cfg_events) != set(Configuration):
        raise AssertionError(f"incomplete admitted cases {admissions=} {cfg_events=}")
    if not held_admit or not held_config:
        raise AssertionError("a response channel was not stalled")
    print(f"Quota oracle {count} cycles; {sum(admissions.values())} admits "
          f"and {sum(cfg_events.values())} cfg responses, holds={held_admit}/{held_config}")
    print("Admission: " + ", ".join(f"{k.name}={v}" for k,v in sorted(admissions.items())))


def main():
    p = ArgumentParser(description=__doc__)
    p.add_argument("path", type=Path)
    p.add_argument("--sessions", type=int, required=True)
    p.add_argument("--log", type=int, required=True)
    p.add_argument("--cost", type=int, required=True)
    p.add_argument("--tick", type=int, required=True)
    p.add_argument("--seed", type=int, required=True)
    p.add_argument("--cycles", type=int, default=4800)
    a = p.parse_args()
    generate(a.path, a.cycles, a.sessions, a.log, a.cost, a.tick, a.seed)


if __name__ == "__main__":
    main()
