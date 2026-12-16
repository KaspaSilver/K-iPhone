#!/usr/bin/env python3
"""What silverc makes of Inheritance Vaults' contracts (contracts/inheritance.sil, inheritance_beacon.sil, inheritance_marker.sil), for
InheritanceSelfTest to compare byte for byte:
   python3 compile.py <silverc> /private/tmp/inheritance.silverc.json
Which vault a1a2a3, the seal 5555..., the Trusted Address's script (version and all) 0000 20 7777... ac, or 0000 aa20 6666... 87."""
import json, os, subprocess, sys, tempfile

SILVERC, OUT = sys.argv[1], sys.argv[2]
CONTRACTS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "contracts")
KEY = bytes([0, 0, 0x20]) + bytes([0x77] * 32) + bytes([0xac])
SCRIPT = bytes([0, 0, 0xaa, 0x20]) + bytes([0x66] * 32) + bytes([0x87])
SEAL = bytes([0x55] * 24)
# (the day it ends, the limit in days): testnet's one day (2), short and long, and numbers whose top byte would read as a minus
CASES = [(20805, 2), (20805, 16), (20805, 17), (20805, 31), (20838, 32), (21170, 366), (24457, 3653), (32767, 127), (32768, 128), (20900, 255), (40000, 256), (65535, 1827)]


def data(value):
    return {"kind": "bytes", "value": list(value)}


def number(value):
    return {"kind": "int", "value": value}


def compiled(source, contract, args):
    with tempfile.TemporaryDirectory() as folder:
        json.dump(args, open(folder + "/args.json", "w"))
        subprocess.run([SILVERC, os.path.join(CONTRACTS, source), "--constructor-args", folder + "/args.json", "-o", folder + "/out.json"], check=True)
        made = json.load(open(folder + "/out.json"))["contracts"][contract]
    script = made["compiled"].get("script") or made["compiled"].get("bytecode")
    script = bytes.fromhex(script) if isinstance(script, str) else bytes(script)
    return {"script": script.hex(), **{name: entry["dispatch_tag"] for name, entry in made["entries"].items()}}


out = {}
for name, trusted in (("key", KEY), ("script", SCRIPT)):
    for day, limit in CASES:
        out[f"vault:{name}:{day}:{limit}"] = compiled("inheritance.sil", "Inheritance", [number(day), data([0xa1, 0xa2, 0xa3]), data(SEAL), number(limit), data(trusted), number(86400000)])
    for minute, limit in ((29780000, 8), (30000000, 8)):
        out[f"minutes:{name}:{minute}:{limit}"] = compiled("inheritance.sil", "Inheritance", [number(minute), data([0xa1, 0xa2, 0xa3]), data(SEAL), number(limit), data(trusted), number(60000)])
    out[f"beacon:{name}"] = compiled("inheritance_beacon.sil", "InheritanceBeacon", [data(trusted)])
for slot in (0, 7, 31):
    out[f"marker:{slot}"] = compiled("inheritance_marker.sil", "InheritanceMarker", [data(SEAL), data([0x20 + slot])])
json.dump(out, open(OUT, "w"), indent=1)
