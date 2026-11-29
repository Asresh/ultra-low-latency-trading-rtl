"""Project a trusted DCA1 capture's published matches into bounded balances."""

from __future__ import annotations

import argparse
import json
import sys
from collections import Counter
from pathlib import Path

from audit_tape import Seal, verify
from drop_copy_audit import AuditError, Record, decode_key, decode_payload, describe_status
from settlement_model import Diagnostic, MATCH, RESTART, Settlement


OUTCOMES = (
    "FILL", "BUST", "STAGED_BUST", "SUPPRESSED_FILL", "DUPLICATE",
    "CONFLICT", "FULL", "STALE", "BAD", "NEW_EPOCH",
)
EXCEPTIONS = {"CONFLICT", "FULL", "STALE", "BAD"}


class Projection:
    def __init__(self, namespaces: int, slots: int, evidence_limit: int):
        if slots < namespaces or evidence_limit < 0:
            raise AuditError("projection requires a slot per namespace and nonnegative evidence limit")
        self.ledger = Settlement(namespaces, slots)
        self.evidence_limit = evidence_limit
        self.outcomes = [Counter() for _ in range(namespaces)]
        self.ignored = Counter()
        self.faults = 0
        self.evidence = []

    def observe(self, record: Record) -> None:
        if not record.report:
            return
        namespace, status, source, key, expected, observed, difference, *_ = record.report
        if status not in (MATCH, RESTART):
            self.ignored[describe_status(status)] += 1
            return
        outcome, state, epoch, position, cash, opened = self.ledger.event(
            Diagnostic(namespace, status, source, key, expected, observed, difference))
        name = OUTCOMES[outcome]
        self.outcomes[namespace][name] += 1
        if name in EXCEPTIONS:
            self.faults += 1
            if len(self.evidence) < self.evidence_limit:
                self.evidence.append({
                    "record": record.index,
                    "cycle": record.cycle,
                    "namespace": namespace,
                    "outcome": name,
                    "key": describe_key(key),
                    "result_epoch": epoch,
                    "state": state,
                    "position": position,
                    "cash_debit": cash,
                    "open_fills": opened,
                })

    def summary(self, include_rows: bool) -> list[dict]:
        result = []
        for namespace, rows in enumerate(self.ledger.banks):
            position, cash, opened = self.ledger.balance(rows)
            entry = {
                "namespace": namespace,
                "epoch": self.ledger.epochs[namespace],
                "capacity": self.ledger.capacities[namespace],
                "occupied": len(rows),
                "open_fills": opened,
                "position": position,
                "cash_debit": cash,
                "outcomes": dict(sorted(self.outcomes[namespace].items())),
            }
            if include_rows:
                entry["executions"] = [describe_execution(key, state, body)
                                       for key, (state, body) in sorted(rows.items())]
            result.append(entry)
        return result


def describe_key(key: int) -> dict:
    native = decode_key(key)
    return {"epoch": native.epoch, "venue": native.venue, "session": native.session,
            "execution": native.execution, "kind": native.kind}


def describe_execution(identity: int, state: str, body: int) -> dict:
    key = describe_key(identity << 2)
    del key["epoch"], key["kind"]
    payload = decode_payload(body)
    return {"identity": key, "state": state, "order": payload.order, "quantity": payload.quantity,
            "price": payload.price, "side": payload.side}


def project(tape: Path, anchor: Seal, slots: int, *, evidence_limit: int = 32,
            include_rows: bool = False, max_cycles: int = 1_000_000_000) -> dict:
    if anchor is None:
        raise AuditError("an independent terminal seal is required")
    state = Projection(anchor.layout.namespaces, slots, evidence_limit)
    _, verified = verify(tape, anchor.layout, expected=anchor, max_cycles=max_cycles, observe=state.observe)
    return {
        "run": verified.run,
        "sha256": verified.sha256,
        "through_cycle": verified.final_cycle,
        "basis": "matched diagnostics published in the verified tape",
        "capacity_or_integrity_exceptions": state.faults,
        "exceptions_omitted": state.faults - len(state.evidence),
        "exceptions": state.evidence,
        "ignored_native_reports": dict(sorted(state.ignored.items())),
        "namespaces": state.summary(include_rows),
    }


def main() -> int:
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("tape", type=Path)
    cli.add_argument("--seal", type=Path, required=True)
    cli.add_argument("--slots", type=int, default=12)
    cli.add_argument("--evidence-limit", type=int, default=32)
    cli.add_argument("--max-cycles", type=int, default=1_000_000_000)
    cli.add_argument("--include-rows", action="store_true")
    args = cli.parse_args()
    try:
        summary = project(args.tape, Seal.read(args.seal), args.slots, evidence_limit=args.evidence_limit,
                          include_rows=args.include_rows, max_cycles=args.max_cycles)
        print(json.dumps(summary, indent=2, sort_keys=True))
        return 0
    except (OSError, ValueError, TypeError) as error:
        print(f"Settlement projection: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
