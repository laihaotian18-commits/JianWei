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
    var buffer = [UInt8](repeating: 0, count: 65536), discard = false
    while true {
      let n = Darwin.read(input.fileDescriptor, &buffer, 65536)
      if n < 0 && errno == EINTR { continue }
      if n < 0 {
        try? input.close()
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
        return nil
      }
      if n == 0 { break }
      var start = 0
      while start < n {
        let end = buffer[start..<n].firstIndex(of: 10) ?? n
        if pending.count + end - start > 65536 { discard = true; result.invalid = true }
        if !discard { pending.append(contentsOf: buffer[start..<end]) }
        start = end + 1
        guard end < n else { break }
        defer { pending.removeAll(keepingCapacity: true); discard = false }
        guard !discard else { continue }
        let line = pending
        // Avoid date parsing for unrelated activity while draining the pipe.
        let category = line.dropFirst(25).drop(while: { $0 == 32 || $0 == 9 })
        if line.count >= 26 && (result.earliest.isInfinite || category.starts(with: "Sleep".utf8)) {
          autoreleasepool { result.parse(String(decoding: line, as: UTF8.self)) }
        }
      }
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
    // Retain the shared forecast floor (seven-day cycle plus 24-hour window)
    // for stale forecast activity while keeping the freshness estimate
    // anchored to the display window.
    let reach = min(lower, forecastFloor(now))
    live.removeAll { $0.b <= reach }
    return SleepWindow(spans: union((history?.spans ?? []) + live, reach, now),
      estimated: history?.invalid != false || (history?.earliest ?? .infinity) > lower || !live.isEmpty)
  }
}
