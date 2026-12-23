import Foundation

struct SleepWindow: Equatable {
  var spans = [Span]()
  var estimated = false
}
// Both inputs are clipped, sorted, disjoint half-open intervals.
func awake(_ tasks: [Span], _ sleep: [Span]) -> [Span] {
  var out = [Span](), i = 0
  for task in tasks {
    var a = task.a
    while i < sleep.count && sleep[i].b <= a { i += 1 }
    var j = i
    while j < sleep.count && sleep[j].a < task.b {
      if a < sleep[j].a { out.append(Span(a, sleep[j].a)) }
      a = max(a, sleep[j].b)
      if a >= task.b { break }
      j += 1
    }
    if a < task.b { out.append(Span(a, task.b)) }
  }
  return out
}

struct SleepReader {
  var spans = [Span](), earliest = Double.infinity, invalid = false
  let date: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
    return f
  }()
  mutating func parse(_ line: String) {
    let fields = line.split(maxSplits: 4, whereSeparator: { $0.isWhitespace })
    guard fields.count == 5, fields[0].count == 10, fields[1].count == 8,
          fields[2].count == 5, let t = date.date(from: fields.prefix(3).joined(separator: " "))?.timeIntervalSince1970 else { return }
    earliest = min(earliest, t)
    // Never join a Sleep to a later full Wake across maintenance periods.
    guard fields[3] == "Sleep" else { return }
    let body = fields[4].trimmingCharacters(in: .whitespacesAndNewlines)
    let words = body.split(whereSeparator: { $0.isWhitespace })
    guard words.starts(with: ["Entering", "Sleep"]) else { return }
    guard let tail = words.last, tail.hasSuffix("secs"),
          let seconds = Int(tail == "secs" ? words[words.count-2] : tail.dropLast(4)),
          (0...31536000).contains(seconds) else { invalid = true; return }
    if seconds > 0 { spans.append(Span(t, t + Double(seconds))) }
  }
  static func read() -> SleepReader? {
    let process = Process(), pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
    process.arguments = ["-g", "log"]
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch { return nil }
    DispatchQueue.global().asyncAfter(deadline: .now() + 8) {
      if process.isRunning { process.terminate() }
    }
    var result = SleepReader(), pending = Data()
    let input = pipe.fileHandleForReading
    while true {
      let chunk = input.availableData
      if chunk.isEmpty { break }
      pending.append(chunk)
      while let end = pending.firstIndex(of: 10) {
        let line = pending[..<end]
        // Avoid date parsing for unrelated activity while draining the pipe.
        let category = line.dropFirst(25).drop(while: { $0 == 32 || $0 == 9 })
        if line.count >= 26 && (result.earliest.isInfinite || category.starts(with: "Sleep".utf8)) {
          autoreleasepool { result.parse(String(decoding: line, as: UTF8.self)) }
        }
        pending.removeSubrange(...end)
      }
      if pending.count > 65536 { pending.removeAll(); result.invalid = true }
    }
    process.waitUntilExit()
    return process.terminationStatus == 0 && result.earliest.isFinite && !result.spans.isEmpty ? result : nil
  }
}

// Confined to Store's serial worker. Notification pairs are provisional until history arrives.
struct SleepLedger {
  var live = [Span](), history: SleepReader?, last = -Double.infinity
  mutating func snapshot(_ now: Double, load: () -> SleepReader? = SleepReader.read) -> SleepWindow {
    if now < last || now - last >= 300 {
      last = now
      if let fresh = load(), !fresh.spans.isEmpty {
        history = fresh
        live.removeAll { pair in fresh.spans.contains { $0.a < pair.b && pair.a < $0.b } }
      } else { history?.invalid = true }
    }
    let lower = min(now - 86400, Calendar.current.startOfDay(for: Date(timeIntervalSince1970: now)).timeIntervalSince1970)
    live.removeAll { $0.b <= lower }
    return SleepWindow(spans: union((history?.spans ?? []) + live, lower, now),
      estimated: history?.invalid != false || (history?.earliest ?? .infinity) > lower || !live.isEmpty)
  }
}
