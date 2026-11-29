"""Make a portfolio compare transaction from an anchored, replayed journal."""

from __future__ import annotations

import argparse
from dataclasses import dataclass
from pathlib import Path

from portfolio_journal import JournalError, canonical, check_journal
from portfolio_model import Caps, Exposure, PortfolioModel
from risk_model import Profile, bits_for


@dataclass(frozen=True)
class View:
    gross: int
    turnover: int
    orders: int
    mask: int
    gross_limit: int
    count_limit: int
    usage_limit: int

    @classmethod
    def from_book(cls, exposure: Exposure, caps: Caps) -> View:
        return cls(exposure.gross, exposure.turnover, exposure.orders, *caps.wire_fields())

    def pack(self, profile: Profile) -> int:
        """Build the mode-independent seven-field scope word."""
        total_width = profile.notional_bits + bits_for(
            profile.slots + 2 * profile.accounts * profile.instruments + 1
        )
        counter_width = bits_for(profile.slots + 1)
        fields = (
            (self.gross, total_width),
            (self.turnover, total_width),
            (self.orders, counter_width),
            (self.mask, 3),
            (self.gross_limit, total_width),
            (self.count_limit, counter_width),
            (self.usage_limit, total_width),
        )
        word = 0
        for value, width in fields:
            if type(value) is not int or not 0 <= value < 1 << width:
                raise ValueError(f"view value {value!r} is outside the {width}-bit field")
            word = word * (1 << width) + value
        return word


def scope_views(model: PortfolioModel) -> list[View]:
    """Read each account and the final firm from the independent order book."""
    scopes = [*range(model.profile.accounts), None]
    return [
        View.from_book(model.exposure(scope), model.caps.get(scope, Caps()))
        for scope in scopes
    ]


def compile_plan(journal: Path, anchor: str, identity: int, id_width: int = 16) -> dict:
    if type(id_width) is not int or not 1 <= id_width <= 64:
        raise ValueError("transaction width must be between 1 and 64")
    if type(identity) is not int or not 0 < identity < 1 << id_width:
        raise ValueError("identity must be positive and inside the transaction width")
    if len(anchor) != 64 or any(symbol not in "0123456789abcdef" for symbol in anchor):
        raise ValueError("anchor must be a 64-digit lowercase hexadecimal digest")
    with journal.open("r", encoding="ascii", newline="") as source:
        profile, terminal, count, _, model = check_journal(source, anchor)
    views = scope_views(model)
    return {
        "format": "day03-hardware-checkpoint-v1",
        "profile": profile,
        "terminal_digest": terminal,
        "journal_rows": count,
        "begin": {"id": identity, "epoch": model.epoch},
        "rows": [
            {"id": identity, "scope": i, "last": i + 1 == len(views),
             "view": f"{view.pack(model.profile):x}"}
            for i, view in enumerate(views)
        ],
    }


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("journal", type=Path)
    parser.add_argument("--anchor", required=True)
    parser.add_argument("--identity", required=True, type=lambda value: int(value, 0))
    parser.add_argument("--id-width", type=int, default=16)
    args = parser.parse_args()
    try:
        plan = compile_plan(args.journal, args.anchor, args.identity, args.id_width)
    except (JournalError, OSError, UnicodeError, ValueError) as error:
        parser.exit(2, f"{error}\n")
    print(canonical(plan))


if __name__ == "__main__":
    main()
