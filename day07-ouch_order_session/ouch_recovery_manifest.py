"""Bind explicit recovery decisions to an exact OUCH checkpoint and socket view."""

from __future__ import annotations

import argparse
from dataclasses import dataclass
from enum import IntEnum
from hashlib import sha256
from hmac import compare_digest
import json
from pathlib import Path

from ouch_checkpoint import Archive, COMMAND_BITS, row_fields
from ouch_model import pack


FORMAT = "ouch_retry_manifest_v1"
REQUEST_WIDTHS = (2, 64, 32, 80, 64, 8, 8, COMMAND_BITS)
REPLY_WIDTHS = (2, 3, 64, 8, 8)


class Op(IntEnum):
    BEGIN = 0
    ROW = 1
    COMMIT = 2
    ABORT = 3


class Outcome(IntEnum):
    OK = 0
    CONTEXT = 1
    STATE = 2
    ID = 3
    ENTRY = 4
    DUPLICATE = 5
    COUNT = 6


def number(value, width, name):
    if type(value) is not int or not 0 <= value < 1 << width:
        raise ValueError(f"{name} must be an unsigned {width}-bit integer")
    return value


@dataclass(frozen=True)
class Request:
    op: Op
    id: int
    socket_epoch: int = 0
    session_id: bytes = b""
    next_sequence: int = 0
    count: int = 0
    slot: int = 0
    command: int = 0

    def bits(self):
        fields = (self.op, self.id, self.socket_epoch, self.session_id,
                  self.next_sequence, self.count, self.slot, self.command)
        return pack(fields, REQUEST_WIDTHS)


@dataclass(frozen=True)
class Receipt:
    op: Op
    status: Outcome
    id: int
    slot: int
    count: int

    def bits(self):
        return pack((self.op, self.status, self.id, self.slot, self.count), REPLY_WIDTHS)


@dataclass(frozen=True)
class Entry:
    slot: int
    pending_kind: int
    order_ref: int
    command: int

    @property
    def digest(self):
        payload = self.command.to_bytes((COMMAND_BITS+7)//8, "big")
        return sha256(payload).hexdigest()

    def evidence_fields(self):
        return {
            "slot": self.slot, "kind": self.pending_kind, "order_ref": self.order_ref,
            "command_sha256": self.digest,
        }


def inspect_archive(raw):
    archive = Archive.decode(raw)
    entries = []
    for slot, row in enumerate(archive.records):
        view, command, _ = row_fields(row)
        _, pending, ref, next_ref, *_ = view
        if pending:
            entries.append(Entry(slot, pending, next_ref if pending == 2 else ref, command))
    anchor = {
        "format": FORMAT, "archive_id": archive.image_id, "archive_sha256": sha256(raw).hexdigest(),
        "session_id": archive.metadata.session.decode("ascii"), "next_sequence": archive.metadata.checkpoint,
    }
    return anchor, entries


def require_anchor(document, anchor):
    for field, value in anchor.items():
        provided = document.get(field)
        if type(provided) is not type(value):
            raise ValueError(f"{field} does not match the checkpoint")
        matched = (compare_digest(provided.encode("utf-8"), value.encode("ascii"))
                   if field == "archive_sha256" else provided == value)
        if not matched:
            raise ValueError(f"{field} does not match the checkpoint")


@dataclass(frozen=True)
class Manifest:
    id: int
    socket_epoch: int
    session_id: bytes
    next_sequence: int
    approved: tuple[Entry, ...]

    def requests(self):
        yield Request(Op.BEGIN, self.id, self.socket_epoch, self.session_id, self.next_sequence, len(self.approved))
        for entry in self.approved:
            yield Request(Op.ROW, self.id, slot=entry.slot, command=entry.command)
        yield Request(Op.COMMIT, self.id)

    def verify_receipts(self, receipts):
        requests = tuple(self.requests())
        receipts = tuple(receipts)
        if len(receipts) != len(requests):
            raise ValueError("manifest response count differs from the offered transaction")
        count = 0
        for request, reply in zip(requests, receipts):
            count += request.op == Op.ROW
            expected = Receipt(request.op, Outcome.OK, request.id, request.slot, count)
            if reply != expected:
                raise ValueError(f"manifest did not commit cleanly at {request.op.name}, slot {request.slot}")


def from_evidence(raw, evidence):
    """Require an external decision for each pending row, including denied rows."""
    if not isinstance(evidence, dict):
        raise ValueError("evidence must be a JSON object")
    anchor, entries = inspect_archive(raw)
    require_anchor(evidence, anchor)
    transaction = number(evidence.get("manifest_id"), 64, "manifest ID")
    epoch = number(evidence.get("socket_epoch"), 32, "socket epoch")
    if not transaction or not epoch:
        raise ValueError("manifest ID and socket epoch must be positive")
    rows = evidence.get("decisions")
    if not isinstance(rows, list) or len(rows) != len(entries):
        raise ValueError("each pending command requires one explicit recovery decision")
    membership = {entry.slot: entry for entry in entries}
    approved = []
    for decision in rows:
        if not isinstance(decision, dict):
            raise ValueError("a recovery decision must be an object")
        slot = number(decision.get("slot"), 8, "decision slot")
        entry = membership.pop(slot, None)
        if entry is None:
            raise ValueError(f"duplicate or nonpending decision slot {slot}")
        fingerprint = entry.evidence_fields()
        for field, expected in fingerprint.items():
            provided = decision.get(field)
            if type(provided) is not type(expected) or provided != expected:
                raise ValueError(f"decision {slot} does not match the pending {field}")
        code = decision.get("disposition")
        if code not in ("approved", "observed", "unresolved"):
            raise ValueError(f"unrecognized external verdict for slot {slot}")
        source = decision.get("evidence")
        if not isinstance(source, str) or not source.strip():
            raise ValueError(f"external evidence reference is missing for slot {slot}")
        if code == "approved":
            approved.append(entry)
    return Manifest(transaction, epoch, anchor["session_id"].encode("ascii"),
                    anchor["next_sequence"], tuple(sorted(approved, key=lambda entry: entry.slot)))


def unique_json(pairs):
    value = {}
    for key, member in pairs:
        if key in value:
            raise ValueError(f"duplicate JSON field {key}")
        value[key] = member
    return value


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("checkpoint", type=Path)
    parser.add_argument("--evidence", type=Path)
    args = parser.parse_args()
    try:
        raw = args.checkpoint.read_bytes()
        if args.evidence:
            evidence = json.loads(args.evidence.read_text(encoding="utf-8"), object_pairs_hook=unique_json)
            manifest = from_evidence(raw, evidence)
            output = {
                "format": FORMAT, "manifest_id": manifest.id, "socket_epoch": manifest.socket_epoch,
                "approved_slots": [entry.slot for entry in manifest.approved],
                "requests_hex": [f"{request.bits():x}" for request in manifest.requests()],
            }
        else:
            output, entries = inspect_archive(raw)
            output["pending"] = [entry.evidence_fields() for entry in entries]
    except (OSError, ValueError) as exc:
        parser.exit(1, f"{parser.prog}: {exc}\n")
    print(json.dumps(output, indent=2))


if __name__ == "__main__":
    main()
