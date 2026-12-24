#if WATCHCHECK
  import Foundation
  import Combine
  @main struct WatchChecks {
    static func waitState(_ store: Store, _ expected: ReadState) throws {
      let limit = ProcessInfo.processInfo.systemUptime + 8
      while store.readState != expected && ProcessInfo.processInfo.systemUptime < limit {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
      }
      guard store.readState == expected else {
        print("state timeout", store.readState, store.message)
        throw Failure.check
      }
    }
    // Synthetic store-level checks: no records, unreadable directory and a
    // partial file error must stay distinct and recover on the next good read.
    static func readErrorChecks() throws {
      let base = Bundle.main.executableURL!.deletingLastPathComponent().appendingPathComponent(
        "read-errors-" + UUID().uuidString)
      defer { try? fm.removeItem(at: base) }
      let empty = base.appendingPathComponent("empty")
      for d in ["sessions", "archived_sessions"] {
        try fm.createDirectory(at: empty.appendingPathComponent(d), withIntermediateDirectories: true)
      }
      let none = Store(source: empty, cache: try Index())
      none.refresh(force: true)
      try waitState(none, .noRecords)
      guard none.report == nil, none.message == "还没有找到 Codex 记录" else { throw Failure.check }
      let broken = base.appendingPathComponent("broken")
      try fm.createDirectory(at: broken, withIntermediateDirectories: true)
      try Data("not a directory".utf8).write(to: broken.appendingPathComponent("sessions"))
      let badDirectory = Store(source: broken, cache: try Index())
      badDirectory.refresh(force: true)
      try waitState(badDirectory, .directoryUnreadable)
      guard badDirectory.report == nil, badDirectory.message == "无法读取记录目录" else {
        throw Failure.check
      }
      try fm.removeItem(at: broken.appendingPathComponent("sessions"))
      try fm.createDirectory(
        at: broken.appendingPathComponent("sessions"), withIntermediateDirectories: true)
      try fm.createDirectory(
        at: broken.appendingPathComponent("archived_sessions"), withIntermediateDirectories: true)
      try Data("{\"type\":\"session_meta\",\"payload\":{\"id\":\"ok\"}}\n".utf8).write(
        to: broken.appendingPathComponent("sessions/ok.jsonl"))
      badDirectory.refresh(force: true)
      try waitState(badDirectory, .ready)
      guard badDirectory.report != nil, badDirectory.message.isEmpty else { throw Failure.check }
      let partial = base.appendingPathComponent("partial")
      let sessions = partial.appendingPathComponent("sessions")
      try fm.createDirectory(at: sessions, withIntermediateDirectories: true)
      try fm.createDirectory(
        at: partial.appendingPathComponent("archived_sessions"), withIntermediateDirectories: true)
      try Data("{\"type\":\"session_meta\",\"payload\":{\"id\":\"ok\"}}\n".utf8).write(
        to: sessions.appendingPathComponent("ok.jsonl"))
      let badFile = sessions.appendingPathComponent("bad.jsonl")
      try fm.createSymbolicLink(
        at: badFile, withDestinationURL: sessions.appendingPathComponent("missing.jsonl"))
      let store = Store(source: partial, cache: try Index())
      store.refresh(force: true)
      try waitState(store, .partial)
      guard store.report != nil, store.message == "部分记录无法读取" else { throw Failure.check }
      try fm.removeItem(at: badFile)
      store.refresh(force: true)
      try waitState(store, .ready)
      guard store.report != nil, store.message.isEmpty else { throw Failure.check }
      print("PASS read states no-records directory-error directory-recover partial-recover")
    }
    static func main() throws {
      try readErrorChecks()
      let root = Bundle.main.executableURL!.deletingLastPathComponent().appendingPathComponent(
        UUID().uuidString)
      for d in ["sessions", "archived_sessions"] {
        try fm.createDirectory(
          at: root.appendingPathComponent(d), withIntermediateDirectories: true)
      }
      defer { try? fm.removeItem(at: root) }
      let file = root.appendingPathComponent("sessions/test.jsonl")
      let header = Data("{\"type\":\"session_meta\",\"payload\":{\"id\":\"test\"}}\n".utf8)
      try header.write(to: file)
      let cache = try Index(root.appendingPathComponent("index.db").path)
      let store = Store(source: root, cache: cache)
      let watch = Watch(store)
      defer { watch.stop() }
      func now() -> Double { ProcessInfo.processInfo.systemUptime }
      var published = -1
      var at = 0.0
      store.changed = { [weak store] in
        at = now()
        published = store?.report?.all.tokens ?? -2
      }
      func wait(_ n: Int) throws {
        let limit = now() + 10
        while published != n && now() < limit {
          RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        guard published == n else {
          print("timeout", n, published)
          throw Failure.check
        }
      }
      store.refresh()
      try wait(0)
      watch.start()
      guard watch.stream != nil, watch.fallback != nil else {
        print("stream unavailable")
        throw Failure.check
      }
      var times = [Double]()
      var bytes = header.count
      let f = try FileHandle(forWritingTo: file)
      try f.seekToEnd()
      defer { try? f.close() }
      if CommandLine.arguments.contains("--burst") {
        watch.visible = true
        var starts = [Double]()
        var delays = [Double]()
        store.changed = { [weak store] in
          let end = now()
          published = store?.report?.all.tokens ?? -2
          while delays.count < published { delays.append(1000 * (end - starts[delays.count])) }
        }
        for n in 1...26 {
          let stamp = simple.string(from: Date())
          let data = Data(
            "{\"timestamp\":\"\(stamp)\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"turn_id\":\"t\",\"info\":{\"total_token_usage\":{\"total_tokens\":\(n)},\"last_token_usage\":{\"total_tokens\":1}}}}\n"
              .utf8)
          try f.write(contentsOf: data)
          starts.append(now())
          bytes += data.count
          RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        }
        try wait(26)
        let a = delays.sorted()
        precondition(bytes == store.scanned && cache.inventories == 1 && a.count == 26)
        print(
          "PASS burst 26 median p95 max ms", (a[12] + a[13]) / 2, a[24], a[25], "events",
          watch.events, "ticks", watch.ticks)
        return
      }
      if CommandLine.arguments.contains("--latency") {
        // Appends with FSEvents suppressed; publication is the UI data source update.
        watch.suppressEventRefresh = true
        var publishedAt = [Int: Double]()
        store.changed = { [weak store] in
          let end = now()
          published = store?.report?.all.tokens ?? -2
          if published > 0, publishedAt[published] == nil { publishedAt[published] = end }
        }
        var current = 0
        func phase(_ name: String, _ count: Int, visible: Bool, interval: Double) throws {
          watch.visible = visible
          RunLoop.main.run(until: Date().addingTimeInterval(interval + 0.3))
          var samples = [Double]()
          for i in 0..<count {
            let target = current + 1
            let offset = ((Double(i) + 0.5) / Double(count)) * interval * 0.9 + 0.05
            RunLoop.main.run(until: Date().addingTimeInterval(offset))
            let stamp = simple.string(from: Date())
            let data = Data(
              "{\"timestamp\":\"\(stamp)\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"turn_id\":\"t\",\"info\":{\"total_token_usage\":{\"total_tokens\":\(target)},\"last_token_usage\":{\"total_tokens\":1}}}}\n"
                .utf8)
            let start = now()
            try f.write(contentsOf: data)
            bytes += data.count
            try wait(target)
            guard let shown = publishedAt[target] else { throw Failure.check }
            samples.append((shown - start) * 1000)
            current = target
            guard bytes == store.scanned, cache.inventories == 1 else {
              print("latency invariant failure", bytes, store.scanned, cache.inventories)
              throw Failure.check
            }
          }
          let a = samples.sorted()
          let p95 = a[Int(ceil(Double(a.count) * 0.95)) - 1]
          print(
            "PASS latency", name, "n", a.count, "median_ms", (a[(a.count - 1) / 2] + a[a.count / 2]) / 2,
            "p95_ms", p95, "max_ms", a.last!, "interval_s", interval, "events", watch.events,
            "ticks", watch.ticks)
          fflush(stdout)
        }
        try phase("closed", 20, visible: false, interval: 5)
        try phase("visible", 20, visible: true, interval: 2)
        return
      }
      // Keep the real stream running, but never let a callback rescue a broken timer.
      let silent = CommandLine.arguments.contains("--silent")
      watch.suppressEventRefresh = silent
      for n in 1...(silent ? 4 : 43) {
        if silent && n == 3 { watch.visible = true }
        let previousTicks = watch.ticks
        if n == 41 {
          watch.stop()
          watch.visible = true
          precondition(watch.activity != nil)
        }
        if n == 42 {
          watch.visible = false
          precondition(watch.activity == nil)
        }
        if n == 43 {
          watch.start { _ in false }
          precondition(watch.fallback != nil && watch.stream == nil)
        }
        let stamp = simple.string(from: Date())
        let data = Data(
          "{\"timestamp\":\"\(stamp)\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"turn_id\":\"t\",\"info\":{\"total_token_usage\":{\"total_tokens\":\(n)},\"last_token_usage\":{\"total_tokens\":1}}}}\n"
            .utf8)
        try f.write(contentsOf: data)
        let start = now()
        bytes += data.count
        try wait(n)
        let ms = (at - start) * 1000
        precondition(bytes == store.scanned && ms >= 0)
        if silent {
          guard watch.stream != nil, watch.fallback != nil, watch.ticks > previousTicks,
            cache.inventories == 1, ms < (watch.visible ? 4000 : 8000)
          else { print("silent failure", n, ms, watch.ticks); throw Failure.check }
          print("PASS held-open silent", n, "ms", ms, "events", watch.events, "ticks", watch.ticks)
          continue
        }
        if n > 40 { print("PASS fallback", n, "ms", ms, "bytes", bytes) } else { times.append(ms) }
        if n == 40 {
          let a = times.sorted()
          print("PASS FSEvents 40 median p95 max ms", (a[19] + a[20]) / 2, a[37], a[39])
          print("events", watch.events, "ticks", watch.ticks, "inventories", cache.inventories)
          precondition(cache.inventories == 1)
          let last = at
          let checked = store.checked
          let reportBefore = store.report, nowBefore = store.report?.now ?? 0
          var quietSignals = 0
          let quietToken = store.objectWillChange.sink { _ in quietSignals += 1 }
          defer { quietToken.cancel() }
          watch.visible = true
          RunLoop.main.run(until: Date().addingTimeInterval(2.4))
          precondition(
            store.checked > checked && at == last && store.scanned == bytes
              && store.report == reportBefore && store.report?.now == nowBefore && quietSignals > 0)
          print("idle check PASS checked_advanced report_unchanged")
          fflush(stdout)
        }
      }
    }
  }
#endif
