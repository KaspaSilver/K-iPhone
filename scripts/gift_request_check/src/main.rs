// Puts the gift request transactions K made (GiftRequestSelfTest) through Kaspa's own transaction rules, scripts included:
//   CARGO_TARGET_DIR=/private/tmp/gift_request_check cargo run --release -- /private/tmp/gift_request.json
// Each one K made must pass, and fail once anything in it is changed. A case with "fails": true is one a thief would try
// (part of the pot elsewhere, more than the fee kept, too often, below the least, someone else's key): it must fail.

use kaspa_consensus::processes::transaction_validator::{tx_validation_in_utxo_context::TxValidationFlags, TransactionValidator};
use kaspa_consensus_core::config::params::{ForkActivation, MAINNET_PARAMS};
use kaspa_consensus_core::mass::{MassCalculator, SigopCount};
use kaspa_consensus_core::tx::*;
use kaspa_consensus_core::Hash;
use serde_json::Value;

fn bytes(v: &Value) -> Vec<u8> {
    hex::decode(v.as_str().unwrap()).unwrap()
}
fn covenant(v: &Value) -> Option<Hash> {
    v.as_str().filter(|s| !s.is_empty()).map(|s| s.parse().unwrap())
}

fn build(case: &Value) -> (Transaction, Vec<UtxoEntry>) {
    let inputs = case["inputs"].as_array().unwrap();
    let made = inputs
        .iter()
        .map(|i| {
            let at = TransactionOutpoint { transaction_id: i["txId"].as_str().unwrap().parse().unwrap(), index: i["index"].as_u64().unwrap() as u32 };
            match i.get("budget") {
                Some(budget) => TransactionInput::new_with_compute_budget(at, bytes(&i["signatureScript"]), i["sequence"].as_u64().unwrap(), budget.as_u64().unwrap() as u16),
                None => TransactionInput {
                    previous_outpoint: at,
                    signature_script: bytes(&i["signatureScript"]),
                    sequence: i["sequence"].as_u64().unwrap(),
                    compute_commit: SigopCount(i["sigOps"].as_u64().unwrap() as u8).into(),
                },
            }
        })
        .collect();
    let outputs = case["outputs"]
        .as_array()
        .unwrap()
        .iter()
        .map(|o| TransactionOutput {
            value: o["value"].as_u64().unwrap(),
            script_public_key: ScriptPublicKey::from_vec(0, bytes(&o["script"])),
            covenant: covenant(&o["covenant"]).map(|id| CovenantBinding { authorizing_input: o["by"].as_u64().unwrap() as u16, covenant_id: id }),
        })
        .collect();
    let entries = inputs
        .iter()
        .map(|i| {
            let mut e = UtxoEntry::new(i["amount"].as_u64().unwrap(), ScriptPublicKey::from_vec(0, bytes(&i["script"])), i["coinDaa"].as_u64().unwrap(), false, None);
            e.covenant_id = covenant(&i["covenant"]);
            e
        })
        .collect();
    let tx = Transaction::new(case["version"].as_u64().unwrap() as u16, made, outputs, case["lockTime"].as_u64().unwrap(), Default::default(), 0, bytes(&case["payload"]));
    (tx, entries)
}

struct Rules {
    validator: TransactionValidator,
    mass: MassCalculator,
}

impl Rules {
    /// The fee, or why not. `as_made`: K's own commitment to the storage mass is kept, so a wrong one is caught.
    fn judge(&self, tx: Transaction, entries: &[UtxoEntry], daa: u64, as_made: Option<u64>) -> Result<u64, String> {
        let storage = self.mass.calc_contextual_masses(&PopulatedTransaction::new(&tx, entries.to_vec())).map(|m| m.storage_mass).ok_or("no storage mass")?;
        tx.set_storage_mass(storage);
        if let Some(mass) = as_made.filter(|m| *m > 0) {
            assert_eq!(mass, storage, "the storage mass K put in");
        }
        if storage > 100_000 {
            return Err(format!("storage mass {storage}"));
        }
        self.validator.validate_tx_in_isolation(&tx).map_err(|e| e.to_string())?;
        // what a block's header checks: the lock time, when an input asks for it
        if tx.lock_time != 0 && tx.lock_time >= daa && tx.inputs.iter().any(|i| i.sequence != u64::MAX) {
            return Err("not yet".into());
        }
        self.validator
            .validate_populated_transaction_and_get_fee(&PopulatedTransaction::new(&tx, entries.to_vec()), daa, daa, TxValidationFlags::Full, None, None)
            .map_err(|e| e.to_string())
    }
}

fn main() {
    let cases: Value = serde_json::from_slice(&std::fs::read(std::env::args().nth(1).expect("the JSON K wrote")).unwrap()).unwrap();
    let p = MAINNET_PARAMS;
    let mass = MassCalculator::new_with_consensus_params(&p);
    let validator = TransactionValidator::new(
        p.max_tx_inputs, p.max_tx_outputs, p.max_signature_script_len(), p.max_script_public_key_len, p.coinbase_payload_script_public_key_max_len,
        p.coinbase_maturity(), p.ghostdag_k(), Default::default(), mass.clone(), ForkActivation::always(), p.mass_per_sig_op,
    );
    let cofactors = p.mempool_block_mass_limits().raw_post().cofactors();
    let rules = Rules { validator, mass };
    let mut failed = 0;
    let check = |failed: &mut i32, name: String, ok: bool, result: Result<u64, String>| {
        if result.is_ok() != ok {
            *failed += 1;
        }
        println!("{} {name}: {result:?}", if result.is_ok() == ok { "ok  " } else { "FAIL" });
    };
    for case in cases.as_array().unwrap() {
        let name = case["name"].as_str().unwrap();
        let daa = case["daa"].as_u64().unwrap();
        let (tx, entries) = build(case);
        assert_eq!(tx.id().to_string(), case["id"].as_str().unwrap(), "{name}: the transaction id");
        let result = rules.judge(tx.clone(), &entries, daa, case["mass"].as_u64());
        if case["fails"].as_bool().unwrap_or(false) {
            check(&mut failed, format!("{name} (a thief's)"), false, result);
            continue;
        }
        if let Ok(fee) = result {
            let m = rules.mass.calc_non_contextual_masses(&tx);
            let least = m.compute_mass.max(m.normalized_transient(&cofactors)) * 100;
            println!("     pays {fee}, the network asks for {least} at least");
            if fee < least {
                failed += 1;
                println!("FAIL {name}: pays too little");
            }
        }
        check(&mut failed, name.into(), true, result);
        // every output's amount and where it goes
        // (by more than any of them leaves to the network)
        for at in 0..tx.outputs.len() {
            let mut other = tx.clone();
            other.outputs[at].value -= 6_500_000.min(other.outputs[at].value - 1);
            check(&mut failed, format!("{name}, output {at} smaller"), false, rules.judge(other, &entries, daa, None));
            let mut other = tx.clone();
            other.outputs[at].script_public_key = ScriptPublicKey::from_vec(0, [&[0x20][..], &[0x99; 32], &[0xac]].concat());
            check(&mut failed, format!("{name}, output {at} to someone else"), false, rules.judge(other, &entries, daa, None));
        }
        // a moment too early: younger coins than it needs
        if tx.lock_time > 0 || tx.inputs[0].sequence > 0 {
            let mut young = entries.clone();
            young[0].block_daa_score += 60;
            check(&mut failed, format!("{name}, a moment too early"), false, rules.judge(tx.clone(), &young, daa, None));
        }
    }
    println!("{}", if failed == 0 { "all as it should be".into() } else { format!("{failed} WRONG") });
    std::process::exit(if failed == 0 { 0 } else { 1 });
}
