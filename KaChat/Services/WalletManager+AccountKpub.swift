import Foundation
import P256K

/// The account's extended public keys (Settings > Account > Extended Public Key, owner 2026-12-15), to
/// watch the account in another wallet. Two branches hold K's regular addresses: the chatting chain
/// (m/44'/111111'/0', the standard account other wallets open the same words on) and Manage Addresses'
/// (m/44'/111111'/1'). Quantum-protected addresses (m/22') have none: a kpub would show the keys they hide.
extension WalletManager {
    enum AccountKpubBranch: CaseIterable {
        case chatting
        case addresses

        var account: UInt32 { self == .chatting ? 0 : 1 }
        var path: String { "m/44'/111111'/\(account)'" }
    }

    /// The branch's kpub, or nil when it can't be made or doesn't match what K derives. Checked before it's
    /// handed out: the addresses it gives must be this account's own (the chatting address, Manage
    /// Addresses' first), so a wrong key is never shown. The chatting branch only for accounts on the
    /// standard path (an import from another wallet's path has no kpub that gives its chatting address).
    func accountKpub(_ branch: AccountKpubBranch) -> String? {
        if branch == .chatting, currentWalletSourceFamily != .kaspaStandard { return nil }
        guard let seedPhrase = try? getSeedPhrase(),
              var seed = BIP39.shared.mnemonicToSeed(seedPhrase.phrase, passphrase: seedPhrase.passphrase ?? "") else { return nil }
        defer { seed.zeroOut() }
        let master = deriveMasterKey(from: seed)
        let purpose = deriveChildKey(from: master, index: 44 | 0x80000000)
        let coinType = deriveChildKey(from: purpose, index: 111111 | 0x80000000)
        let account = deriveChildKey(from: coinType, index: branch.account | 0x80000000)
        guard let accountKey = try? P256K.Signing.PrivateKey(dataRepresentation: account.key).publicKey.dataRepresentation,
              let parentKey = try? P256K.Signing.PrivateKey(dataRepresentation: coinType.key).publicKey.dataRepresentation,
              let kpub = KaspaExtendedPublicKey.serialize(
                  publicKey: Data(accountKey), chainCode: account.chainCode, depth: 3,
                  parentPublicKey: Data(parentKey), childNumber: branch.account | 0x80000000),
              let parsed = KaspaExtendedPublicKey(kpubString: kpub) else { return nil }

        let network = SettingsViewModel.loadSettings().networkType
        switch branch {
        case .chatting:
            guard let own = currentWallet?.publicAddress,
                  let index = UInt32(exactly: currentChattingAddressIndex),
                  let derived = try? parsed.receiveAddress(at: index, network: network),
                  Self.accountAddressVariants(own).contains(where: { $0.lowercased() == derived.lowercased() }) else { return nil }
        case .addresses:
            guard let own = spendingAddress(at: 0),
                  let derived = try? parsed.receiveAddress(at: 0, network: network),
                  own.lowercased() == derived.lowercased() else { return nil }
        }
        return kpub
    }
}
