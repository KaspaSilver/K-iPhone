#!/usr/bin/env python3
"""What silverc makes of the Vault's contracts, for every wait K offers, for VaultSelfTest to compare:
   python3 compile.py <silverc> /private/tmp/vault.silverc.json
Owner 2222..., the rule's recovery key's hash 5555..., the Safe Address's script (version and all, a quantum-resistant script
address) 0000 aa20 6666... 87, the next
rule's script (version and all) 0000 3333..., the hold's tree of later rules 3333... (32 bytes), the hold's 0000 aa20 its hash 87, the Trusted Address's script (version and all)
0000 20 7777... ac, hashed after its secret 4444.... The Safe Address's own contract: its key 9999..., the account's escape key 8888..., the same Trusted
Address."""
import hashlib, json, os, subprocess, sys, tempfile

SILVERC, OUT = sys.argv[1], sys.argv[2]
CONTRACTS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "contracts")
OWNER, RECOVERY = bytes([0x22] * 32), bytes([0x55] * 32)
SAFE = bytes([0, 0, 0xaa, 0x20]) + bytes([0x66] * 32) + bytes([0x87])
NEXT = bytes([0, 0]) + bytes([0x33] * 35)
AHEAD = bytes([0x33] * 32)  # the hold's tree of later rules (2026-12-21)
SECRET = bytes([0x44] * 32)
TRUSTED = hashlib.blake2b(SECRET + bytes([0, 0, 0x20]) + bytes([0x77] * 32) + bytes([0xac]), digest_size=32).digest()
WAITS = [600, 3600, 43200, 86400, 259200, 604800, 5400, 9000, 864000, 2592000]  # the buttons', then waits only the wheel picks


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
    hold, hold_tags = compiled("vault_hold.sil", [data(RECOVERY), data(SAFE), {"kind": "int", "value": wait * 10}, data(OWNER), data(TRUSTED),
                                                  data(AHEAD)], "VaultHold")
    hold_script = bytes([0, 0, 0xaa, 0x20]) + hashlib.blake2b(hold, digest_size=32).digest() + bytes([0x87])
    rule, rule_tags = compiled("vault.sil", [data(OWNER), data(RECOVERY), data(SAFE), data(NEXT), data(hold_script), data(TRUSTED)], "Vault")
    out[str(wait)] = {"rule": rule.hex(), "hold": hold.hex(), **rule_tags, **hold_tags}
safe, safe_tags = compiled("vault_safe.sil", [data(bytes([0x99] * 32)), data(bytes([0x88] * 32)), data(TRUSTED)], "VaultSafe")
out["safe"] = {"script": safe.hex(), **safe_tags}
json.dump(out, open(OUT, "w"), indent=1)
