//! K's invites (INVITES.md): a shared pot pays one invite a week, up to five saved, to whoever owns a username.
//! The real username contract, the network's own script engine and its transaction rules, on both networks' numbers.
//!
//! To run: copy contracts/invite_*.sil of K-iPhone into kachat-domains/contracts and this into harness/tests, then
//! `K_IPHONE=<path to K-iPhone> cargo test --release --test invite -- --nocapture`. With K_IPHONE set it also checks that the pots are
//! the very ones in the app.
use kachat_names_harness::{scenarios::*, *};
use rand::{rngs::StdRng, Rng, SeedableRng};
use silverscript_abi::ArtifactValue;
use std::sync::Arc;

/// scripts/invite_check/compile.py has the same numbers.
#[derive(Clone, Copy)]
struct Net { params: &'static str, registry: &'static str, week: u64, link_back: u64, book_back: u64, clock_daa: u64, clock_ms: i64 }
const MAINNET: Net = Net { params: "mainnet", registry: "348bd2c81170f267a2a7039cbf3a6f275e80b189d6c956183ea73ff3ffde75a4", week: 6_048_000, link_back: 25_920_000, book_back: 155_520_000, clock_daa: 609_897_740, clock_ms: 1_796_410_427_000 };
const TESTNET: Net = Net { params: "testnet10", registry: "1283f749506c454488a6b7264197658ed1c12051f1887905c4396243a89fbfa2", week: 6_000, link_back: 36_000, book_back: 864_000, clock_daa: 640_361_603, clock_ms: 1_796_371_611_000 };
const AMOUNT: u64 = 20_800_000;
const LINK: u64 = 20_400_000;
const LEAST: u64 = 30_000_000;
const MAX_FEE: u64 = 3_000_000;
/// How long after the clocks were read all this happens.
const LATER: u64 = 200_000_000;
const FEE: u64 = 1_500_000;

fn src(n: &str) -> String { std::fs::read_to_string(repo_root().join("contracts").join(n)).unwrap() }
fn versioned(spk: &ScriptPublicKey) -> Vec<u8> { [spk.version().to_be_bytes().as_slice(), spk.script()].concat() }
fn b(v: &[u8]) -> ArtifactValue { ArtifactValue::Bytes(v.to_vec()) }
fn n(v: u64) -> ArtifactValue { ArtifactValue::Int(v as i64) }
fn p2sh(r: &[u8]) -> ScriptPublicKey { kaspa_txscript::pay_to_script_hash_script(r) }
/// Both the book and the link begin with whose they are, then the pot.
fn state(key: &[u8; 32], pot: &[u8]) -> Vec<u8> { [&[0x20u8][..], key, &[0x25], pot].concat() }
/// A contract's script around its key and the pot.
fn pieces(t: &Template) -> (Vec<u8>, Vec<u8>, Vec<u8>) { ([t.prefix.clone(), vec![0x20]].concat(), vec![0x25], t.suffix.clone()) }

struct Case { net: Net, daa: u64, now: i64, kit: Kit, pot: Arc<Template>, book: Arc<Template>, link: Arc<Template>, n: NameCase, keeper: secp256k1::Keypair }
fn case(net: Net, weeks: u64) -> Case {
    let mut kit = Kit::for_network(net.params);
    kit.registry_id = net.registry.parse().unwrap();
    let daa = net.clock_daa + LATER;
    let now = net.clock_ms + LATER as i64 * 100;
    let link = compile_source(&src("invite_link.sil"), &[b(&ZERO32), b(&[0xbb; 37]), n(net.link_back)]);
    let (lh, lm, lt) = pieces(&link);
    let book = compile_source(&src("invite_book.sil"), &[b(&ZERO32), b(&[0xbb; 37]), b(&lh), b(&lm), b(&lt), n(net.book_back)]);
    let (bh, bm, bt) = pieces(&book);
    let pot = Arc::new(compile_source(&src("invite_pot.sil"), &[
        b(&kit.registry_id.as_bytes()), b(&kit.name.template_hash), n(kit.name.prefix.len() as u64), n(kit.name.suffix.len() as u64),
        b(&bh), b(&bm), b(&bt), n(net.week), n(net.clock_daa), ArtifactValue::Int(net.clock_ms),
    ]));
    if let Ok(app) = std::env::var("K_IPHONE") {
        let shipped = std::fs::read_to_string(format!("{app}/KaChat/Services/InviteContracts.swift")).unwrap();
        let hash = blake2b_simd::Params::new().hash_length(32).hash(&pot.bytecode).to_hex().to_string();
        assert!(shipped.contains(&hash), "the app has another pot on {}", net.params);
    }
    let mut name = name_case(&kit, b"alice", 0);
    // paid for twice as long as the username's oldest batch here
    name.fields = name.fields.with_period(now, now + 40 * 7 * 86_400_000);
    name.utxo = kit.name_utxo(&name.fields, 20).with_daa(daa - weeks * net.week - 10);
    Case { net, daa, now, kit, pot, book: Arc::new(book), link: Arc::new(link), n: name, keeper: keypair(33) }
}
fn coin(v: u64, spk: ScriptPublicKey, tag: u8, daa: u64) -> Utxo { Utxo::new(TransactionOutpoint::new(TransactionId::from_bytes([tag; 32]), 0), UtxoEntry::new(v, spk, daa, false, None)) }

impl Case {
    fn block(&self) -> Block { Block { daa: self.daa, time_ms: self.now as u64 } }
    fn spk(&self) -> ScriptPublicKey { p2sh(&self.pot.bytecode) }
    fn own(&self) -> Vec<u8> { versioned(&self.spk()) }
    fn book_spk(&self, k: &secp256k1::Keypair) -> ScriptPublicKey { self.book.spk(&state(&xonly(k), &self.own())) }
    fn link_spk(&self, k: &secp256k1::Keypair) -> ScriptPublicKey { self.link.spk(&state(&xonly(k), &self.own())) }
    fn pot_in(&self, v: u64, tag: u8, entry: &str, args: Vec<Arg>) -> Input {
        Input::new(coin(v, self.spk(), tag, 1_000), Unlock::Contract { tpl: self.pot.clone(), redeem: self.pot.bytecode.clone(), entry: entry.into(), args })
    }
    fn name_in(&self, entry: &str, args: Vec<Arg>) -> Input { Input::contract(self.n.utxo.clone(), &self.kit.name, self.n.fields.encode(), entry, args) }
    fn invite(&self, count: u64, held: u64) -> TxSpec {
        TxSpec {
            inputs: vec![self.name_in("transfer", vec![bytes(&self.n.fields.owner), Arg::Sig(self.n.owner)]),
                         self.pot_in(held, 60, "invite", vec![int(count as i64), bytes(&xonly(&self.keeper)), int(0)])],
            outputs: vec![self.kit.name_output(&self.n.fields, 0), TransactionOutput::new(count * AMOUNT, self.book_spk(&self.keeper)),
                          TransactionOutput::new(held - count * AMOUNT - FEE, self.spk())],
            lock_time: self.daa - 5,
        }
    }
    fn book_in(&self, held: u64, entry: &str, args: Vec<Arg>, age: u64) -> Input {
        Input::contract(coin(held, self.book_spk(&self.keeper), 62, self.daa - age), &self.book, state(&xonly(&self.keeper), &self.own()), entry, args)
    }
    fn make(&self, held: u64, for_: &secp256k1::Keypair) -> TxSpec {
        let mut outputs = vec![TransactionOutput::new(LINK, self.link_spk(for_))];
        if held >= 2 * AMOUNT { outputs.push(TransactionOutput::new(held - AMOUNT, self.book_spk(&self.keeper))); }
        TxSpec { inputs: vec![self.book_in(held, "make", vec![bytes(&xonly(for_)), Arg::Sig(self.keeper)], 100)], outputs, lock_time: 0 }
    }
    fn link_in(&self, k: &secp256k1::Keypair, entry: &str, args: Vec<Arg>, age: u64) -> Input {
        Input::contract(coin(LINK, self.link_spk(k), 63, self.daa - age), &self.link, state(&xonly(k), &self.own()), entry, args)
    }
    fn good(&self, s: &TxSpec, what: &str) -> Costs {
        let x = self.kit.build(s);
        for r in x.run_inputs() { r.unwrap_or_else(|e| panic!("{what}: {e}")); }
        self.kit.validate(&x, self.block()).unwrap_or_else(|e| panic!("{what}: {e}"));
        let c = self.kit.costs(&x);
        assert!(c.storage_mass <= 100_000 && c.compute_mass <= 100_000, "{what}: too heavy {c:?}");
        println!("ok: {what} (fee at least {} KAS, pays {}, storage mass {}, {} bytes, budgets {:?})", c.min_fee as f64 / 1e8, s.fee() as f64 / 1e8, c.storage_mass, c.size, c.budgets);
        assert!(s.fee() >= c.min_fee as i64, "{what}: pays too little");
        c
    }
    fn passes(&self, s: &TxSpec) -> bool {
        let x = self.kit.build(s);
        x.run_inputs().iter().all(|r| r.is_ok()) && self.kit.validate(&x, self.block()).is_ok()
    }
    fn bad(&self, s: &TxSpec, what: &str) { assert!(!self.passes(s), "should be refused: {what}"); println!("refused: {what}"); }
}

/// A covenant id of one's own on an output: whoever builds a transaction can put one there, unless a script asks.
fn marked(mut s: TxSpec, by: usize, out: usize) -> TxSpec {
    let id = kaspa_consensus_core::hashing::covenant_id::covenant_id(s.inputs[by].utxo.outpoint, [(out as u32, &s.outputs[out])].into_iter());
    s.outputs[out].covenant = Some(kaspa_consensus_core::tx::CovenantBinding { authorizing_input: by as u16, covenant_id: id });
    s
}

#[test]
fn making_invites() { for net in [MAINNET, TESTNET] { println!("-- {}", net.params); making_invites_on(net); } }
fn making_invites_on(net: Net) {
    for (weeks, count) in [(1, 1), (2, 2), (3, 3), (4, 4), (5, 5), (12, 5), (12, 1)] { let c = case(net, weeks); c.good(&c.invite(count, kas(100)), &format!("{count} after {weeks} weeks")); }
    let c = case(net, 3);
    c.good(&c.invite(1, 60_000_000), "1 from a small pot coin");
    for (weeks, count) in [(0, 1), (1, 2), (2, 3), (3, 4), (4, 5)] { let c = case(net, weeks); c.bad(&c.invite(count, kas(100)), &format!("{count} after {weeks} weeks")); }
    // a username nobody renews: it expired `ago` weeks ago, and last moved `moved` weeks ago
    let expired = |ago: i64, moved: u64| { let mut c = case(net, moved); c.n.fields = c.n.fields.with_expiry(c.now - ago * c.net.week as i64 * 100); c.n.utxo = c.kit.name_utxo(&c.n.fields, 20).with_daa(c.daa - moved * c.net.week - 10); c };
    let c = expired(2, 5); c.good(&c.invite(5, kas(100)), "expired since its last invites: the last batch");
    let c = expired(8, 5); c.bad(&c.invite(5, kas(100)), "already expired the last time");
    let c = expired(200, 5); c.bad(&c.invite(1, kas(100)), "expired years ago");
    let c = { let mut c = case(net, 0); let to = keypair(7); c.n.fields = c.n.fields.with_owner(&xonly(&to)); c.n.owner = to; c.n.utxo = c.kit.name_utxo(&c.n.fields, 20).with_daa(c.daa - 100); c };
    c.bad(&c.invite(1, kas(100)), "sent to another address to start over");
    let c = { let mut c = case(net, 12); c.n.fields = c.n.fields.with_price(1); c.n.utxo = c.kit.name_utxo(&c.n.fields, 20).with_daa(c.daa - 12 * c.net.week); c };
    let mut s = c.invite(1, kas(100)); s.outputs[0] = c.kit.name_output(&c.n.fields.with_price(0), 0); c.bad(&s, "one that's for sale");

    let c = case(net, 12);
    c.bad(&marked(c.invite(5, kas(100)), 1, 2), "the rest of the pot marked as a covenant's");
    let bot = p2pk_spk(&xonly(&keypair(51)));
    let t = |what: &str, f: &dyn Fn(&mut TxSpec)| { let mut s = c.invite(1, kas(100)); f(&mut s); c.bad(&s, what); };
    let mut s = c.invite(5, kas(100)); s.inputs[1].args_mut()[0] = int(6); s.outputs[1].value = 6 * AMOUNT; s.outputs[2].value -= AMOUNT; c.bad(&s, "6 at once");
    let mut s = c.invite(5, kas(100)); s.inputs[1].args_mut()[0] = int(1); c.bad(&s, "five paid, one counted");
    t("none, only a fee", &|s| { s.inputs[1].args_mut()[0] = int(0); s.outputs[1].value = 1_000; });
    t("a negative number of them", &|s| { s.inputs[1].args_mut()[0] = int(-1); });
    t("more than the amount", &|s| { s.outputs[1].value += 10; s.outputs[2].value -= 10; });
    t("the rest of the pot to oneself", &|s| s.outputs[2].script_public_key = bot.clone());
    t("burning the pot as a fee", &|s| s.outputs[2].value -= 10_000_000);
    t("skimming one sompi too many", &|s| { s.outputs[2].value = kas(100) - AMOUNT - MAX_FEE - 1; s.outputs.push(TransactionOutput::new(1_000, bot.clone())) });
    t("straight to an address", &|s| s.outputs[1].script_public_key = bot.clone());
    t("into the book of someone else than it says", &|s| s.outputs[1].script_public_key = c.book_spk(&keypair(34)));
    t("into a book whose pot is one's own address", &|s| s.outputs[1].script_public_key = c.book.spk(&state(&xonly(&c.keeper), &[&versioned(&bot)[..], &[0]].concat())));
    t("nothing back to the pot", &|s| s.outputs.truncate(2));
    t("no username", &|s| { s.inputs.remove(0); s.outputs.remove(0); });
    t("no username, pointing at the pot itself", &|s| { s.inputs.remove(0); s.outputs.remove(0); s.inputs.insert(0, s.inputs[0].clone()); s.inputs[0].utxo = coin(kas(50), c.spk(), 61, 1_000); });
    t("someone else's username", &|s| s.inputs[0] = c.name_in("transfer", vec![bytes(&c.n.fields.owner), Arg::Sig(keypair(77))]));
    t("someone else's, through extend", &|s| { s.inputs[0] = c.name_in("extend", vec![int(1)]); s.outputs[0] = c.kit.name_output(&c.n.fields.extended(1, PERIOD), 0); });
    t("with its price set in the same step", &|s| { s.inputs[0] = c.name_in("list", vec![int(5), Arg::Sig(c.n.owner)]); s.outputs[0] = c.kit.name_output(&c.n.fields.with_price(5), 0); });
    t("a username that isn't from the registry", &|s| { s.inputs[0].utxo.entry.covenant_id = None; s.outputs[0].covenant = None; });
    t("another registry's username", &|s| { let other = kaspa_hashes::Hash::from_bytes([9; 32]); s.inputs[0].utxo.entry.covenant_id = Some(other); s.outputs[0].covenant.as_mut().unwrap().covenant_id = other; });
    let a = || vec![int(1), bytes(&xonly(&c.keeper)), int(0)];
    t("one username, two pot coins", &|s| { s.inputs.push(c.pot_in(kas(100), 61, "invite", a())); s.outputs.push(TransactionOutput::new(kas(100) - AMOUNT, c.spk())); });
    t("one username, a second pot coin as \"merge\"", &|s| { s.inputs.push(c.pot_in(kas(100), 61, "merge", vec![])); });
    t("the pot coin first", &|s| s.inputs.swap(0, 1));
    let to = xonly(&keypair(7));
    t("handing the username on in the same step", &|s| { s.inputs[0] = c.name_in("transfer", vec![bytes(&to), Arg::Sig(c.n.owner)]); s.outputs[0] = c.kit.name_output(&c.n.fields.with_owner(&to), 0); });
    t("a lock time that isn't here yet", &|s| s.lock_time = c.daa + 50);
    let mut s = c.invite(1, 55_000_000); s.outputs[2].value = LEAST; c.bad(&s, "leaving more than a little to the network from a small coin");
    let mut s = c.invite(1, LEAST + AMOUNT + 100); s.outputs[2].value = LEAST - 1; c.bad(&s, "a pot coin too small to use");
    // two usernames, one for each pot coin: the username contract moves alone
    let mut s = c.invite(1, kas(100));
    let other = name_case(&c.kit, b"bobby", 0);
    let u = Utxo::new(TransactionOutpoint::new(TransactionId::from_bytes([77; 32]), 0), other.utxo.entry.clone()).with_daa(c.daa - 12 * c.net.week);
    s.inputs.push(Input::contract(u, &c.kit.name, other.fields.encode(), "transfer", vec![bytes(&other.fields.owner), Arg::Sig(other.owner)]));
    s.inputs.push(c.pot_in(kas(100), 61, "invite", vec![int(1), bytes(&xonly(&c.keeper)), int(2)]));
    s.outputs.extend([c.kit.name_output(&other.fields, 2), TransactionOutput::new(AMOUNT, c.book_spk(&c.keeper)), TransactionOutput::new(kas(100) - AMOUNT, c.spk())]);
    c.bad(&s, "two usernames in one transaction");
}

/// Blocks made faster than ten a second: for a while every username looks expired, and then nothing is asked any more.
#[test]
fn never_locked_for_good() {
    for (rate, years, ok) in [(1u64, 4.9, true), (10, 0.15, true), (10, 0.3, false), (10, 0.51, true), (3, 1.2, false), (3, 1.7, true), (2, 2.2, false), (2, 2.6, true)] {
        let mut c = case(MAINNET, 5);
        let ms = (years * 31_536_000_000f64) as u64;
        c.daa = c.net.clock_daa + ms / 100 * rate;
        c.now = c.net.clock_ms + ms as i64;
        // renewed a moment ago for two years, the most there is
        c.n.fields = c.n.fields.with_period(c.now - 1, c.now - 1 + 2 * 31_536_000_000);
        c.n.utxo = c.kit.name_utxo(&c.n.fields, 20).with_daa(c.daa - 5 * c.net.week - 10);
        let what = format!("{rate} times the blocks, {years} years on");
        if ok { c.good(&c.invite(5, kas(100)), &what); } else { c.bad(&c.invite(5, kas(100)), &what); }
    }
}

#[test]
fn making_a_link() { for net in [MAINNET, TESTNET] { println!("-- {}", net.params); making_a_link_on(net); } }
fn making_a_link_on(net: Net) {
    let c = case(net, 5);
    let (one, thief) = (keypair(50), keypair(66));
    let bot = p2pk_spk(&xonly(&thief));
    for count in 1..=5 { c.good(&c.make(count * AMOUNT, &one), &format!("a link, {count} saved")); }
    let t = |what: &str, held: u64, f: &dyn Fn(&mut TxSpec)| { let mut s = c.make(held, &one); f(&mut s); c.bad(&s, what); };
    t("someone else's invites", 5 * AMOUNT, &|s| s.inputs[0] = c.book_in(5 * AMOUNT, "make", vec![bytes(&xonly(&one)), Arg::Sig(thief)], 100));
    t("straight to an address", AMOUNT, &|s| s.outputs[0].script_public_key = bot.clone());
    t("the rest to an address", 5 * AMOUNT, &|s| s.outputs[1].script_public_key = bot.clone());
    t("the rest to the fee", 5 * AMOUNT, &|s| { s.outputs.truncate(1); });
    t("all of it in one link", 5 * AMOUNT, &|s| { s.outputs[0].value = 5 * AMOUNT - 400_000; s.outputs.truncate(1); });
    t("a link with a pot of one's own", AMOUNT, &|s| s.outputs[0].script_public_key = c.link.spk(&state(&xonly(&one), &[&versioned(&bot)[..], &[0]].concat())));
    t("a link for another key than signed for", AMOUNT, &|s| s.outputs[0].script_public_key = c.link_spk(&thief));
    t("two books, one link", AMOUNT, &|s| { let mut i = c.book_in(AMOUNT, "make", vec![bytes(&xonly(&one)), Arg::Sig(c.keeper)], 100); i.utxo.outpoint.index = 9; s.inputs.push(i); s.outputs.push(TransactionOutput::new(AMOUNT, bot.clone())); });
    // more for the network when it's busy, from one's own Kaspa
    let mut s = c.make(5 * AMOUNT, &one); s.inputs.push(Input::new(c.kit.p2pk_utxo(&thief, kas(2), 21), Unlock::P2pk(thief))); s.outputs.push(TransactionOutput::new(kas(2) - 5_000_000, bot.clone())); c.good(&s, "a link, paying the network more from one's own");
    let back = |age: u64, held: u64, left: u64, to: ScriptPublicKey| { let mut i = c.book_in(held, "goBack", vec![], age); i.sequence = c.net.book_back; TxSpec { inputs: vec![i], outputs: vec![TransactionOutput::new(held - left, to)], lock_time: 0 } };
    c.good(&back(c.net.book_back + 10, 5 * AMOUNT, 500_000, c.spk()), "nobody used them: back to the pot");
    c.bad(&back(c.net.book_back + 10, 5 * AMOUNT, 500_000, bot.clone()), "nobody used them: to oneself");
    c.bad(&marked(back(c.net.book_back + 10, 5 * AMOUNT, 500_000, c.spk()), 0, 0), "back to the pot, marked as a covenant's");
    c.bad(&back(c.net.book_back + 10, 5 * AMOUNT, 1_000_001, c.spk()), "back to the pot, mostly burned");
    c.bad(&back(c.net.book_back - 10, 5 * AMOUNT, 500_000, c.spk()), "back to the pot too soon");
    let mut s = back(c.net.book_back - 10, 5 * AMOUNT, 500_000, c.spk()); s.inputs[0].sequence = c.net.book_back - 20; c.bad(&s, "back to the pot too soon, saying so");
    let mut s = back(c.net.book_back - 10, 5 * AMOUNT, 500_000, c.spk()); s.inputs[0].sequence = c.net.book_back | (1 << 63); c.bad(&s, "back to the pot too soon, with the age switched off");
}

#[test]
fn opening_a_link() { for net in [MAINNET, TESTNET] { println!("-- {}", net.params); opening_a_link_on(net); } }
fn opening_a_link_on(net: Net) {
    let c = case(net, 5);
    let (one, thief) = (keypair(50), keypair(66));
    let friend = p2pk_spk(&xonly(&keypair(90)));
    let open = |by: secp256k1::Keypair, fee: u64| TxSpec { inputs: vec![c.link_in(&one, "open", vec![Arg::Sig(by)], 100)], outputs: vec![TransactionOutput::new(LINK - fee, friend.clone())], lock_time: 0 };
    let x = c.good(&open(one, 400_000), "opened: 0.2 KAS lands");
    assert!(LINK - x.min_fee >= 20_000_000);
    c.good(&open(one, 10_000_000), "opened, paying the network a lot");
    c.bad(&open(thief, 400_000), "opened without the link");
    c.bad(&open(c.keeper, 400_000), "opened by whoever made it, without the link");
    let back = |age: u64, left: u64, to: ScriptPublicKey| { let mut i = c.link_in(&one, "goBack", vec![], age); i.sequence = c.net.link_back; TxSpec { inputs: vec![i], outputs: vec![TransactionOutput::new(LINK - left, to)], lock_time: 0 } };
    c.good(&back(c.net.link_back + 10, 500_000, c.spk()), "not opened: back to the pot");
    c.bad(&back(c.net.link_back + 10, 500_000, friend.clone()), "not opened: to oneself");
    c.bad(&marked(back(c.net.link_back + 10, 500_000, c.spk()), 0, 0), "back to the pot, marked as a covenant's");
    c.bad(&back(c.net.link_back + 10, 1_000_001, c.spk()), "not opened: mostly burned");
    c.bad(&back(c.net.link_back - 10, 500_000, c.spk()), "back too soon");
    let mut s = back(c.net.link_back + 10, 500_000, c.spk()); let mut i = c.link_in(&one, "goBack", vec![], c.net.link_back + 10); i.sequence = c.net.link_back; i.utxo.outpoint.index = 3; s.inputs.push(i); s.outputs.push(TransactionOutput::new(LINK, friend.clone())); c.bad(&s, "two going back, one kept");
}

#[test]
fn small_coins_together() { for net in [MAINNET, TESTNET] { println!("-- {}", net.params); small_coins_together_on(net); } }
fn small_coins_together_on(net: Net) {
    let c = case(net, 3); let me = keypair(40); let bot = p2pk_spk(&xonly(&me));
    let m = |values: &[u64], out: u64| TxSpec { inputs: values.iter().enumerate().map(|(i, v)| c.pot_in(*v, 1 + i as u8, "merge", vec![])).collect(), outputs: vec![TransactionOutput::new(out, c.spk())], lock_time: 0 };
    c.good(&m(&[20_000_000, 50_000_000], 69_200_000), "two small pot coins into one");
    let x = c.good(&m(&[20_000_000; 8], 160_000_000 - 4_000_000), "eight of them"); assert!(x.min_fee <= 3_200_000);
    c.bad(&m(&[20_000_000; 2], 38_399_999), "one sompi too many out of the pot");
    c.bad(&m(&[kas(1)], kas(1) - 300_000), "one coin alone, wearing it down");
    c.bad(&marked(m(&[20_000_000; 2], 39_200_000), 0, 0), "marked as a covenant's");
    c.good(&m(&[199_999_999, 2_000_000], 200_999_999), "the biggest and the smallest there can be");
    c.bad(&m(&[200_000_000, 20_000_000], 219_200_000), "a coin that's enough by itself");
    c.bad(&m(&[kas(5_000), kas(5_000)], kas(10_000)), "the whole pot into one coin");
    c.bad(&m(&[100_000_000, 1_999_999], 101_999_999), "a speck, even for nothing");
    c.bad(&m(&[20_000_000; 9], 180_000_000 - 900_000), "nine");
    let mut s = m(&[20_000_000; 2], 39_200_000); s.outputs[0].script_public_key = bot.clone(); c.bad(&s, "to oneself");
    let mut s = m(&[20_000_000; 2], 39_200_000); s.outputs.insert(0, TransactionOutput::new(kas(1), bot.clone())); s.inputs.push(Input::new(c.kit.p2pk_utxo(&me, kas(2), 21), Unlock::P2pk(me))); c.bad(&s, "the pot's share somewhere else");
    // merging while making an invite must put both in full
    let c = case(net, 12);
    let mut s = c.invite(1, kas(100));
    s.inputs.extend([c.pot_in(kas(1), 2, "merge", vec![]), c.pot_in(kas(1), 3, "merge", vec![])]);
    s.outputs.insert(0, TransactionOutput::new(kas(2), c.spk()));
    c.bad(&s, "merging what an invite is taken from");
    let mut s = c.invite(1, kas(100)); s.inputs.push(c.pot_in(kas(1), 2, "merge", vec![])); s.outputs[2].value += kas(1); c.bad(&s, "a merge that isn't first");
}

/// Thousands of transactions with their pieces changed, moved and mixed at random, each signed properly by whoever has
/// the username. Whatever the network would take, the pot may only lose what was counted, and only into a book.
#[test]
fn at_random() {
    let mut r = StdRng::seed_from_u64(20261204);
    let me = keypair(66);
    let (mut taken, mut tried) = (0, 0);
    for round in 0..6_000u64 {
        let weeks = r.gen_range(0..8);
        let c = case_cached(weeks);
        let count = r.gen_range(1..=5);
        let mut s = match r.gen_range(0..3) { 0 => c.invite(count, kas(r.gen_range(2..100))), 1 => c.make(count * AMOUNT, &keypair(50)), _ => {
            // in full: what the merge counts is the invite's coin too
            let held = 150_000_000; let mut s = c.invite(count.min(5), held); s.inputs.extend([c.pot_in(kas(1), 2, "merge", vec![]), c.pot_in(kas(1), 3, "merge", vec![])]); s.outputs.insert(0, TransactionOutput::new(held + kas(2), c.spk())); s.inputs[0].args_mut(); s } };
        s.inputs.push(Input::new(c.kit.p2pk_utxo(&me, kas(200), 21), Unlock::P2pk(me)));
        s.outputs.push(TransactionOutput::new(kas(199), p2pk_spk(&xonly(&me))));
        for _ in 0..r.gen_range(0..4) {
            let (i, o) = (r.gen_range(0..s.inputs.len()), r.gen_range(0..s.outputs.len()));
            match r.gen_range(0..9) {
                0 => { let j = r.gen_range(0..s.inputs.len()); s.inputs.swap(i, j); }
                1 => { let j = r.gen_range(0..s.outputs.len()); s.outputs.swap(o, j); }
                2 => { let v = s.outputs[o].value as i64 + [1, -1, 1_000_000, -1_000_000, AMOUNT as i64, -(AMOUNT as i64), kas(1) as i64, -(kas(1) as i64)][r.gen_range(0..8)]; s.outputs[o].value = v.max(1) as u64; }
                3 => { let j = r.gen_range(0..s.outputs.len()); s.outputs[o].script_public_key = s.outputs[j].script_public_key.clone(); }
                4 => { if s.outputs.len() > 1 { s.outputs.remove(o); } }
                5 => { if s.inputs.len() > 1 { s.inputs.remove(i); } }
                6 => { let x = s.outputs[o].clone(); s.outputs.push(x); }
                7 => { let mut x = s.inputs[i].clone(); x.utxo.outpoint.index += 7 + round as u32; s.inputs.push(x); }
                _ => { if let Unlock::Contract { args, entry, .. } = &mut s.inputs[i].unlock { if entry == "invite" { let k = r.gen_range(0..3); if k != 1 { args[k] = int(r.gen_range(-1..7)); } } } }
            }
        }
        // whatever it lacks, the cheat pays in, so it isn't refused for that
        if s.total_out() > s.total_in() { let missing = s.total_out() - s.total_in() + kas(1); s.inputs.push(Input::new(c.kit.p2pk_utxo(&me, missing, 22), Unlock::P2pk(me))); }
        tried += 1;
        if !c.passes(&s) { continue; }
        taken += 1;
        let pot = c.spk(); let book = c.book_spk(&c.keeper);
        let sum_in = |spk: &ScriptPublicKey| s.inputs.iter().filter(|i| &i.utxo.entry.script_public_key == spk).map(|i| i.utxo.entry.amount as i64).sum::<i64>();
        let sum_out = |spk: &ScriptPublicKey| s.outputs.iter().filter(|o| &o.script_public_key == spk).map(|o| o.value as i64).sum::<i64>();
        let links = s.outputs.iter().filter(|o| o.script_public_key == c.link_spk(&keypair(50))).map(|o| o.value as i64).sum::<i64>();
        let lost = sum_in(&pot) - sum_out(&pot);
        let gained = sum_out(&book) - sum_in(&book) + links;
        let allowed = if sum_in(&pot) > 0 { 5.min(weeks) as i64 * AMOUNT as i64 } else { 0 };
        assert!(lost <= allowed + MAX_FEE as i64 + 8 * 800_000, "the pot lost {lost} in {round}");
        assert!(gained >= lost - MAX_FEE as i64 - 8 * 800_000 || lost <= 0, "it went somewhere else in {round}: lost {lost}, gained {gained}");
        // nothing but links out of a book
        if sum_in(&book) > 0 && sum_in(&pot) == 0 { assert!(gained >= -((AMOUNT - LINK) as i64), "a book lost {gained} in {round}"); }
    }
    println!("{tried} tried, {taken} taken by the network, the pot whole every time");
    assert!(taken > 100);
}
fn case_cached(weeks: u64) -> &'static Case {
    use std::sync::OnceLock;
    static ALL: OnceLock<Vec<Case>> = OnceLock::new();
    &ALL.get_or_init(|| (0..8).map(|w| case(MAINNET, w)).collect())[weeks as usize]
}
