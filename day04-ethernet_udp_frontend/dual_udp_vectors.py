"""Generate real MAC bytes and a host policy oracle for dual-stack ingress."""
from dataclasses import replace
from ipaddress import IPv4Address, IPv6Address, ip_address
from pathlib import Path
import argparse
import random

from dual_flow_policy import Flow, Policy, Rule
from ipv6_rx_vectors import Frame, extension, frame, oracle, udp_segment
from net_wire import Packet, Result, parse_frame


ROWS, QUEUES, EPOCH_BITS = 8, 8, 3
IP4_SRC, IP4_DST = "10.21.4.8", "239.32.7.9"
IP6_SRC, IP6_DST = "2001:db8:21:4::8", "ff3e:40:2001:db8::9"
PAYLOAD = bytes((13+31*i) % 256 for i in range(23))


def profiles():
    return {
        0: Rule("0.0.0.0/0","0.0.0.0/0",group=(0,1)),
        1: Rule("10.21.4.0/24",IP4_DST+"/32",dport=(7000,7010),tags=(101,),group=(2,1)),
        2: Rule(IP4_SRC+"/32",IP4_DST+"/32",sport=(18007,18007),dport=(7000,7010),
                tags=(101,),drop=True),
        3: Rule("::/0","::/0",group=(4,2)),
        4: Rule("2001:db8:21:4::/64",IP6_DST+"/128",tags=(311,33),dport=(7010,7020),
                group=(0,2)),
        5: Rule(IP6_SRC+"/128",IP6_DST+"/128",sport=(18007,18007),dport=(7010,7020),
                tags=(311,33),drop=True),
        6: Rule("10.21.4.0/24",IP4_DST+"/32",dport=(7000,7010),tags=(101,),group=(6,1)),
    }


def ipv4(src=IP4_SRC, dst=IP4_DST, sport=18000, dport=7000, tags=(101,), body=PAYLOAD,
         bad=False, zero=False, frag=0):
    tag_fields = tuple((0x88A8 if len(tags)==2 and i==0 else 0x8100, vid | (0xA000 if i==0 else 0x6000))
                       for i,vid in enumerate(tags))
    pkt = Packet(0x01005e200709,0x024754465901,int(IPv4Address(src)),int(IPv4Address(dst)),
                 sport,dport,body,tag_fields,ident=0xEA52,udp_zero=zero,frag_bits=frag,
                 options=b"\x01\x01\x00\x00")
    raw = pkt.serialize()
    parsed = parse_frame(raw,max_frame=512,allow_zero=False)
    expected, mask = parsed.rx_info()
    return Frame(raw,bad_beat=2 if bad else -1), Flow(ip_address(src),ip_address(dst),sport,dport,tags), (
        Result.MAC_BAD if bad else parsed.result, expected, mask if not bad and parsed.result == Result.OK else 0, body
    )


def ipv6(src=IP6_SRC, dst=IP6_DST, sport=18000, dport=7010, tags=(311,33), body=PAYLOAD,
         with_extension=True, corrupt=False):
    source, dest = IPv6Address(src), IPv6Address(dst)
    segment = udp_segment(body,(sport,dport),source.packed,dest.packed)
    if corrupt:
        segment = segment[:6]+bytes((segment[6]^0x85,segment[7]))+segment[8:]
    tag_fields = tuple((0x88A8 if len(tags)==2 and i==0 else 0x8100, vid | (0xC000 if i==0 else 0x8000))
                       for i,vid in enumerate(tags))
    packet = frame(60 if with_extension else 17,
                   extension(17)+segment if with_extension else segment,
                   tags=tag_fields,src=source.packed,dst=dest.packed)
    reason, meta, _ = oracle(packet)
    mask = ((1 << 640)-1) ^ (((1 << 64)-1) << 512)
    return packet, Flow(source,dest,sport,dport,tags), (reason,int.from_bytes(meta,"big"),mask if not reason else 0,body)


class Tape:
    def __init__(self):
        self.policy = Policy(ROWS,QUEUES,EPOCH_BITS)
        self.output = []
        self.frame_id = 0

    def row(self, index, rule, bad=False):
        valid = not bad and self.policy.write(index,rule)
        self.output.append(f"P {index} {(rule.pack() if rule else 0) | int(bad):x} {int(not valid)}")

    def commit(self):
        valid = self.policy.commit()
        self.output.append(f"C {self.policy.epoch} {int(not valid)}")

    def program(self, rules):
        for index,rule in rules.items():
            self.row(index,rule)
        self.commit()

    def send(self, fixture):
        packet,flow,(reason,meta,meta_mask,body) = fixture
        info = self.policy.lookup(flow,reason)
        data = body if info.reason == 0 else b""
        index = self.frame_id
        self.frame_id += 1
        wire = tuple(packet.wire[i:i+8] for i in range(0,len(packet.wire),8))
        self.output.append(
            f"F {index} {len(wire)} {int(flow.v6)} {info.reason} {int(info.hit)} {info.row} {info.queue} "
            f"{info.rss:x} {info.epoch} {len(body) if not reason else -1} {meta:x} {meta_mask:x} {len(data)}")
        for i, chunk in enumerate(wire):
            flags = 4*(packet.bad_beat==i)+2*(i==0)+(i==len(wire)-1)
            self.output.append(f"{flags:x} {(1 << len(chunk))-1:x} {int.from_bytes(chunk,'little'):x}")
        for i in range(0,len(data),8):
            self.output.append(f"{int.from_bytes(data[i:i+8],'little'):x}")
        return index

    def receive(self,index):
        self.output.append(f"R {index}")

    def transact(self,*fixtures):
        for fixture in fixtures:
            self.receive(self.send(fixture))


def suite(seed, random_count):
    t = Tape()
    rules = profiles()
    t.program(rules)
    fixed = t.send(ipv4())
    t.output.append("H")
    changed = dict(rules)
    changed[1] = replace(rules[1],group=(4,1))
    changed[4] = replace(rules[4],group=(2,1))
    t.row(1,replace(rules[1],group=(0,2)),bad=True)
    t.program(changed)
    ipv6_successor = t.send(ipv6())
    t.receive(fixed)
    t.receive(ipv6_successor)

    t.transact(ipv4(), ipv4(sport=18007), ipv4(sport=18007,tags=(102,)), ipv4(dport=7011),
               ipv4(tags=(),body=b""), ipv4(zero=True), ipv4(frag=0x2000), ipv4(bad=True),
               ipv6(dport=7020), ipv6(sport=18007), ipv6(sport=18007,tags=(311,34)),
               ipv6(src="2001:db8:21:5::8"), ipv6(corrupt=True), ipv6(body=b""),
               ipv6(tags=(311,),with_extension=False))
    rng = random.Random(seed)
    for turn in range(random_count):
        if rng.randrange(2):
            t.transact(ipv4(src=rng.choice((IP4_SRC,"10.21.4.9","10.21.5.11")),
                            sport=rng.choice((18000,18007)), dport=rng.randrange(6999,7013),
                            tags=rng.choice(((101,), (102,), (), (310,37))), body=rng.randbytes(turn%36)))
        else:
            t.transact(ipv6(src=rng.choice((IP6_SRC,"2001:db8:21:4::7","2001:db8:21:5::8")),
                            sport=rng.choice((18000,18007)),dport=rng.randrange(7008,7022),
                            tags=rng.choice(((311,33),(311,34),(311,),())),body=rng.randbytes(turn%31)))
    t.program({0:rules[0]})
    t.transact(ipv6(),ipv4())
    t.commit()  # Empty staging image must not resurrect an earlier policy.
    t.transact(ipv4(),ipv6(with_extension=False))
    t.program({0:rules[3]})
    t.commit()
    t.program({0:rules[0]})
    t.commit()  # Exhausted epoch preserves policy and reports an error.
    t.transact(ipv4(),ipv6())
    t.output.append("Q")
    t.send(ipv4())
    t.output.extend(("H","Z"))
    return t.output


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("output",type=Path)
    p.add_argument("--seed",type=int,default=4108)
    p.add_argument("--random",type=int,default=72)
    args = p.parse_args()
    lines = suite(args.seed,args.random)
    args.output.write_text("\n".join(lines)+"\n",encoding="ascii")
    print(f"Dual-stack host oracle generated {sum(line.startswith('F ') for line in lines)} native MAC frames")
