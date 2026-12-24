import Foundation

struct Span: Equatable {
  var a, b: Double
  init(_ x: Double, _ y: Double) {
    a = x
    b = y
  }
}
func union(_ spans: [Span], _ start: Double, _ end: Double) -> [Span] {
  var result = [Span]()
  for s in spans.sorted(by: { $0.a < $1.a }) {
    let a = max(start, s.a)
    let b = min(end, s.b)
    guard b > a else { continue }
    if let l = result.last, l.b >= a {
      result[result.count - 1].b = max(l.b, b)
    } else {
      result.append(Span(a, b))
    }
  }
  return result
}
func duration(_ spans: [Span]) -> Double { spans.reduce(0) { $0 + $1.b - $1.a } }
// A weekly cycle plus its 24-hour sample window fits in eight days. Forecast
// active spans and sleep spans must be clipped at this same floor instead of
// the sliding display window (`lower`), or a stale same-cycle estimate loses
// the activity that happened before the current day/24h boundary.
let forecastLookback = 8 * 86400.0
func forecastFloor(_ now: Double) -> Double { now - forecastLookback }
// Exact units of 10^-7 USD per token; parsed counts are below 10^12.
struct Rate { let input, cache, output: Int }
let shortRate = Rate(input: 80, cache: 4, output: 400)
let longRate = Rate(input: 160, cache: 8, output: 600)
// Standard API equivalent, 2026-12-23. Input already includes cache reads.
func cost(_ u: Usage, _ model: String, _ t: Double) -> Decimal? {
  costUnits(u, model, t).map(dollarsFromUnits)
}
func dollarsFromUnits(_ units: Int) -> Decimal {
  Decimal(sign: .plus, exponent: -7, significand: Decimal(units))
}
func costUnits(_ u: Usage, _ model: String, _ t: Double) -> Int? {
  guard u.valid, model == "gpt-6.3-astra", t >= priceStart else { return nil }
  let r = u.i > 272_000 ? longRate : shortRate
  guard u.n <= Int.max / 600 else { return nil }
  let units = (u.i - u.c) * r.input + u.c * r.cache + u.o * r.output
  return units
}
let priceStart = simple.date(from: "2026-12-23T00:00:00+08:00")!.timeIntervalSince1970
func money(_ n: Decimal) -> String {
  if n > 0 && n < Decimal(1) / 100 { return "<0.01" }
  var v = n
  var r = Decimal()
  NSDecimalRound(&r, &v, 2, .plain)
  return String(format: "%.2f", NSDecimalNumber(decimal: r).doubleValue)
}
// Read status is independent from quota sample age: a directory or file read
// failure must never be presented as a merely stale quota snapshot.
enum ReadState: Equatable {
  case loading, ready, noRecords, partial, directoryUnreadable, indexUnavailable
  var text: String {
    switch self {
    case .loading: return "正在读取本地记录"
    case .ready: return ""
    case .noRecords: return "还没有找到 Codex 记录"
    case .partial: return "部分记录无法读取"
    case .directoryUnreadable: return "无法读取记录目录"
    case .indexUnavailable: return "本地索引不可用"
    }
  }
  var isError: Bool {
    self == .partial || self == .directoryUnreadable || self == .indexUnavailable
  }
}
enum QuotaHeroMode: Equatable {
  case loading, readError, noSnapshot, staleInsufficient, historical, expired, live
}
func quotaHeroMode(_ read: ReadState, _ forecasts: [Forecast], hasReport: Bool) -> QuotaHeroMode {
  if read == .loading { return .loading }
  if read.isError { return .readError }
  guard hasReport, let f = forecasts.first else { return .noSnapshot }
  if f.expired { return .expired }
  if f.stale { return f.seconds != nil && f.left > 0 ? .historical : .staleInsufficient }
  return .live
}
// Relative age wording for a retained quota estimate. Never negative.
func quotaAgeText(_ seconds: Double) -> String {
  let minutes = Int(min(max(0, seconds), 1e12).rounded(.down) / 60)
  if minutes < 1 { return "不到 1 分钟前更新" }
  if minutes < 60 { return "\(minutes) 分钟前更新" }
  let hours = minutes / 60, rest = minutes % 60
  if hours < 24 { return rest == 0 ? "\(hours) 小时前更新" : "\(hours) 小时 \(rest) 分钟前更新" }
  let days = hours / 24, tail = hours % 24
  return tail == 0 ? "\(days) 天前更新" : "\(days) 天 \(tail) 小时前更新"
}
func quotaHistoricalTitle(updated seconds: Double) -> String {
  "历史估算 · " + quotaAgeText(seconds)
}
struct Forecast: Equatable {
  var q: Sample, rate: Double?, seconds: Double?, stale: Bool, expired: Bool, count: Int,
    active: Double
  var left: Double { 100 - q.used }
  var historical: Bool { stale && !expired && seconds != nil && left > 0 }
  var cycle: String {
    q.minutes == 10080 ? "周" : q.minutes % 60 == 0 ? "\(q.minutes/60) 小时" : "\(q.minutes) 分钟"
  }
}
func predict(_ samples: [Sample], _ spans: [Span], _ now: Double) -> [Forecast] {
  let windows = union(spans, -.infinity, now)
  let sorted = samples.filter { $0.t <= now }.sorted { $0.t < $1.t }
  guard let pool = sorted.last?.pool else { return [] }
  let recent = Array(sorted.reversed().prefix(while: { $0.pool == pool }).reversed())
  var result = [Forecast]()
  for slot in ["primary", "secondary"] {
    let set = recent.filter { $0.slot == slot }
    guard let q = set.last else { continue }
    var last = q
    var active = 0.0
    var used = 0.0
    var count = 1
    // Active spans are already unioned. Walk backwards with the sample windows.
    var cursor = windows.count
    for x in set.dropLast().reversed() {
      // Keep the sample window anchored to the latest sample, not to the
      // current clock, so a same-cycle estimate does not decay while stale.
      guard x.reset == q.reset, x.minutes == q.minutes, x.t >= q.t - 86400, x.used <= last.used
      else { break }
      if last.t == x.t {
        if last.used != x.used { break }
        continue
      }
      while cursor > 0 && windows[cursor - 1].a >= last.t { cursor -= 1 }
      var first = cursor
      while first > 0 && windows[first - 1].b > x.t { first -= 1 }
      var d = 0.0
      for span in windows[first..<cursor] {
        d = d + min(last.t, span.b) - max(x.t, span.a)
      }
      let delta = last.used - x.used
      if d == 0 && delta > 0 || active + d > 7200 { break }
      active += d
      used += delta
      count += 1
      last = x
    }
    let stale = now - q.t > 900
    let expired = now >= q.reset
    // A valid same-cycle estimate survives into the stale display state. It is
    // never carried across the reset point, and insufficient samples stay nil.
    let sufficient = count >= 3 && active >= 1800 && used >= 2
    let r: Double? = !expired && sufficient ? used * 3600 / active : nil
    result.append(
      Forecast(
        q: q, rate: r, seconds: r.map { (100 - q.used) * 3600 / $0 }, stale: stale,
        expired: expired, count: count, active: active))
  }
  func rank(_ f: Forecast) -> Double {
    if f.expired { return 1e16 }
    if f.stale { return 1e15 }
    if f.left == 0 { return 0 }
    if let d = f.seconds, d < f.q.reset - now { return d }
    return 1e13 + f.left
  }
  return result.sorted { rank($0) < rank($1) }
}
struct Stats: Equatable {
  var tokens = 0, input = 0, output = 0, cache = 0, unknown = 0, priced = 0, carried = Decimal(), units = 0,
    missing = Set<String>(), bins = Array(repeating: 0, count: 48)
  var spans = [Span](), latest = 0.0, running = false, status = "最近活跃", estimated = false
  var time: Double { duration(spans) }
  var usd: Decimal {
    get { carried + dollarsFromUnits(units) }
    set { carried = newValue; units = 0 }
  }
  mutating func add(_ u: Usage, _ e: Event, _ day: Double, _ now: Double, _ charge: Int?) {
    tokens += u.n
    bins[min(47, max(0, Int((e.t - day) * 48 / max(1, now - day))))] += u.n
    if u.valid {
      input += u.i
      output += u.o
      cache += u.c
    } else {
      unknown += u.n
    }
    if e.last == u, let v = charge {
      if units > Int.max - v { carried += dollarsFromUnits(units); units = 0 }
      units += v
      priced += u.n
    } else {
      missing.insert(
        !u.valid
          ? "拆分待核"
          : e.last != u
            ? "请求边界未知" : e.t < priceStart ? "早于费率版本" : e.model.isEmpty ? "模型未知" : e.model)
    }
  }
}
struct Report: Equatable {
  var all = Stats(), rows = [String](), groups = [String: Stats](), forecasts = [Forecast](),
    bad = 0, gaps = 0, replayed = 0, duplicate = 0, zero = 0, events = 0, day = 0.0, now = 0.0,
    sum = 0.0, firstGap: Double?, lastGap: Double?
  var sleepRemoved = 0.0, sleepEstimated = false, foreignTokens = 0, foreignUSD = Decimal(), retained = 0, skipped = 0
  var issues = [Issue](), recoveredToday = 0, confirmed = 0, confirmedToday = 0,
    confirmedTokensToday = 0
  mutating func gap(_ t: Double, _ reason: String) {
    issues.append(Issue(reason: reason, time: t))
    gaps += 1
    firstGap = min(firstGap ?? t, t)
    lastGap = max(lastGap ?? t, t)
  }
}
struct Finger: Hashable { let t: Double, turn: String, u: Usage }
// Observe only actual gaps, never join unrelated sessions by timestamp.
func compute(_ files: [Log], _ now: Double, sleep: SleepWindow = SleepWindow(),
             recoverForeign: Bool = true, detail: Consumption? = nil, auditGap: ((String, Log, Event) -> Void)? = nil) -> Report {
  var r = Report()
  r.now = now
  r.day = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: now)).timeIntervalSince1970
  let day = r.day
  let lower = min(detail?.start ?? day, now - 86400)
  // Display stats keep `lower` (today/local 24h), but forecast activity and
  // sleep are clipped at the shared forecast floor so the sliding display
  // window cannot trim a same-cycle sample-time estimate.
  let forecastReach = forecastFloor(now)
  let grouped = Dictionary(grouping: files, by: { $0.id })
  var logs = [String: Log]()
  var archived = Set<String>()
  var proofs = [String: Log]()
  var plainCount = [String: Int]()
  var verifiedChain = Set<String>()
  var rolloutOwner = [String: String]()
  for id in grouped.keys.sorted() {
    let evidence = grouped[id]!.filter { $0.proofStamp != nil }
    if evidence.count == 1 { proofs[id] = evidence[0] }
  }
  // Revert/continuation pages supersede an earlier page's tail at history_base.
  // Only a linear chain whose physical source, ordinal and byte edges all verify
  // is merged. Anything ambiguous keeps the previous per-file ambiguity barriers.
  func mergePages(_ parts: [Log], _ id: String) -> Log? {
    guard parts.count > 1, parts.allSatisfy({ $0.origin && $0.foreignMeta == 0 && $0.bad == 0
      && !$0.pageInvalid && $0.page != nil && $0.rollout != nil && $0.rollout!.isEmpty == false })
    else { return nil }
    let referenced = Set(parts.compactMap { $0.page?.source }.filter { !$0.isEmpty })
    guard parts.filter({ !referenced.contains($0.rollout!) }).count == 1,
      let head = parts.first(where: { !referenced.contains($0.rollout!) })
    else { return nil }
    var rev = [head], used = Set([head.rollout!])
    var cur = head
    while true {
      guard let cp = cur.page else { return nil }
      if cp.source.isEmpty { break }
      if let pred = parts.first(where: { $0.rollout == cp.source }) {
        guard !used.contains(cp.source), let pp = pred.page, !pp.ends.isEmpty,
          pp.first >= 0, cp.first > pp.first
        else { return nil }
        let (rel, relOverflow) = cp.first.subtractingReportingOverflow(pp.first)
        guard !relOverflow, rel >= 1, rel <= pp.ends.count,
          cp.end == cp.first, let bytes = cp.bytes, bytes > 0,
          pp.ends[rel - 1] == bytes
        else { return nil }
        rev.append(pred); used.insert(pred.rollout!); cur = pred
        continue
      }
      let source = cp.source == id ? proofs[id]
        : (logs[cp.source] ?? proofs[cp.source] ?? rolloutOwner[cp.source].flatMap { logs[$0] ?? proofs[$0] })
      guard let evidence = source, evidence.origin, evidence.foreignMeta == 0,
        evidence.bad == 0, !evidence.pageInvalid, let ep = evidence.page, ep.first == 0,
        cp.first > 0, cp.end == cp.first, let bytes = cp.bytes, bytes > 0,
        cp.first <= ep.ends.count, ep.ends[cp.first - 1] == bytes
      else { return nil }
      break
    }
    let chain = Array(rev.reversed())
    guard used.count == parts.count else { return nil }
    var events = [Event](), lastFirst = -1, start = 0, endExclusive = 0
    var ends = [Int](), breaks = [PageBreak]()
    var seenEvents = Set<Event>()
    for (pageIndex, part) in chain.enumerated() {
      guard let p = part.page, p.first > lastFirst, p.first >= 0, p.ends.count > 0 else {
        return nil
      }
      if pageIndex == 0 { start = p.first }
      guard p.first >= start else { return nil }
      let offset = p.first - start
      guard offset <= ends.count else { return nil }
      if offset < ends.count { ends.removeSubrange(offset...) }
      guard p.ends.count <= Int.max - ends.count else { return nil }
      ends.append(contentsOf: p.ends)
      // Keep verified page chain order (file/ordinal order within each page),
      // never a global timestamp splice: a later page restarts its baseline at
      // history_base independently of the rewound tail's timestamps.
      // eventIndex is an offset into merged events; pageIndex is the position
      // in the verified page chain. Never use one to index the other.
      let eventIndex = events.count
      // history_base rewinds visible context, not metered calls. Keep every
      // distinct page event; exact duplicates are dropped, numeric repeats are
      // handled as zero deltas rather than silently refunded here.
      for e in part.events {
        guard e.ordinal != nil else { return nil }
        if seenEvents.insert(e).inserted { events.append(e) }
      }
      if pageIndex > 0, events.count > eventIndex, let pg = part.page {
        let rollout = chain[pageIndex].rollout ?? ""
        if !rollout.isEmpty {
          breaks.append(PageBreak(index: eventIndex, page: pg, rollout: rollout))
        }
      }
      lastFirst = p.first
      let (nextEnd, endOverflow) = p.first.addingReportingOverflow(p.ends.count)
      guard !endOverflow else { return nil }
      endExclusive = nextEnd
    }
    guard let old = chain.first, let new = rev.first, let op = old.page,
      endExclusive >= start, ends.count == endExclusive - start,
      let lastEnd = ends.last, lastEnd == new.offset
    else { return nil }
    var merged = old
    merged.id = id
    merged.events = events
    merged.pageBreaks = breaks.isEmpty ? nil : breaks
    merged.pageRollouts = chain.map { $0.rollout ?? "" }
    merged.rollout = new.rollout
    merged.archive = parts.allSatisfy { $0.archive }
    merged.proofStamp = nil
    merged.page = Page(first: start, fork: op.fork, cutoff: op.cutoff, source: op.source,
      end: op.end, bytes: op.bytes, ends: ends)
    return merged
  }
  // Index every plain part first so chains verify chain links and single-page
  // ancestors regardless of id sort order.
  var pending = [String: [Log]]()
  for id in grouped.keys.sorted() {
    let parts = grouped[id]!.filter { $0.proofStamp == nil }
    if parts.isEmpty { continue }
    plainCount[id] = parts.count
    for part in parts { if let r = part.rollout, !r.isEmpty { rolloutOwner[r] = id } }
    if parts.allSatisfy({ $0.archive }) { archived.insert(id) }
    if parts.count == 1 {
      logs[id] = parts[0]
    } else {
      pending[id] = parts
    }
  }
  for id in grouped.keys.sorted() {
    var l: Log
    if let single = logs[id] {
      l = single
    } else if let parts = pending[id] {
      if let merged = mergePages(parts, id) {
        l = merged
        verifiedChain.insert(id)
      } else {
        let ordered = parts.sorted { $0.events.count > $1.events.count }
        l = ordered[0]
        var seen = Set(l.events)
        for p in ordered.dropFirst() {
          for e in p.events where seen.insert(e).inserted { l.events.append(e) }
        }
        l.events.sort { $0.t < $1.t }
      }
      logs[id] = l
    } else {
      continue
    }
    r.bad += l.bad
    r.issues += l.issues.filter { ($0.time ?? 0) <= now }
  }
  func unambiguous(_ id: String) -> Bool {
    plainCount[id] == 1 || verifiedChain.contains(id)
      || (plainCount[id] == nil && grouped[id]?.count == 1)
  }
  func canonical(_ source: String) -> String { rolloutOwner[source] ?? source }
  func evidenceLog(_ source: String, _ selfID: String) -> Log? {
    if source == selfID { return proofs[source] }
    if let l = logs[source] { return l }
    if let l = proofs[source] { return l }
    if let owner = rolloutOwner[source] { return logs[owner] ?? proofs[owner] }
    return nil
  }
  // Verified page breaks: rebuild a later page's baseline from the last metered
  // snapshot in the visible prefix at its history_base cut (page order, not time).
  func pageSegments(_ x: Log) -> [(rollout: String, source: String, end: Int, events: ArraySlice<Event>)] {
    let breaks = x.pageBreaks ?? []
    let rolls = x.pageRollouts ?? []
    var result = [(rollout: String, source: String, end: Int, events: ArraySlice<Event>)]()
    var start = 0
    for segmentIndex in 0...breaks.count {
      let stop = segmentIndex < breaks.count ? breaks[segmentIndex].index : x.events.count
      guard stop >= start, stop <= x.events.count else { return [] }
      let rollout: String
      let source: String
      let end: Int
      if segmentIndex == 0 {
        rollout = rolls.indices.contains(0) ? rolls[0] : (x.rollout ?? "")
        source = x.page?.source ?? ""
        end = x.page?.end ?? 0
      } else {
        let b = breaks[segmentIndex - 1]
        rollout = rolls.indices.contains(segmentIndex) ? rolls[segmentIndex] : b.rollout
        source = b.source
        end = b.end ?? 0
      }
      result.append((rollout, source, end, x.events[start..<stop]))
      start = stop
    }
    return result
  }
  func meterTotal(_ events: ArraySlice<Event>, _ end: Int) -> Usage? {
    var best: (ordinal: Int, usage: Usage)?
    for e in events {
      guard let ordinal = e.ordinal, ordinal >= 0, ordinal < end, let u = e.total else { continue }
      if best == nil || ordinal >= best!.ordinal { best = (ordinal, u) }
    }
    return best?.usage
  }
  // Resolve a cut baseline from the verified pages preceding the rebuilt page.
  // Same-thread cuts inspect that page prefix directly before any compressed
  // root proof, and never borrow totals from pages after the cut.
  func visibleBaseline(_ x: Log, _ source: String, _ end: Int, before pageLimit: Int,
                       _ depth: Int = 0) -> Usage? {
    guard !source.isEmpty, end > 0, depth < 8 else { return nil }
    let segments = pageSegments(x)
    let limit = min(max(pageLimit, 0), segments.count)
    if source == x.id {
      // Same-thread cut: check the verified pages before this page directly
      // for the last ordinal < end cumulative before consulting any root proof.
      var found: Usage?
      for pageIndex in 0..<limit {
        if let u = meterTotal(segments[pageIndex].events, end) { found = u }
      }
      if let u = found { return u }
      // A head page's rollout can itself equal the thread id. If no prior page
      // supplied a snapshot, follow that page's own history_base chain.
      if let pageIndex = (0..<limit).last(where: { segments[$0].rollout == source }) {
        let seg = segments[pageIndex]
        if !seg.source.isEmpty, seg.source != source, seg.end > 0 {
          return visibleBaseline(x, seg.source, min(end, seg.end), before: pageIndex, depth + 1)
        }
        return nil
      }
      guard let p = proofs[source] else { return nil }
      if let u = meterTotal(p.events[...], end) { return u }
      if let pg = p.page, !pg.source.isEmpty, pg.source != source {
        return visibleBaseline(x, pg.source, min(end, pg.end ?? end), before: limit, depth + 1)
      }
      return nil
    }
    // A physical rollout source identifies a visible prior page exactly.
    for pageIndex in 0..<limit where segments[pageIndex].rollout == source {
      let seg = segments[pageIndex]
      if let u = meterTotal(seg.events, end) { return u }
      if !seg.source.isEmpty, seg.source != source, seg.end > 0 {
        return visibleBaseline(x, seg.source, min(end, seg.end), before: pageIndex, depth + 1)
      }
      return nil
    }
    guard let evidence = evidenceLog(source, x.id) else { return nil }
    if evidence.id == x.id {
      // Same merged log but no prior matching page: stop instead of looping.
      return nil
    }
    return visibleBaseline(evidence, source, end, before: segments.count, depth + 1)
  }
  // Physical rollout IDs and logical thread IDs diverge after a revert.
  func prefix(_ child: Log, _ start: Double, _ base: Usage) -> Bool {
    var node = child, seen = Set<String>(), latest: Event?
    while let p = node.page, !p.source.isEmpty {
      let source = canonical(p.source)
      guard seen.insert(node.id).inserted, !node.pageInvalid, node.bad == 0,
        unambiguous(node.id), unambiguous(source),
        let src = evidenceLog(p.source, node.id),
        let head = src.page, !src.pageInvalid, src.bad == 0,
        let end = p.end, end == p.first, end > head.first,
        src.origin ? src.foreignMeta == 0 : src.foreignMeta == 1 else { return false }
      let (headSpan, headOverflow) = end.subtractingReportingOverflow(head.first)
      guard !headOverflow, headSpan >= 1, headSpan <= head.ends.count,
        head.ends[headSpan - 1] == p.bytes else { return false }
      let owner = src.origin ? src.id : src.foreignID
      if node.origin {
        guard p.fork.isEmpty ? (source == node.id && (p.cutoff == nil || p.cutoff == end))
          : p.cutoff == end else { return false }
        // A logical parent may itself inherit the requested prefix through multiple forks.
        var logical = p.fork
        while !logical.isEmpty && logical != owner {
          guard seen.insert(logical).inserted, unambiguous(logical),
            let parent = logs[logical], parent.origin, parent.foreignMeta == 0,
            !parent.pageInvalid, parent.bad == 0, let link = parent.page,
            let stop = link.end, stop == link.first, stop == link.cutoff, stop >= end,
            unambiguous(link.source), let next = logs[link.source],
            next.origin, next.foreignMeta == 0, next.id == link.fork,
            !next.pageInvalid, next.bad == 0, let segment = next.page,
            stop > segment.first else { return false }
          let (segmentSpan, segmentOverflow) = stop.subtractingReportingOverflow(segment.first)
          guard !segmentOverflow, segmentSpan >= 1, segmentSpan <= segment.ends.count,
            segment.ends[segmentSpan - 1] == link.bytes,
            next.id == src.id || segment.first >= end else { return false }
          logical = next.id
        }
      } else {
        guard owner == node.foreignID, p.fork == head.fork, p.cutoff == head.cutoff,
          p.fork.isEmpty || (p.cutoff ?? Int.max) <= end else { return false }
      }
      if latest == nil {
        latest = src.events.last { ($0.ordinal ?? Int.max) < end && ($0.total != nil || $0.last != nil) }
      }
      node = src
    }
    guard node.origin, node.page?.first == 0, let x = latest else { return false }
    return x.t < start && x.total == base && base.valid
  }
  func proven(_ l: Log, _ e: Event, _ u: Usage, _ v: Usage, _ task: [Event]) -> Bool {
    guard !l.origin, l.foreignMeta == 1, let rawSource = l.foreignID, rawSource != l.id,
      let prior = evidenceLog(rawSource, l.id), prior.origin, !e.turn.isEmpty,
      unambiguous(l.id), unambiguous(canonical(rawSource)), rawSource != "",
      prior.proofStamp == nil || l.page?.source.isEmpty == false,
      u.valid, v.valid, v.n > 0, u.n > v.n,
      let start = task.first, start.kind == "task_started", start.t < e.t,
      let meta = l.foreignTime, meta <= start.t,
      !task.contains(where: { $0.t > e.t || ["task_complete", "turn_aborted"].contains($0.kind) }),
      l.events.filter({ $0.t <= now && $0.turn == e.turn && $0.kind == "task_started" }).count == 1,
      let latest = prior.events.lazy.filter({ $0.t < start.t && $0.total != nil }).map({ $0.t }).max()
    else { return false }
    // Require the source frontier, not just a matching historical prefix.
    let baseline = u.diff(v)
    guard baseline.valid else { return false }
    if l.page != nil {
      guard prefix(l, start.t, baseline) else { return false }
    } else {
      for x in prior.events where x.t <= start.t {
        guard let total = x.total else {
          if x.last != nil { return false }
          continue
        }
        guard total.valid, baseline.diff(total).valid, x.t < start.t,
          x.t != latest || total == baseline else { return false }
      }
    }
    for other in files {
      for x in other.events where x.t <= now {
        // A copied cumulative snapshot may acquire a new timestamp and turn.
        // Block speculative recovery only; independent metered turns are not duplicates.
        if other.id != l.id {
          // A verified page can share turn markers, never another meter for that turn.
          if x.total == u { return false }
          if x.turn == e.turn {
            // Only the verified source chain supplies offsets; peers supply event evidence.
            guard l.page != nil, other.bad == 0,
              x.kind == "task_started" || x.kind == "task_complete",
              x.total == nil, x.last == nil else { return false }
          }
        }
        if other.id == l.id && x.t == e.t {
          var same = x; same.ordinal = e.ordinal
          if same == e { continue }
        }
        if !e.eid.isEmpty && x.eid == e.eid { return false }
        if x.t == e.t && (x.total == u || x.last == v) { return false }
      }
    }
    return true
  }
  var samples = [Sample]()
  var intervals = [Span]()
  var forecastSpans = [Span]()
  var forecastTails = [Double]()
  var ids = Set<String>()
  var prints = [String: Set<Finger>]()
  var turns = [String: Set<String>]()
  func chain(_ id: String, _ parentsOnly: Bool) -> [String] {
    var path = [id]
    while let l = logs[path.last!] {
      let p = parentsOnly || !l.parent.isEmpty ? l.parent : l.fork
      guard !p.isEmpty, !path.contains(p) else { break }
      path.append(p)
    }
    return path
  }
  var paths: [[String]] = logs.keys.map { chain($0, false) }
  paths.sort { a, b in
    if a.count == b.count { return a[0] < b[0] }
    return a.count < b.count
  }
  let roots = Dictionary(grouping: logs.keys, by: { chain($0, true).last! })
  let ancestors = Set(paths.flatMap { $0.dropFirst() })
  for path in paths {
    let id = path[0]
    let l = logs[id]!
    // Re-evaluate from immutable per-file events on every pass, including parent arrivals.
    if !l.fork.isEmpty && (logs[l.fork] == nil || path.contains(where: { logs[$0] == nil })) {
      if let first = l.events.first(where: { $0.t <= now }) { r.gap(first.t, "pendingForkParent") }
      continue
    }
    let root = chain(id, true).last!
    var inherited = Set<String>()
    var ancestorEvents = Set<Finger>()
    for a in path.dropFirst() {
      inherited.formUnion(turns[a] ?? [])
      if let parent = logs[a] {
        for e in parent.events {
          if let u = e.total { ancestorEvents.insert(Finger(t: e.t, turn: e.turn, u: u)) }
        }
      }
    }
    var base: Usage?
    // Keep only timing fields on the hot path; materialize events for proof or detail only.
    var tasks = [String: [(t: Double, kind: String, index: Int)]]()
    var owned = Set<String>()
    let shared = (roots[root]?.count ?? 0) > 1
    let hasChildren = ancestors.contains(id)
    var local = Set<Finger>()
    local.reserveCapacity(l.events.count)
    var row = r.groups[root] ?? Stats()
    let pageBreaks = l.pageBreaks ?? []
    let breakAt = Dictionary(uniqueKeysWithValues: pageBreaks.map { ($0.index, $0) })
    let breakBaselines = Dictionary(uniqueKeysWithValues: pageBreaks.enumerated().compactMap { offset, b -> (Int, Usage)? in
      // offset + 1 is the page index in the verified chain; b.index is an event index.
      guard let cut = visibleBaseline(
        l, b.source, b.end ?? 0, before: offset + 1), cut.valid
      else { return nil }
      return (b.index, cut)
    })
    var pendingBreak: PageBreak?
    for (index, e) in l.events.enumerated() {
      if let b = breakAt[index] { pendingBreak = b }
      guard e.t <= now else { continue }
      let fp = e.total.map { Finger(t: e.t, turn: e.turn, u: $0) }
      let history =
        (!e.turn.isEmpty && inherited.contains(e.turn) && !l.fork.isEmpty)
        || (fp.map { ancestorEvents.contains($0) } ?? false)
      if history {
        if let u = e.total {
          // Only the inherited prefix can establish a baseline. Late copies must not rewind it.
          if local.isEmpty { base = u }
          r.replayed += 1
        }
        continue
      }
      if hasChildren && !e.turn.isEmpty { owned.insert(e.turn) }
      if e.kind == "token_count" {
        samples += e.samples
        guard let u = e.total else { continue }
        r.events += 1
        guard let fp = fp, local.insert(fp).inserted else {
          r.duplicate += 1
          continue
        }
        let prior = base
        base = u
        var old = prior
        var d = u
        var recovered = false, retainedReason: String?
        var boundaryConfirmed = false, boundaryUnverified = false
        if let boundary = pendingBreak {
          pendingBreak = nil
          if let cut = breakBaselines[boundary.index], cut.valid, u.valid {
            // Rebuild from the verified cutpoint baseline, covering positive,
            // zero and negative cumulative differences without borrowing the
            // rewound tail's baseline.
            let delta = u.diff(cut)
            if delta.n == 0 {
              base = cut
              r.zero += 1
              continue
            } else if delta.n > 0 {
              d = delta
              boundaryConfirmed = true
            } else {
              base = cut
              r.skipped += 1
              r.gap(e.t, "rollback")
              auditGap?("rollback", l, e)
              continue
            }
          } else {
            // Missing or invalid cutpoint proof: never inherit the previous
            // page's cumulative total and never confirm a guessed baseline.
            old = nil
            boundaryUnverified = true
          }
        }
        if !boundaryConfirmed, let b = old {
          d = u.diff(b)
          if d.n == 0 {
            r.zero += 1
            continue
          }
        }
        if boundaryConfirmed {
          r.confirmed += 1
          if e.t >= day {
            r.confirmedToday += 1
            r.confirmedTokensToday += d.n
          }
        } else if old == nil || d.n < 0 {
          if u.n == 0 { continue }
          if old == nil, !l.origin, l.foreignMeta == 1, let owner = l.foreignID,
            !owner.isEmpty, owner != l.id, let meta = l.foreignTime, meta <= e.t,
            l.page != nil, prefix(l, e.t, u) {
            // A replacement can repeat the retained total with a stale last usage.
            r.zero += 1
            continue
          }
          if old == nil && l.origin && !boundaryUnverified && e.last?.n == u.n
            && (l.fork.isEmpty
              || (!e.turn.isEmpty && logs[l.fork] != nil && !inherited.contains(e.turn)))
          {
            d = u
          } else if l.origin, l.foreignMeta == 0, !boundaryUnverified, let pg = l.page, !pg.source.isEmpty,
            pg.end == pg.first, let v = e.last, v.valid, v.n > 0, u.valid, u.n > v.n,
            prefix(l, e.t, u.diff(v))
          {
            d = v
            r.confirmed += 1
            if e.t >= day {
              r.confirmedToday += 1
              r.confirmedTokensToday += v.n
            }
          } else if old == nil, l.origin, !boundaryUnverified, !l.fork.isEmpty, l.parent.isEmpty, !e.turn.isEmpty,
            !inherited.contains(e.turn), let v = e.last, v.valid, v.n > 0, u.valid, u.n > v.n,
            let ancestor = logs[l.fork], ancestor.origin,
            (l.page == nil ? ancestor.events.contains(where: { event in
              event.t <= e.t && event.total.map { $0.valid && u.diff($0) == v } == true
            }) : (tasks[e.turn]?.first.map { start in
              start.kind == "task_started" && start.t < e.t && prefix(l, start.t, u.diff(v))
            } == true))
          {
            d = v
            r.confirmed += 1
            if e.t >= day {
              r.confirmedToday += 1
              r.confirmedTokensToday += v.n
            }
          } else if recoverForeign, old == nil, let v = e.last, proven(l, e, u, v, tasks[e.turn]?.map { l.events[$0.index] } ?? []) {
            d = v
            recovered = true
          } else if l.origin, let v = e.last, v.valid, v.n <= u.n, !e.turn.isEmpty,
            tasks[e.turn]?.first?.kind == "task_started"
          {
            d = v
            retainedReason = old == nil ? "firstRetainLast" : "rollbackRetainLast"
          } else {
            let reason =
              old != nil
              ? "rollback"
              : !l.origin
                ? "noOrigin"
                : e.last == nil
                  ? "noLast"
                  : e.last?.valid != true
                    ? "invalidLast" : e.last!.n > u.n ? "lastExceedsTotal" : "firstMismatch"
            r.skipped += 1
            r.gap(e.t, reason)
            auditGap?(reason, l, e)
            continue
          }
        }
        guard d.n > 0 else { continue }
        if !e.eid.isEmpty && !ids.insert(root + "|" + e.eid).inserted {
          r.duplicate += 1
          continue
        }
        // A single file has already checked this exact fingerprint in local.
        if shared && !e.turn.isEmpty && !prints[root, default: []].insert(fp).inserted
        {
          r.duplicate += 1
          continue
        }
        if let reason = retainedReason {
          r.retained += 1
          r.gap(e.t, reason)
          auditGap?(reason, l, e)
          if e.t >= day { r.recoveredToday += d.n }
        }
        if let detail, e.t >= detail.start { detail.record(id, e, d) }
        if e.t >= day {
          let charge = costUnits(d, e.model, e.t)
          if recovered {
            r.foreignTokens += d.n
            r.foreignUSD += dollarsFromUnits(charge ?? 0)
          }
          row.add(d, e, day, now, charge)
          r.all.add(d, e, day, now, charge)
        }
      }
      if e.t >= row.latest {
        row.latest = e.t
        row.status = e.kind == "turn_aborted" ? "已中止" : e.kind == "task_complete" ? "已结束" : "最近活跃"
      }
      if !e.turn.isEmpty {
        tasks[e.turn, default: []].append((e.t, e.kind, index))
      } else if e.kind == "task_started" || e.kind == "task_complete" || e.kind == "turn_aborted" {
        r.gap(e.t, "missingTurn")
      }
    }
    turns[id] = owned.union(inherited)
    for task in tasks.values {
      let sorted = task.sorted { $0.t < $1.t }
      guard let last = sorted.last else { continue }
      let shown = last.t >= lower
      let predicted = last.t >= forecastReach
      guard shown || predicted else { continue }
      let finish = sorted.last(where: { ["task_complete", "turn_aborted"].contains($0.kind) })
      var spans = [Span]()
      var estimated = false, running = false
      if let start = sorted.first(where: { $0.kind == "task_started" }), let end = finish,
        end.t >= start.t
      {
        spans.append(Span(start.t, end.t))
      } else {
        estimated = true
        for (a, b) in zip(sorted, sorted.dropFirst()) where b.t - a.t <= 300 {
          spans.append(Span(a.t, b.t))
        }
        if finish == nil && now - last.t <= 90 {
          running = true
          spans.append(Span(last.t, now))
        } else if finish == nil && predicted && last.t <= now {
          forecastTails.append(last.t)
        }
      }
      if shown {
        let spanStart = row.spans.count
        row.spans.append(contentsOf: spans)
        detail?.recordTime(id, sorted.map { l.events[$0.index] }, row.spans.dropFirst(spanStart))
        if estimated {
          row.estimated = true
          if running { row.running = true }
        }
      }
      if predicted { forecastSpans.append(contentsOf: spans) }
    }
    if row.latest > 0 { r.groups[root] = row }
  }
  let asleep = union(sleep.spans, lower, now)
  r.sleepEstimated = sleep.estimated
  for id in r.groups.keys.sorted() {
    var s = r.groups[id]!
    intervals += s.spans
    s.spans = awake(union(s.spans, day, now), asleep)
    s.estimated = s.estimated || sleep.estimated
    r.sum += s.time
    r.all.estimated = r.all.estimated || s.estimated
    r.groups[id] = s
  }
  let raw = union(intervals, day, now)
  r.all.spans = awake(raw, asleep)
  r.sleepRemoved = duration(raw) - r.all.time
  // Estimated running turns are closed at the latest sample time when the
  // forecast is evaluated later, preserving what was active when that sample
  // was recorded instead of decaying with the current clock.
  let forecastAnchor = samples.lazy.map { $0.t }.filter { $0 <= now }.max() ?? now
  for tail in forecastTails where tail <= forecastAnchor && forecastAnchor - tail <= 90 {
    forecastSpans.append(Span(tail, forecastAnchor))
  }
  let forecastSleep = union(sleep.spans, forecastReach, now)
  r.forecasts = predict(
    samples, awake(union(forecastSpans, forecastReach, now), forecastSleep), now)
  r.rows = Array(
    r.groups.keys.filter { !archived.contains($0) }.sorted {
      let a = r.groups[$0]!.latest
      let b = r.groups[$1]!.latest
      return a == b ? $0 < $1 : a > b
    }.prefix(4))
  return r
}
