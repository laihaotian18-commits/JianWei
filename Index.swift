import CryptoKit
import Darwin
import Foundation
import SQLite3

typealias J = [String: Any]
func dict(_ x: Any?) -> J { x as? J ?? [:] }
func key(_ x: Any?) -> String {
  guard let s = x as? String, !s.isEmpty, s.utf8.count <= 128,
    s.utf8.allSatisfy({
      $0 >= 45 && $0 <= 57 || $0 >= 65 && $0 <= 90 || $0 >= 97 && $0 <= 122 || $0 == 95 || $0 == 58
    })
  else { return "" }
  return s
}
func num(_ x: Any?) -> Int? {
  guard let n = x as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue >= 0,
    n.doubleValue < 1e12, Double(n.intValue) == n.doubleValue
  else { return nil }
  return n.intValue
}
let precise: ISO8601DateFormatter = {
  let f = ISO8601DateFormatter()
  f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
  return f
}()
let simple = ISO8601DateFormatter()
struct Usage: Codable, Hashable {
  var n: Int, i: Int, c: Int, o: Int
  init?(_ d: J) {
    guard let t = num(d["total_tokens"]) else { return nil }
    n = t
    i = num(d["input_tokens"]) ?? -1
    c = num(d["cached_input_tokens"] ?? d["cache_read_input_tokens"]) ?? -1
    #if CHECKS
      if c < 0 { probe["cacheMissing", default: 0] += 1 }
      if c > i { probe["cacheExceeds", default: 0] += 1 }
      if d["cache_creation_input_tokens"] != nil || d["cache_write_input_tokens"] != nil {
        probe["writeField", default: 0] += 1
      }
    #endif
    o = num(d["output_tokens"]) ?? -1
    for field in ["cache_creation_input_tokens", "cache_write_input_tokens"] {
      if let value = d[field], num(value) != 0 { c = -1 }
    }
  }
  func diff(_ b: Usage) -> Usage {
    var a = self
    a.n -= b.n
    a.i = b.i < 0 ? -1 : i - b.i
    a.c = b.c < 0 ? -1 : c - b.c
    a.o = b.o < 0 ? -1 : o - b.o
    return a
  }
  var valid: Bool { i >= c && c >= 0 && o >= 0 && i + o == n }
}
struct Sample: Codable, Hashable {
  var t: Double, pool: String, slot: String, minutes: Int, reset: Double, used: Double
}
struct Event: Codable, Hashable {
  var t: Double, kind: String, turn: String, model: String = "", eid: String = "",
    total: Usage? = nil, last: Usage? = nil, samples: [Sample] = [], ordinal: Int? = nil
  var effort: String?, reasoning: Int?
}
struct TurnInfo: Codable, Equatable { let model, effort: String }
struct Issue: Codable, Equatable {
  let reason: String
  let time: Double?
}
func prefixTime(_ data: Data) -> Double? {
  let s = String(decoding: data.prefix(128), as: UTF8.self)
  guard let key = s.range(of: "\"timestamp\""), let q = s[key.upperBound...].firstIndex(of: "\"")
  else { return nil }
  let value = String(s[s.index(after: q)...].prefix(while: { $0 != "\"" }))
  return (precise.date(from: value) ?? simple.date(from: value))?.timeIntervalSince1970
}
// Preserve object structure across chunk boundaries. Never parse strings as embedded JSON.
private struct Envelope {
  var bytes = [UInt8](), quoted = false, escape = false, start = 0, dropped = false, arrays = 0,
    failed = false
  mutating func push(_ data: Data) {
    guard !failed else { return }
    for b in data {
      guard bytes.count < 65536 else {
        failed = true
        return
      }
      if quoted {
        let end = !escape && b == 34
        escape = !escape && b == 92
        if arrays == 0 {
          if end {
            bytes.append(34)
          } else if !dropped {
            if bytes.count - start >= 512 {
              bytes.removeSubrange(start...)
              dropped = true
            } else {
              bytes.append(b)
            }
          }
        }
        if end { quoted = false }
      } else if b == 34 {
        quoted = true
        dropped = false
        escape = false
        if arrays == 0 {
          bytes.append(b)
          start = bytes.count
        }
      } else if b == 91 {
        if arrays == 0 { bytes.append(b) }
        arrays += 1
      } else if b == 93 {
        arrays -= 1
        if arrays < 0 {
          failed = true
          return
        }
        if arrays == 0 { bytes.append(b) }
      } else if arrays == 0 {
        bytes.append(b)
      }
    }
  }
}
private let responseHeader = try! NSRegularExpression(
  pattern:
    #"^\s*\{\s*(?:"timestamp"\s*:\s*"[0-9TZ:.+-]+"\s*,\s*)?"type"\s*:\s*"response_item"\s*[,}]"#)
private func responseOnly(_ data: Data) -> Bool {
  let head = data.prefix(192)
  guard head.range(of: Data("response_item".utf8)) != nil else { return false }
  let s = String(decoding: head, as: UTF8.self)
  return responseHeader.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
}
struct Page: Codable, Equatable {
  let first: Int, fork: String, cutoff: Int?, source: String, end: Int?, bytes: Int?
  var ends = [Int]()
}
// A later page merged into one logical session starts its own cumulative baseline.
struct PageBreak: Codable, Equatable {
  let index: Int, first: Int, fork: String, cutoff: Int?, source: String, end: Int?, bytes: Int?
  var rollout: String = ""
  init(index: Int, page: Page, rollout: String = "") {
    self.index = index
    first = page.first
    fork = page.fork
    cutoff = page.cutoff
    source = page.source
    end = page.end
    bytes = page.bytes
    self.rollout = rollout
  }
}
struct Log: Codable, Equatable {
  var page: Page?, pageInvalid = false
  var pageBreaks: [PageBreak]? = nil
  var pageRollouts: [String]? = nil
  var rawPageOffsets: Bool? = true
  var rollout: String? = nil
  var identitySchema: Int? = 1
  var detailSchema: Int? = 1
  var contexts: [String: TurnInfo]? = [:]
  // A compressed prefix is evidence only, never a billable rollout.
  var proofStamp: String?
  fileprivate mutating func oversized(_ env: Envelope, expected: String, rawEnd: Int) {
    let data = Data(env.bytes)
    guard !env.failed, !env.quoted, env.arrays == 0,
      let j = (try? JSONSerialization.jsonObject(with: data)) as? J
    else {
      reject("oversize.unresolved", prefixTime(data))
      return
    }
    let type = key(j["type"])
    let k = key(dict(j["payload"])["type"])
    let known = [
      "token_count", "task_started", "task_complete", "turn_aborted", "agent_message",
      "user_message", "agent_reasoning", "exec_command_end", "function_call_output",
      "patch_apply_end", "mcp_tool_call_end", "collab_agent_spawn_end", "collab_waiting_end",
      "web_search_end", "tool_result", "context_compacted",
    ]
    let label: String
    switch type {
    case "compacted", "response_item", "turn_context", "session_meta": label = type
    case "event_msg" where !k.isEmpty:
      label = "event_msg." + (known.contains(k) ? k : "nonMeterNonBoundary")
    default:
      reject("oversize.unresolved", prefixTime(data))
      return
    }
    let stamp = j["timestamp"] as? String ?? ""
    issues.append(
      Issue(
        reason: "classified." + label,
        time: (precise.date(from: stamp) ?? simple.date(from: stamp))?.timeIntervalSince1970))
    line(data, expected: expected, rawEnd: rawEnd)
  }
  var issues = [Issue](), foreignMeta = 0
  var foreignID: String?, foreignTime: Double?
  mutating func reject(_ reason: String, _ t: Double?) {
    bad += 1
    issues.append(Issue(reason: reason, time: t))
  }
  var id = "", fork = "", parent = "", turn = "", model = "", events = [Event](), bad = 0,
    offset = 0, size = 0, stamp = 0.0, edge = Data(), archive = false, origin = false
  mutating func line(_ data: Data, expected: String, rawEnd: Int? = nil) {
    guard !data.isEmpty else { return }
    guard let j = (try? JSONSerialization.jsonObject(with: data)) as? J else {
      reject("invalidJSON", prefixTime(data))
      return
    }
    let p = dict(j["payload"])
    let type = key(j["type"])
    let ordinal = num(j["ordinal"])
    if type == "session_meta", ordinal != nil || p["history_base"] != nil {
      let h = dict(p["history_base"])
      if offset != 0 || page != nil || ordinal == nil { pageInvalid = true }
      page = Page(first: ordinal ?? 0, fork: key(p["forked_from_id"]),
        cutoff: num(p["forked_from_ordinal_exclusive"]), source: key(h["thread_id"]),
        end: num(h["end_ordinal_exclusive"]), bytes: num(h["end_byte_offset"]))
    }
    if let first = page?.first, let count = page?.ends.count {
      if ordinal != first + count { pageInvalid = true }
      page?.ends.append(rawEnd ?? (offset + data.count + 1))
    }
    if type == "session_meta" {
      let sid = key(p["id"])
      guard !sid.isEmpty else {
        reject("metaID", prefixTime(data))
        return
      }
      if !expected.isEmpty && sid != expected {
        foreignMeta += 1
        if events.isEmpty && foreignMeta == 1 {
          foreignID = sid
          let stamp = j["timestamp"] as? String ?? ""
          foreignTime = (precise.date(from: stamp) ?? simple.date(from: stamp))?.timeIntervalSince1970
        } else { foreignID = "" }
        return
      }
      if id.isEmpty || id == sid || !origin || (expected.isEmpty && key(p["forked_from_id"]) == id)
      {
        id = sid
        origin = true
        let sub = dict(dict(dict(p["source"])["subagent"])["thread_spawn"])
        parent = key(sub["parent_thread_id"] ?? p["parent_thread_id"] ?? p["parent_session_id"])
        fork = key(p["forked_from_id"] ?? p["forked_from"] ?? p["forked_from_thread_id"])
      }
      return
    }
    let k = key(p["type"])
    let tid = key(p["turn_id"] ?? j["turn_id"])
    if type == "turn_context" {
      guard !tid.isEmpty else { return }
      if turn.isEmpty { turn = tid }
      contexts?[tid] = TurnInfo(model: key(p["model"]), effort: key(p["effort"]))
      return
    }
    guard type == "event_msg",
      [
        "task_started", "task_complete", "turn_aborted", "token_count", "agent_message",
        "agent_reasoning", "exec_command_end", "function_call_output",
      ].contains(k)
    else { return }
    let s = j["timestamp"] as? String ?? ""
    guard let t = (precise.date(from: s) ?? simple.date(from: s))?.timeIntervalSince1970 else {
      reject("timestamp", nil)
      return
    }
    if k == "task_started" {
      turn = tid
      model = ""
    }
    let info = dict(p["info"])
    let m = key(p["model"] ?? info["model"])
    let bound = tid.isEmpty ? turn : tid
    let context = contexts?[bound]
    var e = Event(
      t: t, kind: k, turn: bound, model: m.isEmpty ? (context?.model ?? "") : m,
      eid: key(p["event_id"] ?? j["event_id"] ?? p["request_id"]))
    e.effort = context?.effort
    if k == "token_count" {
      e.reasoning = num(dict(info["last_token_usage"])["reasoning_output_tokens"])
      e.total = Usage(dict(info["total_token_usage"]))
      e.last = Usage(dict(info["last_token_usage"]))
      if !info.isEmpty && e.total == nil {
        reject(info["total_token_usage"] == nil ? "missingTotal" : "invalidTotal", t)
      }
      let r = dict(p["rate_limits"])
      for slot in ["primary", "secondary"] {
        let q = dict(r[slot])
        guard let u = q["used_percent"] as? Double, (0...100).contains(u),
          let w = num(q["window_minutes"] ?? q["window_duration_mins"]), w > 0,
          let reset = num(q["resets_at"]), Double(reset) > t
        else { continue }
        e.samples.append(
          Sample(
            t: t, pool: key(r["limit_id"]) + ":" + key(r["plan_type"]), slot: slot, minutes: w,
            reset: Double(reset), used: u))
      }
    }
    e.ordinal = ordinal
    events.append(e)
    if k == "task_complete" || k == "turn_aborted" {
      contexts?.removeValue(forKey: bound)
      if bound == turn { turn = "" }
      model = ""
    }
  }
}
func displayName(_ id: String, _ names: [String: String]) -> String {
  guard let title = names[id] else { return "会话 · " + id.suffix(8) }
  return names.contains(where: { $0.key != id && $0.value == title })
    ? title + " · " + id.suffix(8) : title
}
// UI only. No title is part of a Codable index object or a diagnostic.
func readNames(_ root: URL, _ ids: [String]) -> [String: String] {
  let selected = Set(ids.prefix(4))
  var names = [String: String]()
  guard !selected.isEmpty, let f = try? safeOpen(root.appendingPathComponent("session_index.jsonl"))
  else { return [:] }
  defer { try? f.close() }
  var line = Data()
  var skip = false
  while let block = try? f.read(upToCount: 65536), !block.isEmpty {
    for byte in block {
      if byte == 10 {
        if !skip {
          autoreleasepool {
            guard let j = (try? JSONSerialization.jsonObject(with: line)) as? J,
              let id = j["id"] as? String, selected.contains(id),
              let title = j["thread_name"] as? String
            else { return }
            let text = title.trimmingCharacters(in: .whitespacesAndNewlines)
            names[id] = text.isEmpty ? nil : text
          }
        }
        line.removeAll(keepingCapacity: true)
        skip = false
      } else if line.count < 65536 {
        line.append(byte)
      } else {
        skip = true
      }
    }
  }
  return names
}
enum Failure: Error { case storage, read, changed, check }
let fm = FileManager.default
let home = URL(
  fileURLWithPath: ProcessInfo.processInfo.environment["CODEX_HOME"]
    ?? fm.homeDirectoryForCurrentUser.appendingPathComponent(".codex").path)
func safeOpen(_ u: URL) throws -> FileHandle {
  let fd = open(u.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
  var st = stat()
  guard fd >= 0, fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1 else {
    if fd >= 0 { close(fd) }
    throw Failure.read
  }
  return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
}
func digest(_ f: FileHandle, _ n: Int) throws -> Data {
  var h = SHA256()
  for pos in Set([0, max(0, n / 2 - 2048), max(0, n - 4096)]).sorted() {
    try f.seek(toOffset: UInt64(pos))
    h.update(data: try f.read(upToCount: min(4096, n - pos)) ?? Data())
  }
  return Data(h.finalize())
}
final class Index {
  var db: OpaquePointer?, files = [String: Log](), loaded = false, bytes = 0, errors = 0
  init(_ path: String = ":memory:") throws {
    guard sqlite3_open(path, &db) == SQLITE_OK else { throw Failure.storage }
    sqlite3_busy_timeout(db, 1500)
    try sql("CREATE TABLE IF NOT EXISTS cache(k TEXT PRIMARY KEY,v BLOB NOT NULL)")
  }
  deinit { sqlite3_close(db) }
  func sql(_ s: String) throws {
    guard sqlite3_exec(db, s, nil, nil, nil) == SQLITE_OK else { throw Failure.storage }
  }
  func load() throws {
    var stmt: OpaquePointer?
    defer { sqlite3_finalize(stmt) }
    guard sqlite3_prepare_v2(db, "SELECT k,v FROM cache", -1, &stmt, nil) == SQLITE_OK else {
      throw Failure.storage
    }
    while sqlite3_step(stmt) == SQLITE_ROW {
      let k = String(cString: sqlite3_column_text(stmt, 0))
      let d = Data(bytes: sqlite3_column_blob(stmt, 1), count: Int(sqlite3_column_bytes(stmt, 1)))
      if let entry = try? PropertyListDecoder().decode(Log.self, from: d), entry.detailSchema == 1 {
        files[k] = entry
      }
    }
    loaded = true
  }
  func save(_ k: String, _ l: Log) throws {
    var stmt: OpaquePointer?
    defer { sqlite3_finalize(stmt) }
    guard
      sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO cache VALUES ('\(k)',?)", -1, &stmt, nil)
        == SQLITE_OK
    else { throw Failure.storage }
    let d = try PropertyListEncoder().encode(l)
    try d.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
      guard sqlite3_bind_blob(stmt, 1, p.baseAddress, Int32(p.count), nil) == SQLITE_OK,
        sqlite3_step(stmt) == SQLITE_DONE
      else { throw Failure.storage }
    }
  }
  private var dirs = [URL: String](), paths = [URL: String]()
  private var archives = [String: [URL]](), watched = [URL: String]()
  private var failedProofs = [String: Double]()
  var decoder = ["/usr/bin/zstd", "/opt/homebrew/bin/zstd", "/usr/local/bin/zstd"]
    .first(where: fm.isExecutableFile(atPath:))
  var decodes = 0, proofBytes = 0
  private func version(_ a: stat) -> String {
    key(a) + "_\(a.st_size)_\(a.st_mtimespec.tv_sec)_\(a.st_mtimespec.tv_nsec)_\(a.st_ctimespec.tv_sec)_\(a.st_ctimespec.tv_nsec)_\(a.st_nlink)"
  }
  private func version(_ url: URL) -> String {
    var a = stat()
    return lstat(url.path, &a) == 0 ? version(a) : "-"
  }
  private func decode(_ url: URL, _ id: String, _ limit: Int, _ stamp: String,
                      _ deadline: Double, _ executable: String) throws -> Log {
    let file = try safeOpen(url)
    defer { try? file.close() }
    var a = stat()
    guard fstat(file.fileDescriptor, &a) == 0, version(a) == stamp,
      a.st_size > 0, a.st_size <= 64 << 20 else { throw Failure.read }
    let process = Process(), pipe = Pipe(), reader = pipe.fileHandleForReading
    process.executableURL = URL(fileURLWithPath: executable)
    process.environment = [:]
    process.arguments = ["-dcq", "-M32MB"]
    process.standardInput = file; process.standardOutput = pipe; process.standardError = FileHandle.nullDevice
    try process.run(); decodes += 1
    let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
    DispatchQueue.global().asyncAfter(deadline: .now() + max(0, deadline - ProcessInfo.processInfo.systemUptime), execute: timeout)
    defer {
      timeout.cancel(); try? reader.close()
      if process.isRunning { process.terminate() }
      process.waitUntilExit()
    }
    var log = Log(), pos = 0, env = Envelope()
    while pos < limit {
      try autoreleasepool {
        guard ProcessInfo.processInfo.systemUptime < deadline,
          let block = try reader.read(upToCount: min(65536, limit - pos)), !block.isEmpty else { throw Failure.read }
        proofBytes += block.count
        defer { pos += block.count }
        var start = 0
        while start < block.count {
          let end = block[start...].firstIndex(of: 10) ?? block.count
          env.push(block[start..<end])
          guard !env.failed else { throw Failure.read }
          if end < block.count {
            guard !env.quoted, env.arrays == 0 else { throw Failure.read }
            log.line(Data(env.bytes), expected: id, rawEnd: pos + end + 1)
            log.offset = pos + end + 1
            guard !log.pageInvalid, log.bad == 0, let page = log.page, page.ends.last == log.offset,
              page.ends.count <= 20000, log.events.count <= 10000 else { throw Failure.read }
            env = Envelope()
          }
          start = end + 1
        }
      }
    }
    // Probe EOF for decoder errors on a complete frame; never drain an unused suffix.
    if try reader.read(upToCount: 1)?.isEmpty != false {
      process.waitUntilExit()
      guard process.terminationStatus == 0 else { throw Failure.read }
    }
    guard log.offset == limit, version(url) == stamp, ProcessInfo.processInfo.systemUptime < deadline,
      log.origin ? log.id == id && log.foreignMeta == 0 : log.foreignMeta == 1 && log.foreignID != nil
    else { throw Failure.read }
    log.id = id; log.archive = true; log.proofStamp = stamp
    return log
  }
  private func attachProofs(_ next: inout [String: Log], _ catalog: [String: [URL]]) throws {
    for k in next.keys.filter({ $0.hasPrefix("-") }) { next.removeValue(forKey:k) }
    watched = [:]
    guard !catalog.isEmpty, let decoder, fm.isExecutableFile(atPath: decoder) else { return }
    failedProofs = failedProofs.filter { $0.value > ProcessInfo.processInfo.systemUptime }
    let plain = Set(next.values.map(\.id))
    var queue = next.values.compactMap(\.page).filter { !$0.source.isEmpty }.sorted { ($0.bytes ?? 0) < ($1.bytes ?? 0) }
    var seen = Set<String>(), budget = 64 << 20
    let deadline = ProcessInfo.processInfo.systemUptime + 6
    while let p = queue.popLast() {
      let id = p.source
      // A logical session can have an uncompressed continuation page whose prefix
      // lives at an earlier ordinal in a compressed page of the same session.
      let continuesProof = next.values.contains { l in
        l.proofStamp == nil && l.origin && l.foreignMeta == 0 && l.page?.source == id &&
          (l.page?.first ?? 0) > 0 && l.page?.end == l.page?.first && (l.page?.bytes ?? 0) > 0
      }
      guard (!plain.contains(id) || continuesProof), let candidates = catalog[id], candidates.count == 1,
        let url = candidates.first, let n = p.bytes, n > 0, n <= 32 << 20, n <= budget,
        p.end == p.first, seen.count < 8, seen.insert(id).inserted else { continue }
      budget -= n
      let stamp = version(url), k = "-" + stamp + "_\(n)"
      watched[url] = stamp
      let log: Log
      if let cached = files[k], cached.proofStamp == stamp, cached.id == id, cached.offset == n {
        log = cached
      } else {
        let now = ProcessInfo.processInfo.systemUptime
        guard now < deadline, (failedProofs[k] ?? 0) <= now else { continue }
        do { log = try decode(url, id, n, stamp, deadline, decoder) }
        catch { failedProofs[k] = now + 60; continue }
        try save(k, log)
      }
      next[k] = log
      if let parent = log.page, !parent.source.isEmpty { queue.append(parent) }
    }
  }
  private func key(_ a: stat) -> String {
    "\(a.st_dev)_\(a.st_ino)_\(a.st_birthtimespec.tv_sec)_\(a.st_birthtimespec.tv_nsec)"
  }
  private func mark(_ u: URL) -> String {
    var a = stat()
    guard lstat(u.path, &a) == 0 else { return "-\(errno)" }
    return key(a) + "_\(a.st_mtimespec.tv_sec)_\(a.st_mtimespec.tv_nsec)"
  }
  // Only the index queue accesses this in-memory inventory. Never persist paths.
  var inventories = 0
  // Only the live worker opts in. Durable snapshots always pair events and cursor.
  var checkpointInterval = 0.0
  private var savedAt = [String: Double]()
  private(set) var saveCount = 0
  func poll(_ root: URL) throws -> [Log]? {
    saveCount = 0
    bytes = 0
    guard !dirs.isEmpty, errors == 0, !failedProofs.values.contains(where: { $0 <= ProcessInfo.processInfo.systemUptime }),
      watched.allSatisfy({ version($0.key) == $0.value }),
      dirs.allSatisfy({ mark($0.key) == $0.value }) else {
      return try scan(root)
    }
    var changed = [URL]()
    for (url, k) in paths {
      var a = stat()
      guard lstat(url.path, &a) == 0, a.st_nlink == 1, key(a) == k, let l = files[k] else {
        return try scan(root)
      }
      let stamp = Double(a.st_mtimespec.tv_sec) + Double(a.st_mtimespec.tv_nsec) / 1e9
      if a.st_size != l.size || stamp != l.stamp { changed.append(url) }
    }
    if changed.isEmpty { return nil }
    let prior = files
    let updated = try scan(root, only: changed)
    // A response-only append on an unpaged file cannot change any measurement.
    // Still commit its cursor. Never skip changed proof boundaries or rewritten history.
    guard errors == 0, prior.count == files.count,
      prior.keys.filter({ $0.hasPrefix("-") }).allSatisfy({ files[$0] != nil }) else { return updated }
    for url in changed {
      guard let k = paths[url], var old = prior[k], let new = files[k], old.page == nil,
        new.page == nil, new.size > old.size else { return updated }
      old.offset = new.offset; old.size = new.size; old.stamp = new.stamp; old.edge = new.edge
      if old != new { return updated }
    }
    return nil
  }
  func scan(_ root: URL, only: [URL]? = nil) throws -> [Log] {
    if !loaded { try load() }
    bytes = 0
    errors = 0
    var next = only == nil ? [String: Log]() : files
    var work = [(URL, Bool)]()
    var newDirs = dirs
    var newPaths = paths
    var catalog = only == nil ? [:] : archives
    if let only {
      work = only.map { ($0, files[paths[$0]!]!.archive) }
    } else {
      inventories += 1
      newDirs = [:]
      newPaths = [:]
      for name in ["sessions", "archived_sessions"] {
        let dir = root.appendingPathComponent(name)
        newDirs[dir] = mark(dir)
        var st = stat()
        if lstat(dir.path, &st) != 0 {
          if errno != ENOENT { errors += 1 }
          continue
        }
        guard st.st_mode & S_IFMT == S_IFDIR,
          let it = fm.enumerator(
            at: dir, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles],
            errorHandler: { _, _ in
              self.errors += 1
              return true
            })
        else {
          errors += 1
          continue
        }
        for case let url as URL in it {
          if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            newDirs[url] = mark(url)
          } else if url.pathExtension == "jsonl" {
            work.append((url, name != "sessions"))
          } else if name == "archived_sessions", url.lastPathComponent.hasSuffix(".jsonl.zst") {
            let id = String(url.lastPathComponent.dropLast(10).suffix(36))
            if UUID(uuidString: id) != nil { catalog[id, default: []].append(url) }
          }
        }
      }
    }
    var checkpoints = savedAt
    let clock = ProcessInfo.processInfo.systemUptime
    try sql("BEGIN IMMEDIATE")
    defer { if sqlite3_get_autocommit(db) == 0 { try? sql("ROLLBACK") } }
    for (url, arch) in work {
      do {
        try autoreleasepool {
          let f = try safeOpen(url)
          defer { try? f.close() }
          var a = stat()
          guard fstat(f.fileDescriptor, &a) == 0 else { throw Failure.read }
          let k =
            "\(a.st_dev)_\(a.st_ino)_\(a.st_birthtimespec.tv_sec)_\(a.st_birthtimespec.tv_nsec)"
          let size = Int(a.st_size)
          let stamp = Double(a.st_mtimespec.tv_sec) + Double(a.st_mtimespec.tv_nsec) / 1e9
          if only != nil && paths[url] != k { throw Failure.changed }
          newPaths[url] = k
          var l = files[k] ?? Log()
          if l.foreignMeta > 0 && l.foreignID == nil { l = Log() }
          if l.page != nil && l.rawPageOffsets != true { l = Log() }
          if l.identitySchema != 1 { l = Log() }
          if l.size == size && l.stamp == stamp && l.archive == arch {
            next[k] = l
            return
          }
          let stem = url.deletingPathExtension().lastPathComponent
          let tail = String(stem.suffix(36))
          // Revert pages use <thread>_<rollout>.jsonl; the trailing UUID is not the session identity.
          var expected = UUID(uuidString: tail) != nil ? tail : ""
          if expected != "", stem.count > 37,
            stem[stem.index(stem.endIndex, offsetBy: -37)] == "_"
          {
            let thread = String(stem.dropLast(37).suffix(36))
            if UUID(uuidString: thread) != nil { expected = thread }
          }
          if size < l.size || (size == l.size && stamp != l.stamp) || l.rollout == nil { l = Log() }
          l.rollout = UUID(uuidString: tail) != nil ? tail : ""
          if l.offset > 0 {
            let hash = try digest(f, l.offset)
            if hash != l.edge { l = Log() }
          }
          try f.seek(toOffset: UInt64(l.offset))
          let continued = l.offset > 0 && size > l.size
          var pos = l.offset
          var line = Data()
          var large = false
          var skipBody = false
          var envelope = Envelope()
          while pos < size {
            try autoreleasepool {
              guard let chunk = try f.read(upToCount: min(size - pos, 262144)), !chunk.isEmpty
              else { throw Failure.changed }
              bytes += chunk.count
              defer { pos += chunk.count }
              var start = 0
              while start < chunk.count {
                let end = chunk[start...].firstIndex(of: 10) ?? chunk.count
                if !large && line.count + end - start > 2_097_152 {
                  large = true
                  // Paged responses may put the ordinal after the payload.
                  skipBody = l.page == nil && responseOnly(line)
                  if !skipBody { envelope.push(line) }
                  line = Data()
                }
                if large {
                  if !skipBody { envelope.push(chunk[start..<end]) }
                } else {
                  line.append(chunk[start..<end])
                }
                if end < chunk.count {
                  let rawEnd = pos + end + 1
                  if large {
                    if !skipBody { autoreleasepool { l.oversized(envelope, expected: expected, rawEnd: rawEnd) } }
                    envelope = Envelope()
                    skipBody = false
                  } else if l.page != nil || !responseOnly(line) {
                    autoreleasepool { l.line(line, expected: expected, rawEnd: rawEnd) }
                  }
                  if l.page != nil && l.page?.ends.last != rawEnd { l.pageInvalid = true }
                  l.offset = rawEnd
                  line.removeAll(keepingCapacity: true)
                  large = false
                }
                start = end + 1
              }
            }
          }
          if l.id.isEmpty { l.id = expected.isEmpty ? k : expected }
          l.archive = arch
          l.edge = try digest(f, l.offset)
          l.size = size
          l.stamp = stamp
          if only == nil || !continued || clock - (savedAt[k] ?? -.infinity) >= checkpointInterval {
            try save(k, l)
            saveCount += 1
            checkpoints[k] = clock
            if l.size > 8_000_000 { sqlite3_db_release_memory(db) }
          }
          next[k] = l
        }
      } catch Failure.storage { throw Failure.storage } catch { errors += 1 }
    }
    if errors > 0 && next.isEmpty { throw Failure.read }
    try attachProofs(&next, catalog)
    archives = catalog
    if errors == 0 {
      for k in files.keys where next[k] == nil {
        guard k.allSatisfy({ $0.isNumber || $0 == "_" || $0 == "-" }) else { throw Failure.storage }
        try sql("DELETE FROM cache WHERE k='\(k)'")
      }
    }
    try sql("COMMIT")
    savedAt = only == nil ? checkpoints.filter { next[$0.key] != nil } : checkpoints
    dirs = newDirs
    paths = newPaths
    files = next
    return next.keys.sorted().compactMap { next[$0] }
  }
}
