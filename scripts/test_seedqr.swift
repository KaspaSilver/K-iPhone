// swiftc -parse-as-library -o /tmp/seedqr KaChat/Utilities/SeedQR.swift scripts/test_seedqr.swift && /tmp/seedqr
// Checks SeedQR against KasSigner's vectors (../KasSigner/spec/vectors/v107/seedqr) and round trips.
import Foundation

@main struct TestSeedQR {
    static func main() {
        let list = try! String(contentsOfFile: "KaChat/Resources/english.txt", encoding: .utf8)
            .split(whereSeparator: \.isNewline).map(String.init)
        precondition(list.count == 2048)
        let vectors = "../KasSigner/spec/vectors/v107/seedqr/"
        var failed = 0
        func check(_ name: String, _ got: [String]?, _ want: [String]) {
            if got != want { failed += 1; print("FAIL \(name): \(got?.joined(separator: " ") ?? "nil")") }
        }
        let abandon12 = Array(repeating: "abandon", count: 11) + ["about"]
        let abandon24 = Array(repeating: "abandon", count: 23) + ["art"]
        let zoo12 = Array(repeating: "zoo", count: 11) + ["wrong"]
        for (file, want) in [("abandon12", abandon12), ("abandon24", abandon24), ("zoo12", zoo12)] {
            let compact = try! Data(contentsOf: URL(fileURLWithPath: vectors + file + ".compact"))
            let standard = String(data: try! Data(contentsOf: URL(fileURLWithPath: vectors + file + ".standard")), encoding: .utf8)!
            check(file + ".compact", SeedQR.words(scannedText: nil, payload: compact, wordList: list), want)
            check(file + ".standard", SeedQR.words(scannedText: standard, payload: nil, wordList: list), want)
            if SeedQR.standard(want, wordList: list) != standard.trimmingCharacters(in: .whitespacesAndNewlines) {
                failed += 1; print("FAIL encode \(file)")
            }
            check(file + ".plain", SeedQR.words(scannedText: want.joined(separator: " "), payload: nil, wordList: list), want)
        }
        // round trips of random seeds through Compact -> words -> Standard -> words
        for n in 0..<500 {
            let bytes = Data((0..<(n % 2 == 0 ? 16 : 32)).map { _ in UInt8.random(in: 0...255) })
            guard let words = SeedQR.words(fromCompact: bytes, wordList: list),
                  let digits = SeedQR.standard(words, wordList: list),
                  SeedQR.words(fromStandard: digits, wordList: list) == words else { failed += 1; print("FAIL round trip \(n)"); continue }
        }
        // refusals: a bad checksum, a wrong length, a non-word
        if SeedQR.standard(Array(repeating: "abandon", count: 12), wordList: list) != nil { failed += 1; print("FAIL bad checksum taken") }
        if SeedQR.words(scannedText: String(repeating: "0", count: 47), payload: nil, wordList: list) != nil { failed += 1; print("FAIL 47 digits taken") }
        if SeedQR.words(scannedText: "kaspa:qqxyz", payload: Data(repeating: 1, count: 20), wordList: list) != nil { failed += 1; print("FAIL junk taken") }
        print(failed == 0 ? "all passed" : "\(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }
}
