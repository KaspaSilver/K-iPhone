#!/usr/bin/env python3
"""What silverc makes of Waiting Period's contracts, for every wait K offers, for WaitingPeriodSelfTest to compare:
   python3 compile.py <silverc> /private/tmp/waiting.silverc.json
Owner 2222..., the cancelling key's hash 5555..., the next rule's script public key 3333..."""
import json, os, subprocess, sys, tempfile

SILVERC, OUT = sys.argv[1], sys.argv[2]
CONTRACTS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "contracts")
OWNER, CANCEL, NEXT, WHO = bytes([0x22] * 32), bytes([0x55] * 32), bytes([0x33] * 37), bytes([0x11] * 32)
WAITS = [600, 3600, 43200, 86400, 259200, 604800]


def compiled(source, args, contract):
    with tempfile.TemporaryDirectory() as folder:
        json.dump(args, open(folder + "/args.json", "w"))
        subprocess.run([SILVERC, os.path.join(CONTRACTS, source), "--constructor-args", folder + "/args.json", "-o", folder + "/out.json"], check=True)
        made = json.load(open(folder + "/out.json"))["contracts"][contract]
    script = made["compiled"].get("script") or made["compiled"].get("bytecode")
    tags = {name: entry["dispatch_tag"] for name, entry in made["entries"].items()}
    return (bytes.fromhex(script) if isinstance(script, str) else bytes(script)), tags


def data(value):
    return {"kind": "bytes", "value": list(value)}


out = {}
for wait in WAITS:
    hold, hold_tags = compiled("waiting_period_hold.sil", [data(WHO), data(CANCEL), data(NEXT), {"kind": "int", "value": wait * 10}], "OnHold")
    assert hold.count(WHO) == 1
    head, tail = hold.split(WHO)
    rule, rule_tags = compiled("waiting_period.sil", [data(OWNER), data(NEXT), data(head), data(tail)], "WaitingPeriod")
    out[str(wait)] = {"rule": rule.hex(), "holdHead": head.hex(), "holdTail": tail.hex(), **rule_tags, **hold_tags}
json.dump(out, open(OUT, "w"), indent=1)
