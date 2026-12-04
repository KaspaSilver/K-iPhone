#!/usr/bin/env python3
"""Compiles K's invite contracts for both networks and writes them into the app:
   python3 compile.py <silverc>            writes KaChat/Services/InviteContracts.swift
   python3 compile.py <silverc> --check    only says whether that file is what the contracts make

The pot's address comes from these bytes, so once anyone has added to a pot nothing that goes into it may change: not the
contracts, not the numbers below, not the username registry. A change is a new pot, and the old one stays where it is."""
import hashlib, json, os, subprocess, sys, tempfile

SILVERC = sys.argv[1]
HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.join(HERE, "..", "..")
OUT = os.path.join(ROOT, "KaChat", "Services", "InviteContracts.swift")
# DAA score counts 10 a second. The clocks are one moment of each network, read from its node on 2026-12-04.
NETWORKS = {
    "mainnet": {"week": 6_048_000, "linkBack": 25_920_000, "bookBack": 155_520_000, "clockDaa": 609_897_740, "clockMs": 1_796_410_427_000},
    # ten minutes, an hour and a day, to try it
    "testnet-10": {"week": 6_000, "linkBack": 36_000, "bookBack": 864_000, "clockDaa": 640_361_603, "clockMs": 1_796_371_611_000},
}


def compiled(source, args, contract):
    with tempfile.TemporaryDirectory() as folder:
        json.dump(args, open(folder + "/args.json", "w"))
        subprocess.run([SILVERC, os.path.join(ROOT, "contracts", source), "--constructor-args", folder + "/args.json", "-o", folder + "/out.json"], check=True)
        made = json.load(open(folder + "/out.json"))["contracts"][contract]
    script = made["compiled"].get("script") or made["compiled"].get("bytecode")
    return (bytes.fromhex(script) if isinstance(script, str) else bytes(script)), {name: entry["dispatch_tag"] for name, entry in made["entries"].items()}


data = lambda v: {"kind": "bytes", "value": list(v)}
number = lambda v: {"kind": "int", "value": v}
KEY, POT = bytes([0x5a] * 32), bytes([0xbb] * 37)


def around(script):
    """A script's parts around its key and the pot, which it begins with."""
    both = b"\x20" + KEY + b"\x25" + POT
    assert script.count(both) == 1 and script.count(KEY) == 1 and script.count(POT) == 1
    head, tail = script.split(both)
    return head + b"\x20", b"\x25", tail


def lines(hexed):
    return " +\n            ".join(f'"{hexed[i:i + 120]}"' for i in range(0, len(hexed), 120))


out = []
for network, n in NETWORKS.items():
    manifest = json.load(open(os.path.join(ROOT, "KaChat", "Resources", f"kachat-names-{network}.json")))
    name = manifest["artifacts"]["KachatName"]
    link, link_tags = compiled("invite_link.sil", [data(KEY), data(POT), number(n["linkBack"])], "InviteLink")
    link_parts = around(link)
    book, book_tags = compiled("invite_book.sil", [data(KEY), data(POT), *map(data, link_parts), number(n["bookBack"])], "InviteBook")
    book_parts = around(book)
    pot, pot_tags = compiled("invite_pot.sil", [
        data(bytes.fromhex(manifest["registryCovenantId"])), data(bytes.fromhex(name["templateHash"])), number(name["prefixLen"]), number(name["suffixLen"]),
        *map(data, book_parts), number(n["week"]), number(n["clockDaa"]), number(n["clockMs"])], "InvitePot")
    tags = {**{"link." + k: v for k, v in link_tags.items()}, **{"book." + k: v for k, v in book_tags.items()}, **{"pot." + k: v for k, v in pot_tags.items()}}
    out.append((network, n, manifest["registryCovenantId"], link_parts, book_parts, pot, tags, hashlib.blake2b(pot, digest_size=32).hexdigest()))

tags = out[0][6]
assert all(o[6] == tags for o in out)
T = lambda name: f'Data([{", ".join("0x" + tags[name][i:i + 2] for i in range(0, 8, 2))}])'
text = f"""import Foundation

// Written by scripts/invite_check/compile.py from contracts/invite_pot.sil, invite_book.sil and invite_link.sil. Don't edit it.
// A pot's address comes from its script: once there's Kaspa in one, none of this may ever change (INVITES.md).

/// What silverc makes of the invite contracts, for one network.
struct InviteContracts {{
    let registryCovenantId: String
    /// In DAA score, 10 a second.
    let week: UInt64
    let linkBack: UInt64
    let bookBack: UInt64
    let clockDaa: UInt64
    let clockMs: Int64
    /// Each script is `head`, whose it is (32 bytes), 0x25, the pot (37 bytes), `tail`.
    let linkHead: Data
    let linkTail: Data
    let bookHead: Data
    let bookTail: Data
    let pot: Data

    enum Tag {{
        static let open = {T("link.open")}
        static let linkBack = {T("link.goBack")}
        static let make = {T("book.make")}
        static let bookBack = {T("book.goBack")}
        static let invite = {T("pot.invite")}
        static let merge = {T("pot.merge")}
    }}
"""
for network, n, registry, l, b, pot, _, digest in out:
    text += f"""
    static let {"mainnet" if network == "mainnet" else "testnet"} = InviteContracts(
        registryCovenantId: "{registry}",
        week: {n["week"]:_}, linkBack: {n["linkBack"]:_}, bookBack: {n["bookBack"]:_}, clockDaa: {n["clockDaa"]:_}, clockMs: {n["clockMs"]:_},
        linkHead: hex("{l[0].hex()}"),
        linkTail: hex({lines(l[2].hex())}),
        bookHead: hex("{b[0].hex()}"),
        bookTail: hex({lines(b[2].hex())}),
        // its address is the hash {digest}
        pot: hex({lines(pot.hex())})
    )
"""
text += """
    private static func hex(_ text: String) -> Data { Data(hexString: text) ?? Data() }
}
"""
if "--check" in sys.argv:
    same = open(OUT).read() == text
    print("the app has what the contracts make" if same else "DIFFERENT from what the app has")
    sys.exit(0 if same else 1)
open(OUT, "w").write(text)
for network, n, registry, l, b, pot, _, digest in out:
    print(network, "link", sum(map(len, l)) + 69, "book", sum(map(len, b)) + 69, "pot", len(pot), digest)
