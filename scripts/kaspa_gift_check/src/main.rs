// Runs the Kaspa Gift transactions K signed (KaspaGiftSelfTest) through Kaspa's own script engine:
//   cargo run --release -- /private/tmp/gift.json
// Opening and taking back must pass; anyone else opening, taking back early, and any change to what was
// signed must fail.

use kaspa_consensus_core::hashing::sighash::SigHashReusedValuesUnsync;
use kaspa_consensus_core::mass::SigopCount;
use kaspa_consensus_core::tx::*;
use kaspa_txscript::{caches::Cache, get_sig_op_count_upper_bound, EngineCtx, EngineFlags, TxScriptEngine};
use serde_json::Value;

fn bytes(v: &Value) -> Vec<u8> {
    hex::decode(v.as_str().unwrap()).unwrap()
}

fn run(case: &Value, lock_time: u64, cut: u64, swap_tag: bool) -> Result<(), String> {
    let script = ScriptPublicKey::from_vec(0, bytes(&case["script"]));
    let inputs: Vec<TransactionInput> = case["inputs"]
        .as_array()
        .unwrap()
        .iter()
        .map(|i| {
            let mut signature_script = bytes(&i["signatureScript"]);
            if swap_tag {
                // the other entry's tag with the same signature
                let open = hex::decode("2426ad45").unwrap();
                let back = hex::decode("5e85493e").unwrap();
                let other = if signature_script[67..71] == open[..] { back } else { open };
                signature_script[67..71].copy_from_slice(&other);
            }
            TransactionInput {
                previous_outpoint: TransactionOutpoint {
                    transaction_id: i["txId"].as_str().unwrap().parse().unwrap(),
                    index: i["index"].as_u64().unwrap() as u32,
                },
                signature_script,
                sequence: i["sequence"].as_u64().unwrap(),
                compute_commit: SigopCount(i["sigOps"].as_u64().unwrap() as u8).into(),
            }
        })
        .collect();
    let outputs = case["outputs"]
        .as_array()
        .unwrap()
        .iter()
        .map(|o| TransactionOutput {
            value: o["value"].as_u64().unwrap() - cut,
            script_public_key: ScriptPublicKey::from_vec(0, bytes(&o["script"])),
            covenant: None,
        })
        .collect();
    let entries: Vec<UtxoEntry> = case["inputs"]
        .as_array()
        .unwrap()
        .iter()
        .map(|i| UtxoEntry::new(i["amount"].as_u64().unwrap(), script.clone(), 1, false, None))
        .collect();
    let tx = Transaction::new(0, inputs, outputs, lock_time, Default::default(), 0, vec![]);
    if cut == 0 && !swap_tag && lock_time == case["lockTime"].as_u64().unwrap() {
        assert_eq!(tx.id().to_string(), case["id"].as_str().unwrap(), "transaction id");
    }
    let populated = PopulatedTransaction::new(&tx, entries);
    let reused = SigHashReusedValuesUnsync::new();
    let cache = Cache::new(100);
    for (index, input) in tx.inputs.iter().enumerate() {
        let sigops = get_sig_op_count_upper_bound::<PopulatedTransaction, SigHashReusedValuesUnsync>(&input.signature_script, &script);
        assert_eq!(sigops, case["inputs"][index]["sigOps"].as_u64().unwrap(), "signature operations in the script");
        TxScriptEngine::from_transaction_input(
            &populated,
            input,
            index,
            &populated.entries[index],
            EngineCtx::new(&cache).with_reused(&reused),
            EngineFlags { covenants_enabled: true, ..Default::default() },
        )
        .execute()
        .map_err(|e| e.to_string())?;
    }
    Ok(())
}

fn main() {
    let path = std::env::args().nth(1).expect("the JSON K wrote");
    let cases: Value = serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap();
    let mut failed = 0;
    let mut check = |name: &str, ok: bool, result: Result<(), String>| {
        let good = result.is_ok() == ok;
        if !good {
            failed += 1;
        }
        println!("{} {name}: {result:?}", if good { "ok  " } else { "FAIL" });
    };
    for case in cases.as_array().unwrap() {
        let name = case["name"].as_str().unwrap();
        let lock = case["lockTime"].as_u64().unwrap();
        check(name, name != "openByOther", run(case, lock, 0, false));
        if name == "openByOther" {
            continue;
        }
        check(&format!("{name}, the amount changed"), false, run(case, lock, 1, false));
        check(&format!("{name}, through the other entry"), false, run(case, lock.max(1_800_000_000_000), 0, true));
        if name == "takeBack" {
            check("takeBack a millisecond early", false, run(case, lock - 1, 0, false));
            check("takeBack with no lock time", false, run(case, 0, 0, false));
        }
    }
    std::process::exit(if failed == 0 { 0 } else { 1 });
}
