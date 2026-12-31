// Runs the Vault (contracts/vault.sil, vault_hold.sil) through Kaspa's own script engine, with the limits consensus sets:
//   cargo run --release -- <silverc> [K's JSON]
// It compiles both contracts with silverc for test keys, then puts through every transaction K makes, which must pass,
// and everything someone holding a key could try, signed properly each time, which must fail: a thief with the
// account's words or a key a spend has shown, a quantum computer, and the recovery key used anywhere but the Safe
// Address. With K's JSON (VaultSelfTest) its own signed transactions are run too.

use kaspa_consensus_core::hashing::sighash::{calc_schnorr_signature_hash, SigHashReusedValuesUnsync};
use kaspa_consensus_core::hashing::sighash_type::SIG_HASH_ALL;
use kaspa_consensus_core::mass::SigopCount;
use kaspa_consensus_core::tx::*;
use kaspa_txscript::{caches::Cache, get_sig_op_count_upper_bound, EngineCtx, EngineFlags, TxScriptEngine};
use serde_json::{json, Value};
use std::path::{Path, PathBuf};
use std::process::Command;

const KAS: u64 = 100_000_000;
const MAX_FEE: u64 = 10_000_000;
/// What leaves the vault for good may pay this much.
const MAX_EXIT_FEE: u64 = 100_000_000;
/// But an escape, which the account's words alone can send: a hundredth of what moves, at least MAX_FEE, never over 1 KAS (2026-12-31).
fn escape_fee(total: u64) -> u64 { (total / 100).clamp(MAX_FEE, MAX_EXIT_FEE) }
/// The secret beside the Trusted Address in its hash.
const SECRET: [u8; 32] = [0x5a; 32];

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

fn trusted_hash(script: &[u8]) -> [u8; 32] {
    blake(&[&SECRET[..], &versioned(script)].concat())
}
/// One day, in DAA score.
const WAIT: u64 = 864_000;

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

/// A script number as a signature script must push it: the fewest bytes.
fn push_num(n: i64) -> Vec<u8> {
    match n {
        0 => vec![0x00],
        1..=16 => vec![0x50 + n as u8],
        -1 => vec![0x4f],
        _ => {
            let mut rest = n.unsigned_abs();
            let mut b = vec![];
            while rest > 0 {
                b.push((rest & 0xff) as u8);
                rest >>= 8;
            }
            if b.last().unwrap() & 0x80 != 0 {
                b.push(if n < 0 { 0x80 } else { 0 });
            } else if n < 0 {
                *b.last_mut().unwrap() |= 0x80;
            }
            push(&b)
        }
    }
}

/// The hold's tree of later rules (vault_hold.sil's `back`): 1,024 leaves, each the BLAKE2b of a later rule's script (version and
/// all) or 32 zero bytes, each node the BLAKE2b of its two children, left first. Every level, the leaves first.
fn tree(leaves: &[(usize, Vec<u8>)]) -> Vec<Vec<[u8; 32]>> {
    let mut level = vec![[0u8; 32]; 1024];
    for (at, script) in leaves {
        level[*at] = blake(&versioned(script));
    }
    let mut levels = vec![level];
    while levels.last().unwrap().len() > 1 {
        let made = levels.last().unwrap().chunks(2).map(|p| blake(&[p[0], p[1]].concat())).collect();
        levels.push(made);
    }
    levels
}

/// The ten siblings from leaf `place` up.
fn path_in(levels: &[Vec<[u8; 32]>], place: usize) -> Vec<u8> {
    (0..10).flat_map(|l| levels[l][(place >> l) ^ 1]).collect()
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
    sequence: u64,
}

#[derive(Clone, PartialEq)]
enum Entry {
    /// The vault: on hold, or moved to the next rule.
    Start,
    /// The vault: everything to the Safe Address, by the recovery key.
    Recover,
    /// The hold: to who it was started for, after the wait; the proof shown.
    Send(Vec<u8>),
    /// The hold: the same at once, by the recovery key.
    Hurry(Vec<u8>),
    /// The hold: to a later rule of the vault, by the owner's key: the leaf's place and the path up the tree.
    Back(i64, Vec<u8>),
    /// The hold: to the Safe Address, by the recovery key.
    Cancel,
    /// The vault or the hold: everything to the Trusted Address, by the owner's key (a lost Recovery Phrase). On the Safe
    /// Address, by the account's escape key.
    Escape,
    /// The same with another secret.
    EscapeWith([u8; 32]),
    /// The Safe Address: anywhere, by the Recovery Phrase's safe key.
    SafeSpend,
}

struct Tags {
    start: Vec<u8>,
    recover: Vec<u8>,
    send: Vec<u8>,
    hurry: Vec<u8>,
    back: Vec<u8>,
    cancel: Vec<u8>,
    escape: Vec<u8>,
    safe_spend: Vec<u8>,
}

/// Signs properly with `key` for every coin, then runs it.
fn attempt(tags: &Tags, key: &secp256k1::Keypair, entry: Entry, redeem: &[u8], coins: &[Coin], outputs: &[(u64, Vec<u8>)]) -> Result<(), String> {
    attempt_from(tags, key, entry, redeem, coins, outputs, None)
}

/// `from`: the transaction the first coin came from (a start), for what proves who it's for.
fn attempt_from(tags: &Tags, key: &secp256k1::Keypair, entry: Entry, redeem: &[u8], coins: &[Coin], outputs: &[(u64, Vec<u8>)], from: Option<&Transaction>) -> Result<(), String> {
    let inputs = coins
        .iter()
        .enumerate()
        .map(|(i, c)| TransactionInput {
            previous_outpoint: TransactionOutpoint {
                transaction_id: match from { Some(tx) if i == 0 => tx.id(), _ => format!("{:064x}", i + 1).parse().unwrap() },
                index: 0,
            },
            signature_script: vec![],
            sequence: c.sequence,
            // Put Back's ten hashes need two signature operations' worth of script units, as K declares
            compute_commit: SigopCount(if matches!(entry, Entry::Back(..)) { 2 } else { 1 }).into(),
        })
        .collect();
    let outputs = outputs
        .iter()
        .map(|(value, script)| TransactionOutput { value: *value, script_public_key: ScriptPublicKey::from_vec(0, script.clone()), covenant: None })
        .collect();
    let entries: Vec<UtxoEntry> =
        coins.iter().map(|c| UtxoEntry::new(c.amount, ScriptPublicKey::from_vec(0, c.script.clone()), 1, false, None)).collect();
    let mut tx = Transaction::new(VERSION.get(), inputs, outputs, 0, Default::default(), 0, vec![]);
    tie(&mut tx);
    let unsigned = tx.clone();
    let populated = PopulatedTransaction::new(&unsigned, entries.clone());
    let reused = SigHashReusedValuesUnsync::new();
    let xonly = key.x_only_public_key().0.serialize();
    for i in 0..coins.len() {
        let hash = calc_schnorr_signature_hash(&populated, i, SIG_HASH_ALL, &reused);
        let message = secp256k1::Message::from_digest_slice(&hash.as_bytes()).unwrap();
        let signature = [&key.sign_schnorr(message).as_ref()[..], &[1]].concat();
        tx.inputs[i].signature_script = match &entry {
            Entry::Start => [push(&signature), push(&tags.start), push(redeem)].concat(),
            Entry::Recover => [push(&xonly), push(&signature), push(&tags.recover), push(redeem)].concat(),
            Entry::Send(proof) => [push(proof), push(&tags.send), push(redeem)].concat(),
            Entry::Hurry(proof) => [push(proof), push(&xonly), push(&signature), push(&tags.hurry), push(redeem)].concat(),
            Entry::Back(place, path) => [push_num(*place), push(path), push(&signature), push(&tags.back), push(redeem)].concat(),
            Entry::Cancel => [push(&xonly), push(&signature), push(&tags.cancel), push(redeem)].concat(),
            Entry::Escape => [push(&SECRET), push(&signature), push(&tags.escape), push(redeem)].concat(),
            Entry::EscapeWith(secret) => [push(secret), push(&signature), push(&tags.escape), push(redeem)].concat(),
            Entry::SafeSpend => [push(&signature), push(&tags.safe_spend), push(redeem)].concat(),
        };
    }
    let spk = &entries[0].script_public_key;
    let sigops = get_sig_op_count_upper_bound::<PopulatedTransaction, SigHashReusedValuesUnsync>(&tx.inputs[0].signature_script, spk);
    // the vault holds three signature checks (start, recover, escape), the hold four, and each runs one at most; every input declares one, and
    // the engine refuses an input that runs more than it declared
    assert!(sigops <= 4, "at most four signature operations in a script, found {sigops}");
    run(&tx, entries)
}

const PREFIX: &[u8] = b"kvt:2:hold:";

fn le64(n: usize) -> Vec<u8> { (n as u64).to_le_bytes().to_vec() }

/// The starting transaction as its id hashes it (version 0), all but the payload.
fn head_of(tx: &Transaction) -> Vec<u8> {
    let mut b = tx.version.to_le_bytes().to_vec();
    b.extend(le64(tx.inputs.len()));
    for i in &tx.inputs {
        b.extend(i.previous_outpoint.transaction_id.as_bytes());
        b.extend(i.previous_outpoint.index.to_le_bytes());
        b.extend(le64(0));
        b.extend(i.sequence.to_le_bytes());
    }
    b.extend(le64(tx.outputs.len()));
    for o in &tx.outputs {
        b.extend(o.value.to_le_bytes());
        b.extend(o.script_public_key.version().to_le_bytes());
        b.extend(le64(o.script_public_key.script().len()));
        b.extend(o.script_public_key.script());
    }
    b.extend(tx.lock_time.to_le_bytes());
    b.extend(AsRef::<[u8]>::as_ref(&tx.subnetwork_id));
    b.extend(tx.gas.to_le_bytes());
    b.extend(le64(tx.payload.len()));
    b
}

fn main() {
    let silverc = PathBuf::from(std::env::args().nth(1).expect("the silverc binary"));
    let contracts = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../contracts");
    let pair = |bytes: &[u8]| secp256k1::Keypair::from_seckey_slice(secp256k1::SECP256K1, bytes).unwrap();

    let owner = pair(&[0x21; 32]);
    let recovery = pair(&[0x31; 32]);
    let thief = pair(&[0x66; 32]);
    let stranger = pair(&[0x77; 32]);
    let owner_x = owner.x_only_public_key().0.serialize();
    let recovery_x = recovery.x_only_public_key().0.serialize();
    let recovery_hash = blake(&recovery_x);
    // the Trusted Address, picked when the vault is made: a KasSigner's, say
    let trusted = pay_to(0x99);
    // the Safe Address: a script address (contracts/vault_safe.sil) of the Recovery Phrase's second key, never the one
    // that signs cancels and sweeps, and of the account's escape key, which can only send it to the Trusted Address
    let safe_key = pair(&[0x41; 32]);
    let escape_key = pair(&[0x51; 32]);
    let (safe_redeem, safe_tags) = compile(
        &silverc,
        &contracts,
        "vault_safe.sil",
        "VaultSafe",
        json!([bytes_arg(&safe_key.x_only_public_key().0.serialize()), bytes_arg(&escape_key.x_only_public_key().0.serialize()),
               bytes_arg(&trusted_hash(&trusted))]),
    );
    let safe = p2sh(&safe_redeem);
    let recovery_own = pay_to_key(&recovery_x);
    let next = p2sh(&[0x51]);
    // the hold is of rule 3: rule 4 is `next`, rule 700 one the vault moved on to since; nothing at 0 to 3
    let later = p2sh(&[0x52]);
    let levels = tree(&[(4, next.clone()), (700, later.clone()), (999, p2sh(&[0x53]))]);
    let ahead = levels[10][0];
    let to_next = Entry::Back(4, path_in(&levels, 4));
    let to_later = Entry::Back(700, path_in(&levels, 700));

    let (hold_redeem, hold_tags) = compile(
        &silverc,
        &contracts,
        "vault_hold.sil",
        "VaultHold",
        json!([bytes_arg(&recovery_hash), bytes_arg(&versioned(&safe)), { "kind": "int", "value": WAIT },
               bytes_arg(&owner_x), bytes_arg(&trusted_hash(&trusted)), bytes_arg(&ahead)]),
    );
    let hold = p2sh(&hold_redeem);
    let (rule, rule_tags) = compile(
        &silverc,
        &contracts,
        "vault.sil",
        "Vault",
        json!([bytes_arg(&owner_x), bytes_arg(&recovery_hash), bytes_arg(&versioned(&safe)), bytes_arg(&versioned(&next)),
               bytes_arg(&versioned(&hold)), bytes_arg(&trusted_hash(&trusted))]),
    );
    let tag = |tags: &Value, name: &str| hex::decode(tags[name].as_str().unwrap()).unwrap();
    let tags = Tags {
        start: tag(&rule_tags, "start"),
        recover: tag(&rule_tags, "recover"),
        send: tag(&hold_tags, "send"),
        hurry: tag(&hold_tags, "hurry"),
        back: tag(&hold_tags, "back"),
        cancel: tag(&hold_tags, "cancel"),
        escape: tag(&rule_tags, "escape"),
        safe_spend: tag(&safe_tags, "spend"),
    };
    assert_eq!(tag(&hold_tags, "escape"), tags.escape, "one escape tag in the hold");
    assert_eq!(tag(&safe_tags, "escape"), tags.escape, "and in the Safe Address");
    println!("vault {} bytes, hold {} bytes; tags {} {} {} {}", rule.len(), hold_redeem.len(), hex::encode(&tags.start),
             hex::encode(&tags.recover), hex::encode(&tags.send), hex::encode(&tags.cancel));
    if let Some(out) = std::env::args().nth(3) {
        // what K's self-test compares its own scripts with
        let summary = json!({ "rule": hex::encode(&rule), "hold": hex::encode(&hold_redeem),
                              "tags": { "start": hex::encode(&tags.start), "recover": hex::encode(&tags.recover),
                                        "send": hex::encode(&tags.send), "cancel": hex::encode(&tags.cancel) } });
        std::fs::write(out, serde_json::to_vec_pretty(&summary).unwrap()).unwrap();
    }

    let mut failed = 0;
    let mut count = 0;
    let mut check = |name: &str, ok: bool, result: Result<(), String>| {
        count += 1;
        let good = result.is_ok() == ok;
        if !good {
            failed += 1;
        }
        println!("{} {name}: {}", if good { "ok  " } else { "FAIL" }, result.err().unwrap_or("passes".into()));
    };

    // K's own signed transactions, as they would reach a node (VaultSelfTest)
    if let Some(path) = std::env::args().nth(2).filter(|p| p != "-") {
        let k: Value = serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap();
        for case in k["cases"].as_array().unwrap_or(&vec![]) {
            let inputs = case["inputs"].as_array().unwrap();
            let tx = Transaction::new(
                0,
                inputs
                    .iter()
                    .map(|i| TransactionInput {
                        previous_outpoint: TransactionOutpoint {
                            transaction_id: i["txId"].as_str().unwrap().parse().unwrap(),
                            index: i["index"].as_u64().unwrap() as u32,
                        },
                        signature_script: hexed(&i["signatureScript"]),
                        sequence: i["sequence"].as_u64().unwrap(),
                        compute_commit: SigopCount(i["sigOps"].as_u64().unwrap() as u8).into(),
                    })
                    .collect(),
                case["outputs"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .map(|o| TransactionOutput {
                        value: o["value"].as_u64().unwrap(),
                        script_public_key: ScriptPublicKey::from_vec(0, hexed(&o["script"])),
                        covenant: None,
                    })
                    .collect(),
                0,
                Default::default(),
                0,
                hexed(&case["payload"]),
            );
            assert_eq!(tx.id().to_string(), case["id"].as_str().unwrap(), "transaction id");
            let entries = inputs
                .iter()
                .map(|i| UtxoEntry::new(i["amount"].as_u64().unwrap(), ScriptPublicKey::from_vec(0, hexed(&i["script"])), 1, false, None))
                .collect();
            check(&format!("K: {}", case["name"].as_str().unwrap()), true, run(&tx, entries));
        }
    }

    let vault = p2sh(&rule);
    assert_ne!(vault, next, "the next rule is another address");
    let friend = pay_to(0x44);
    let thief_spk = pay_to_key(&thief.x_only_public_key().0.serialize());
    // a start of `n` coins for `who`, whose id and payload say who the hold is for
    let begin = |n: usize, who: &[u8]| {
        let inputs = (0..n).map(|i| TransactionInput {
            previous_outpoint: TransactionOutpoint { transaction_id: format!("{:064x}", i + 700).parse().unwrap(), index: i as u32 },
            signature_script: vec![9; 1200], sequence: 0, compute_commit: SigopCount(1).into() }).collect();
        let pay = |value: u64, script: &Vec<u8>| TransactionOutput { value, script_public_key: ScriptPublicKey::from_vec(0, script.clone()), covenant: None };
        Transaction::new(0, inputs, vec![pay(30 * KAS, &hold), pay(60 * KAS, &next)], 0, Default::default(), 0, [PREFIX, &versioned(who)[..]].concat())
    };
    let begun = begin(1, &friend);
    let begun_thief = begin(2, &thief_spk);
    let proof = head_of(&begun);
    let coin = |kas: u64| Coin { amount: kas * KAS, script: vault.clone(), sequence: 0 };
    let fee = 1_000_000;

    // starting a withdrawal: the owner's key, into a hold or to the next rule
    let s = |key: &secp256k1::Keypair, coins: &[Coin], outputs: &[(u64, Vec<u8>)]| attempt(&tags, key, Entry::Start, &rule, coins, outputs);
    check("start, with the rest to the next rule", true, s(&owner, &[coin(100)], &[(30 * KAS, hold.clone()), (70 * KAS - fee, next.clone())]));
    check("start, everything", true, s(&owner, &[coin(100)], &[(100 * KAS - fee, hold.clone())]));
    check("start, the most fee", true, s(&owner, &[coin(100)], &[(30 * KAS, hold.clone()), (70 * KAS - MAX_FEE, next.clone())]));
    for n in 2..=8 {
        let coins: Vec<Coin> = (0..n).map(|_| coin(10)).collect();
        check(&format!("start, {n} coins"), true, s(&owner, &coins, &[(5 * KAS, hold.clone()), ((10 * n - 5) * KAS - fee, next.clone())]));
        check(&format!("{n} coins moved to the next rule"), true, s(&owner, &coins, &[(10 * n * KAS - fee, next.clone())]));
    }
    let nine: Vec<Coin> = (0..9).map(|_| coin(10)).collect();
    check("start, 9 coins", false, s(&owner, &nine, &[(5 * KAS, hold.clone()), (85 * KAS - fee, next.clone())]));
    check("straight to the thief", false, s(&owner, &[coin(100)], &[(100 * KAS - fee, thief_spk.clone())]));
    check("straight to the one it's for", false, s(&owner, &[coin(100)], &[(100 * KAS - fee, friend.clone())]));
    check("straight to the Safe Address", false, s(&owner, &[coin(100)], &[(100 * KAS - fee, safe.clone())]));
    check("the rest to the thief", false, s(&owner, &[coin(100)], &[(30 * KAS, hold.clone()), (70 * KAS - fee, thief_spk.clone())]));
    check("the rest back to the key that was shown", false, s(&owner, &[coin(100)], &[(30 * KAS, hold.clone()), (70 * KAS - fee, vault.clone())]));
    check("moved, part to the thief", false, s(&owner, &[coin(100)], &[(30 * KAS, next.clone()), (70 * KAS - fee, thief_spk.clone())]));
    check("moved to itself", false, s(&owner, &[coin(100)], &[(100 * KAS - fee, vault.clone())]));
    check("a third output", false, s(&owner, &[coin(100)], &[(30 * KAS, hold.clone()), (30 * KAS, next.clone()), (40 * KAS - fee, thief_spk.clone())]));
    check("two holds", false, s(&owner, &[coin(100)], &[(30 * KAS, hold.clone()), (70 * KAS - fee, hold.clone())]));
    check("the rest burned as a fee", false, s(&owner, &[coin(100)], &[(30 * KAS, hold.clone())]));
    check("a sompi too much fee", false, s(&owner, &[coin(100)], &[(30 * KAS, hold.clone()), (70 * KAS - MAX_FEE - 1, next.clone())]));
    check("moved, burned as a fee", false, s(&owner, &[coin(100)], &[(100 * KAS - MAX_FEE - 1, next.clone())]));
    check("two coins, one burned", false, s(&owner, &[coin(50), coin(50)], &[(50 * KAS - fee, hold.clone())]));
    let changed = |from: &[u8], to: &[u8]| -> Vec<u8> {
        let at = hold_redeem.windows(from.len()).position(|w| w == from).expect("in the hold's script");
        p2sh(&[&hold_redeem[..at], to, &hold_redeem[at + from.len()..]].concat())
    };
    let wait = WAIT.to_le_bytes();
    let wait = push(&wait[..wait.iter().rposition(|b| *b != 0).map_or(0, |at| at + 1)]);
    check("to a hold with no wait", false, s(&owner, &[coin(100)], &[(100 * KAS - fee, changed(&wait, &[0x51]))]));
    check("to a hold that cancels to the thief", false,
          s(&owner, &[coin(100)], &[(100 * KAS - fee, changed(&versioned(&safe), &versioned(&thief_spk)))]));
    check("to a hold the owner's key can cancel", false,
          s(&owner, &[coin(100)], &[(100 * KAS - fee, changed(&recovery_hash, &blake(&owner_x)))]));
    check("to a hold the thief can cancel", false,
          s(&owner, &[coin(100)], &[(100 * KAS - fee, changed(&recovery_hash, &blake(&thief.x_only_public_key().0.serialize())))]));
    check("a coin of the thief's beside it", true, s(&owner, &[coin(100), coin(1)], &[(30 * KAS, hold.clone()), (71 * KAS - fee, next.clone())]));
    check("start, the thief's key", false, s(&thief, &[coin(100)], &[(100 * KAS - fee, hold.clone())]));
    check("start, the recovery key", false, s(&recovery, &[coin(100)], &[(100 * KAS - fee, hold.clone())]));
    // the most someone with the owner's key (the account's words leaked) can do: a hold of their own, which the recovery
    // key cancels, to the Safe Address
    // (the same address as any hold of this rule: only the transaction that started it says it's for the thief)
    check("a hold for the thief, with the owner's key", true,
          attempt(&tags, &owner, Entry::Start, &rule, &[coin(100)], &[(100 * KAS - fee, hold.clone())]));
    let their_coin = |sequence| Coin { amount: 100 * KAS, script: hold.clone(), sequence };
    check("which the recovery key cancels", true, attempt(&tags, &recovery, Entry::Cancel, &hold_redeem, &[their_coin(0)], &[(100 * KAS - fee, safe.clone())]));
    check("which can't leave early", false, attempt_from(&tags, &owner, Entry::Send(head_of(&begun_thief)), &hold_redeem, &[their_coin(WAIT - 1)], &[(100 * KAS - fee, thief_spk.clone())], Some(&begun_thief)));
    check("which the owner's key can't speed up", false, attempt_from(&tags, &owner, Entry::Hurry(head_of(&begun_thief)), &hold_redeem, &[their_coin(0)], &[(100 * KAS - fee, thief_spk.clone())], Some(&begun_thief)));
    check("which the owner's key puts back in the vault", true, attempt_from(&tags, &owner, to_next.clone(), &hold_redeem, &[their_coin(0)], &[(100 * KAS - fee, next.clone())], Some(&begun_thief)));
    check("which the owner's key can't cancel", false, attempt(&tags, &owner, Entry::Cancel, &hold_redeem, &[their_coin(0)], &[(100 * KAS - fee, thief_spk.clone())]));

    // the recovery key on the vault: everything to the Safe Address, at any time
    let r = |key: &secp256k1::Keypair, coins: &[Coin], outputs: &[(u64, Vec<u8>)]| attempt(&tags, key, Entry::Recover, &rule, coins, outputs);
    check("recover, everything to the Safe Address", true, r(&recovery, &[coin(100)], &[(100 * KAS - fee, safe.clone())]));
    check("recover, the most fee", true, r(&recovery, &[coin(100)], &[(100 * KAS - MAX_EXIT_FEE, safe.clone())]));
    for n in 2..=8 {
        let coins: Vec<Coin> = (0..n).map(|_| coin(10)).collect();
        check(&format!("recover, {n} coins"), true, r(&recovery, &coins, &[(10 * n * KAS - fee, safe.clone())]));
    }
    check("recover, 9 coins", false, r(&recovery, &nine, &[(90 * KAS - fee, safe.clone())]));
    check("recover, the owner's key", false, r(&owner, &[coin(100)], &[(100 * KAS - fee, safe.clone())]));
    check("recover, the thief's key", false, r(&thief, &[coin(100)], &[(100 * KAS - fee, safe.clone())]));
    check("recover, to the thief", false, r(&recovery, &[coin(100)], &[(100 * KAS - fee, thief_spk.clone())]));
    check("recover, to the next rule", false, r(&recovery, &[coin(100)], &[(100 * KAS - fee, next.clone())]));
    // a quantum computer that worked the recovery key out from a cancel it saw: it can only push Kaspa to the Safe Address,
    // whose own key is another, hidden behind a hash
    check("recover, to the recovery key's own address", false, r(&recovery, &[coin(100)], &[(100 * KAS - fee, recovery_own.clone())]));
    check("recover, part to the thief", false, r(&recovery, &[coin(100)], &[(60 * KAS, safe.clone()), (40 * KAS - fee, thief_spk.clone())]));
    check("recover, burned as a fee", false, r(&recovery, &[coin(100)], &[(100 * KAS - MAX_EXIT_FEE - 1, safe.clone())]));
    check("recover, two coins, one burned", false, r(&recovery, &[coin(50), coin(50)], &[(50 * KAS - fee, safe.clone())]));
    // someone else's key that hashes differently but signs: still refused
    let wrong_key = attempt(&tags, &stranger, Entry::Recover, &rule, &[coin(100)], &[(100 * KAS - fee, safe.clone())]);
    check("recover, a stranger's key", false, wrong_key);

    // on hold
    let held = |kas: u64, sequence: u64| Coin { amount: kas * KAS, script: hold.clone(), sequence };
    let h = |key: &secp256k1::Keypair, entry: Entry, coins: &[Coin], outputs: &[(u64, Vec<u8>)]| attempt_from(&tags, key, entry, &hold_redeem, coins, outputs, Some(&begun));
    check("send, after the wait", true, h(&recovery, Entry::Send(proof.clone()), &[held(30, WAIT)], &[(30 * KAS - fee, friend.clone())]));
    check("send, by anyone", true, h(&stranger, Entry::Send(proof.clone()), &[held(30, WAIT)], &[(30 * KAS - fee, friend.clone())]));
    check("send, later", true, h(&recovery, Entry::Send(proof.clone()), &[held(30, WAIT + 500_000)], &[(30 * KAS - MAX_FEE, friend.clone())]));
    check("send, one too soon", false, h(&recovery, Entry::Send(proof.clone()), &[held(30, WAIT - 1)], &[(30 * KAS - fee, friend.clone())]));
    check("send, no sequence", false, h(&recovery, Entry::Send(proof.clone()), &[held(30, 0)], &[(30 * KAS - fee, friend.clone())]));
    check("send, the sequence turned off", false, h(&recovery, Entry::Send(proof.clone()), &[held(30, u64::MAX)], &[(30 * KAS - fee, friend.clone())]));
    check("send, the sequence turned off but long enough", false, h(&recovery, Entry::Send(proof.clone()), &[held(30, (1 << 63) | WAIT)], &[(30 * KAS - fee, friend.clone())]));
    check("send, past what's counted", false, h(&recovery, Entry::Send(proof.clone()), &[held(30, 1 << 32)], &[(30 * KAS - fee, friend.clone())]));
    check("send, to the thief", false, h(&recovery, Entry::Send(proof.clone()), &[held(30, WAIT)], &[(30 * KAS - fee, thief_spk.clone())]));
    check("send, part to the thief", false, h(&recovery, Entry::Send(proof.clone()), &[held(30, WAIT)], &[(1 * KAS, friend.clone()), (29 * KAS - fee, thief_spk.clone())]));
    check("send, burned as a fee", false, h(&recovery, Entry::Send(proof.clone()), &[held(30, WAIT)], &[(30 * KAS - MAX_FEE - 1, friend.clone())]));
    check("send, two paying once", false, h(&recovery, Entry::Send(proof.clone()), &[held(30, WAIT), held(30, WAIT)], &[(30 * KAS - fee, friend.clone())]));
    // who it's for is only ever who the starting transaction says
    check("send, the thief's own start shown", false, h(&recovery, Entry::Send(head_of(&begun_thief)), &[held(30, WAIT)], &[(30 * KAS - fee, thief_spk.clone())]));
    check("send, to the friend with the thief's start shown", false, h(&recovery, Entry::Send(head_of(&begun_thief)), &[held(30, WAIT)], &[(30 * KAS - fee, friend.clone())]));
    check("send, the proof cut short", false, h(&recovery, Entry::Send(proof[..proof.len() - 8].to_vec()), &[held(30, WAIT)], &[(30 * KAS - fee, friend.clone())]));
    check("send, the whole transaction shown, the thief after it", false, h(&recovery, Entry::Send([&proof[..], &begun.payload[..]].concat()), &[held(30, WAIT)], &[(30 * KAS - fee, thief_spk.clone())]));
    check("send, nothing shown", false, h(&recovery, Entry::Send(vec![0]), &[held(30, WAIT)], &[(30 * KAS - fee, friend.clone())]));
    let eight = begin(8, &p2sh(&[0x53]));
    check(&format!("send, started from 8 coins for a script address ({} bytes shown)", head_of(&eight).len()), true,
          attempt_from(&tags, &stranger, Entry::Send(head_of(&eight)), &hold_redeem, &[held(30, WAIT)], &[(30 * KAS - fee, p2sh(&[0x53]))], Some(&eight)));
    // anyone may push it through beside coins of their own, for what's under the most fee, and several at once
    let stranger_coin = |kas: u64| Coin { amount: kas * KAS, script: p2sh(&[0x51]), sequence: 0 };
    let many = |from: &[&Transaction], own: Option<Coin>, outs: &[(u64, Vec<u8>)]| {
        let mut inputs: Vec<TransactionInput> = from.iter().map(|f| TransactionInput {
            previous_outpoint: TransactionOutpoint { transaction_id: f.id(), index: 0 },
            signature_script: [push(&head_of(f)), push(&tags.send), push(&hold_redeem)].concat(), sequence: WAIT, compute_commit: SigopCount(1).into() }).collect();
        let mut entries: Vec<UtxoEntry> = from.iter().map(|_| UtxoEntry::new(30 * KAS, ScriptPublicKey::from_vec(0, hold.clone()), 1, false, None)).collect();
        if let Some(own) = own {
            inputs.push(TransactionInput { previous_outpoint: TransactionOutpoint { transaction_id: format!("{:064x}", 99).parse().unwrap(), index: 0 },
                signature_script: push(&[0x51]), sequence: 0, compute_commit: SigopCount(1).into() });
            entries.push(UtxoEntry::new(own.amount, ScriptPublicKey::from_vec(0, own.script), 1, false, None));
        }
        let outputs = outs.iter().map(|(v, s)| TransactionOutput { value: *v, script_public_key: ScriptPublicKey::from_vec(0, s.clone()), covenant: None }).collect();
        run(&Transaction::new(0, inputs, outputs, 0, Default::default(), 0, vec![]), entries)
    };
    let second = pay_to(0x45);
    let other = begin(2, &second);
    check("pushed by a stranger, what's under the most fee theirs", true, many(&[&begun], Some(stranger_coin(5)), &[(30 * KAS - MAX_FEE, friend.clone()), (5 * KAS + MAX_FEE - fee, thief_spk.clone())]));
    check("pushed by a stranger who keeps more", false, many(&[&begun], Some(stranger_coin(5)), &[(30 * KAS - MAX_FEE - 1, friend.clone()), (5 * KAS + MAX_FEE, thief_spk.clone())]));
    check("two pushed at once, each to its own", true, many(&[&begun, &other], None, &[(30 * KAS - fee, friend.clone()), (30 * KAS - fee, second.clone())]));
    check("two pushed at once, one kept", false, many(&[&begun, &other], None, &[(30 * KAS - fee, friend.clone()), (30 * KAS - fee, thief_spk.clone())]));
    check("two pushed at once, swapped round", false, many(&[&begun, &other], None, &[(30 * KAS - fee, second.clone()), (30 * KAS - fee, friend.clone())]));
    check("two for one person, paid once", false, many(&[&begun, &begin(3, &friend)], None, &[(30 * KAS - fee, friend.clone()), (30 * KAS - fee, thief_spk.clone())]));
    // Speed Up: the recovery key, at once, to who it was started for
    let hu = |key: &secp256k1::Keypair, outputs: &[(u64, Vec<u8>)]| h(key, Entry::Hurry(proof.clone()), &[held(30, 0)], outputs);
    check("speed up, at once", true, hu(&recovery, &[(30 * KAS - fee, friend.clone())]));
    check("speed up, after the wait too", true, h(&recovery, Entry::Hurry(proof.clone()), &[held(30, WAIT)], &[(30 * KAS - fee, friend.clone())]));
    check("speed up, the owner's key", false, hu(&owner, &[(30 * KAS - fee, friend.clone())]));
    check("speed up, the thief's key", false, hu(&thief, &[(30 * KAS - fee, friend.clone())]));
    check("speed up, the Safe Address's key", false, hu(&safe_key, &[(30 * KAS - fee, friend.clone())]));
    check("speed up, to the thief", false, hu(&recovery, &[(30 * KAS - fee, thief_spk.clone())]));
    check("speed up, to the recovery key's own address", false, hu(&recovery, &[(30 * KAS - fee, recovery_own.clone())]));
    check("speed up, the thief's start shown", false, h(&recovery, Entry::Hurry(head_of(&begun_thief)), &[held(30, 0)], &[(30 * KAS - fee, thief_spk.clone())]));
    check("speed up, burned as a fee", false, hu(&recovery, &[(30 * KAS - MAX_FEE - 1, friend.clone())]));
    // Put Back in Vault: the owner's key, the account's words alone, to any later rule (2026-12-21)
    let ba = |key: &secp256k1::Keypair, outputs: &[(u64, Vec<u8>)]| h(key, to_next.clone(), &[held(30, 0)], outputs);
    let bat = |entry: Entry, outputs: &[(u64, Vec<u8>)]| h(&owner, entry, &[held(30, 0)], outputs);
    check("back, into the vault's next rule", true, ba(&owner, &[(30 * KAS - fee, next.clone())]));
    check("back, straight to where the vault is now", true, bat(to_later.clone(), &[(30 * KAS - fee, later.clone())]));
    check("back, after the wait too", true, h(&owner, to_later.clone(), &[held(30, WAIT)], &[(30 * KAS - fee, later.clone())]));
    check("back, to the rule it came from", false, bat(Entry::Back(3, path_in(&levels, 3)), &[(30 * KAS - fee, vault.clone())]));
    check("back, to the thief", false, ba(&owner, &[(30 * KAS - fee, thief_spk.clone())]));
    check("back, to the thief with a path of their own", false,
          bat(Entry::Back(5, path_in(&tree(&[(4, next.clone()), (5, thief_spk.clone()), (700, later.clone())]), 5)), &[(30 * KAS - fee, thief_spk.clone())]));
    check("back, to the one it was for", false, ba(&owner, &[(30 * KAS - fee, friend.clone())]));
    check("back, the later rule at the next one's place", false, bat(Entry::Back(4, path_in(&levels, 700)), &[(30 * KAS - fee, later.clone())]));
    check("back, the next rule with the later one's path", false, bat(Entry::Back(4, path_in(&levels, 700)), &[(30 * KAS - fee, next.clone())]));
    check("back, a place past the tree", false, bat(Entry::Back(1028, path_in(&levels, 4)), &[(30 * KAS - fee, next.clone())]));
    check("back, a place under it", false, bat(Entry::Back(-1, path_in(&levels, 1023)), &[(30 * KAS - fee, next.clone())]));
    check("back, a path a node short", false, bat(Entry::Back(4, path_in(&levels, 4)[..288].to_vec()), &[(30 * KAS - fee, next.clone())]));
    check("back, a path a node long", false, bat(Entry::Back(4, [path_in(&levels, 4), vec![0; 32]].concat()), &[(30 * KAS - fee, next.clone())]));
    check("back, an empty leaf's place", false, bat(Entry::Back(5, path_in(&levels, 5)), &[(30 * KAS - fee, next.clone())]));
    check("back, part to the thief", false, ba(&owner, &[(1 * KAS, next.clone()), (29 * KAS - fee, thief_spk.clone())]));
    check("back, burned as a fee", false, ba(&owner, &[(30 * KAS - MAX_FEE - 1, next.clone())]));
    check("back, the recovery key", false, ba(&recovery, &[(30 * KAS - fee, next.clone())]));
    check("back, the thief's key", false, ba(&thief, &[(30 * KAS - fee, next.clone())]));
    check("back, two as one", false, h(&owner, to_next.clone(), &[held(30, 0), held(30, 0)], &[(30 * KAS - fee, next.clone())]));
    check("back on the vault itself", false, attempt(&tags, &owner, to_next.clone(), &rule, &[coin(100)], &[(100 * KAS - fee, next.clone())]));
    check("speed up on the vault itself", false, attempt(&tags, &recovery, Entry::Hurry(proof.clone()), &rule, &[coin(100)], &[(100 * KAS - fee, friend.clone())]));
    check("cancel, at once", true, h(&recovery, Entry::Cancel, &[held(30, 0)], &[(30 * KAS - fee, safe.clone())]));
    check("cancel, after the wait too", true, h(&recovery, Entry::Cancel, &[held(30, WAIT)], &[(30 * KAS - fee, safe.clone())]));
    check("cancel, the owner's key", false, h(&owner, Entry::Cancel, &[held(30, 0)], &[(30 * KAS - fee, safe.clone())]));
    check("cancel, the thief's key", false, h(&thief, Entry::Cancel, &[held(30, 0)], &[(30 * KAS - fee, safe.clone())]));
    check("cancel, to the vault it came from", false, h(&recovery, Entry::Cancel, &[held(30, 0)], &[(30 * KAS - fee, vault.clone())]));
    check("cancel, to the next rule", false, h(&recovery, Entry::Cancel, &[held(30, 0)], &[(30 * KAS - fee, next.clone())]));
    check("cancel, to the thief", false, h(&recovery, Entry::Cancel, &[held(30, 0)], &[(30 * KAS - fee, thief_spk.clone())]));
    check("cancel, to the recovery key's own address", false, h(&recovery, Entry::Cancel, &[held(30, 0)], &[(30 * KAS - fee, recovery_own.clone())]));
    check("cancel, the Safe Address's own key", false, h(&safe_key, Entry::Cancel, &[held(30, 0)], &[(30 * KAS - fee, safe.clone())]));
    check("cancel, to the one it was for", false, h(&recovery, Entry::Cancel, &[held(30, 0)], &[(30 * KAS - fee, friend.clone())]));
    check("cancel, burned as a fee", false, h(&recovery, Entry::Cancel, &[held(30, 0)], &[(30 * KAS - MAX_EXIT_FEE - 1, safe.clone())]));
    check("cancel, part to the thief", false, h(&recovery, Entry::Cancel, &[held(30, 0)], &[(1 * KAS, safe.clone()), (29 * KAS - fee, thief_spk.clone())]));
    check("cancel, two coming back as one", false, h(&recovery, Entry::Cancel, &[held(30, 0), held(30, 0)], &[(30 * KAS - fee, safe.clone())]));
    // the hold's other entry with the vault's tag, and the vault's with the hold's: nothing passes
    check("recover on a hold", false, h(&recovery, Entry::Recover, &[held(30, 0)], &[(30 * KAS - fee, safe.clone())]));
    check("cancel on the vault", false, attempt(&tags, &recovery, Entry::Cancel, &rule, &[coin(100)], &[(100 * KAS - fee, safe.clone())]));
    check("send on the vault, after a day", false, attempt(&tags, &recovery, Entry::Send(proof.clone()), &rule, &[Coin { amount: 100 * KAS, script: vault.clone(), sequence: WAIT }], &[(100 * KAS - fee, friend.clone())]));

    // A lost Recovery Phrase (owner, 2026-12-15): the owner's key takes everything to the Trusted Address, at once, and
    // nowhere else. A thief with the account's words can press it too, and only sends the Kaspa to the owner's Trusted
    // Address.
    let e = |key: &secp256k1::Keypair, coins: &[Coin], outputs: &[(u64, Vec<u8>)]| attempt(&tags, key, Entry::Escape, &rule, coins, outputs);
    check("escape, everything to the Trusted Address", true, e(&owner, &[coin(100)], &[(100 * KAS - fee, trusted.clone())]));
    check("escape, the most fee", true, e(&owner, &[coin(100)], &[(100 * KAS - MAX_EXIT_FEE, trusted.clone())]));
    for kas in [1u64, 5, 10, 11, 25, 60, 99, 100, 101, 250, 5_000] {
        let most = escape_fee(kas * KAS);
        check(&format!("escape, {kas} KAS, the most fee"), true, e(&owner, &[coin(kas)], &[(kas * KAS - most, trusted.clone())]));
        check(&format!("escape, {kas} KAS, one more"), false, e(&owner, &[coin(kas)], &[(kas * KAS - most - 1, trusted.clone())]));
        check(&format!("hold escape, {kas} KAS, the most fee"), true, h(&owner, Entry::Escape, &[held(kas, 0)], &[(kas * KAS - most, trusted.clone())]));
        check(&format!("hold escape, {kas} KAS, one more"), false, h(&owner, Entry::Escape, &[held(kas, 0)], &[(kas * KAS - most - 1, trusted.clone())]));
    }
    // what a small one could lose before: nearly all of it
    check("escape, 1.02 KAS burned", false, e(&owner, &[Coin { amount: 102_000_000, ..coin(1) }], &[(2_000_000, trusted.clone())]));
    check("escape, eight coins, the most fee together", true, e(&owner, &(0..8).map(|_| coin(5)).collect::<Vec<_>>(), &[(40 * KAS - escape_fee(40 * KAS), trusted.clone())]));
    check("escape, eight coins, one more", false, e(&owner, &(0..8).map(|_| coin(5)).collect::<Vec<_>>(), &[(40 * KAS - escape_fee(40 * KAS) - 1, trusted.clone())]));
    for n in 2..=8 {
        let coins: Vec<Coin> = (0..n).map(|_| coin(10)).collect();
        check(&format!("escape, {n} coins"), true, e(&owner, &coins, &[(10 * n * KAS - fee, trusted.clone())]));
    }
    check("escape, 9 coins", false, e(&owner, &nine, &[(90 * KAS - fee, trusted.clone())]));
    check("escape, to the thief", false, e(&owner, &[coin(100)], &[(100 * KAS - fee, thief_spk.clone())]));
    check("escape, to the owner's own address", false, e(&owner, &[coin(100)], &[(100 * KAS - fee, pay_to_key(&owner_x))]));
    check("escape, to the Safe Address", false, e(&owner, &[coin(100)], &[(100 * KAS - fee, safe.clone())]));
    check("escape, to the next rule", false, e(&owner, &[coin(100)], &[(100 * KAS - fee, next.clone())]));
    check("escape, part to the thief", false, e(&owner, &[coin(100)], &[(60 * KAS, trusted.clone()), (40 * KAS - fee, thief_spk.clone())]));
    check("escape, burned as a fee", false, e(&owner, &[coin(100)], &[(100 * KAS - MAX_EXIT_FEE - 1, trusted.clone())]));
    check("escape, two coins, one burned", false, e(&owner, &[coin(50), coin(50)], &[(50 * KAS - fee, trusted.clone())]));
    check("escape, the recovery key", false, e(&recovery, &[coin(100)], &[(100 * KAS - fee, trusted.clone())]));
    check("escape, the thief's key", false, e(&thief, &[coin(100)], &[(100 * KAS - fee, trusted.clone())]));
    check("escape, the escape key of the Safe Address", false, e(&escape_key, &[coin(100)], &[(100 * KAS - fee, trusted.clone())]));
    // on hold: the owner's key sends it to the Trusted Address instead, before it leaves, and after its wait too
    check("hold escape, at once", true, h(&owner, Entry::Escape, &[held(30, 0)], &[(30 * KAS - fee, trusted.clone())]));
    check("hold escape, after the wait", true, h(&owner, Entry::Escape, &[held(30, WAIT)], &[(30 * KAS - fee, trusted.clone())]));
    check("hold escape, a thief's own hold", true,
          attempt(&tags, &owner, Entry::Escape, &hold_redeem, &[their_coin(0)], &[(100 * KAS - fee, trusted.clone())]));
    check("hold escape, to the thief", false, h(&owner, Entry::Escape, &[held(30, 0)], &[(30 * KAS - fee, thief_spk.clone())]));
    check("hold escape, to the one it was for", false, h(&owner, Entry::Escape, &[held(30, 0)], &[(30 * KAS - fee, friend.clone())]));
    check("hold escape, to the Safe Address", false, h(&owner, Entry::Escape, &[held(30, 0)], &[(30 * KAS - fee, safe.clone())]));
    check("hold escape, burned as a fee", false, h(&owner, Entry::Escape, &[held(30, 0)], &[(30 * KAS - escape_fee(30 * KAS) - 1, trusted.clone())]));
    check("hold escape, part to the thief", false, h(&owner, Entry::Escape, &[held(30, 0)], &[(1 * KAS, trusted.clone()), (29 * KAS - fee, thief_spk.clone())]));
    check("hold escape, two coming out as one", false, h(&owner, Entry::Escape, &[held(30, 0), held(30, 0)], &[(30 * KAS - fee, trusted.clone())]));
    check("hold escape, the recovery key", false, h(&recovery, Entry::Escape, &[held(30, 0)], &[(30 * KAS - fee, trusted.clone())]));
    check("hold escape, the thief's key", false, h(&thief, Entry::Escape, &[held(30, 0)], &[(30 * KAS - fee, trusted.clone())]));
    check("hold escape, a stranger's key", false, h(&stranger, Entry::Escape, &[held(30, 0)], &[(30 * KAS - fee, trusted.clone())]));

    // the Safe Address: the Recovery Phrase's safe key anywhere; the account's escape key to the Trusted Address only
    let safe_coin = |kas: u64| Coin { amount: kas * KAS, script: safe.clone(), sequence: 0 };
    let sa = |key: &secp256k1::Keypair, entry: Entry, coins: &[Coin], outputs: &[(u64, Vec<u8>)]| attempt(&tags, key, entry, &safe_redeem, coins, outputs);
    check("safe, moved anywhere by its key", true, sa(&safe_key, Entry::SafeSpend, &[safe_coin(50)], &[(50 * KAS - fee, friend.clone())]));
    check("safe, two outputs by its key", true, sa(&safe_key, Entry::SafeSpend, &[safe_coin(50)], &[(20 * KAS, friend.clone()), (30 * KAS - fee, recovery_own.clone())]));
    check("safe, the escape key can't move it anywhere", false, sa(&escape_key, Entry::SafeSpend, &[safe_coin(50)], &[(50 * KAS - fee, thief_spk.clone())]));
    check("safe, the owner's key", false, sa(&owner, Entry::SafeSpend, &[safe_coin(50)], &[(50 * KAS - fee, thief_spk.clone())]));
    check("safe, the recovery key", false, sa(&recovery, Entry::SafeSpend, &[safe_coin(50)], &[(50 * KAS - fee, thief_spk.clone())]));
    check("safe escape, to the Trusted Address", true, sa(&escape_key, Entry::Escape, &[safe_coin(50)], &[(50 * KAS - fee, trusted.clone())]));
    for n in 2..=8 {
        let coins: Vec<Coin> = (0..n).map(|_| safe_coin(10)).collect();
        check(&format!("safe escape, {n} coins"), true, sa(&escape_key, Entry::Escape, &coins, &[(10 * n * KAS - fee, trusted.clone())]));
    }
    let nine_safe: Vec<Coin> = (0..9).map(|_| safe_coin(10)).collect();
    check("safe escape, 9 coins", false, sa(&escape_key, Entry::Escape, &nine_safe, &[(90 * KAS - fee, trusted.clone())]));
    check("safe escape, to the thief", false, sa(&escape_key, Entry::Escape, &[safe_coin(50)], &[(50 * KAS - fee, thief_spk.clone())]));
    check("safe escape, part to the thief", false, sa(&escape_key, Entry::Escape, &[safe_coin(50)], &[(10 * KAS, trusted.clone()), (40 * KAS - fee, thief_spk.clone())]));
    check("safe escape, burned as a fee", false, sa(&escape_key, Entry::Escape, &[safe_coin(50)], &[(50 * KAS - escape_fee(50 * KAS) - 1, trusted.clone())]));
    check("safe escape, the owner's key", false, sa(&owner, Entry::Escape, &[safe_coin(50)], &[(50 * KAS - fee, trusted.clone())]));
    check("safe escape, the thief's key", false, sa(&thief, Entry::Escape, &[safe_coin(50)], &[(50 * KAS - fee, trusted.clone())]));
    check("safe escape, the safe key itself", false, sa(&safe_key, Entry::Escape, &[safe_coin(50)], &[(50 * KAS - fee, trusted.clone())]));

    // what was added on 2026-12-16
    check("hold escape, the most fee", true, h(&owner, Entry::Escape, &[held(30, 0)], &[(30 * KAS - escape_fee(30 * KAS), trusted.clone())]));
    check("safe escape, the most fee", true, sa(&escape_key, Entry::Escape, &[safe_coin(50)], &[(50 * KAS - escape_fee(50 * KAS), trusted.clone())]));
    check("cancel, the most fee", true, h(&recovery, Entry::Cancel, &[held(30, 0)], &[(30 * KAS - MAX_EXIT_FEE, safe.clone())]));
    check("start, an exit's fee", false, s(&owner, &[coin(100)], &[(100 * KAS - MAX_EXIT_FEE, next.clone())]));
    check("back, an exit's fee", false, ba(&owner, &[(30 * KAS - MAX_EXIT_FEE, next.clone())]));
    check("send, an exit's fee", false, h(&recovery, Entry::Send(proof.clone()), &[held(30, WAIT)], &[(30 * KAS - MAX_EXIT_FEE, friend.clone())]));
    let wrong = [0x5b; 32];
    check("escape, another secret", false, attempt(&tags, &owner, Entry::EscapeWith(wrong), &rule, &[coin(100)], &[(100 * KAS - fee, trusted.clone())]));
    check("hold escape, another secret", false, h(&owner, Entry::EscapeWith(wrong), &[held(30, 0)], &[(30 * KAS - fee, trusted.clone())]));
    check("safe escape, another secret", false, sa(&escape_key, Entry::EscapeWith(wrong), &[safe_coin(50)], &[(50 * KAS - fee, trusted.clone())]));
    check("a later version: start", false, at_version(1, || s(&owner, &[coin(100)], &[(30 * KAS, hold.clone()), (70 * KAS - fee, next.clone())])));
    check("a later version: moved", false, at_version(1, || s(&owner, &[coin(100)], &[(100 * KAS - fee, next.clone())])));
    check("a later version: back", false, at_version(1, || ba(&owner, &[(30 * KAS - fee, next.clone())])));
    check("a later version: send beside another output", false, at_version(1, || h(&recovery, Entry::Send(proof.clone()), &[held(30, WAIT)], &[(30 * KAS - fee, friend.clone()), (1, thief_spk.clone())])));
    check("a later version: send alone", true, at_version(1, || h(&recovery, Entry::Send(proof.clone()), &[held(30, WAIT)], &[(30 * KAS - fee, friend.clone())])));
    check("a later version: speed up beside another output", false, at_version(1, || hu(&recovery, &[(30 * KAS - fee, friend.clone()), (1, thief_spk.clone())])));
    check("tied to a contract: send", false, bound(|| h(&recovery, Entry::Send(proof.clone()), &[held(30, WAIT)], &[(30 * KAS - fee, friend.clone())])));
    check("tied to a contract: speed up", false, bound(|| hu(&recovery, &[(30 * KAS - fee, friend.clone())])));
    check("tied to a contract: start", false, bound(|| s(&owner, &[coin(100)], &[(30 * KAS, hold.clone()), (70 * KAS - fee, next.clone())])));
    check("tied to a contract: back", false, bound(|| ba(&owner, &[(30 * KAS - fee, next.clone())])));
    check("tied to a contract: recover", false, bound(|| r(&recovery, &[coin(100)], &[(100 * KAS - fee, safe.clone())])));
    check("tied to a contract: cancel", false, bound(|| h(&recovery, Entry::Cancel, &[held(30, 0)], &[(30 * KAS - fee, safe.clone())])));
    check("tied to a contract: escape", false, bound(|| e(&owner, &[coin(100)], &[(100 * KAS - fee, trusted.clone())])));
    check("tied to a contract: hold escape", false, bound(|| h(&owner, Entry::Escape, &[held(30, 0)], &[(30 * KAS - fee, trusted.clone())])));
    check("tied to a contract: safe escape", false, bound(|| sa(&escape_key, Entry::Escape, &[safe_coin(50)], &[(50 * KAS - fee, trusted.clone())])));
    check("a later version: recover", true, at_version(1, || r(&recovery, &[coin(100)], &[(100 * KAS - fee, safe.clone())])));
    check("a later version: cancel", true, at_version(1, || h(&recovery, Entry::Cancel, &[held(30, 0)], &[(30 * KAS - fee, safe.clone())])));
    check("a later version: escape", true, at_version(1, || e(&owner, &[coin(100)], &[(100 * KAS - fee, trusted.clone())])));
    check("a later version: hold escape", true, at_version(1, || h(&owner, Entry::Escape, &[held(30, 0)], &[(30 * KAS - fee, trusted.clone())])));

    println!("{} of {count} as they should be", count - failed);
    std::process::exit(if failed == 0 { 0 } else { 1 });
}
