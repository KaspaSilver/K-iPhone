// Runs Money Rules' Waiting Period through Kaspa's own script engine, with the limits consensus sets:
//   cargo run --release -- /private/tmp/waiting.json
// The JSON is what K writes (WaitingPeriodSelfTest): its scripts, test keys, and transactions it signed, which must pass.
// Then everything someone holding a key could try, signed properly each time, which must fail: a thief, or a quantum
// computer that has worked the rule's key out from a spend it saw.

use kaspa_consensus_core::hashing::sighash::{calc_schnorr_signature_hash, SigHashReusedValuesUnsync};
use kaspa_consensus_core::hashing::sighash_type::SIG_HASH_ALL;
use kaspa_consensus_core::mass::SigopCount;
use kaspa_consensus_core::tx::*;
use kaspa_txscript::{caches::Cache, get_sig_op_count_upper_bound, EngineCtx, EngineFlags, TxScriptEngine};
use serde_json::Value;

const KAS: u64 = 100_000_000;
const MAX_FEE: u64 = 10_000_000;

fn hexed(v: &Value) -> Vec<u8> {
    hex::decode(v.as_str().unwrap()).unwrap()
}

fn p2sh(redeem: &[u8]) -> Vec<u8> {
    let hash = blake2b_simd::Params::new().hash_length(32).hash(redeem);
    [&[0xaa, 0x20], hash.as_bytes(), &[0x87]].concat()
}

/// A script public key as the scripts see it: its version first.
fn versioned(script: &[u8]) -> Vec<u8> {
    [&[0, 0], script].concat()
}

fn pay_to(key: u8) -> Vec<u8> {
    [&[0x20], &[key; 32][..], &[0xac]].concat()
}

fn push(data: &[u8]) -> Vec<u8> {
    match data.len() {
        n @ 1..=75 => [&[n as u8], data].concat(),
        n @ 76..=255 => [&[0x4c, n as u8], data].concat(),
        n => [&[0x4d, n as u8, (n >> 8) as u8], data].concat(),
    }
}

struct Coin {
    amount: u64,
    script: Vec<u8>,
    sequence: u64,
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

#[derive(Clone)]
struct Lab {
    /// What signs: the rule's key, or the one that cancels.
    key: secp256k1::Keypair,
    rule: Vec<u8>,
    spend_tag: Vec<u8>,
    send_tag: Vec<u8>,
    cancel_tag: Vec<u8>,
    hold_head: Vec<u8>,
    hold_tail: Vec<u8>,
    wait: u64,
}

#[derive(Clone, Copy, PartialEq)]
enum Entry {
    Start([u8; 32]),
    Send,
    Cancel,
}

impl Lab {
    fn hold(&self, recipient: &[u8; 32]) -> Vec<u8> {
        [&self.hold_head[..], recipient, &self.hold_tail].concat()
    }

    fn with(&self, key: secp256k1::Keypair) -> Lab {
        Lab { key, ..self.clone() }
    }

    /// Signs properly for every coin, then runs it.
    fn attempt(&self, entry: Entry, redeem: &[u8], coins: &[Coin], outputs: &[(u64, Vec<u8>)]) -> Result<(), String> {
        let inputs = coins
            .iter()
            .enumerate()
            .map(|(i, c)| TransactionInput {
                previous_outpoint: TransactionOutpoint { transaction_id: format!("{:064x}", i + 1).parse().unwrap(), index: 0 },
                signature_script: vec![],
                sequence: c.sequence,
                compute_commit: SigopCount(1).into(),
            })
            .collect();
        let outputs = outputs
            .iter()
            .map(|(value, script)| TransactionOutput { value: *value, script_public_key: ScriptPublicKey::from_vec(0, script.clone()), covenant: None })
            .collect();
        let entries: Vec<UtxoEntry> =
            coins.iter().map(|c| UtxoEntry::new(c.amount, ScriptPublicKey::from_vec(0, c.script.clone()), 1, false, None)).collect();
        let mut tx = Transaction::new(0, inputs, outputs, 0, Default::default(), 0, vec![]);
        let unsigned = tx.clone();
        let populated = PopulatedTransaction::new(&unsigned, entries.clone());
        let reused = SigHashReusedValuesUnsync::new();
        for i in 0..coins.len() {
            let hash = calc_schnorr_signature_hash(&populated, i, SIG_HASH_ALL, &reused);
            let message = secp256k1::Message::from_digest_slice(&hash.as_bytes()).unwrap();
            let signature = [&self.key.sign_schnorr(message).as_ref()[..], &[1]].concat();
            tx.inputs[i].signature_script = match entry {
                Entry::Start(recipient) => [push(&recipient), push(&signature), push(&self.spend_tag), push(redeem)].concat(),
                Entry::Send => [push(&self.send_tag), push(redeem)].concat(),
                Entry::Cancel => [push(&self.key.x_only_public_key().0.serialize()), push(&signature), push(&self.cancel_tag), push(redeem)].concat(),
            };
        }
        let spk = &entries[0].script_public_key;
        let sigops = get_sig_op_count_upper_bound::<PopulatedTransaction, SigHashReusedValuesUnsync>(&tx.inputs[0].signature_script, spk);
        assert!(sigops <= 1, "one signature operation, found {sigops}");
        run(&tx, entries)
    }
}

fn main() {
    let path = std::env::args().nth(1).expect("the JSON K wrote");
    let json: Value = serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap();
    let pair = |bytes: &[u8]| secp256k1::Keypair::from_seckey_slice(secp256k1::SECP256K1, bytes).unwrap();
    let lab = Lab {
        key: pair(&hexed(&json["key"])),
        rule: hexed(&json["rule"]),
        spend_tag: hexed(&json["spendTag"]),
        send_tag: hexed(&json["sendTag"]),
        cancel_tag: hexed(&json["cancelTag"]),
        hold_head: hexed(&json["holdHead"]),
        hold_tail: hexed(&json["holdTail"]),
        wait: json["wait"].as_u64().unwrap(),
    };
    let canceller = lab.with(pair(&hexed(&json["cancelKey"])));
    let next = hexed(&json["next"]);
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

    // what K signed, as it would reach a node
    for case in json["cases"].as_array().unwrap_or(&vec![]) {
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

    let rule = p2sh(&lab.rule);
    assert_ne!(rule, next, "the next rule is another address");
    let friend = pay_to(0x44);
    let thief = pay_to(0x66);
    let to = |script: &[u8]| -> [u8; 32] {
        blake2b_simd::Params::new().hash_length(32).hash(&versioned(script)).as_bytes().try_into().unwrap()
    };
    let friend_hash = to(&friend);
    let hold_redeem = lab.hold(&friend_hash);
    let hold = p2sh(&hold_redeem);
    let coin = |kas: u64| Coin { amount: kas * KAS, script: rule.clone(), sequence: 0 };
    let start = Entry::Start(friend_hash);
    let fee = 1_000_000;

    // putting a send on hold
    let s = |coins: &[Coin], outputs: &[(u64, Vec<u8>)]| lab.attempt(start, &lab.rule, coins, outputs);
    check("start, with the rest to the next rule", true, s(&[coin(100)], &[(30 * KAS, hold.clone()), (70 * KAS - fee, next.clone())]));
    check("start, everything", true, s(&[coin(100)], &[(100 * KAS - fee, hold.clone())]));
    check("start, the most fee", true, s(&[coin(100)], &[(30 * KAS, hold.clone()), (70 * KAS - MAX_FEE, next.clone())]));
    for n in 2..=8 {
        let coins: Vec<Coin> = (0..n).map(|_| coin(10)).collect();
        check(&format!("start, {n} coins"), true, s(&coins, &[(5 * KAS, hold.clone()), ((10 * n - 5) * KAS - fee, next.clone())]));
        check(&format!("{n} coins moved to the next rule"), true, s(&coins, &[(10 * n * KAS - fee, next.clone())]));
    }
    check("one coin moved to the next rule", true, s(&[coin(100)], &[(100 * KAS - fee, next.clone())]));
    let nine: Vec<Coin> = (0..9).map(|_| coin(10)).collect();
    check("start, 9 coins", false, s(&nine, &[(5 * KAS, hold.clone()), (85 * KAS - fee, next.clone())]));
    check("straight to someone", false, s(&[coin(100)], &[(100 * KAS - fee, thief.clone())]));
    check("straight to the one it's for", false, s(&[coin(100)], &[(100 * KAS - fee, friend.clone())]));
    check("the rest to someone else", false, s(&[coin(100)], &[(30 * KAS, hold.clone()), (70 * KAS - fee, thief.clone())]));
    check("the rest back to the key that was shown", false, s(&[coin(100)], &[(30 * KAS, hold.clone()), (70 * KAS - fee, rule.clone())]));
    check("moved, part to someone else", false, s(&[coin(100)], &[(30 * KAS, next.clone()), (70 * KAS - fee, thief.clone())]));
    check("moved to itself", false, s(&[coin(100)], &[(100 * KAS - fee, rule.clone())]));
    check("a third output", false, s(&[coin(100)], &[(30 * KAS, hold.clone()), (30 * KAS, next.clone()), (40 * KAS - fee, thief.clone())]));
    check("two holds", false, s(&[coin(100)], &[(30 * KAS, hold.clone()), (70 * KAS - fee, hold.clone())]));
    check("the rest burned as a fee", false, s(&[coin(100)], &[(30 * KAS, hold.clone())]));
    check("a sompi too much fee", false, s(&[coin(100)], &[(30 * KAS, hold.clone()), (70 * KAS - MAX_FEE - 1, next.clone())]));
    check("moved, burned as a fee", false, s(&[coin(100)], &[(100 * KAS - MAX_FEE - 1, next.clone())]));
    check("two coins, one burned", false, s(&[coin(50), coin(50)], &[(50 * KAS - fee, hold.clone())]));
    check("to a hold for someone else than it says", false, s(&[coin(100)], &[(100 * KAS - fee, p2sh(&lab.hold(&to(&thief))))]));
    let changed = |from: &[u8], to: &[u8]| -> Vec<u8> {
        let at = hold_redeem.windows(from.len()).position(|w| w == from).expect("in the hold's script");
        p2sh(&[&hold_redeem[..at], to, &hold_redeem[at + from.len()..]].concat())
    };
    let wait = lab.wait.to_le_bytes();
    let wait = push(&wait[..wait.iter().rposition(|b| *b != 0).map_or(0, |at| at + 1)]);
    check("to a hold with no wait", false, s(&[coin(100)], &[(100 * KAS - fee, changed(&wait, &[0x51]))]));
    check("to a hold that comes back to the thief", false, s(&[coin(100)], &[(100 * KAS - fee, changed(&versioned(&next), &versioned(&p2sh(&[0x51]))))]));
    let cancel_hash = blake2b_simd::Params::new().hash_length(32).hash(&canceller.key.x_only_public_key().0.serialize());
    let shown_hash = blake2b_simd::Params::new().hash_length(32).hash(&lab.key.x_only_public_key().0.serialize());
    check("to a hold the thief can cancel", false, s(&[coin(100)], &[(100 * KAS - fee, changed(cancel_hash.as_bytes(), shown_hash.as_bytes()))]));
    check("a coin of the thief's beside it", true, s(&[coin(100), coin(1)], &[(30 * KAS, hold.clone()), (71 * KAS - fee, next.clone())]));
    let other = lab.with(pair(&[0x77; 32]));
    check("start, someone else's key", false, other.attempt(start, &lab.rule, &[coin(100)], &[(100 * KAS - fee, hold.clone())]));
    check("start, the key that cancels", false, canceller.attempt(start, &lab.rule, &[coin(100)], &[(100 * KAS - fee, hold.clone())]));
    // the most someone with the key a spend has shown can do: a hold of their own, which its owner can cancel
    let theirs = lab.hold(&to(&thief));
    check("a hold for the thief, with the shown key", true, lab.attempt(Entry::Start(to(&thief)), &lab.rule, &[coin(100)], &[(100 * KAS - fee, p2sh(&theirs))]));
    let their_coin = |sequence| Coin { amount: 100 * KAS, script: p2sh(&theirs), sequence };
    check("which its owner cancels", true, canceller.attempt(Entry::Cancel, &theirs, &[their_coin(0)], &[(100 * KAS - fee, next.clone())]));
    check("and which can't leave early", false, lab.attempt(Entry::Send, &theirs, &[their_coin(lab.wait - 1)], &[(100 * KAS - fee, thief.clone())]));

    // on hold
    let held = |kas: u64, sequence: u64| Coin { amount: kas * KAS, script: hold.clone(), sequence };
    let h = |entry: Entry, coins: &[Coin], outputs: &[(u64, Vec<u8>)]| canceller.attempt(entry, &hold_redeem, coins, outputs);
    check("send, after the wait", true, h(Entry::Send, &[held(30, lab.wait)], &[(30 * KAS - fee, friend.clone())]));
    check("send, by anyone", true, other.attempt(Entry::Send, &hold_redeem, &[held(30, lab.wait)], &[(30 * KAS - fee, friend.clone())]));
    check("send, later", true, h(Entry::Send, &[held(30, lab.wait + 500_000)], &[(30 * KAS - MAX_FEE, friend.clone())]));
    check("send, one too soon", false, h(Entry::Send, &[held(30, lab.wait - 1)], &[(30 * KAS - fee, friend.clone())]));
    check("send, no sequence", false, h(Entry::Send, &[held(30, 0)], &[(30 * KAS - fee, friend.clone())]));
    check("send, the sequence turned off", false, h(Entry::Send, &[held(30, u64::MAX)], &[(30 * KAS - fee, friend.clone())]));
    check("send, the sequence turned off but long enough", false, h(Entry::Send, &[held(30, (1 << 63) | lab.wait)], &[(30 * KAS - fee, friend.clone())]));
    check("send, past what's counted", false, h(Entry::Send, &[held(30, 1 << 32)], &[(30 * KAS - fee, friend.clone())]));
    check("send, to the thief", false, h(Entry::Send, &[held(30, lab.wait)], &[(30 * KAS - fee, thief.clone())]));
    check("send, part to the thief", false, h(Entry::Send, &[held(30, lab.wait)], &[(1 * KAS, friend.clone()), (29 * KAS - fee, thief.clone())]));
    check("send, burned as a fee", false, h(Entry::Send, &[held(30, lab.wait)], &[(30 * KAS - MAX_FEE - 1, friend.clone())]));
    check("send, two paying once", false, h(Entry::Send, &[held(30, lab.wait), held(30, lab.wait)], &[(30 * KAS - fee, friend.clone())]));
    check("cancel, at once", true, h(Entry::Cancel, &[held(30, 0)], &[(30 * KAS - fee, next.clone())]));
    check("cancel, after the wait too", true, h(Entry::Cancel, &[held(30, lab.wait)], &[(30 * KAS - fee, next.clone())]));
    check("cancel, the rule's key, which its spend showed", false, lab.attempt(Entry::Cancel, &hold_redeem, &[held(30, 0)], &[(30 * KAS - fee, next.clone())]));
    check("cancel, to the rule it came from", false, h(Entry::Cancel, &[held(30, 0)], &[(30 * KAS - fee, rule.clone())]));
    check("cancel, someone else's key", false, other.attempt(Entry::Cancel, &hold_redeem, &[held(30, 0)], &[(30 * KAS - fee, next.clone())]));
    check("cancel, to the thief", false, h(Entry::Cancel, &[held(30, 0)], &[(30 * KAS - fee, thief.clone())]));
    check("cancel, to the one it was for", false, h(Entry::Cancel, &[held(30, 0)], &[(30 * KAS - fee, friend.clone())]));
    check("cancel, burned as a fee", false, h(Entry::Cancel, &[held(30, 0)], &[(30 * KAS - MAX_FEE - 1, next.clone())]));
    check("cancel, part to the thief", false, h(Entry::Cancel, &[held(30, 0)], &[(1 * KAS, next.clone()), (29 * KAS - fee, thief.clone())]));
    check("cancel, two coming back as one", false, h(Entry::Cancel, &[held(30, 0), held(30, 0)], &[(30 * KAS - fee, next.clone())]));

    println!("{} of {count} as they should be", count - failed);
    std::process::exit(if failed == 0 { 0 } else { 1 });
}
