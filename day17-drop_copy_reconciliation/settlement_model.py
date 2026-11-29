"""Dictionary reference for native paired fill and bust settlement."""

from dataclasses import dataclass


MATCH, RESTART = 1, 11


@dataclass(frozen=True)
class Diagnostic:
    namespace: int
    status: int
    source: int
    key: int
    expected: int
    observed: int
    difference: int = 0


def execution(epoch, identity, bust, venue=5, session=71):
    return (epoch << 58) | (venue << 50) | (session << 34) | (identity << 2) | int(bust)


def payload(order, quantity, price, sale):
    return (order << 57) | (quantity << 33) | (price << 1) | sale


class Settlement:
    def __init__(self, namespaces, slots):
        self.namespaces = namespaces
        self.banks = [dict() for _ in range(namespaces)]
        self.capacities = [len(range(ns,slots,namespaces)) for ns in range(namespaces)]
        self.epochs = [0]*namespaces

    @staticmethod
    def balance(rows):
        position, cash, count = 0, 0, 0
        for state, fingerprint in rows.values():
            if state == "live":
                sign = -1 if fingerprint & 1 else 1
                quantity = (fingerprint >> 33) & 0xffffff
                price = (fingerprint >> 1) & 0xffffffff
                position += sign*quantity
                cash += sign*quantity*price
                count += 1
        return position,cash,count

    def event(self, diagnosis):
        epoch, kind = diagnosis.key >> 58, diagnosis.key & 3
        identity = (diagnosis.key >> 2) & ((1 << 56)-1)
        namespace = diagnosis.namespace
        if namespace >= self.namespaces:
            return 8,0,0,0,0,0
        rows = self.banks[namespace]
        original, saved = rows.get(identity,("free",None))
        if diagnosis.status == RESTART:
            flags = diagnosis.key & ((1 << 58)-1)
            if diagnosis.source != 3 or flags or diagnosis.expected or diagnosis.observed or diagnosis.difference:
                verdict = 8
            elif self.epochs[namespace] >= epoch:
                verdict = 7
            else:
                self.epochs[namespace] = epoch
                verdict = 9
            new_state = "free"
        else:
            record = diagnosis.observed
            quantity = (record >> 33) & 0xffffff
            original_id = identity & 0xffffffff
            if (diagnosis.source >= 2 or diagnosis.difference or diagnosis.expected != record or
                    not quantity or not original_id or kind >= 2):
                verdict = 8
            elif self.epochs[namespace] != epoch:
                verdict = 7
            elif saved is not None and record != saved:
                verdict = 5
            elif original == "free":
                if len(rows) == self.capacities[namespace]:
                    verdict = 6
                else:
                    rows[identity] = ("waiting" if kind else "live",record)
                    verdict = 2 if kind else 0
            elif (kind and original == "live") or (not kind and original == "waiting"):
                rows[identity] = ("closed",saved)
                verdict = 1 if kind else 3
            else:
                verdict = 4
            new_state = rows.get(identity,("free",None))[0]
        state = {"free":0,"live":1,"waiting":2,"closed":3}[new_state]
        return verdict,state,self.epochs[namespace],*self.balance(rows)
