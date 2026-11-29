"""Generate native OUCH wire, lifecycle and producer stimuli independently."""

from dataclasses import replace
from itertools import chain, repeat
from pathlib import Path
import sys

from gen_ouch_vectors import Act, DEFAULT_LOGIN, SESSION, Scenario
from ouch_model import pack_login
from ouch_protocol import login_accepted


def generate(path):
    flow=Scenario(2,replay_depth=3)
    flow.next_tag=chain((0x55,0x55,0x56,0x57),repeat(0x70))
    flow.link(True)
    flow.login()
    flow.rx(login_accepted(SESSION,1))
    flow.system()
    flow.enter(0,qty=30,price=10007,ref=1)
    first=flow.device.store.view(0).outstanding
    flow.enter(1,qty=40,price=10019,ref=2)
    second=flow.device.store.view(1).outstanding
    flow.ack(0)
    flow.ack(1)
    flow.replace(1,qty=55,price=10033,ref=3)
    third=flow.device.store.view(1).outstanding
    flow.ack(1)
    flow.exec(0,30,10007)
    flow.enter(0,qty=15,price=10039,ref=4)
    fourth=flow.device.store.view(0).outstanding
    flow.ack(0)
    assert len(flow.packets)==5 and flow.device.store.high_water==4 and flow.device.checkpoint==7
    flow.write(path)
    (path/"mailbox.hex").write_text("\n".join(f"{value:x}" for value in (
        pack_login(DEFAULT_LOGIN),*(replace(c,ref=0).pack() for c in (first,second,third,fourth))
    ))+"\n",encoding="ascii")
    with (path/"rx.txt").open("w",encoding="ascii") as stream:
        for action in flow.actions:
            if action.action==Act.BYTES:
                print(action.arg_a,f"{action.payload:x}",file=stream)


if __name__=="__main__":
    generate(Path(sys.argv[1]))
