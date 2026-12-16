// Runs Inheritance (contracts/inheritance.sil) through Kaspa's own script engine, with the limits consensus sets:
//   cargo run --release -- <silverc> [K's JSON]
// It compiles the contract with silverc for test keys, then puts through every transaction K makes, which must pass, and
// everything someone could try, signed properly each time, which must fail: a thief with the account's words (or a quantum
// computer's copy of the key a check-in shows), the one it's left to in a hurry, and a stranger pushing a claim through. With
// K's JSON (InheritanceSelfTest) its own signed transactions are run too.

use kaspa_consensus_core::hashing::sighash::{calc_schnorr_signature_hash, SigHashReusedValuesUnsync};
use kaspa_consensus_core::hashing::sighash_type::SIG_HASH_ALL;
use kaspa_consensus_core::mass::SigopCount;
use kaspa_consensus_core::tx::*;
use kaspa_txscript::{caches::Cache, EngineCtx, EngineFlags, TxScriptEngine};
use serde_json::{json, Value};
use std::path::{Path, PathBuf};
use std::process::Command;

const KAS: u64 = 100_000_000;
const MAX_FEE: u64 = 10_000_000;
/// The owner's own, a check-in or an end, may pay this much.
const MAX_OWNER_FEE: u64 = 100_000_000;

thread_local! {
    /// The version of the transactions tried: 0, but where a later one is.
    static VERSION: std::cell::Cell<u16> = const { std::cell::Cell::new(0) };
    /// Whether the first output is tied to a contract of its own, as whoever pushes a later version through could.
    static BOUND: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

fn bound<T>(work: impl FnOnce() -> T) -> T {
    BOUND.set(true);
    let out = at_version(1, work);
    BOUND.set(false);
    out
}

/// A new id on the first output, the way the network makes one, so nothing but the contract can refuse it.
fn tie(tx: &mut Transaction) {
    if !BOUND.get() { return }
    let id = kaspa_consensus_core::hashing::covenant_id::covenant_id(tx.inputs[0].previous_outpoint, std::iter::once((0u32, &tx.outputs[0])));
    tx.outputs[0].covenant = Some(CovenantBinding { authorizing_input: 0, covenant_id: id });
}

fn at_version<T>(version: u16, work: impl FnOnce() -> T) -> T {
    VERSION.set(version);
    let out = work();
    VERSION.set(0);
    out
}

/// One day, in milliseconds.
const DAY: u64 = 86_400_000;
/// When the vault tried here ends, and its limit: days.
const ENDS: u64 = 21_170;
const LIMIT: u64 = 366;

fn hexed(v: &Value) -> Vec<u8> {
    hex::decode(v.as_str().unwrap()).unwrap()
}

fn blake(data: &[u8]) -> [u8; 32] {
    blake2b_simd::Params::new().hash_length(32).hash(data).as_bytes().try_into().unwrap()
}

fn p2sh(redeem: &[u8]) -> Vec<u8> {
    [&[0xaa, 0x20], &blake(redeem)[..], &[0x87]].concat()
}

/// A script public key as the scripts see it: its version first.
fn versioned(script: &[u8]) -> Vec<u8> {
    [&[0, 0], script].concat()
}

fn pay_to_key(key: &[u8; 32]) -> Vec<u8> {
    [&[0x20], &key[..], &[0xac]].concat()
}

fn pay_to(byte: u8) -> Vec<u8> {
    pay_to_key(&[byte; 32])
}

fn push(data: &[u8]) -> Vec<u8> {
    match data.len() {
        n @ 1..=75 => [&[n as u8], data].concat(),
        n @ 76..=255 => [&[0x4c, n as u8], data].concat(),
        n => [&[0x4d, n as u8, (n >> 8) as u8], data].concat(),
    }
}

/// silverc's output for `source` with these constructor arguments: the script and each entry's dispatch tag.
fn compile(silverc: &Path, contracts: &Path, source: &str, contract: &str, args: Value) -> (Vec<u8>, Value) {
    let folder = std::env::temp_dir().join(format!("vault_check_{}_{}", contract, std::process::id()));
    std::fs::create_dir_all(&folder).unwrap();
    let args_path = folder.join("args.json");
    let out_path = folder.join("out.json");
    std::fs::write(&args_path, serde_json::to_vec(&args).unwrap()).unwrap();
    let status = Command::new(silverc)
        .arg(contracts.join(source))
        .arg("--constructor-args")
        .arg(&args_path)
        .arg("-o")
        .arg(&out_path)
        .status()
        .expect("silverc runs");
    assert!(status.success(), "silverc compiled {source}");
    let made: Value = serde_json::from_slice(&std::fs::read(&out_path).unwrap()).unwrap();
    let made = &made["contracts"][contract];
    let compiled = &made["compiled"];
    let script = compiled.get("script").or_else(|| compiled.get("bytecode")).unwrap();
    let script = match script {
        Value::String(text) => hex::decode(text).unwrap(),
        Value::Array(bytes) => bytes.iter().map(|b| b.as_u64().unwrap() as u8).collect(),
        _ => panic!("no script"),
    };
    let tags: serde_json::Map<String, Value> =
        made["entries"].as_object().unwrap().iter().map(|(name, entry)| (name.clone(), entry["dispatch_tag"].clone())).collect();
    std::fs::remove_dir_all(&folder).ok();
    (script, Value::Object(tags))
}

fn bytes_arg(value: &[u8]) -> Value {
    json!({ "kind": "bytes", "value": value })
}

fn run(tx: &Transaction, entries: Vec<UtxoEntry>) -> Result<(), String> {
    let populated = PopulatedTransaction::new(tx, entries);
    let reused = SigHashReusedValuesUnsync::new();
    let cache = Cache::new(100);
    for (index, input) in tx.inputs.iter().enumerate() {
        TxScriptEngine::from_transaction_input_with_script_units_limit(
            &populated,
            input,
            index,
            &populated.entries[index],
            EngineCtx::new(&cache).with_reused(&reused),
            EngineFlags { covenants_enabled: true, ..Default::default() },
            input.compute_commit.allowed_script_units(),
        )
        .execute()
        .map_err(|e| e.to_string())?;
    }
    Ok(())
}


struct Coin {
    amount: u64,
    script: Vec<u8>,
    redeem: Vec<u8>,
    /// What this input shows, its signature aside.
    entry: Entry,
}

#[derive(Clone, PartialEq)]
enum Entry {
    /// Today, as it's claimed to be.
    CheckIn(u64),
    Claim,
    End,
    /// A coin anyone can spend.
    Free,
    /// A beacon's or a marker's: the backup key signs.
    Take,
}

struct Tags {
    check_in: Vec<u8>,
    claim: Vec<u8>,
    end: Vec<u8>,
    take: Vec<u8>,
}

/// What the seal is the hash of, shown when the owner acts.
#[derive(Clone)]
struct Shown {
    owner: [u8; 32],
    backup: [u8; 32],
    reset: Vec<u8>,
}

impl Shown {
    fn seal(&self) -> Vec<u8> {
        blake(&[&self.owner[..], &blake(&self.backup)[..], &self.reset[..]].concat())[..24].to_vec()
    }
}

fn number(n: u64) -> Vec<u8> {
    let mut bytes = n.to_le_bytes().to_vec();
    while bytes.last() == Some(&0) { bytes.pop(); }
    if bytes.last().map_or(false, |b| b & 0x80 != 0) { bytes.push(0) }
    push(&bytes)
}

/// The same contract, ending another day: only its first number changes.
fn on_day(redeem: &[u8], day: u64) -> Vec<u8> {
    assert_eq!(&redeem[..2], &[0x6b, 0x08], "the day comes first");
    [&redeem[..2], &day.to_le_bytes()[..], &redeem[10..]].concat()
}

/// Signs properly with `key` wherever a signature goes, then runs every input. `time` is the transaction's lock time (ms).
fn attempt(tags: &Tags, shown: &Shown, ids: &[u64], key: &secp256k1::Keypair, time: u64, sequence: u64, coins: &[Coin], outputs: &[(u64, Vec<u8>)]) -> Result<(), String> {
    let inputs = coins.iter().enumerate().map(|(i, _)| TransactionInput {
        previous_outpoint: TransactionOutpoint { transaction_id: format!("{:064x}", ids.get(i).copied().unwrap_or(i as u64 + 1)).parse().unwrap(), index: i as u32 },
        signature_script: vec![], sequence, compute_commit: SigopCount(1).into() }).collect();
    let outputs = outputs.iter().map(|(value, script)| TransactionOutput { value: *value, script_public_key: ScriptPublicKey::from_vec(0, script.clone()), covenant: None }).collect();
    let entries: Vec<UtxoEntry> = coins.iter().map(|c| UtxoEntry::new(c.amount, ScriptPublicKey::from_vec(0, c.script.clone()), 1, false, None)).collect();
    let mut tx = Transaction::new(VERSION.get(), inputs, outputs, time, Default::default(), 0, vec![]);
    tie(&mut tx);
    let unsigned = tx.clone();
    let populated = PopulatedTransaction::new(&unsigned, entries.clone());
    let reused = SigHashReusedValuesUnsync::new();
    for (i, coin) in coins.iter().enumerate() {
        let hash = calc_schnorr_signature_hash(&populated, i, SIG_HASH_ALL, &reused);
        let message = secp256k1::Message::from_digest_slice(&hash.as_bytes()).unwrap();
        let signature = push(&[&key.sign_schnorr(message).as_ref()[..], &[1]].concat());
        tx.inputs[i].signature_script = match &coin.entry {
            Entry::CheckIn(today) => [number(*today), push(&shown.owner), push(&blake(&shown.backup)), push(&shown.reset), signature, push(&tags.check_in), push(&coin.redeem)].concat(),
            Entry::Claim => [push(&tags.claim), push(&coin.redeem)].concat(),
            Entry::Take => [push(&shown.owner), push(&shown.backup), push(&shown.reset), signature, push(&tags.take), push(&coin.redeem)].concat(),
            Entry::End => [push(&shown.owner), push(&blake(&shown.backup)), push(&shown.reset), signature, push(&tags.end), push(&coin.redeem)].concat(),
            Entry::Free => push(&coin.redeem),
        };
    }
    run(&tx, entries)
}

fn friend_of(_: &u64) -> Vec<u8> {
    pay_to(0x44)
}

fn main() {
    let silverc = PathBuf::from(std::env::args().nth(1).expect("the silverc binary"));
    let contracts = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../contracts");
    let pair = |b: u8| secp256k1::Keypair::from_seckey_slice(secp256k1::SECP256K1, &[b; 32]).unwrap();
    let (owner, thief, other_owner) = (pair(0x21), pair(0x66), pair(0x23));
    let x = |k: &secp256k1::Keypair| k.x_only_public_key().0.serialize();
    let (trusted, reset, thief_spk) = (pay_to(0x99), p2sh(&[0x52]), pay_to_key(&x(&thief)));
    let int = |n: u64| json!({ "kind": "int", "value": n });
    let backup = pair(0x24);
    let shown = Shown { owner: x(&owner), backup: x(&backup), reset: versioned(&reset) };
    let which = [0xa1u8, 0xa2, 0xa3];
    let make = |seal: &[u8], which: &[u8], limit: u64, to: &[u8]| compile(&silverc, &contracts, "inheritance.sil", "Inheritance",
        json!([int(ENDS), bytes_arg(which), bytes_arg(seal), int(limit), bytes_arg(&versioned(to)), int(DAY)]));
    let (redeem, made) = make(&shown.seal(), &which, LIMIT, &trusted);
    let tag = |name: &str| hex::decode(made[name].as_str().unwrap()).unwrap();
    let (beacon, beacon_tags) = compile(&silverc, &contracts, "inheritance_beacon.sil", "InheritanceBeacon", json!([bytes_arg(&versioned(&trusted))]));
    let (marker, marker_tags) = compile(&silverc, &contracts, "inheritance_marker.sil", "InheritanceMarker", json!([bytes_arg(&shown.seal()), bytes_arg(&[3u8])]));
    let take = hex::decode(beacon_tags["take"].as_str().unwrap()).unwrap();
    assert_eq!(beacon_tags["take"], marker_tags["take"], "one tag for both");
    let tags = Tags { check_in: tag("checkIn"), claim: tag("claim"), end: tag("end"), take };
    assert!(redeem.windows(32).all(|w| w != x(&owner) && w != x(&backup)), "no key of the owner's in the vault's script");
    println!("{} bytes; tags {} {} {}", redeem.len(), hex::encode(&tags.check_in), hex::encode(&tags.claim), hex::encode(&tags.end));

    let mut failed = 0;
    let mut count = 0;
    let mut check = |name: &str, ok: bool, result: Result<(), String>| {
        count += 1;
        let good = result.is_ok() == ok;
        if !good { failed += 1 }
        println!("{} {name}: {}", if good { "ok  " } else { "FAIL" }, result.err().unwrap_or("passes".into()));
    };

    // K's own signed transactions, as they would reach a node (InheritanceSelfTest)
    if let Some(path) = std::env::args().nth(2) {
        let k: Value = serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap();
        for case in k["cases"].as_array().unwrap() {
            let inputs = case["inputs"].as_array().unwrap();
            let tx = Transaction::new(0,
                inputs.iter().map(|i| TransactionInput {
                    previous_outpoint: TransactionOutpoint { transaction_id: i["txId"].as_str().unwrap().parse().unwrap(), index: i["index"].as_u64().unwrap() as u32 },
                    signature_script: hexed(&i["signatureScript"]), sequence: i["sequence"].as_u64().unwrap(),
                    compute_commit: SigopCount(i["sigOps"].as_u64().unwrap() as u8).into() }).collect(),
                case["outputs"].as_array().unwrap().iter().map(|o| TransactionOutput { value: o["value"].as_u64().unwrap(),
                    script_public_key: ScriptPublicKey::from_vec(0, hexed(&o["script"])), covenant: None }).collect(),
                case["lockTime"].as_u64().unwrap(), Default::default(), 0, hexed(&case["payload"]));
            assert_eq!(tx.id().to_string(), case["id"].as_str().unwrap(), "transaction id");
            let entries = inputs.iter().map(|i| UtxoEntry::new(i["amount"].as_u64().unwrap(), ScriptPublicKey::from_vec(0, hexed(&i["script"])), 1, false, None)).collect();
            check(&format!("K: {}", case["name"].as_str().unwrap()), true, run(&tx, entries));
        }
    }

    let coin_on = |day: u64, kas: u64, entry: Entry| { let r = on_day(&redeem, day); Coin { amount: kas * KAS, script: p2sh(&r), redeem: r, entry } };
    let coin = |kas: u64, entry: Entry| coin_on(ENDS, kas, entry);
    let on = |day: u64| p2sh(&on_day(&redeem, day));
    let fee = 1_000_000;
    // half a year before it ends
    let today = ENDS - 180;
    let now = today * DAY + 5 * 3_600_000;
    let until = today + LIMIT;
    let t = |key: &secp256k1::Keypair, time: u64, coins: &[Coin], outputs: &[(u64, Vec<u8>)]| attempt(&tags, &shown, &[], key, time, 0, coins, outputs);

    // checking in
    let ci = || Entry::CheckIn(today);
    check("check in: the limit again from today", true, t(&owner, now, &[coin(100, ci())], &[(100 * KAS - fee, on(until))]));
    check("check in, the most fee", true, t(&owner, now, &[coin(100, ci())], &[(100 * KAS - MAX_OWNER_FEE, on(until))]));
    for n in 2..=8 {
        let coins: Vec<Coin> = (0..n).map(|_| coin(10, ci())).collect();
        check(&format!("check in, {n} coins into one"), true, t(&owner, now, &coins, &[(10 * n * KAS - fee, on(until))]));
    }
    check("check in, coins that end on different days into one", true,
          t(&owner, now, &[coin(50, ci()), coin_on(ENDS - 40, 20, ci()), coin_on(today + 1, 5, ci())], &[(75 * KAS - fee, on(until))]));
    check("check in late, before anyone claimed", true, t(&owner, (ENDS + 9) * DAY, &[coin(100, Entry::CheckIn(ENDS + 9))], &[(100 * KAS - fee, on(ENDS + 9 + LIMIT))]));
    let nine: Vec<Coin> = (0..9).map(|_| coin(10, ci())).collect();
    check("check in, 9 coins", false, t(&owner, now, &nine, &[(90 * KAS - fee, on(until))]));
    check("check in, the thief's key", false, t(&thief, now, &[coin(100, ci())], &[(100 * KAS - fee, on(until))]));
    check("check in, to the thief", false, t(&owner, now, &[coin(100, ci())], &[(100 * KAS - fee, thief_spk.clone())]));
    check("check in, part to the thief", false, t(&owner, now, &[coin(100, ci())], &[(60 * KAS, on(until)), (40 * KAS - fee, thief_spk.clone())]));
    check("check in, burned as a fee", false, t(&owner, now, &[coin(100, ci())], &[(100 * KAS - MAX_OWNER_FEE - 1, on(until))]));
    check("check in, two coins, one burned", false, t(&owner, now, &[coin(50, ci()), coin(50, ci())], &[(50 * KAS - fee, on(until))]));
    check("check in, a day later than the limit", false, t(&owner, now, &[coin(100, ci())], &[(100 * KAS - fee, on(until + 1))]));
    check("check in, a day sooner than the limit", false, t(&owner, now, &[coin(100, ci())], &[(100 * KAS - fee, on(until - 1))]));
    check("check in, the date left as it was", false, t(&owner, now, &[coin(100, ci())], &[(100 * KAS - fee, on(ENDS))]));
    check("check in, as if it were next year (locked further than the limit)", false,
          t(&owner, now, &[coin(100, Entry::CheckIn(today + 365))], &[(100 * KAS - fee, on(today + 365 + LIMIT))]));
    check("check in, an old day: the date brought forward", false,
          t(&owner, now, &[coin(100, Entry::CheckIn(today - 300))], &[(100 * KAS - fee, on(today - 300 + LIMIT))]));
    check("check in, an old day that leaves the date where it is", false,
          t(&owner, now, &[coin(100, Entry::CheckIn(ENDS - LIMIT))], &[(100 * KAS - fee, on(ENDS))]));
    check("check in, with no lock time", false, t(&owner, 0, &[coin(100, ci())], &[(100 * KAS - fee, on(until))]));
    check("check in, the lock time turned off", false, attempt(&tags, &shown, &[], &owner, now, u64::MAX, &[coin(100, ci())], &[(100 * KAS - fee, on(until))]));
    let into = |name: &str, other: &[u8]| (format!("check in, into a vault {name}"), p2sh(&on_day(other, until)));
    let mut sealed = |change: Shown| make(&change.seal(), &which, LIMIT, &trusted).0;
    let others = [
        into("left to the thief", &make(&shown.seal(), &which, LIMIT, &thief_spk).0),
        into("that resets to the thief", &sealed(Shown { reset: versioned(&thief_spk), ..shown.clone() })),
        into("with the thief's key", &sealed(Shown { owner: x(&thief), ..shown.clone() })),
        into("with a longer limit", &make(&shown.seal(), &which, 3_650, &trusted).0),
        into("of another number", &make(&shown.seal(), &[0xa1, 0xa2, 0xa4], LIMIT, &trusted).0),
    ];
    for (name, script) in others {
        check(&name, false, t(&owner, now, &[coin(100, ci())], &[(100 * KAS - fee, script)]));
    }
    // what's shown has to be what the seal hides
    let lies = [("the thief's key as the owner's", Shown { owner: x(&thief), ..shown.clone() }), ("another Reset Address", Shown { reset: versioned(&thief_spk), ..shown.clone() }),
                ("another backup key", Shown { backup: x(&thief), ..shown.clone() })];
    for (name, lie) in &lies {
        for key in [&owner, &thief] {
            check(&format!("check in, {name} shown"), false, attempt(&tags, lie, &[], key, now, 0, &[coin(100, ci())], &[(100 * KAS - fee, on(until))]));
            check(&format!("end early, {name} shown"), false, attempt(&tags, lie, &[], key, 0, 0, &[coin(100, Entry::End)], &[(100 * KAS - fee, reset.clone())]));
            check(&format!("end early, {name} shown, to the thief"), false, attempt(&tags, lie, &[], key, 0, 0, &[coin(100, Entry::End)], &[(100 * KAS - fee, thief_spk.clone())]));
        }
    }

    // claiming, once its day has come: nobody's key
    let over = ENDS * DAY;
    check("claim, the moment its day comes", true, t(&thief, over, &[coin(100, Entry::Claim)], &[(100 * KAS - fee, trusted.clone())]));
    check("claim, years later", true, t(&thief, (ENDS + 2_000) * DAY, &[coin(100, Entry::Claim)], &[(100 * KAS - MAX_FEE, trusted.clone())]));
    check("claim, a millisecond too soon", false, t(&thief, over - 1, &[coin(100, Entry::Claim)], &[(100 * KAS - fee, trusted.clone())]));
    check("claim, too soon with the owner's key", false, t(&owner, now, &[coin(100, Entry::Claim)], &[(100 * KAS - fee, trusted.clone())]));
    check("claim, with no lock time", false, t(&thief, 0, &[coin(100, Entry::Claim)], &[(100 * KAS - fee, trusted.clone())]));
    check("claim, a lock time in blocks", false, t(&thief, 499_999_999_999, &[coin(100, Entry::Claim)], &[(100 * KAS - fee, trusted.clone())]));
    check("claim, the lock time turned off", false, attempt(&tags, &shown, &[], &thief, over, u64::MAX, &[coin(100, Entry::Claim)], &[(100 * KAS - fee, trusted.clone())]));
    check("claim, to the thief", false, t(&thief, over, &[coin(100, Entry::Claim)], &[(100 * KAS - fee, thief_spk.clone())]));
    check("claim, to the Reset Address", false, t(&thief, over, &[coin(100, Entry::Claim)], &[(100 * KAS - fee, reset.clone())]));
    check("claim, part to the thief", false, t(&thief, over, &[coin(100, Entry::Claim)], &[(50 * KAS, trusted.clone()), (50 * KAS - fee, thief_spk.clone())]));
    check("claim, burned as a fee", false, t(&thief, over, &[coin(100, Entry::Claim)], &[(100 * KAS - MAX_FEE - 1, trusted.clone())]));
    let free = |kas: u64| Coin { amount: kas * KAS, script: p2sh(&[0x51]), redeem: vec![0x51], entry: Entry::Free };
    check("claim pushed by a stranger, what's under the most fee theirs", true,
          t(&thief, over, &[coin(100, Entry::Claim), free(5)], &[(100 * KAS - MAX_FEE, trusted.clone()), (5 * KAS + MAX_FEE - fee, thief_spk.clone())]));
    check("claim pushed by a stranger who keeps more", false,
          t(&thief, over, &[coin(100, Entry::Claim), free(5)], &[(100 * KAS - MAX_FEE - 1, trusted.clone()), (5 * KAS + MAX_FEE, thief_spk.clone())]));
    check("two claimed at once, each paid", true, t(&thief, over, &[coin(100, Entry::Claim), coin(7, Entry::Claim)], &[(100 * KAS - fee, trusted.clone()), (7 * KAS - fee, trusted.clone())]));
    check("two claimed at once, one kept", false, t(&thief, over, &[coin(100, Entry::Claim), coin(100, Entry::Claim)], &[(100 * KAS - fee, trusted.clone()), (100 * KAS - fee, thief_spk.clone())]));
    check("two claimed as one", false, t(&thief, over, &[coin(100, Entry::Claim), coin(100, Entry::Claim)], &[(200 * KAS - fee, trusted.clone())]));
    check("one that's over claimed beside one that isn't", false,
          t(&thief, over, &[coin(100, Entry::Claim), coin_on(ENDS + 1, 7, Entry::Claim)], &[(100 * KAS - fee, trusted.clone()), (7 * KAS - fee, trusted.clone())]));

    // ending it early: the owner's key, to the Reset Address only
    let e = |key: &secp256k1::Keypair, coins: &[Coin], outputs: &[(u64, Vec<u8>)]| t(key, 0, coins, outputs);
    check("end early, to the Reset Address", true, e(&owner, &[coin(100, Entry::End)], &[(100 * KAS - fee, reset.clone())]));
    check("end early, the most fee", true, e(&owner, &[coin(100, Entry::End)], &[(100 * KAS - MAX_OWNER_FEE, reset.clone())]));
    check("end early, coins of different days", true, e(&owner, &[coin(100, Entry::End), coin_on(ENDS + 30, 3, Entry::End)], &[(103 * KAS - fee, reset.clone())]));
    check("end after its day, not claimed yet", true, t(&owner, (ENDS + 1) * DAY, &[coin(100, Entry::End)], &[(100 * KAS - fee, reset.clone())]));
    for n in 2..=8 {
        let coins: Vec<Coin> = (0..n).map(|_| coin(10, Entry::End)).collect();
        check(&format!("end early, {n} coins"), true, e(&owner, &coins, &[(10 * n * KAS - fee, reset.clone())]));
    }
    let nine: Vec<Coin> = (0..9).map(|_| coin(10, Entry::End)).collect();
    check("end early, 9 coins", false, e(&owner, &nine, &[(90 * KAS - fee, reset.clone())]));
    check("end early, the thief's key", false, e(&thief, &[coin(100, Entry::End)], &[(100 * KAS - fee, reset.clone())]));
    check("end early, to the thief with the owner's key", false, e(&owner, &[coin(100, Entry::End)], &[(100 * KAS - fee, thief_spk.clone())]));
    check("end early, to the Trusted Address", false, e(&owner, &[coin(100, Entry::End)], &[(100 * KAS - fee, trusted.clone())]));
    check("end early, to the owner's own address", false, e(&owner, &[coin(100, Entry::End)], &[(100 * KAS - fee, pay_to_key(&x(&owner)))]));
    check("end early, part to the thief", false, e(&owner, &[coin(100, Entry::End)], &[(1 * KAS, reset.clone()), (99 * KAS - fee, thief_spk.clone())]));
    check("end early, burned as a fee", false, e(&owner, &[coin(100, Entry::End)], &[(100 * KAS - MAX_OWNER_FEE - 1, reset.clone())]));
    // what was added on 2026-12-16
    check("claim, an owner's fee", false, t(&thief, over, &[coin(100, Entry::Claim)], &[(100 * KAS - MAX_OWNER_FEE, trusted.clone())]));
    check("a later version: check in", false, at_version(1, || t(&owner, now, &[coin(100, ci())], &[(100 * KAS - fee, on(until))])));
    check("a later version: end early", true, at_version(1, || e(&owner, &[coin(100, Entry::End)], &[(100 * KAS - fee, reset.clone())])));
    check("tied to a contract: claim", false, bound(|| t(&thief, over, &[coin(100, Entry::Claim)], &[(100 * KAS - fee, trusted.clone())])));
    check("tied to a contract: check in", false, bound(|| t(&owner, now, &[coin(100, ci())], &[(100 * KAS - fee, on(until))])));
    check("tied to a contract: end early", false, bound(|| e(&owner, &[coin(100, Entry::End)], &[(100 * KAS - fee, reset.clone())])));
    check("a later version: claim alone", true, at_version(1, || t(&thief, over, &[coin(100, Entry::Claim)], &[(100 * KAS - fee, trusted.clone())])));
    check("a later version: claim beside another output", false, at_version(1, || t(&thief, over, &[coin(100, Entry::Claim), free(5)], &[(100 * KAS - fee, trusted.clone()), (5 * KAS, thief_spk.clone())])));
    check("end early, two coins, one burned", false, e(&owner, &[coin(50, Entry::End), coin(50, Entry::End)], &[(50 * KAS - fee, reset.clone())]));
    // another vault of someone else's beside it, each signed by one key only
    let (theirs, _) = make(&Shown { owner: x(&other_owner), ..shown.clone() }.seal(), &which, LIMIT, &trusted);
    check("another owner's vault ended with it", false,
          e(&owner, &[coin(50, Entry::End), Coin { amount: 50 * KAS, script: p2sh(&theirs), redeem: theirs.clone(), entry: Entry::End }], &[(100 * KAS - fee, reset.clone())]));
    // two ways at once over one output
    check("one checked in, one ended, one output", false, t(&owner, now, &[coin(50, ci()), coin(50, Entry::End)], &[(100 * KAS - fee, on(until))]));
    check("one claimed, one checked in, one output", false, t(&owner, over, &[coin(50, Entry::Claim), coin_on(ENDS + 1, 50, Entry::CheckIn(ENDS))], &[(100 * KAS - fee, trusted.clone())]));

    // what tells the one it's left to: eight coins at the Trusted Address's own beacon, back to who left them only
    const BASE: u64 = 45_000_000;
    let part = |seal: &[u8], i: usize| BASE + (seal[3 * i] as u64 | (seal[3 * i + 1] as u64) << 8 | (seal[3 * i + 2] as u64) << 16);
    let beacon_coin = |amount: u64| Coin { amount, script: p2sh(&beacon), redeem: beacon.clone(), entry: Entry::Take };
    let parts = |seal: &[u8]| (0..8).map(|i| beacon_coin(part(seal, i))).collect::<Vec<Coin>>();
    let own = [5u64, 5, 5, 5, 9, 9, 9, 9];
    let sum = |coins: &[Coin]| coins.iter().map(|c| c.amount).sum::<u64>();
    let seal = shown.seal();
    let all = sum(&parts(&seal));
    let b = |shown: &Shown, ids: &[u64], key: &secp256k1::Keypair, coins: &[Coin]| { let total = sum(coins); attempt(&tags, shown, ids, key, 0, 0, coins, &[(total - fee, friend_of(&total))]) };
    check("beacon, taken back by who left it", true, b(&shown, &own, &backup, &parts(&seal)));
    check("beacon, anywhere they like", true, attempt(&tags, &shown, &own, &backup, 0, 0, &parts(&seal), &[(all / 2, reset.clone()), (all / 2 - fee, pay_to(0x31))]));
    check("beacon, the owner's key", false, b(&shown, &own, &owner, &parts(&seal)));
    check("beacon, the thief's key", false, b(&shown, &own, &thief, &parts(&seal)));
    check("beacon, the thief's own seal shown", false, b(&Shown { backup: x(&thief), ..shown.clone() }, &own, &thief, &parts(&seal)));
    let hers = Shown { owner: x(&thief), backup: x(&thief), reset: versioned(&thief_spk) };
    check("beacon, the thief's own coins are the thief's", true, b(&hers, &own, &thief, &parts(&hers.seal())));
    // half of each: never enough
    let mut half = parts(&hers.seal());
    half.truncate(4);
    half.extend(parts(&seal).into_iter().skip(4));
    check("beacon, the thief's first half with the owner's second", false, b(&hers, &own, &thief, &half));
    for at in 0..8 {
        let mut mixed = parts(&hers.seal());
        mixed[at] = beacon_coin(part(&seal, at));
        check(&format!("beacon, the owner's coin {at} among the thief's"), false, b(&hers, &own, &thief, &mixed));
    }
    // a coin the thief fits their seal to still has to come from their transaction
    check("beacon, a coin of another transaction in it", false, b(&shown, &[5, 5, 7, 5, 9, 9, 9, 9], &backup, &parts(&seal)));
    check("beacon, a coin of another transaction in its second half", false, b(&shown, &[5, 5, 5, 5, 9, 9, 9, 7], &backup, &parts(&seal)));
    let mut swapped = parts(&seal);
    swapped.swap(0, 1);
    check("beacon, two swapped round", false, b(&shown, &own, &backup, &swapped));
    let mut seven = parts(&seal);
    seven.truncate(7);
    check("beacon, seven of them", false, b(&shown, &own, &backup, &seven));
    let mut more = parts(&seal);
    more.push(free(3));
    check("beacon, with a coin of their own after it", true, b(&shown, &own, &backup, &more));
    let mut small = parts(&seal);
    small[2] = beacon_coin(BASE - 1);
    check("beacon, a coin below a part's least", false, b(&shown, &own, &backup, &small));
    let (elsewhere, _) = compile(&silverc, &contracts, "inheritance_beacon.sil", "InheritanceBeacon", json!([bytes_arg(&versioned(&thief_spk))]));
    let mut other = parts(&seal);
    other[3] = Coin { amount: part(&seal, 3), script: p2sh(&elsewhere), redeem: elsewhere.clone(), entry: Entry::Take };
    check("beacon, one of another address's", false, b(&shown, &own, &backup, &other));
    // and one coin a vault
    let m = |key: &secp256k1::Keypair, shown: &Shown| attempt(&tags, shown, &[], key, 0, 0, &[Coin { amount: KAS, script: p2sh(&marker), redeem: marker.clone(), entry: Entry::Take }], &[(KAS - fee, reset.clone())]);
    check("marker, taken back by who left it", true, m(&backup, &shown));
    check("marker, the owner's key", false, m(&owner, &shown));
    check("marker, the thief's key", false, m(&thief, &shown));
    check("marker, the thief's own seal shown", false, m(&thief, &Shown { backup: x(&thief), ..shown.clone() }));

    // testnet's vaults of a few minutes: the same contract, counting in minutes
    const MINUTE: u64 = 60_000;
    let ends = 29_780_000u64;
    let (quick, quick_tags) = compile(&silverc, &contracts, "inheritance.sil", "Inheritance",
        json!([int(ends), bytes_arg(&which), bytes_arg(&shown.seal()), int(8), bytes_arg(&versioned(&trusted)), int(MINUTE)]));
    assert_eq!((&quick_tags["checkIn"], &quick_tags["claim"], &quick_tags["end"]), (&made["checkIn"], &made["claim"], &made["end"]), "the same tags");
    let q = |at: u64, entry: Entry| { let r = on_day(&quick, at); Coin { amount: 5 * KAS, script: p2sh(&r), redeem: r, entry } };
    let to = |at: u64| p2sh(&on_day(&quick, at));
    let minute = ends - 4;
    check("minutes: check in", true, t(&owner, minute * MINUTE, &[q(ends, Entry::CheckIn(minute))], &[(5 * KAS - fee, to(minute + 8))]));
    check("minutes: check in, two that end apart", true, t(&owner, minute * MINUTE, &[q(ends, Entry::CheckIn(minute)), q(ends - 3, Entry::CheckIn(minute))], &[(10 * KAS - fee, to(minute + 8))]));
    check("minutes: check in, a minute not here yet", false, t(&owner, minute * MINUTE, &[q(ends, Entry::CheckIn(minute + 1))], &[(5 * KAS - fee, to(minute + 9))]));
    check("minutes: check in, later than the limit", false, t(&owner, minute * MINUTE, &[q(ends, Entry::CheckIn(minute))], &[(5 * KAS - fee, to(minute + 9))]));
    check("minutes: check in, the thief's key", false, t(&thief, minute * MINUTE, &[q(ends, Entry::CheckIn(minute))], &[(5 * KAS - fee, to(minute + 8))]));
    check("minutes: check in, out to the thief", false, t(&owner, minute * MINUTE, &[q(ends, Entry::CheckIn(minute))], &[(5 * KAS - fee, thief_spk.clone())]));
    check("minutes: claim", true, t(&thief, ends * MINUTE, &[q(ends, Entry::Claim)], &[(5 * KAS - fee, trusted.clone())]));
    check("minutes: claim, a millisecond early", false, t(&thief, ends * MINUTE - 1, &[q(ends, Entry::Claim)], &[(5 * KAS - fee, trusted.clone())]));
    check("minutes: claim, to the thief", false, t(&thief, ends * MINUTE, &[q(ends, Entry::Claim)], &[(5 * KAS - fee, thief_spk.clone())]));
    check("minutes: end early", true, t(&owner, 0, &[q(ends, Entry::End)], &[(5 * KAS - fee, reset.clone())]));
    check("minutes: end early, to the thief", false, t(&owner, 0, &[q(ends, Entry::End)], &[(5 * KAS - fee, thief_spk.clone())]));
    // and a real one never counts in them
    check("days: claim, at its day's number in minutes", false, t(&thief, ENDS * MINUTE + 600_000_000_000, &[coin(100, Entry::Claim)], &[(100 * KAS - fee, trusted.clone())]));

    println!("{} of {count} as they should be", count - failed);
    std::process::exit(if failed == 0 { 0 } else { 1 });
}
