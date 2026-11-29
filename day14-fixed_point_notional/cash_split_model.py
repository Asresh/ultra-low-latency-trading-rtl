"""Reference proportional allocation using exact integers and ordered ties."""

from dataclasses import dataclass


@dataclass(frozen=True)
class Portion:
    beneficiary: int
    weight: int
    amount: int
    remainder: int
    awarded_unit: bool


def allocate(amount, requested):
    """Perform a largest-remainder allocation and preserve the signed sum."""
    if not requested or any(identity <= 0 or weight <= 0 for identity, weight in requested):
        raise ValueError("positive identified beneficiaries and weights are required")
    if len({identity for identity, _ in requested}) != len(requested):
        raise ValueError("beneficiary IDs must be unique")
    total_weight = sum(weight for _, weight in requested)
    absolute = abs(amount)
    differences = [divmod(absolute * weight, total_weight) for _, weight in requested]
    remaining = absolute - sum(whole for whole, _ in differences)
    if not 0 <= remaining < len(requested):
        raise ArithmeticError("remainder does not fit allocation bounds")
    priority = sorted(range(len(requested)), key=lambda i: (-differences[i][1], i))
    winners = set(priority[:remaining])
    sign = -1 if amount < 0 else 1
    return [Portion(identity, weight, sign * (whole + (i in winners)), remainder, i in winners)
            for i, ((identity, weight), (whole, remainder))
            in enumerate(zip(requested, differences))]
