import Foundation
import P256K

/// A multisig spend as it goes round its cosigners: a KSPT whose every input is this group's, with the
/// signatures collected so far. One read from a code or pasted text is trusted for nothing: each input's
/// script is rebuilt from the group's own keys, each output marked as the group's is too, and every
/// signature is checked against its key over the transaction itself. Nothing here can sign.
struct MultisigTransaction: Equatable {
    struct Input: Equatable {
        let txId: String
        let index: UInt32
        let amount: UInt64
        let place: MultisigPlace
        let address: String
        let script: Data
        let redeem: Data
        /// By key position (cosigner number): a 64-byte signature that has been checked.
        var signatures: [Int: Data] = [:]
        var outpoint: String { "\(txId):\(index)" }
    }

    struct Output: Equatable {
        let amount: UInt64
        let script: Data
        let address: String
        /// Set when the group's own keys make this address: change.
        let place: MultisigPlace?
    }

    enum Failure: LocalizedError, Equatable {
        /// Not a multisig request, or one with terms K doesn't send (a lock time, a payload, a covenant).
        case notARequest
        /// Its coins aren't this wallet's.
        case otherWallet
        /// A signature that doesn't check out.
        case badSignature
        /// The reply is for another transaction than the one shown.
        case otherTransaction
        /// The reply adds no signature that wasn't there.
        case nothingNew
        case notComplete

        var errorDescription: String? {
            switch self {
            case .notARequest: return AppLocalization.string("That isn't a multisig transaction K can read.")
            case .otherWallet: return AppLocalization.string("That transaction doesn't spend from this multisig wallet.")
            case .badSignature: return AppLocalization.string("A signature in it is wrong, so it won't be used. Sign again on KasSigner.")
            case .otherTransaction: return AppLocalization.string("That's a different transaction from the one shown here, so it won't be used.")
            case .nothingNew: return AppLocalization.string("There's no new signature in it. Sign with another cosigner's KasSigner.")
            case .notComplete: return AppLocalization.string("It doesn't have enough signatures yet.")
            }
        }
    }

    let group: MultisigGroup
    private(set) var inputs: [Input]
    let outputs: [Output]

    // MARK: Building one

    init(group: MultisigGroup, coins: [(utxo: UTXO, place: MultisigPlace)], outputs: [(address: String, amount: UInt64, place: MultisigPlace?)]) throws {
        self.group = group
        inputs = try coins.map { coin in
            let script = try group.lockingScript(at: coin.place)
            guard script == coin.utxo.scriptPublicKey else { throw Failure.otherWallet }
            return Input(txId: coin.utxo.outpoint.transactionId, index: coin.utxo.outpoint.index, amount: coin.utxo.amount,
                         place: coin.place, address: try group.address(at: coin.place), script: script, redeem: try group.redeem(at: coin.place))
        }
        self.outputs = try outputs.map { output in
            guard let script = KaspaAddress.scriptPublicKey(from: output.address) else { throw KasiaError.invalidAddress }
            if let place = output.place {
                guard try group.lockingScript(at: place) == script else { throw Failure.otherWallet }
            }
            return Output(amount: output.amount, script: script, address: output.address, place: output.place)
        }
        guard !inputs.isEmpty, !self.outputs.isEmpty, totalIn >= totalOut else { throw Failure.notARequest }
    }

    // MARK: Reading one

    init(kspt: Data, group: MultisigGroup) throws {
        guard let decoded = try? KsptCodec.decode(kspt), decoded.version == KsptCodec.versionV6,
              decoded.txVersion == 0, decoded.lockTime == 0, decoded.gas == 0, decoded.payloadHex.isEmpty,
              decoded.subnetworkIdHex.allSatisfy({ $0 == "0" }) else { throw Failure.notARequest }
        var inputPlaces: [Int: MultisigPlace] = [:]
        var outputPlaces: [Int: MultisigPlace] = [:]
        for record in decoded.records {
            switch record {
            case .inputHint(let i, let cosigner, let chain, let index):
                inputPlaces[Int(i)] = MultisigPlace(cosigner: cosigner, chain: chain, index: index)
            case .outputHint(let i, let cosigner, let chain, let index):
                outputPlaces[Int(i)] = MultisigPlace(cosigner: cosigner, chain: chain, index: index)
            // covenants, or another kind of wallet's inputs
            default: throw Failure.notARequest
            }
        }

        self.group = group
        var seen = Set<String>()
        inputs = try decoded.inputs.enumerated().map { i, input in
            guard let place = inputPlaces[i] else { throw Failure.notARequest }
            guard place.cosigner < UInt32(group.total), place.chain <= 1, place.index < 0x8000_0000,
                  let script = Data(hexString: input.spkScriptHex), input.spkVersion == 0,
                  let redeemHex = input.redeemScriptHex, let redeem = Data(hexString: redeemHex),
                  let own = try? group.redeem(at: place), own == redeem,
                  KachatNames.Codec.p2shScript(redeem) == script else { throw Failure.otherWallet }
            // Exactly what a spend of this group commits: one signature operation a key, no relative lock.
            guard Int(input.sigOpCount) == group.total, input.sequence == 0,
                  seen.insert("\(input.prevTxId):\(input.prevIndex)").inserted else { throw Failure.notARequest }
            return Input(txId: input.prevTxId, index: input.prevIndex, amount: input.amountSompi, place: place,
                         address: try group.address(at: place), script: script, redeem: redeem)
        }
        outputs = try decoded.outputs.enumerated().map { i, output in
            guard output.spkVersion == 0, output.valueSompi > 0, let script = Data(hexString: output.spkScriptHex),
                  let address = Self.address(paidBy: script) else { throw Failure.notARequest }
            let place = outputPlaces[i]
            if let place {
                guard place.cosigner < UInt32(group.total), place.chain <= 1, place.index < 0x8000_0000,
                      (try? group.lockingScript(at: place)) == script else { throw Failure.otherWallet }
            }
            return Output(amount: output.valueSompi, script: script, address: address, place: place)
        }
        guard totalIn >= totalOut else { throw Failure.notARequest }
        // last: the hashes are over everything above
        for (i, input) in decoded.inputs.enumerated() {
            for signature in input.signatures {
                guard signature.sighashType == 0x01, let bytes = Data(hexString: signature.signatureHex),
                      verify(bytes, by: Int(signature.pubkeyPos), input: i) else { throw Failure.badSignature }
                inputs[i].signatures[Int(signature.pubkeyPos)] = bytes
            }
        }
    }

    // MARK: What it does

    var totalIn: UInt64 { inputs.reduce(UInt64(0)) { $0.addingSaturated($1.amount) } }
    var totalOut: UInt64 { outputs.reduce(UInt64(0)) { $0.addingSaturated($1.amount) } }
    var fee: UInt64 { totalIn - totalOut }
    /// Outputs that leave the wallet.
    var payments: [Output] { outputs.filter { $0.place == nil } }
    /// All of it: one made elsewhere can have several.
    var change: UInt64 { outputs.filter { $0.place != nil }.reduce(UInt64(0)) { $0.addingSaturated($1.amount) } }

    /// The cosigners (by number) who have signed every input.
    var signers: Set<Int> {
        guard let first = inputs.first else { return [] }
        return inputs.dropFirst().reduce(Set(first.signatures.keys)) { $0.intersection($1.signatures.keys) }
    }
    var isComplete: Bool { signers.count >= group.required }

    /// The request, with every signature collected: a KasSigner checks the ones already in.
    func kspt() throws -> Data {
        try KsptCodec.encodeGroup(
            inputs: inputs.map { input in
                KsptCodec.GroupInput(
                    input: KsptCodec.UnsignedInput(prevTxId: input.txId, prevIndex: input.index, amountSompi: input.amount, sequence: 0,
                                                   sigOpCount: UInt8(group.total), spkVersion: 0, spkScriptHex: input.script.hexString),
                    redeem: input.redeem,
                    hint: .init(cosigner: input.place.cosigner, chain: input.place.chain, addrIndex: input.place.index),
                    signatures: input.signatures.map { .init(pubkeyPos: UInt8($0.key), sighashType: 0x01, signatureHex: $0.value.hexString) }
                )
            },
            outputs: outputs.map { .init(valueSompi: $0.amount, spkVersion: 0, spkScriptHex: $0.script.hexString) },
            outputHints: outputs.map { output in
                output.place.map { .init(cosigner: $0.cosigner, chain: $0.chain, addrIndex: $0.index) }
            }
        )
    }

    // MARK: Collecting signatures

    /// The same transaction, whoever has signed it.
    func isSameTransaction(as other: MultisigTransaction) -> Bool {
        guard group == other.group, outputs.count == other.outputs.count, inputs.count == other.inputs.count else { return false }
        return zip(inputs, other.inputs).allSatisfy { $0.outpoint == $1.outpoint && $0.amount == $1.amount && $0.script == $1.script }
            && zip(outputs, other.outputs).allSatisfy { $0.amount == $1.amount && $0.script == $1.script }
    }

    /// This one with a reply's signatures too. The reply has been read by `init(kspt:group:)`, so each is
    /// checked already.
    func adding(_ reply: MultisigTransaction) throws -> MultisigTransaction {
        guard isSameTransaction(as: reply) else { throw Failure.otherTransaction }
        var merged = self
        for (i, input) in reply.inputs.enumerated() {
            // the one already held stays: the same cosigner signing twice is no conflict
            merged.inputs[i].signatures.merge(input.signatures) { held, _ in held }
        }
        guard merged.signers.count > signers.count else { throw Failure.nothingNew }
        return merged
    }

    /// The same for every copy of it, signed or not: a transaction's id leaves the signatures out.
    var txId: String { KasiaTransactionBuilder.computeTransactionId(rpc()) }

    // MARK: Sending it

    /// Ready for the network: the lowest M signatures in key order, then the redeem script.
    func finished() throws -> KaspaRpcTransaction {
        let signing = signers.sorted().prefix(group.required)
        guard signing.count == group.required else { throw Failure.notComplete }
        return rpc(scripts: inputs.map { input in
            var script = Data()
            for position in signing {
                script.append(0x41)
                script.append(input.signatures[position] ?? Data())
                script.append(0x01)
            }
            if input.redeem.count <= 75 {
                script.append(UInt8(input.redeem.count))
            } else {
                script.append(0x4C) // OP_PUSHDATA1: at most 168 bytes for five keys
                script.append(UInt8(input.redeem.count))
            }
            script.append(input.redeem)
            return script
        })
    }

    private func rpc(scripts: [Data]? = nil) -> KaspaRpcTransaction {
        KaspaRpcTransaction(
            version: 0,
            inputs: inputs.enumerated().map { i, input in
                KaspaRpcTransactionInput(previousOutpoint: .init(transactionId: input.txId, index: input.index),
                                         signatureScript: scripts?[i] ?? Data(), sequence: 0, sigOpCount: UInt8(group.total))
            },
            outputs: outputs.map { KaspaRpcTransactionOutput(value: $0.amount, scriptPublicKey: KaspaScriptPublicKey(version: 0, script: $0.script)) },
            lockTime: 0, subnetworkId: KasiaTransactionBuilder.standardSubnetworkId, gas: 0, payload: Data()
        )
    }

    private func verify(_ signature: Data, by position: Int, input i: Int) -> Bool {
        guard signature.count == 64, position < group.total, let keys = try? group.keys(at: inputs[i].place),
              let hash = try? KasiaTransactionBuilder.computeSighash(transaction: rpc(), inputIndex: i, utxoScriptPubKey: inputs[i].script,
                                                                     utxoAmount: inputs[i].amount),
              let parsed = try? P256K.Schnorr.SchnorrSignature(dataRepresentation: signature) else { return false }
        var message = [UInt8](hash)
        return P256K.Schnorr.XonlyKey(dataRepresentation: keys[position]).isValid(parsed, for: &message)
    }

    /// The mainnet address a key's or a script hash's output pays.
    private static func address(paidBy script: Data) -> String? {
        let bytes = [UInt8](script)
        if bytes.count == 34, bytes[0] == 0x20, bytes[33] == 0xAC {
            return KaspaAddress(hrp: "kaspa", type: .pubKey, payload: Data(bytes[1..<33])).address
        }
        if bytes.count == 35, bytes[0] == 0x21, bytes[34] == 0xAB {
            return KaspaAddress(hrp: "kaspa", type: .pubKeyECDSA, payload: Data(bytes[1..<34])).address
        }
        if bytes.count == 35, bytes[0] == 0xAA, bytes[1] == 0x20, bytes[34] == 0x87 {
            return KaspaAddress(hrp: "kaspa", type: .scriptHash, payload: Data(bytes[2..<34])).address
        }
        return nil
    }
}
