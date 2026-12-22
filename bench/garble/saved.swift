// Turns the app's saved typing history (Save Typing History, under Vibe Typing) into two files: a session run.sh scores, each line as typed
// and as it was sent, and `.history.jsonl`, each message with every change to it (typed, fixed, erased), for reading what went wrong.
//   swift bench/garble/saved.swift      then  bench/garble/run.sh <the .jsonl it names> <model.gguf>
// The Keychain asks once to let it open the key (README, Privacy). It writes a plain copy, only into ~/halftype-lab-private/garble/,
// readable by you alone and kept out of backups; Delete All in the app doesn't reach it, so delete it once scored.
// `meant` is what was sent, so a slip nobody put right counts as meant: read the lines again before trusting a score.
import CryptoKit
import Foundation
import Security

struct Edit: Codable { var ms: Int, at: Int, old: String, new: String, fix: Bool }
struct Record: Codable { var date: Date, context: String, text: String, typed: String?, history: [Edit]?, ended: String? }
struct Line: Encodable { var round = "app", context: String, keys: [[Float]], meant: String }

let home = FileManager.default.homeDirectoryForCurrentUser
let file = home.appendingPathComponent("Library/Application Support/Halftype/typing.sealed")
let out = home.appendingPathComponent("halftype-lab-private/garble/app-\(Int(Date().timeIntervalSince1970)).jsonl")

var item: CFTypeRef?
let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "app.halftype.typing", kSecReturnData as String: true]
guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let raw = item as? Data, raw.count == 32 else { fatalError("No saved-typing key, or the Keychain said no") }
let key = SymmetricKey(data: raw)

let records = try Data(contentsOf: file).split(separator: UInt8(ascii: "\n")).compactMap { line -> Record? in
    guard let sealed = Data(base64Encoded: Data(line)), let box = try? AES.GCM.SealedBox(combined: sealed), let json = try? AES.GCM.open(box, using: key) else { return nil }
    return try? JSONDecoder().decode(Record.self, from: json)
}
/// The keys that type it, as Fix.swift reads a field; nil if a character isn't on the keyboard.
func keys(_ text: Substring) -> [[Float]]? {
    var out: [[Float]] = []
    for c in text {
        let k: Character = c == "’" || c == "‘" ? "'" : c == "“" || c == "”" ? "\"" : c
        guard let a = k.asciiValue, (32..<127).contains(a) else { return nil }
        out.append([Float(a), Float(out.count * 100)])  // Order alone reads as well as real times (README).
    }
    return out
}
var lines: [Line] = []
for r in records {
    guard let typed = r.typed else { continue }
    // Fixes never cross a line break, so the two have the same lines.
    let was = typed.split(separator: "\n", omittingEmptySubsequences: false), now = r.text.split(separator: "\n", omittingEmptySubsequences: false)
    guard was.count == now.count else { continue }
    for i in was.indices where now[i].contains(where: \.isLetter) {
        guard let k = keys(was[i]) else { continue }
        lines.append(Line(context: r.context + now[..<i].map { $0 + "\n" }.joined(), keys: k, meant: String(now[i])))
    }
}
try FileManager.default.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
/// Private and out of backups before any text is in it.
func write(_ rows: [some Encodable], to url: URL) throws {
    guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { fatalError("Can't create \(url.path)") }
    var excluded = url, values = URLResourceValues()
    values.isExcludedFromBackup = true
    try excluded.setResourceValues(values)
    let encoder = JSONEncoder(), handle = try FileHandle(forWritingTo: url)
    try handle.write(contentsOf: Data(try rows.map { String(decoding: try encoder.encode($0), as: UTF8.self) }.joined(separator: "\n").utf8))
    try handle.close()
}
let histories = records.filter { $0.history != nil }, historyFile = out.deletingPathExtension().appendingPathExtension("history.jsonl")
try write(lines, to: out)
try write(histories, to: historyFile)
print("\(lines.count) lines to score from \(records.filter { $0.typed != nil }.count) of \(records.count) saved records: \(out.path)")
print("\(histories.count) messages with their history: \(historyFile.path)")
