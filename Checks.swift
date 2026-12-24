import Foundation

func scratch() throws -> URL {
  let u = Bundle.main.executableURL!.deletingLastPathComponent().appendingPathComponent(
    UUID().uuidString)
  try fm.createDirectory(
    at: u, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
  let resolved = u.resolvingSymlinksInPath()
  if resolved.path.hasPrefix("/var/") { return URL(fileURLWithPath: "/private" + resolved.path) }
  return resolved
}
// Disjoint forward windows. Do not interpolate quota at unobserved times.
func backtest(_ logs: [Log], _ now: Double) {
  let series = Set(logs.flatMap { $0.events.flatMap { $0.samples } }).filter {
    $0.t <= now && $0.slot == "primary"
  }.sorted { $0.t < $1.t }
  var intervals = [Span]()
  for log in logs {
    var starts = [String: Double]()
    for e in log.events where !e.turn.isEmpty {
      if e.kind == "task_started" { starts[e.turn] = e.t }
      if ["task_complete", "turn_aborted"].contains(e.kind),
        let t = starts.removeValue(forKey: e.turn)
      {
        intervals.append(Span(t, e.t))
      }
    }
  }
  let active = union(intervals, 0, now)
  var begin = 0
  var errors = [Double]()
  var eligible = 0
  for j in series.indices where j > begin {
    let x = series[begin]
    let y = series[j]
    let prior = series[j - 1]
    if x.pool != y.pool || x.reset != y.reset || x.minutes != y.minutes || y.used < prior.used {
      begin = j
      continue
    }
    let seconds = duration(
      active.lazy.filter { $0.b > x.t && $0.a < y.t }.map { Span(max(x.t, $0.a), min(y.t, $0.b)) })
    if seconds < 1800 { continue }
    defer { begin = j }
    if seconds > 1860 { continue }
    eligible += 1
    let past = Array(series[...begin].reversed().prefix(while: { $0.t >= x.t - 86400 }).reversed())
    if let rate = predict(past, active.filter { $0.b >= x.t - 86400 && $0.a < x.t }, x.t).first?
      .rate
    {
      errors.append(abs(rate * seconds / 3600 - (y.used - x.used)))
    }
  }
  errors.sort()
  let n = errors.count
  print(
    "backtest eligible", eligible, "predicted", n, "median absolute pp",
    n == 0 ? "NA" : String(format: "%.3f", (errors[(n - 1) / 2] + errors[n / 2]) / 2))
}
var probe = [String: Int]()
func audit() throws {
  let tmp = try scratch()
  defer { try? fm.removeItem(at: tmp) }
  let db = tmp.appendingPathComponent("audit.sqlite").path
  let now = Date().timeIntervalSince1970
  func pass(_ path: String, _ name: String) throws -> Report {
    let start = ProcessInfo.processInfo.systemUptime
    let idx = try Index(path)
    let logs = try idx.scan(home)
    let r = compute(logs, now)
    guard !logs.isEmpty, idx.errors == 0 else { throw Failure.read }
    print(
      name, "files", logs.count, "fork", logs.filter { !$0.fork.isEmpty }.count, "children",
      logs.filter { !$0.parent.isEmpty }.count, "readBytes", idx.bytes, "seconds",
      String(format: "%.3f", ProcessInfo.processInfo.systemUptime - start), "events", r.events,
      "replay", r.replayed, "duplicate", r.duplicate, "flat", r.zero, "gaps", r.gaps, "bad", r.bad,
      "cycles", r.forecasts.count)
    if name == "cold" {
      for (name, list) in Dictionary(grouping: r.issues, by: { $0.reason }).sorted(by: {
        $0.key < $1.key
      }) {
        print(
          name, list.count, "today",
          list.filter { ($0.time ?? 0) >= r.day && ($0.time ?? 0) <= now }.count, "undated",
          list.filter { $0.time == nil }.count)
      }
      print(
        "confirmed", r.confirmed, "confirmedToday", r.confirmedToday, "confirmedTokensToday",
        r.confirmedTokensToday, "retainedToday", r.recoveredToday, "foreignMeta",
        logs.reduce(0) { $0 + $1.foreignMeta })
      let lookup = Dictionary(grouping: logs, by: { $0.id })
      var buckets = [String: Int]()
      for l in logs {
        let category = !l.parent.isEmpty ? "child" : !l.fork.isEmpty ? "branch" : "main"
        func bump(_ k: String) { buckets[category + "." + k, default: 0] += 1 }
        bump("count")
        if !l.origin {
          bump("unknownOrigin")
          if l.foreignMeta > 0 { bump("foreignOnly") }
          if let e = l.events.first(where: { $0.total != nil }), e.total == e.last {
            bump("unknownBalanced")
          }
        }
        if let e = l.events.first(where: { $0.total != nil }), let v = e.last, !v.valid {
          bump(v.i + v.o != v.n ? "ioMismatch" : "cacheMismatch")
          if e.t >= r.day { bump("invalidToday") }
        }
        if !l.fork.isEmpty && !l.parent.isEmpty {
          bump(l.parent == l.fork ? "sameLinks" : "differentLinks")
        }
        let link = l.parent.isEmpty ? l.fork : l.parent
        guard !link.isEmpty else { continue }
        guard let parent = lookup[link]?.first else {
          bump("orphan")
          continue
        }
        var visited = Set<String>()
        var root = l.id
        while let p = lookup[root]?.first, !p.parent.isEmpty, visited.insert(root).inserted {
          root = p.parent
        }
        if visited.contains(root) { bump("cycle") }
        if visited.count > 1 { bump("nested") }
        if r.groups[root] != nil { bump("rootPresent") }
        if r.rows.contains(l.id) { bump("visible") }
        let turns = Set(parent.events.map { $0.turn }.filter { !$0.isEmpty })
        let shared = l.events.filter { turns.contains($0.turn) }
        if !shared.isEmpty { bump("sharedTurns") }
        if shared.contains(where: { $0.total != nil }) { bump("sharedUsage") }
        if l.events.contains(where: { $0.total != nil && $0.t >= r.day }) { bump("todayUsage") }
        if let first = l.events.first(where: { $0.total != nil }), let total = first.total,
          let last = first.last, total.n > last.n
        {
          bump("excess")
          if parent.events.contains(where: { e in
            e.t <= first.t && e.total.map { total.diff($0) == last } == true
          }) {
            bump("parentVectorMatch")
            if first.t >= r.day { bump("matchToday") }
          }
          if l.events.contains(where: {
            $0.kind == "task_started" && $0.turn == first.turn && $0.t <= first.t
          }) {
            bump("started")
          }
        }
      }
      for k in buckets.keys.sorted() { print(k, buckets[k]!) }
      print(
        probe, "validSplitCount",
        logs.reduce(0) { $0 + $1.events.filter { $0.total?.valid == true }.count })
      backtest(logs, now)
      let ids = Set(logs.map { $0.id })
      let forks = logs.filter { !$0.fork.isEmpty }
      print(
        "linkedForks", forks.filter { ids.contains($0.fork) }.count, "missingOrigin",
        logs.filter { !$0.origin }.count, "tokenNoTurn",
        logs.reduce(0) { $0 + $1.events.filter { $0.total != nil && $0.turn.isEmpty }.count },
        "allMetadata", logs.reduce(0) { $0 + $1.events.count })
    }
    return r
  }
  let a = try pass(db, "cold")
  let b = try pass(db, "restart")
  let c = try pass(":memory:", "full")
  print(
    "equal groups", a.groups == b.groups && b.groups == c.groups, "totals",
    a.all == b.all && b.all == c.all, "quota",
    a.forecasts == b.forecasts && b.forecasts == c.forecasts)
  guard a == b, b == c else { throw Failure.changed }
  print("PASS aggregate-only")
}
func tests() throws {
  var count = 0
  func check(_ yes: Bool, _ label: String) throws {
    guard yes else {
      print("FAIL", label)
      throw Failure.check
    }
    count += 1
  }
  let day = Calendar.current.startOfDay(for: Date(timeIntervalSince1970: priceStart + 86400 * 2))
    .timeIntervalSince1970
  let now = day + 15 * 3600
  func u(_ n: Int, _ c: Int = 0, _ o: Int = 0) -> Usage {
    Usage(["total_tokens": n + o, "input_tokens": n, "cached_input_tokens": c, "output_tokens": o])!
  }
  func token(_ t: Double, _ turn: String, _ n: Int, _ delta: Int, _ eid: String = "") -> Event {
    Event(
      t: day + t, kind: "token_count", turn: turn, model: "gpt-6.3-astra", eid: eid, total: u(n),
      last: u(delta))
  }
  func log(_ id: String, _ es: [Event], _ fork: String = "", _ parent: String = "") -> Log {
    Log(id: id, fork: fork, parent: parent, events: es, origin: true)
  }
  func run(_ logs: Log...) -> Report { compute(logs, now) }
  do {
    var l = Log(id:"fixture",origin:true)
    func emit(_ t:Int,_ kind:String,_ id:String,_ fields:J = [:]) throws {
      var p = fields; p["turn_id"] = id; p["type"] = kind
      let data = try JSONSerialization.data(withJSONObject:["timestamp":simple.string(from:Date(timeIntervalSince1970:day+Double(t))),"type":kind == "context" ? "turn_context" : "event_msg","payload":p])
      l.line(data,expected:"")
    }
    try emit(-30,"task_started","a"); try emit(1,"context","a",["model":"gpt-6.3-astra","effort":"high"])
    try emit(10,"task_started","b"); try emit(11,"context","b",["model":"other","effort":"ultra"])
    func meter(_ n:Int,_ id:String) throws {
      func vector(_ k:Int) -> J { ["input_tokens":100*k,"output_tokens":20*k,"cached_input_tokens":50*k,"total_tokens":120*k,"reasoning_output_tokens":10*k] }
      try emit(12+n,"token_count",id,["info":["total_token_usage":vector(n),"last_token_usage":vector(1)]])
    }
    try meter(1,"a"); try meter(2,"b"); try meter(3,"c")
    try emit(60,"task_complete","a"); try emit(90,"task_complete","b")
    let sleep = SleepWindow(spans:[Span(day+20,day+30)])
    func detail(_ s:Selection) -> Consumption { let d=Consumption(now,s); d.collect([l],sleep); return d }
    let d = detail(Selection()), e = detail(Selection(byEffort:true))
    try check(d.total.stats.tokens == 360 && d.total.stats.cache == 150 && d.total.reasoning == 30 && d.total.stats.priced == 120,"reasoning and cache subsets only")
    try check(e.rows["high"]?.stats.tokens == 120 && e.rows["ultra"]?.stats.priced == 0 && e.rows["未知"]?.stats.tokens == 120,"interleaved contexts never inherited")
    try check(d.total.stats.time == 80 && e.rows["high"]?.stats.time == 50 && e.rows["ultra"]?.stats.time == 70,"group overlap, sleep and midnight clipping")
    try check(detail(Selection(period:1)).total.stats.time == 30,"yesterday excludes midnight")
    try check(detail(Selection(model:"other",effort:"high")).rows.isEmpty && detail(Selection(model:"other",effort:"ultra")).total.stats.tokens == 120,"cross filtering")
    try check(detail(Selection(period:2)).bins.count == 7 && detail(Selection(period:3)).bins.count == 30,"calendar periods")
    let db = try Index(); l.detailSchema = nil; try db.save("1",l); try db.load()
    try check(db.files.isEmpty,"legacy cache cannot silently supply unknown dimensions")
    l.detailSchema = 1; try db.save("1",l); try db.load(); try check(db.files["1"] == l,"detail metadata cache roundtrip")
  }
  do {
    for suffix in ["1200 secs ", "1200secs", "1200secs  ", "1200\tsecs \t\r"] {
      var reader = SleepReader()
      reader.parse("2026-12-23 00:00:00 +0800 Sleep    Entering Sleep state  " + suffix)
      try check(!reader.invalid && reader.spans == [Span(priceStart, priceStart + 1200)], "pmset duration whitespace")
    }
    let fixtureStart = simple.date(from: "2026-12-23T03:00:00+08:00")!.timeIntervalSince1970
    for tail in ["1200 secs ", "1200secs \t"] {
      var reader = SleepReader()
      let padding = String(repeating: " ", count: 15) + "\t"
      reader.parse("2026-12-23 03:00:00 +0800 Sleep\(padding)Entering Sleep state ... \(tail)")
      try check(!reader.invalid && reader.spans == [Span(fixtureStart, fixtureStart + 1200)], "padded pmset row with units")
    }
    var empty = SleepReader(), emptyLedger = SleepLedger()
    empty.earliest = now - 172800
    let fallback = emptyLedger.snapshot(now) { empty }
    try check(fallback.spans.isEmpty && fallback.estimated, "empty history must be estimated")
    var parser = SleepReader()
    parser.parse("2026-12-23 00:00:00 +0800 Sleep   Entering Sleep state  40 secs")
    parser.parse("2026-12-23 00:00:40 +0800 DarkWake Maintenance 10 secs")
    parser.parse("2026-12-23 00:00:41 +0800 Wake Requests Sleep 10 secs")
    parser.parse("2026-12-23 00:00:50 +0800 Sleep Entering Sleep state 10secs")
    try check(parser.spans == [Span(priceStart,priceStart+40), Span(priceStart+50,priceStart+60)], "sleep only, maintenance excluded")
    parser.parse("2026-12-23 00:02:00 +0800 Sleep Entering Sleep state unknown")
    try check(parser.invalid && parser.spans.count == 2, "no inferred sleep duration")
    func task(_ id: String, _ start: Double, _ end: Double) -> Log {
      log(id,[Event(t: day+start, kind: "task_started", turn: id),token(40,id,99,99),Event(t: day+end, kind: "task_complete", turn:id)])
    }
    let pair = [task("a", -100,100), task("b",20,200)]
    let sleep = SleepWindow(spans:[Span(day-50,day+50), Span(day+40,day+60),Span(day+150,day+300)])
    let result = compute(pair,now,sleep:sleep)
    try check(result.all.time == 90 && result.sleepRemoved == 110 && result.sum == 130, "parallel midnight intersect once")
    try check(result.groups["a"]?.time == 40 && result.groups["b"]?.time == 90 && result.all.tokens == 198,"sleep keeps tokens and trims groups")
    var ledger = SleepLedger(), reads = 0
    let denied = ledger.snapshot(now) { reads += 1; return nil }
    let estimate = compute(pair,now,sleep:denied)
    try check(estimate.all.estimated && estimate.all.time == 200 && estimate.all.tokens == 198,"permission fallback")
    ledger.live = [Span(day,day+50)]
    let live = ledger.snapshot(now+1) { reads += 1; return nil }
    try check(live.estimated && reads == 1 && compute(pair,now,sleep:live).all.time == 150,"live pair and throttle")
    var fresh = SleepReader(); fresh.earliest = day-86400; fresh.spans = [Span(day,day+20),Span(day+30,day+50)]
    let exact = ledger.snapshot(now+301) { fresh }
    try check(!exact.estimated && duration(exact.spans) == 40,"history replaces broad notification")
    var qlog = task("q", 0, 3600)
    qlog.events[1].samples = [0,1800,3600].map { s in Sample(t: day+Double(s), pool:"p",slot:"primary",minutes:300,reset:now,used:Double(s)/900) }
    let q = compute([qlog], day+3600,sleep:SleepWindow(spans:[Span(day+600,day+1500)])).forecasts.first
    try check(q?.active == 2700 && q?.seconds == 64800,"forecast active only")
  }
  do {
    let parent = log("source",[token(1,"old",100,100)])
    var branch = Log(id:"new")
    branch.line(Data(#"{"timestamp":"2026-12-23T00:00:00+08:00","type":"session_meta","payload":{"id":"source"}}"#.utf8),expected:"new")
    let first = Event(t:day+3,kind:"token_count",turn:"fresh",model:"gpt-6.3-astra",eid:"unique",total:u(10100,8000,500),last:u(10000,8000,500))
    branch.events = [Event(t:day+2,kind:"task_started",turn:"fresh"),first,first]
    do {
      var copy = first
      copy.t = day + 1.5; copy.turn = "old"; copy.eid = ""
      var prior = parent
      prior.events.append(copy)
      let blocked = run(prior, branch)
      try check(blocked.all.tokens == 10600 && blocked.foreignTokens == 0 && blocked.skipped == 1,
        "source already billed the entire first usage")
      try check(blocked.foreignUSD == 0 && blocked.all.usd == run(prior).all.usd,
        "copied usage adds no cost")
      prior.events[1] = token(1.5, "old", 150, 50)
      let stale = run(prior, branch)
      try check(stale.foreignTokens == 0 && stale.all.tokens == 150 && stale.skipped == 1,
        "intermediate source growth invalidates historical match")
      prior.events.reverse()
      try check(run(prior, branch).foreignTokens == 0, "source timestamp beats storage order")
      prior.events.reverse()
      prior.events[1].t = day + 1
      let tied = run(prior, branch)
      try check(tied.foreignTokens == 0 && tied.skipped == 1, "ambiguous source timestamp")
      prior.events[1].t = day + 2
      let boundary = run(prior, branch)
      try check(boundary.foreignTokens == 0 && boundary.skipped == 1, "source change at task boundary")
      prior.events[1] = token(1.5, "old", 80, 80)
      try check(run(prior, branch).foreignTokens == 0, "rollback invalidates old baseline")
    }
    do {
      var source = parent, leaf = branch
      source.page = Page(first: 0, fork: "", cutoff: nil, source: "", end: nil, bytes: nil, ends: [20, 80, 130])
      source.events[0].ordinal = 1
      var later = token(1.5, "old", 150, 50); later.ordinal = 2
      source.events.append(later)
      leaf.page = Page(first: 2, fork: "", cutoff: nil, source: "source", end: 2, bytes: 80, ends: [20, 50, 100, 150])
      for i in leaf.events.indices { leaf.events[i].ordinal = 3 + i }
      try check(run(source, leaf).foreignTokens == 10500, "explicit retained prefix excludes discarded suffix")
      let marker = log("marker", [Event(t: day + 1, kind: "task_started", turn: "fresh")])
      try check(run(source, leaf, marker).foreignTokens == 10500, "shared marker without usage")
      do {
        var peers = (0..<4).map { log("peer-\($0)", []) }
        for i in peers.indices {
          for (type, kind) in [("event_msg", "task_started"), ("turn_context", ""), ("event_msg", "task_complete")] {
            let item: J = ["timestamp":simple.string(from: Date(timeIntervalSince1970:day + 1)),
              "type":type, "payload":["type":kind, "turn_id":"fresh"]]
            peers[i].line(try JSONSerialization.data(withJSONObject:item), expected:peers[i].id)
          }
        }
        try check(peers.allSatisfy { $0.turn.isEmpty && $0.events.map(\.turn) == ["fresh", "fresh"] && $0.events.map(\.kind) == ["task_started", "task_complete"] }, "parse boundary-only peers")
        for i in peers.indices { peers[i].pageInvalid = true }
        var unreadable = peers; unreadable[0].bad = 1
        try check(compute([source, leaf] + unreadable, now).skipped == 1, "unreadable peer prevents proof")
        let clean = compute([source, leaf] + peers, now)
        try check(clean.foreignTokens == 10500 && clean.all.tokens == run(source, leaf).all.tokens
          && clean.all.usd == run(source, leaf).all.usd, "four boundary peers do not rebill")
        try check(compute([parent, branch] + peers, now).skipped == 1, "shared markers still block unpaged recovery")
        var broken = leaf; broken.pageInvalid = true
        try check(compute([source, broken] + peers, now).foreignTokens == 0, "invalid prefix with markers")
        for kind in ["token_count", "agent_message"] {
          var ambiguous = peers
          ambiguous[1].events.append(Event(t: day + 1.2, kind: kind, turn: "fresh"))
          try check(compute([source, leaf] + ambiguous, now).skipped == 1, "not a boundary: \(kind)")
        }
        peers[3].events.insert(token(1.3, "fresh", 31, 31), at: 1)
        let conflict = compute([source, leaf] + peers, now)
        let control = compute([source, leaf] + peers, now, recoverForeign: false)
        try check(conflict.foreignTokens == 0 && conflict.skipped == 1 && conflict.all == control.all,
          "one different meter among four peers blocks recovery and cost")
      }
      var peer = marker; peer.events.append(token(1.2, "fresh", 23, 23))
      try check(run(source, leaf, peer).skipped == 1, "shared metered turn stays unresolved")
      var replay = first; replay.turn = "other"; replay.eid = ""; replay.t = day + 1.4
      peer.events = [replay]
      try check(run(source, leaf, peer).foreignTokens == 0, "retimed page replay")
      var flat = leaf; flat.events[1].total = u(100); flat.events.removeLast()
      let zero = run(source, flat)
      try check(zero.zero == 1 && zero.gaps == 0 && zero.all.tokens == 150 && zero.all.usd == run(source).all.usd,
        "same complete cumulative vector adds nothing despite stale last")
      flat.events[1].total = u(100, 1)
      try check(run(source, flat).skipped == 1, "equal count with changed cache is not zero proof")
      var invalid = leaf; invalid.page = Page(first: 3, fork: "", cutoff: nil, source: "source", end: 3, bytes: 130)
      try check(run(source, invalid).foreignTokens == 0, "included newer vector blocks stale recovery")
      invalid.page = Page(first: 2, fork: "", cutoff: nil, source: "source", end: 2, bytes: 79)
      try check(run(source, invalid).skipped == 1, "wrong byte boundary")
      var damaged = source; damaged.pageInvalid = true
      try check(run(damaged, leaf).skipped == 1, "broken ordinal chain")
      var fork = log("child", leaf.events, "source")
      fork.page = Page(first: 2, fork: "source", cutoff: 2, source: "new", end: 2, bytes: 80)
      try check(run(source, fork).retained == 1, "missing physical page")
      fork.page = Page(first: 2, fork: "source", cutoff: 2, source: "source", end: 2, bytes: 80)
      try check(run(source, fork).confirmed == 1, "logical fork at exclusive cutoff")
      var nested = fork; nested.id = "nested"; nested.fork = fork.id
      nested.page = Page(first: 2, fork: fork.id, cutoff: 2, source: "source", end: 2, bytes: 80)
      nested.events = nested.events.map { var x = $0; x.turn = "nested"; x.eid = ""; return x }
      try check(run(source, fork, nested).confirmed == 2, "fork inside inherited prefix")
      var middle = fork; middle.id = "bridge"; middle.events = []
      middle.page = Page(first: 2, fork: "source", cutoff: 2, source: "source", end: 2, bytes: 80, ends: [30])
      var deep = fork; deep.fork = middle.id; deep.events = []
      deep.page = Page(first: 3, fork: middle.id, cutoff: 3, source: middle.id, end: 3, bytes: 30)
      try check(run(source, middle, deep, nested).confirmed == 1, "multi-hop prefix proof")
      var unrelated = middle
      unrelated.page = Page(first: 2, fork: "other", cutoff: 2, source: "source", end: 2, bytes: 80)
      let disputed = run(source, unrelated, deep, nested)
      try check(disputed.retained == 1 && disputed.confirmed == 0 && disputed.all.tokens == run(source, middle, deep, nested).all.tokens,
        "conflicting parent cannot confirm or rebill retained usage")
      middle.pageInvalid = true
      try check(run(source, middle, deep, nested).retained == 1, "broken intermediate hop")
      fork.page = Page(first: 2, fork: "source", cutoff: 1, source: "source", end: 2, bytes: 80)
      try check(run(source, fork).retained == 1, "logical and physical cutoffs disagree")
      var parsed = Log()
      let header = Data(#"{"ordinal":2,"type":"session_meta","payload":{"id":"source","history_base":{"thread_id":"source","end_ordinal_exclusive":2,"end_byte_offset":80}}}"#.utf8)
      parsed.line(header, expected: "replacement")
      try check(parsed.page?.ends == [header.count + 1] && parsed.page?.bytes == 80 && parsed.foreignID == "source", "replacement metadata parsed")
      parsed.line(Data(#"{"ordinal":4,"type":"response_item"}"#.utf8), expected: "replacement")
      try check(parsed.pageInvalid, "ordinal gap invalidates proof")
    }
    let ok = run(parent,branch)
    try check(ok.foreignTokens == 10500 && ok.foreignUSD == Decimal(39200)/1000000 && ok.all.tokens == 10600 && ok.duplicate == 1,"proven foreign only once")
    try check(run(branch).skipped == 1 && compute([parent,branch],day+2).foreignTokens == 0,"absent source or future")
    let shared = log("peer", [Event(t: day + 1, kind: "task_started", turn: "fresh")])
    let overlap = run(parent, branch, shared)
    try check(overlap.skipped == 1 && overlap.foreignTokens == 0 && overlap.all.tokens == 100,
      "unrelated file sharing turn blocks recovery")
    var copy = first
    copy.t = day + 1; copy.turn = "peer-turn"; copy.eid = "peer-id"; copy.last = copy.total
    let peer = log("peer", [copy])
    let conflict = run(parent, branch, peer)
    let reference = run(parent, peer)
    try check(conflict.skipped == 1 && conflict.foreignTokens == 0 && conflict.all.tokens == reference.all.tokens
      && conflict.all.usd == reference.all.usd, "retimed cumulative copy blocks speculative billing")
    try check(conflict == run(peer, branch, parent), "conflicting source order independent")
    copy.t = now + 1
    try check(run(parent, branch, log("peer", [copy])).foreignTokens == ok.foreignTokens,
      "future snapshot cannot veto recovery")
    let independent = run(parent, log("independent", [token(2,"independent",100,100)]))
    try check(independent.all.tokens == 200 && independent.gaps == 0, "equal independent usage is not replay")
    let middle = log("middle", [token(1,"middle",40,40)], "source")
    let leaf = log("leaf", [branch.events[0], first], "middle")
    let distant = run(parent, middle, leaf)
    try check(distant.retained == 1 && distant.confirmed == 0 && distant.groups["leaf"]?.tokens == first.last?.n,
      "distant vector alone cannot clear retained warning")
    var wrong = parent; wrong.events[0].total = u(100,1)
    try check(run(wrong,branch).foreignTokens == 0,"cache mismatch")
    wrong = parent; wrong.events[0].t = day+2
    try check(run(wrong,branch).foreignTokens == 0,"late source")
    wrong = parent; wrong.events[0].turn = "fresh"
    try check(run(wrong,branch).foreignTokens == 0,"inherited turn")
    wrong = parent; wrong.events[0].eid = "unique"
    try check(run(wrong,branch).foreignTokens == 0,"shared event")
    var missing = branch; missing.events.removeFirst()
    try check(run(parent,missing).foreignTokens == 0,"no independent start")
    missing = branch; missing.foreignMeta = 2
    try check(run(parent,missing).foreignTokens == 0,"ambiguous origin")
    missing = branch; missing.origin = true
    let retained = run(parent,missing)
    try check(retained.retained == 1 && retained.recoveredToday == 10500 && retained.foreignTokens == 0 && retained.all.tokens == 10600,"retained not added twice")
  }
  do {
    let start = Event(t: day + 5, kind: "task_started", turn: "alpha")
    let end = Event(t: day + 105, kind: "task_complete", turn: "alpha")
    let first = token(10, "alpha", 750, 50)
    let kept = log("kept", [start, first, first, end])
    let pending = Log(id: "pending", events: [token(10, "beta", 900, 60), token(20, "beta", 930, 30)])
    let window = SleepWindow(spans: [Span(day + 30, day + 45)])
    var seen = [String: String]()
    let report = compute([pending, kept], now, sleep: window) { reason, file, _ in
      seen[file.id] = reason
    }
    try check(seen == ["kept": "firstRetainLast", "pending": "noOrigin"], "same timestamp distinct gaps")
    try check(report.retained == 1 && report.skipped == 1 && report.duplicate == 1, "audit after dedup")
    try check(report.all.tokens == 80 && report.recoveredToday == 50 && report.groups["pending"]?.tokens == 30, "unknown baseline not billed")
    try check(report.all.usd == Decimal(640) / 1_000_000 && report.all.priced == 80, "charge accepted deltas once")
    try check(report.all.time == 85 && report.sum == 85, "sleep excluded independently of gaps")
    try check(report == compute([kept, pending], now, sleep: window), "audit and file order neutral")
  }
  let a = token(1, "x", 100, 100)
  let b = token(2, "y", 130, 30)
  let p = log("P", [a])
  let fork = log("F", [a, b], "P")
  try check(run(p, fork).all.tokens == 130 && run(fork, p).groups["F"]?.tokens == 30, "branch")
  try check(run(p, log("B", [a])).all.tokens == 200, "independent")
  try check(
    run(log("P", [a, token(2, "x", 100, 100), token(3, "x", 145, 45)])).all.tokens == 145, "flat")
  let delayedReplay = run(p, log("F", [a, b, a, token(4, "z", 150, 20)], "P"))
  try check(
    delayedReplay.all.tokens == 150 && delayedReplay.groups["F"]?.tokens == 50,
    "late replay cannot rewind baseline")
  let unknownStart = run(log("U", [token(2, "y", 130, 30), token(3, "y", 150, 20)]))
  try check(unknownStart.gaps == 1 && unknownStart.all.tokens == 20, "uncertain first only")
  let child = log("C", [a, b], "", "P")
  try check(run(p, child).all.tokens == 130 && run(p, child).rows == ["P"], "child replay")
  try check(
    run(
      log("P", [token(2, "z", 30, 30, "shared")]),
      log("C", [token(3, "u", 30, 30, "shared")], "", "P")
    ).all.tokens == 30, "shared request")
  let six = (0..<6).map { log("M\($0)", [token(Double($0), "v", 100, 100)]) }
  let many = compute(
    six + [
      log("c1", [token(7, "k", 20, 20)], "", "M0"), log("c2", [token(8, "l", 10, 10)], "", "M0"),
    ], now)
  try check(many.rows == ["M0", "M5", "M4", "M3"] && many.all.tokens == 630, "four rows")
  func task(_ id: String, _ x: Double, _ y: Double, _ end: String = "task_complete") -> Log {
    log(
      id,
      [Event(t: day + x, kind: "task_started", turn: id), Event(t: day + y, kind: end, turn: id)])
  }
  let parallel = run(task("A", 32400, 39600), task("B", 36000, 43200))
  try check(parallel.sum == 14400 && parallel.all.time == 10800, "parallel")
  try check(run(task("A", -300, 600, "turn_aborted")).all.time == 600, "midnight")
  try check(run(log("P", [token(-1, "x", 100, 100), b])).all.tokens == 30, "baseline")
  try check(run(task("A", 0, 700, "agent_message")).all.time == 0, "idle")
  try check(run(task("A", 53800, 53950, "agent_message")).groups["A"]?.running == true, "live")
  try check(
    run(log("P", [a, token(3, "x", 12, 10), token(4, "x", 32, 20)])).all.tokens == 120, "rollback")
  var broken = a
  broken.total?.i = 99
  try check(run(log("P", [broken])).all.unknown == 100, "unbalanced")
  let m = "gpt-6.3-astra"
  let usd = cost(u(100000, 80000, 10000), m, now)!
  try check(usd == Decimal(592) / 1000 && money(usd * 72 / 10) == "4.26", "currency")
  try check(cost(u(272000), m, now) == Decimal(2176) / 1000, "short inclusive")
  try check(cost(u(272001), m, now) == Decimal(4_352_016) / 1_000_000, "long entire input")
  try check(
    cost(u(272000, 100000, 1000), m, now) == Decimal(1456) / 1000, "output excluded from threshold")
  try check(
    cost(u(272001, 100000, 1000), m, now) == Decimal(2_892_016) / 1_000_000,
    "cache included, entire long request")
  try check(cost(u(272001, 272001), m, now) == Decimal(2_176_008) / 10_000_000, "all cached long")
  try check(
    cost(u(272001), "gpt-6.3", now) == nil && cost(u(5), "other", now) == nil
      && cost(u(5), m, priceStart - 1) == nil, "model and date scope")
  let boundary = token(10, "first", 272000, 272000)
  let above = token(11, "second", 544001, 272001)
  let mixed = run(log("tier", [boundary, above]))
  try check(
    mixed.all.usd == Decimal(6_528_016) / 1_000_000 && mixed.all.priced == 544001,
    "per request not cumulative")
  var unclear = token(12, "aggregate", 844001, 100000)
  let partial = run(log("tier", [boundary, above, unclear])).all
  try check(
    partial.tokens == 844001 && partial.priced == 544001 && partial.usd == mixed.all.usd
      && partial.missing.contains("请求边界未知"), "ambiguous delta unpriced")
  unclear.last = nil
  let missingLast = run(log("tier", [boundary, above, unclear])).all
  try check(missingLast == partial, "no request vector unpriced")
  let qs = [30.5, 30.5, 38].enumerated().map {
    Sample(
      t: now - 5400 + Double($0.offset) * 2700, pool: "a", slot: "primary", minutes: 10080,
      reset: now + 90000, used: $0.element)
  }
  let sp = [Span(now - 5400, now)]
  let live = predict(qs, sp, now)[0]
  try check(live.seconds == 44640 && live.rate == 5 && !live.stale && !live.expired && !live.historical,
    "forecast")
  // Exactly 15 minutes is still current; any later time is stale but keeps the
  // last valid same-cycle estimate and its rate.
  let atBoundary = predict(qs, sp, now + 900)[0]
  try check(
    !atBoundary.stale && atBoundary.seconds == 44640 && atBoundary.rate == 5
      && !atBoundary.historical, "15 minute boundary stays live")
  let stale = predict(qs, sp, now + 900.001)[0]
  try check(
    stale.stale && !stale.expired && stale.seconds == 44640 && stale.rate == 5
      && stale.historical, "past 15 minutes keeps same-cycle historical estimate")
  let justBeforeReset = predict(qs, sp, now + 89999)[0]
  try check(
    justBeforeReset.stale && !justBeforeReset.expired && justBeforeReset.seconds == 44640
      && justBeforeReset.historical, "stale estimate remains before reset")
  let ended = predict(qs, sp, now + 90000)[0]
  try check(
    ended.expired && ended.stale && ended.seconds == nil && ended.rate == nil && !ended.historical,
    "reset drops stale estimate instead of carrying it")
  let nearReset = Sample(
    t: now + 89999, pool: "a", slot: "primary", minutes: 10080, reset: now + 90000, used: 38)
  let expiredFresh = predict(qs + [nearReset], sp + [Span(now, now + 89999)], now + 90000)[0]
  try check(
    expiredFresh.expired && !expiredFresh.stale && expiredFresh.seconds == nil
      && expiredFresh.rate == nil && !expiredFresh.historical,
    "reset drops even a just-updated estimate")
  // A new sample in the same cycle clears staleness and recalculates the rate.
  let nextSample = Sample(
    t: now + 1200, pool: "a", slot: "primary", minutes: 10080, reset: now + 90000, used: 40)
  let recovered = predict(qs + [nextSample], sp + [Span(now, now + 1200)], now + 1200)[0]
  try check(
    !recovered.stale && !recovered.expired && !recovered.historical && recovered.rate != nil
      && recovered.seconds != nil && recovered.seconds != stale.seconds
      && abs((recovered.rate ?? 0) - 57.0 / 11.0) < 1e-9, "new sample auto-recovers forecast")
  // A fresh sample from the next reset cycle starts from scratch; the previous
  // cycle's estimate is never carried across the reset.
  let nextReset = now + 90000 + 604800
  let afterReset = Sample(
    t: now + 90060, pool: "a", slot: "primary", minutes: 10080, reset: nextReset, used: 1)
  let crossed = predict(qs + [afterReset], [Span(now + 90000, now + 90060)], now + 90060)[0]
  try check(
    !crossed.stale && !crossed.expired && crossed.rate == nil && crossed.seconds == nil
      && !crossed.historical && crossed.left == 99, "new cycle does not carry old estimate")
  // Preserve the sample-time estimate after the 24-hour activity window
  // slides past it within the same cycle: spans and sleep are collected from
  // a fixed eight-day reach, while events after the last sample are clipped.
  let forecastBase = now
  let forecastReset = forecastBase + 6 * 86400
  let forecastSamples = [0, 1800, 3600].map { offset -> Sample in
    Sample(
      t: forecastBase - 3600 + Double(offset), pool: "p", slot: "primary",
      minutes: 10080, reset: forecastReset, used: 10 + Double(offset) / 180)
  }
  func forecastEvent(_ offset: Double, _ kind: String, _ samples: [Sample] = []) -> Event {
    Event(t: forecastBase + offset, kind: kind, turn: "q", samples: samples)
  }
  func forecastLog(_ tail: [Event] = []) -> Log {
    Log(
      id: "forecast-reach",
      events: [
        forecastEvent(-3600, "task_started"), forecastEvent(-3600, "token_count", [forecastSamples[0]]),
        forecastEvent(-1800, "token_count", [forecastSamples[1]]),
        forecastEvent(0, "token_count", [forecastSamples[2]]),
        forecastEvent(0, "task_complete"),
      ] + tail, origin: true)
  }
  let forecastSleep = SleepWindow(spans: [Span(forecastBase - 3000, forecastBase - 2400)])
  let measured = compute([forecastLog()], forecastBase, sleep: forecastSleep).forecasts[0]
  try check(
    !measured.stale && !measured.expired && measured.count == 3 && measured.active == 3000
      && measured.rate == 24 && measured.seconds == 10500, "forecast at sample time")
  for later in [forecastBase + 901, forecastBase + 26 * 3600, forecastBase + 5 * 86400] {
    let staleMeasured = compute([forecastLog()], later, sleep: forecastSleep).forecasts[0]
    try check(
      staleMeasured.stale && !staleMeasured.expired && staleMeasured.historical
        && staleMeasured.count == measured.count && staleMeasured.active == measured.active
        && staleMeasured.rate == measured.rate && staleMeasured.seconds == measured.seconds,
      "forecast preserves sample-time active estimate after sliding 24h window")
  }
  let afterSample = forecastLog([
    forecastEvent(3600, "task_started"), forecastEvent(7200, "task_complete"),
  ])
  let staleTail = compute([afterSample], forecastBase + 26 * 3600, sleep: forecastSleep).forecasts[0]
  try check(
    staleTail.active == measured.active && staleTail.rate == measured.rate
      && staleTail.seconds == measured.seconds,
    "events after the sample do not rewrite the retained estimate")
  let expiredLater = compute([forecastLog()], forecastReset, sleep: forecastSleep).forecasts[0]
  try check(
    expiredLater.expired && expiredLater.rate == nil && expiredLater.seconds == nil
      && !expiredLater.historical, "estimate still drops at its own reset")
  // The sleep ledger keeps older spans available for a stale forecast while
  // the freshness flag remains anchored to the display window.
  var forecastLedger = SleepLedger(), forecastHistory = SleepReader()
  forecastHistory.earliest = forecastBase - 30 * 86400
  forecastHistory.spans = forecastSleep.spans
  _ = forecastLedger.snapshot(forecastBase) { forecastHistory }
  let lateSleep = forecastLedger.snapshot(forecastBase + 26 * 3600) { forecastHistory }
  try check(
    lateSleep.spans == forecastSleep.spans && !lateSleep.estimated
      && compute([forecastLog()], forecastBase + 26 * 3600, sleep: lateSleep).forecasts[0]
        == compute([forecastLog()], forecastBase + 26 * 3600, sleep: forecastSleep).forecasts[0],
    "sleep ledger retains sample-window history for stale forecasts")
  // Exact compute-level repro: at ages 85500 (display lower is t-900) and 91000
  // (display lower is t+4600), both inside and outside the sliding 24h window,
  // the 3600s task and the 1800s remaining estimate must survive.
  let longBase = 1_800_000_000.0
  let longSamples = [0, 1800, 3600].map { offset -> Sample in
    Sample(
      t: longBase - 3600 + Double(offset), pool: "p", slot: "primary",
      minutes: 10080, reset: longBase + 200000, used: 97 + Double(offset) / 1800)
  }
  let longLog = Log(
    id: "long",
    events: [
      Event(t: longBase - 3600, kind: "task_started", turn: "a"),
      Event(t: longBase, kind: "token_count", turn: "a", samples: longSamples),
      Event(t: longBase, kind: "task_complete", turn: "a"),
    ], origin: true)
  for age in [0.0, 1464.0, 85500.0, 91000.0] {
    let f = compute([longLog], longBase + age).forecasts[0]
    try check(
      f.seconds == 1800 && f.active == 3600 && f.rate == 2 && f.count == 3
        && (age <= 900 ? !f.stale : f.stale && f.historical),
      "Long compute keeps 1800 seconds at age \(Int(age))")
  }
  let longEnded = compute([longLog], longBase + 200001).forecasts[0]
  try check(
    longEnded.expired && longEnded.seconds == nil && longEnded.rate == nil,
    "Long compute expires at reset")
  // Sleep clipping must use the same forecast floor as active time. The 1200s
  // sleep overlap is inside the task and must still be subtracted at both ages.
  let longSleepSpans = [Span(longBase - 1800, longBase - 600)]
  let longSleep = SleepWindow(spans: longSleepSpans)
  var longLedger = SleepLedger(), longHistory = SleepReader()
  longHistory.earliest = longBase - 30 * 86400
  longHistory.spans = longSleepSpans
  _ = longLedger.snapshot(longBase) { longHistory }
  for age in [0.0, 1464.0, 85500.0, 91000.0] {
    let now = longBase + age
    let viaLedger = longLedger.snapshot(now) { longHistory }
    let direct = compute([longLog], now, sleep: longSleep).forecasts[0]
    let ledger = compute([longLog], now, sleep: viaLedger).forecasts[0]
    try check(
      direct == ledger && direct.seconds == 1200 && direct.active == 2400 && direct.rate == 3
        && viaLedger.spans == longSleepSpans && !viaLedger.estimated,
      "Long compute clips active and sleep spans consistently at age \(Int(age))")
  }
  // Stale without enough samples stays without a forecast (no invented value).
  let thin = predict(Array(qs.dropFirst()), sp, now + 901)[0]
  try check(
    thin.stale && !thin.expired && thin.rate == nil && thin.seconds == nil && !thin.historical,
    "stale insufficient samples keep no estimate")
  try check(
    quotaHeroMode(.ready, [stale], hasReport: true) == .historical
      && quotaHeroMode(.ready, [ended], hasReport: true) == .expired
      && quotaHeroMode(.ready, [live], hasReport: true) == .live
      && quotaHeroMode(.ready, [thin], hasReport: true) == .staleInsufficient
      && quotaHeroMode(.ready, [], hasReport: true) == .noSnapshot
      && quotaHeroMode(.noRecords, [], hasReport: false) == .noSnapshot
      && quotaHeroMode(.loading, [], hasReport: false) == .loading,
    "quota hero modes for live stale reset thin and missing snapshots")
  try check(
    quotaHeroMode(.partial, [stale], hasReport: true) == .readError
      && quotaHeroMode(.directoryUnreadable, [live], hasReport: false) == .readError
      && quotaHeroMode(.indexUnavailable, [], hasReport: false) == .readError,
    "read errors stay distinct from stale historical estimates")
  try check(
    ReadState.loading.text == "正在读取本地记录" && ReadState.ready.text == ""
      && ReadState.noRecords.text == "还没有找到 Codex 记录"
      && ReadState.partial.text == "部分记录无法读取"
      && ReadState.directoryUnreadable.text == "无法读取记录目录"
      && ReadState.indexUnavailable.text == "本地索引不可用"
      && !ReadState.loading.isError && !ReadState.ready.isError && !ReadState.noRecords.isError
      && ReadState.partial.isError && ReadState.directoryUnreadable.isError
      && ReadState.indexUnavailable.isError, "read state messages and error classification")
  try check(
    quotaAgeText(-1) == "不到 1 分钟前更新" && quotaAgeText(0) == "不到 1 分钟前更新"
      && quotaAgeText(59) == "不到 1 分钟前更新" && quotaAgeText(60) == "1 分钟前更新"
      && quotaAgeText(15 * 60) == "15 分钟前更新" && quotaAgeText(24 * 60) == "24 分钟前更新"
      && quotaAgeText(3599) == "59 分钟前更新" && quotaAgeText(3600) == "1 小时前更新"
      && quotaAgeText(3660) == "1 小时 1 分钟前更新" && quotaAgeText(86400) == "1 天前更新"
      && quotaAgeText(90000) == "1 天 1 小时前更新"
      && quotaHistoricalTitle(updated: 24 * 60) == "历史估算 · 24 分钟前更新",
    "Chinese historical label and relative update time")
  var q = qs[2]
  q.slot = "secondary"
  q.used = 100
  try check(predict(qs + [q], sp, now)[0].left == 0, "double")
  var changed = qs
  changed[2].reset += 100
  try check(predict(changed, sp, now)[0].rate == nil, "new cycle")
  try check(predict(qs, [], now)[0].seconds == nil, "remote")
  do {
    let root = try scratch()
    defer { try? fm.removeItem(at: root) }
    let folder = root.appendingPathComponent("sessions")
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    let id = UUID().uuidString.lowercased(), mid = UUID().uuidString.lowercased()
    func url(_ key: String) -> URL { folder.appendingPathComponent("rollout-\(key).jsonl") }
    func record(_ i: Int, _ sec: Int, _ type: String, _ payload: J) throws -> Data {
      let obj: J = ["ordinal": i, "timestamp": simple.string(from: Date(timeIntervalSince1970: day + Double(sec))),
        "type": type, "payload": payload]
      return try JSONSerialization.data(withJSONObject: obj) + Data([10])
    }
    func meter(_ i: Int, _ sec: Int, _ turn: String, _ total: Int, _ delta: Int) throws -> Data {
      func usage(_ n: Int) -> J { ["total_tokens": n, "input_tokens": n, "cached_input_tokens": 0, "output_tokens": 0] }
      return try record(i, sec, "event_msg", ["type":"token_count", "turn_id":turn,
        "info":["total_token_usage":usage(total), "last_token_usage":usage(delta)]])
    }
    func page(_ source: String, _ end: Int, _ bytes: Int) throws -> Data {
      try record(end, 2, "session_meta", ["id":id, "history_base":["thread_id":source,
        "end_ordinal_exclusive":end, "end_byte_offset":bytes]])
    }
    let base = try record(0, 0, "session_meta", ["id":id]) + meter(1, 1, "old", 100, 100)
    let empty = try page(id, 2, base.count)
    let child = try page(mid, 3, empty.count) + record(4, 3, "event_msg", ["type":"task_started", "turn_id":"fresh"]) + meter(5, 4, "fresh", 140, 40)
    if let zstd = try Index().decoder {
      let archiveRoot = try scratch()
      defer { try? fm.removeItem(at: archiveRoot) }
      let archive = archiveRoot.appendingPathComponent("archived_sessions")
      try fm.createDirectory(at: archive, withIntermediateDirectories: true)
      func packed(_ data: Data) throws -> Data {
        let proc = Process(), input = Pipe(), output = Pipe()
        proc.executableURL = URL(fileURLWithPath:zstd); proc.arguments = ["-qc"]
        proc.standardInput = input; proc.standardOutput = output
        try proc.run(); try input.fileHandleForWriting.write(contentsOf:data); try input.fileHandleForWriting.close()
        let bytes = output.fileHandleForReading.readDataToEndOfFile(); proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { throw Failure.check }; return bytes
      }
      func z(_ name: String) -> URL { archive.appendingPathComponent("rollout-\(name).jsonl.zst") }
      let a = z(id), b = z(mid), db = archiveRoot.appendingPathComponent("proof.sqlite").path
      let candidate = archive.appendingPathComponent("rollout-\(UUID().uuidString.lowercased()).jsonl")
      try child.write(to:candidate)
      let cold = try Index(db)
      func read(_ i: Index) throws -> Report { compute(try i.scan(archiveRoot), now) }
      try check(try read(cold).skipped == 1 && cold.decodes == 0, "missing compressed ancestry")
      let firstFrame = try packed(base), secondFrame = try packed(empty)
      try firstFrame.write(to:a); try secondFrame.write(to:b)
      try firstFrame.write(to:z(UUID().uuidString.lowercased()))
      let verified = try read(cold)
      try check(verified.all.tokens == 40 && verified.foreignTokens == 40 && verified.gaps == 0
        && cold.decodes == 2 && cold.proofBytes == base.count + empty.count, "only referenced prefixes, never bill archive")
      let warm = try Index(db)
      try check(try read(warm) == verified && warm.decodes == 0 && warm.bytes == 0 && warm.poll(archiveRoot) == nil, "warm proof cache")
      let snapshot = Array(warm.files.values)
      let billable = snapshot.filter { $0.proofStamp == nil }
      try check(billable.count == 1 && compute(snapshot.filter { $0.proofStamp != nil },now).all.tokens == 0,
        "proof pages alone cannot bill")
      let sameTurn = log("peer", [token(3, "fresh", 19, 19)])
      try check(compute(snapshot + [sameTurn],now).skipped == 1, "compressed proof does not override shared meter")
      let replay = log("peer", [token(5, "other", 140, 140)])
      try check(compute(snapshot + [replay],now).foreignTokens == 0, "retimed replay blocks compressed recovery")
      var wrong = snapshot
      if let pos = wrong.firstIndex(where: { $0.id == mid }) { wrong[pos].foreignID = "unrelated" }
      try check(compute(wrong,now).skipped == 1, "wrong compressed segment owner")
      let unavailable = try Index(); unavailable.decoder = nil
      try check(try read(unavailable).skipped == 1 && unavailable.decodes == 0, "missing decoder")
      let duplicate = z("copy-" + id)
      try firstFrame.write(to:duplicate)
      try check(try read(warm).skipped == 1, "ambiguous compressed source")
      try fm.removeItem(at:duplicate)
      try check(try read(warm) == verified, "unique archive restored")
      try Data(repeating:0, count:firstFrame.count).write(to:a)
      try check(try compute(warm.poll(archiveRoot) ?? [],now).skipped == 1, "in-place corrupt archive invalidates proof")
      try firstFrame.dropLast().write(to:a, options:.atomic)
      try check(try read(warm).skipped == 1, "truncated frame")
      try firstFrame.write(to:a, options:.atomic)
      let suffix = try meter(3, 3, "fresh", 140, 40)
      try packed(empty + suffix).write(to:b, options:.atomic)
      try check(try read(warm) == verified, "discarded suffix not decoded as evidence")
      let tooLarge = try page(mid, 3, 33 << 20) + child.dropFirst(try page(mid, 3, empty.count).count)
      try tooLarge.write(to:candidate, options:.atomic)
      let limited = try Index()
      try check(try read(limited).skipped == 1 && limited.decodes == 0, "oversized prefix rejected before decoding")
      try child.write(to:candidate, options:.atomic)
      try fm.removeItem(at:a)
      try check(try read(warm).skipped == 1, "removed root revokes cached proof")
    } else { print("SKIP compressed archive fixtures: zstd unavailable") }
    try base.write(to: url(id)); try empty.write(to: url(mid)); try child.write(to: url(UUID().uuidString.lowercased()))
    let path = root.appendingPathComponent("index.sqlite").path
    let live = try Index(path)
    func report(_ index: Index) throws -> Report { compute(try index.scan(root), now) }
    let cold = try report(live)
    try check(cold.all.tokens == 140 && cold.foreignTokens == 40, "two page chain through empty segment")
    let append = try meter(2, 6, "later", 115, 15)
    let handle = try FileHandle(forWritingTo: url(id)); try handle.seekToEnd()
    try handle.write(contentsOf: append); try handle.close()
    let after = try report(live)
    try check(after.all.tokens == 155 && after.foreignTokens == 40 && live.bytes == append.count, "append beyond prefix")
    let warm = try Index(path)
    try check(try report(warm) == after && warm.bytes == 0 && report(Index()) == after, "paged cache restart equals rebuild")
    try page(id, 2, base.count - 1).write(to: url(mid), options: .atomic)
    try check(try report(warm).foreignTokens == 0, "changed intermediate offset invalidates cached proof")

    let text = String(repeating: "界", count: 710_000)
    let projected = try record(2, 1, "compacted", ["message":text])
    func response(_ n: Int, _ body: String) -> Data {
      Data("{\"type\":\"response_item\",\"payload\":{\"ordinal\":99,\"text\":\"\(body)\"},\"ordinal\":\(n)}\r\n".utf8)
    }
    let marker = "synthetic_response_body_not_metadata"
    let big = response(3, text), small = response(4, String(repeating: marker, count: 8192))
    let prefix = base + projected + big + small
    try prefix.write(to: url(id), options: .atomic)
    let edge = try page(id, 5, prefix.count)
    try edge.write(to: url(mid), options: .atomic)
    let target = UUID().uuidString.lowercased()
    let next = try page(mid, 6, edge.count) + record(7, 3, "event_msg", ["type":"task_started", "turn_id":"other"]) + meter(8, 4, "other", 160, 60)
    try next.write(to: url(target))
    let scanned = try warm.scan(root)
    let source = scanned.first { $0.id == id }
    let ends = [base.count + projected.count, prefix.count - small.count, prefix.count]
    try check(source?.pageInvalid == false && source?.page?.ends.suffix(3) == ends[...], "raw offsets across projected and response lines")
    guard let source else { throw Failure.check }
    let metadata = try PropertyListEncoder().encode(source)
    try check(metadata.count < 16384 && metadata.range(of: Data(marker.utf8)) == nil,
      "paged response crossing chunks leaves no body in cached metadata")
    let verified = compute(scanned, now)
    try check(verified.foreignTokens == 60 && verified.all.tokens == 160, "long response preserves inherited prefix")
    let restart = try Index(path)
    try check(try report(restart) == verified && restart.bytes == 0, "raw offsets survive cache restart")
    let writer = try FileHandle(forWritingTo: url(id)); try writer.seekToEnd()
    try writer.write(contentsOf: response(5, text)); try writer.close()
    let extended = try report(restart)
    try check(try report(Index()) == extended && extended.all == verified.all && extended.foreignTokens == 60
      && extended.issues.count == verified.issues.count + 1 && extended.gaps == verified.gaps, "long append beyond inherited cutoff")
    try (base + projected + response(9, text) + small).write(to: url(id), options: .atomic)
    try check(try report(restart).foreignTokens == 0, "same byte length with wrong response ordinal")
  }
  let tmp = try scratch()
  defer { try? fm.removeItem(at: tmp) }
  let dir = tmp.appendingPathComponent("sessions")
  let archive = tmp.appendingPathComponent("archived_sessions")
  for url in [dir, archive] { try fm.createDirectory(at: url, withIntermediateDirectories: false) }
  let file = dir.appendingPathComponent("test.jsonl")
  let db = tmp.appendingPathComponent("db").path
  func line(_ n: Int, _ last: Int) throws -> Data {
    let j: J = [
      "type": "event_msg",
      "timestamp": simple.string(from: Date(timeIntervalSince1970: day + Double(n))),
      "payload": [
        "type": "token_count", "turn_id": "t",
        "info": [
          "total_token_usage": ["total_tokens": n], "last_token_usage": ["total_tokens": last],
        ],
      ],
    ]
    return try JSONSerialization.data(withJSONObject: j) + Data([10])
  }
  let meta = Data(
    "{\"type\":\"session_meta\",\"payload\":{\"id\":\"test\",\"cwd\":\"PRIVATE_CANARY\"}}\n".utf8)
  let first = try line(100, 100)
  let second = try line(145, 45)
  do {
    let root = try scratch()
    defer { try? fm.removeItem(at: root) }
    for sub in ["sessions", "archived_sessions"] {
      try fm.createDirectory(at: root.appendingPathComponent(sub), withIntermediateDirectories: false)
    }
    let source = root.appendingPathComponent("sessions/test.jsonl")
    let cache = root.appendingPathComponent("cache").path
    try (meta + first).write(to: source)
    let live = try Index(cache)
    live.checkpointInterval = 30
    _ = try live.scan(root)
    let writer = try FileHandle(forWritingTo: source)
    defer { try? writer.close() }
    try writer.seekToEnd()
    try writer.write(contentsOf: second)
    let update = try live.poll(root)
    try check(compute(update ?? [], now).all.tokens == 145 && live.saveCount == 0, "deferred checkpoint updates live totals")
    try check(try live.poll(root) == nil && live.bytes == 0 && live.saveCount == 0, "idle poll skips cache and computation")
    let replay = try Index(cache)
    let restored = try replay.scan(root)
    try check(try restored == Index().scan(root) && replay.bytes == second.count, "restart replays only uncheckpointed suffix")
    live.checkpointInterval = 0
    try writer.write(contentsOf: line(190, 45))
    let latest = try live.poll(root)
    try check(try live.saveCount == 1 && latest == Index(cache).scan(root) && compute(latest ?? [], now).all.tokens == 190, "checkpoint persists cursor with events")
  }
  try (meta + first + second.dropLast()).write(to: file)
  let idx = try Index(db)
  func read(_ index: Index) throws -> Report { compute(try index.scan(tmp), now) }
  try check(try read(idx).all.tokens == 100, "half")
  let h = try FileHandle(forWritingTo: file)
  try h.seekToEnd()
  try h.write(contentsOf: Data([10]))
  try h.close()
  let incremental = try read(idx)
  let full = try read(Index())
  try check(
    incremental == full && full.all.tokens == 145 && idx.bytes == second.count, "incremental")
  let restarted = try Index(db)
  try check(try read(restarted) == full && restarted.bytes == 0, "restart")
  let copy = dir.appendingPathComponent("copy.jsonl")
  try fm.copyItem(at: file, to: copy)
  try check(try read(idx) == full, "copy")
  try fm.moveItem(at: file, to: archive.appendingPathComponent("a.jsonl"))
  try fm.moveItem(at: copy, to: archive.appendingPathComponent("b.jsonl"))
  let moved = try read(idx)
  try check(moved.rows.isEmpty && moved.all.tokens == 145, "archive")
  for name in ["a", "b"] {
    try (meta + first).write(to: archive.appendingPathComponent(name + ".jsonl"))
  }
  try check(try read(idx).all.tokens == 100, "truncate")
  try check(
    try Data(contentsOf: URL(fileURLWithPath: db)).range(of: Data("PRIVATE_CANARY".utf8)) == nil,
    "privacy")
  let noReplay = log("fork", [token(2, "new", 30, 30)], "P")
  try check(run(p, noReplay).all.tokens == 130, "fresh fork")
  var refresh = token(2, "x", 100, 100)
  refresh.samples = [qs[2]]
  let flat = run(log("F", [a, refresh]))
  try check(flat.forecasts.first?.left == 62 && flat.groups["F"]?.latest == a.t, "quota only")
  let nested = log("grand", [token(7, "g", 10, 10)], "", "C")
  try check(run(p, child, nested).groups["P"]?.tokens == 140, "nested")
  let overlap = run(task("P", 100, 300), log("C", task("C", 200, 500).events, "", "P"))
  try check(overlap.sum == 400 && overlap.all.time == 400, "child union")
  var rise = qs
  rise[2].used = 10
  try check(predict(rise, sp, now)[0].rate == nil, "quota rise")
  var other = qs
  other[2].pool = "b"
  try check(predict(other, sp, now)[0].rate == nil, "pool boundary")
  let movedURL = archive.appendingPathComponent("a.jsonl")
  let replacement = try line(180, 180)
  try (meta + replacement).write(to: movedURL)
  try check(try read(idx) == read(Index()), "rewrite")
  var fields: J = [
    "input_tokens": 100, "cached_input_tokens": 30, "output_tokens": 10, "total_tokens": 110,
    "cache_write_input_tokens": 0, "cache_creation_input_tokens": 0,
  ]
  try check(Usage(fields)?.valid == true, "explicit zero write")
  fields["cache_write_input_tokens"] = 5
  try check(Usage(fields)?.valid == false, "opaque write excluded")
  fields["cache_write_input_tokens"] = NSNull()
  try check(Usage(fields)?.valid == false, "unknown write excluded")
  let implicit = log("branch", [token(2, "b", 130, 30)], "P")
  let proof = run(p, implicit)
  try check(
    proof.all.tokens == 130 && proof.confirmed == 1 && proof.gaps == 0
      && proof.confirmedTokensToday == 30, "parent vector proof")
  var wrong = a
  wrong.total?.c = 5
  try check(run(log("P", [wrong]), implicit).confirmed == 0, "reject mismatch in cache")
  try check(
    run(log("P", [token(3, "x", 100, 100)]), implicit).confirmed == 0, "reject future baseline")
  var orphan = implicit
  orphan.origin = false
  orphan.events.insert(Event(t: day + 1, kind: "task_started", turn: "b"), at: 0)
  try check(
    run(p, orphan).all.tokens == 100 && run(p, orphan).issues.first?.reason == "noOrigin",
    "unknown origin not guessed")
  let linked = log("worker", [a, token(4, "new", 140, 40)], "P", "P")
  try check(run(p, linked).rows == ["P"] && run(p, linked).all.tokens == 140, "both links root")
  var reject1 = log("Z", [])
  var reject2 = log("Q", [])
  reject1.reject("invalidJSON", nil)
  reject2.reject("timestamp", nil)
  try check(run(reject1, reject2) == run(reject2, reject1), "stable diagnostic order")
  let titleFile = tmp.appendingPathComponent("session_index.jsonl")
  var fake = Data()
  for (id, value) in [
    ("A", "before"), ("B", "privateCanary"), ("A", "privateCanary"), ("C", "   "), ("E", "hidden"),
  ] {
    fake.append(try JSONSerialization.data(withJSONObject: ["id": id, "thread_name": value]))
    fake.append(10)
  }
  fake.append(Data("{bad\n{\"id\":\"A\"".utf8))
  try fake.write(to: titleFile)
  var syntheticStat = stat()
  guard lstat(titleFile.path, &syntheticStat) == 0 else { throw Failure.check }
  print(
    "fixture regular", syntheticStat.st_mode & S_IFMT == S_IFREG, "links", syntheticStat.st_nlink)
  do {
    let h = try safeOpen(titleFile)
    try h.close()
  } catch {
    print("fixture errno", errno)
    throw error
  }
  let labels = readNames(tmp, ["A", "B", "C", "D", "E"])
  try check(labels.count == 2, "title count")
  try check(labels == ["A": "privateCanary", "B": "privateCanary"], "last valid and only four")
  try check(
    displayName("A", labels) != displayName("B", labels) && displayName("C", labels) == "会话 · C",
    "disambiguation fallback")
  try check(
    try Data(contentsOf: URL(fileURLWithPath: db)).range(of: Data("privateCanary".utf8)) == nil,
    "title isolated")
  let late = try scratch()
  defer { try? fm.removeItem(at: late) }
  let src = late.appendingPathComponent("sessions")
  try fm.createDirectory(at: src, withIntermediateDirectories: false)
  let cache = late.appendingPathComponent("test.sqlite").path
  let warm = try Index(cache)
  func snapshot(_ i: Index) throws -> Report { compute(try i.scan(late), now) }
  let forkHeader =
    Data(#"{"type":"session_meta","payload":{"id":"branch","forked_from_id":"test"}}"#.utf8)
    + Data([10])
  let fresh = Data(
    String(decoding: second, as: UTF8.self).replacingOccurrences(of: "\"t\"", with: "\"new\"").utf8)
  let branchURL = src.appendingPathComponent("branch.jsonl")
  try (forkHeader + first + fresh).write(to: branchURL)
  let pending = try snapshot(warm)
  try check(
    pending.all.tokens == 0 && pending.issues.map(\.reason) == ["pendingForkParent"],
    "late parent quarantined")
  try (meta + first).write(to: src.appendingPathComponent("parent.jsonl"))
  let resolved = try snapshot(warm)
  try check(
    resolved.gaps == 0 && resolved.replayed == 1 && resolved.groups["branch"]?.tokens == 45
      && resolved.all.tokens == 145 && warm.bytes == meta.count + first.count,
    "late parent rebind untouched branch")
  try check(
    try snapshot(Index(cache)) == resolved && snapshot(Index()) == resolved,
    "late parent restart full")
  let forged = String(decoding: first, as: UTF8.self)
  func fixture(_ obj: J) throws -> Data {
    try JSONSerialization.data(withJSONObject: obj) + Data([10])
  }
  let noise = src.appendingPathComponent("noise.jsonl")
  let fakeEvent: J = [
    "type": "event_msg",
    "payload": [
      "type": "user_message", "message": forged,
      "nested": try JSONSerialization.jsonObject(with: first),
    ],
  ]
  try (meta + fixture(fakeEvent)).write(to: noise)
  try check(
    try warm.scan(late).filter { $0.id == "test" }.map { $0.events.count }.sorted() == [0, 1]
      && snapshot(warm) == resolved, "body is not metadata")
  let huge = String(repeating: "x", count: 2_100_000) + forged
  let hugeFake = try fixture([
    "type": "event_msg", "payload": ["type": "user_message", "message": huge, "nested": fakeEvent],
  ])
  let hugeCompact = try fixture([
    "type": "compacted", "payload": ["message": huge, "history": [fakeEvent]],
  ])
  try (hugeFake + hugeCompact).write(to: noise)
  let inspected = try warm.scan(late).first { $0.issues.count == 2 }
  try check(
    inspected?.events.isEmpty == true && inspected?.bad == 0
      && inspected?.issues.map(\.reason) == [
        "classified.event_msg.user_message", "classified.compacted",
      ], "oversize forged fields")
  var actual = try JSONSerialization.jsonObject(with: first) as! J
  actual["padding"] = huge
  var timing = actual
  timing["payload"] = ["type": "task_started", "turn_id": "real"]
  try (fixture(actual) + fixture(timing)).write(to: noise)
  let found = try warm.scan(late).first { $0.issues.count == 2 }
  try check(
    found?.events.map(\.kind) == ["token_count", "task_started"]
      && found?.events.first?.total?.n == 100, "real oversized metadata")
  do {
    let P = UUID().uuidString.lowercased(), R1 = UUID().uuidString.lowercased(),
      R2 = UUID().uuidString.lowercased(), C = UUID().uuidString.lowercased()
    func record(_ i: Int, _ sec: Int, _ type: String, _ payload: J) throws -> Data {
      let obj: J = ["ordinal": i, "timestamp": simple.string(from: Date(timeIntervalSince1970: day + Double(sec))),
        "type": type, "payload": payload]
      return try JSONSerialization.data(withJSONObject: obj) + Data([10])
    }
    func meter(_ i: Int, _ sec: Int, _ turn: String, _ total: Int, _ delta: Int) throws -> Data {
      func usage(_ n: Int) -> J { ["total_tokens": n, "input_tokens": n, "cached_input_tokens": 0, "output_tokens": 0] }
      return try record(i, sec, "event_msg", ["type":"token_count", "turn_id":turn,
        "info":["total_token_usage":usage(total), "last_token_usage":usage(delta)]])
    }
    func packed(_ data: Data, _ zstd: String) throws -> Data {
      let proc = Process(), input = Pipe(), output = Pipe()
      proc.executableURL = URL(fileURLWithPath:zstd); proc.arguments = ["-qc"]
      proc.standardInput = input; proc.standardOutput = output
      try proc.run(); try input.fileHandleForWriting.write(contentsOf:data); try input.fileHandleForWriting.close()
      let bytes = output.fileHandleForReading.readDataToEndOfFile(); proc.waitUntilExit()
      guard proc.terminationStatus == 0 else { throw Failure.check }; return bytes
    }
    // Revert pages are named <thread>_<rollout>. A compressed root proves the first
    // history_base; later pages chain by physical rollout id without refunding a repeated tail.
    func populate(_ dir: URL, boundary: Bool = true, proof: Bool = true,
                  tail: (Int, Int) = (150, 50), restart: (Int, Int) = (170, 20),
                  zstd: String) throws {
      let arch = dir.appendingPathComponent("archived_sessions")
      try fm.createDirectory(at: arch, withIntermediateDirectories: true)
      try fm.createDirectory(at: dir.appendingPathComponent("sessions"), withIntermediateDirectories: true)
      let base = try record(0, 0, "session_meta", ["id": P])
        + record(1, 1, "event_msg", ["type": "task_started", "turn_id": "old"])
        + meter(2, 2, "old", 100, 100)
      if proof {
        try packed(base, zstd).write(to: arch.appendingPathComponent("rollout-2026-12-15T00-00-00-\(P).jsonl.zst"))
      }
      let head = try record(3, 3, "session_meta", ["id": P, "history_base": ["thread_id": P,
          "end_ordinal_exclusive": 3, "end_byte_offset": boundary ? base.count : base.count - 1]])
        + record(4, 4, "event_msg", ["type": "task_started", "turn_id": "a"])
        + meter(5, 5, "a", 150, 50)
      let cut = head.count
      try (head + meter(6, 6, "a", tail.0, tail.1)).write(
        to: arch.appendingPathComponent("rollout-2026-12-16T17-23-43-\(P)_\(R1).jsonl"))
      try (try record(6, 7, "session_meta", ["id": P, "history_base": ["thread_id": R1,
          "end_ordinal_exclusive": 6, "end_byte_offset": cut]])
        + meter(7, 8, "a", restart.0, restart.1)
        + record(8, 9, "event_msg", ["type": "task_complete", "turn_id": "a"])).write(
        to: arch.appendingPathComponent("rollout-2026-12-17T01-00-00-\(P)_\(R2).jsonl"))
      try (try record(6, 10, "session_meta", ["id": C, "forked_from_id": P,
          "forked_from_ordinal_exclusive": 6, "history_base": ["thread_id": R2,
          "end_ordinal_exclusive": 6, "end_byte_offset": cut]])
        + record(7, 11, "event_msg", ["type": "task_started", "turn_id": "c"])
        + meter(8, 12, "c", 180, 30)
        + record(9, 13, "event_msg", ["type": "task_complete", "turn_id": "c"])).write(
        to: arch.appendingPathComponent("rollout-2026-12-17T02-00-00-\(C).jsonl"))
    }
    if let zstd = try Index().decoder {
      let root = try scratch()
      defer { try? fm.removeItem(at: root) }
      try populate(root, zstd: zstd)
      let cache = root.appendingPathComponent("revert.sqlite").path
      let cold = try Index(cache)
      let logs = try cold.scan(root)
      let pages = logs.filter { $0.proofStamp == nil && $0.id == P }
      try check(
        pages.count == 2 && pages.allSatisfy { $0.origin && $0.foreignMeta == 0 && $0.archive }
          && Set(pages.compactMap(\.rollout)) == Set([R1, R2])
          && logs.first { $0.id == C }?.origin == true && logs.allSatisfy { $0.foreignMeta == 0 },
        "revert page identity uses leading thread UUID")
      let report = compute(logs, now)
      try check(
        report.gaps == 0 && report.skipped == 0 && report.retained == 0 && report.confirmed == 3
          && report.confirmedToday == 3 && report.confirmedTokensToday == 100 && report.zero == 1
          && report.all.tokens == 100 && report.groups[P]?.tokens == 70
          && report.groups[C]?.tokens == 30 && report.foreignTokens == 0,
        "revert chain ignores repeated tail snapshot and confirms verified cut baseline")
      let warm = try Index(cache)
      try check(
        try compute(warm.scan(root), now) == report && warm.bytes == 0 && warm.decodes == 0,
        "revert chain cache restart equals rebuild")
      if let (key, entry) = warm.files.first(where: { $0.value.proofStamp == nil && $0.value.rollout == R2 }) {
        var legacy = entry
        legacy.identitySchema = nil
        legacy.id = R2; legacy.rollout = nil; legacy.origin = false
        legacy.foreignMeta = 1; legacy.foreignID = P
        try warm.save(key, legacy)
      } else { try check(false, "revert page cache entry present") }
      let migrated = try Index(cache)
      try check(
        try compute(migrated.scan(root), now) == report && migrated.bytes > 0,
        "legacy identity cache rebuilt from revert filename")
      let broken = try scratch()
      defer { try? fm.removeItem(at: broken) }
      try populate(broken, boundary: false, zstd: zstd)
      let unproven = compute(try Index().scan(broken), now)
      try check(
        unproven.confirmed == 0 && unproven.retained == 2 && unproven.skipped == 0
          && unproven.gaps == 2 && unproven.all.tokens == 100
          && unproven.issues.map(\.reason) == ["firstRetainLast", "firstRetainLast"]
          && !unproven.issues.contains { $0.reason == "pendingForkParent" },
        "wrong history boundary is not merged or confirmed")
      let orphan = try scratch()
      defer { try? fm.removeItem(at: orphan) }
      try populate(orphan, proof: false, zstd: zstd)
      let missing = compute(try Index().scan(orphan), now)
      try check(
        missing.confirmed == 0 && missing.retained == 2 && missing.skipped == 0
          && missing.gaps == 2 && missing.all.tokens == 100
          && missing.issues.map(\.reason) == ["firstRetainLast", "firstRetainLast"]
          && !missing.issues.contains { $0.reason == "pendingForkParent" },
        "missing compressed root keeps retained gaps and resolves parent")
      func revertCase(
        _ tail: (Int, Int), _ restart: (Int, Int), _ label: String, tokens: Int,
        confirmed: Int, todayTokens: Int, zero: Int = 0, skipped: Int = 0, retained: Int = 0,
        reasons: [String] = []
      ) throws {
        let dir = try scratch()
        defer { try? fm.removeItem(at: dir) }
        try populate(dir, tail: tail, restart: restart, zstd: zstd)
        let r = compute(try Index().scan(dir), now)
        try check(
          r.all.tokens == tokens && r.groups[P]?.tokens == tokens - 30
            && r.groups[C]?.tokens == 30 && r.confirmed == confirmed
            && r.confirmedToday == confirmed && r.confirmedTokensToday == todayTokens
            && r.zero == zero && r.skipped == skipped && r.retained == retained
            && r.gaps == skipped + retained && r.issues.map(\.reason) == reasons
            && r.foreignTokens == 0 && r.duplicate == 0, label)
      }
      // Self-consistent rewound tail 150 -> 160(+10), new page restarts at the
      // verified cut baseline 150 -> 170(+20); both calls stay billed and the
      // new page delta is 20, not 170-160 = 10.
      try revertCase(
        (160, 10), (170, 20), "cut baseline rebuilds later page delta instead of time splice",
        tokens: 110, confirmed: 3, todayTokens: 100)
      // Zero cumulative difference at the verified cut is a zero increment, not
      // a gap and not a confirmation, and never subtracts from the rewound tail.
      try revertCase(
        (160, 10), (150, 20), "zero cut difference records zero without confirmation",
        tokens: 90, confirmed: 2, todayTokens: 80, zero: 1)
      // Negative cumulative difference is rejected as rollback, never subtracted
      // and never confirmed against the prior page's total.
      try revertCase(
        (160, 10), (140, 20), "negative cut difference is rejected without subtraction",
        tokens: 90, confirmed: 2, todayTokens: 80, skipped: 1, reasons: ["rollback"])
      // The verified cut baseline, not last_usage's implied start, defines the
      // delta when the new page's last window overlaps the cut.
      try revertCase(
        (160, 10), (160, 30), "cut baseline wins over lower implied start",
        tokens: 100, confirmed: 3, todayTokens: 90)
      // Positive difference above the cut baseline is confirmed from cumulative
      // totals; unknown request split stays unpriced rather than guessed.
      try revertCase(
        (160, 10), (200, 20), "positive cut difference counts cumulative increase once",
        tokens: 140, confirmed: 3, todayTokens: 130)
    } else { print("SKIP revert-page fixtures: zstd unavailable") }
  }
  do {
    // Revert links must have a strictly later start ordinal within the previous
    // page's byte table. Equal starts used to index -1; extreme values must not trap.
    func paged(_ id: String, _ rollout: String, _ first: Int, _ ends: [Int],
               _ source: String = "", _ end: Int? = nil, _ bytes: Int? = nil,
               _ events: [Event] = []) -> Log {
      var l = Log(id: id, fork: "", parent: "", events: events, origin: true)
      l.rollout = rollout
      l.page = Page(first: first, fork: "", cutoff: nil, source: source, end: end, bytes: bytes, ends: ends)
      return l
    }
    func step(_ t: Double, _ kind: String, _ total: Int? = nil, _ last: Int? = nil) -> Event {
      var e = Event(
        t: day + t, kind: kind, turn: "a", model: "gpt-6.3-astra",
        total: total.map { u($0) }, last: last.map { u($0) })
      e.ordinal = 6
      return e
    }
    let probe = [
      paged("probeSameStart", "r1", 5, [12], "", nil, nil,
        [step(1, "task_started"), step(2, "token_count", 100, 50)]),
      paged("probeSameStart", "r2", 5, [12], "r1", 5, 12,
        [step(3, "task_started"), step(4, "token_count", 200, 100)]),
    ]
    let same = compute(probe, now)
    try check(
      same.all.tokens == 150 && same.retained == 1 && same.gaps == 1
        && same.confirmed == 0 && same.skipped == 0
        && same.issues.map(\.reason) == ["firstRetainLast"],
      "same start page link is rejected without trapping")
    let beyond = [
      paged("probeBeyond", "r1", 5, [12], "", nil, nil,
        [step(1, "task_started"), step(2, "token_count", 100, 50)]),
      paged("probeBeyond", "r2", 7, [12], "r1", 7, 12,
        [step(3, "task_started"), step(4, "token_count", 200, 100)]),
    ]
    let past = compute(beyond, now)
    try check(
      past.all.tokens == 150 && past.retained == 1 && past.gaps == 1
        && past.confirmed == 0 && past.skipped == 0
        && past.issues.map(\.reason) == ["firstRetainLast"],
      "page link past byte table end is rejected")
    let maxStart = [
      paged("probeMaxStart", "r1", Int.max, [12], "", nil, nil,
        [step(1, "task_started"), step(2, "token_count", 100, 50)]),
      paged("probeMaxStart", "r2", Int.max, [12], "r1", Int.max, 12,
        [step(3, "task_started"), step(4, "token_count", 200, 100)]),
    ]
    let top = compute(maxStart, now)
    try check(
      top.all.tokens == 150 && top.retained == 1 && top.gaps == 1
        && top.confirmed == 0 && top.skipped == 0
        && top.issues.map(\.reason) == ["firstRetainLast"],
      "max ordinal equal start rejects before addition overflow")
    let high = Int.max - 1
    let highTail = [
      paged("probeHighTail", "r1", high, [12, 13], "", nil, nil,
        [step(1, "task_started"), step(2, "token_count", 100, 50)]),
      paged("probeHighTail", "r2", Int.max, [13], "r1", Int.max, 12,
        [step(3, "task_started"), step(4, "token_count", 200, 100)]),
    ]
    let tail = compute(highTail, now)
    try check(
      tail.all.tokens == 150 && tail.retained == 1 && tail.gaps == 1
        && tail.confirmed == 0 && tail.skipped == 0
        && tail.issues.map(\.reason) == ["firstRetainLast"],
      "extreme ordinal range overflow rejects merge")
  }
  do {
    // A history_base rewind replaces visible context, not consumed API calls.
    // The earlier page's tail and a new attempt that restarts from the parent
    // baseline are independent calls and both must remain billed.
    let P = UUID().uuidString.lowercased()
    func metered(_ sec: Double, _ turn: String, _ total: Int, _ last: Int, _ ord: Int) -> Event {
      var e = token(sec, turn, total, last)
      e.ordinal = ord
      return e
    }
    var proof = Log(id: P, origin: true)
    proof.proofStamp = "rootProof"
    proof.page = Page(first: 0, fork: "", cutoff: nil, source: "", end: nil, bytes: nil,
      ends: [10, 20, 36])
    proof.events = [metered(2, "root", 100, 100, 2)]
    var old = Log(id: P, origin: true)
    old.rollout = "rolloutA"
    old.offset = 60
    old.page = Page(first: 3, fork: "", cutoff: nil, source: P, end: 3, bytes: 36,
      ends: [12, 24, 36, 48, 60])
    old.events = [
      Event(t: day + 4, kind: "task_started", turn: "a", ordinal: 4),
      metered(5, "a", 150, 50, 5), metered(6, "a", 160, 10, 6),
      Event(t: day + 7, kind: "turn_aborted", turn: "a", ordinal: 7),
    ]
    var rewound = Log(id: P, origin: true)
    rewound.rollout = "rolloutB"
    rewound.offset = 52
    rewound.page = Page(first: 4, fork: "", cutoff: nil, source: "rolloutA", end: 4,
      bytes: 12, ends: [16, 28, 40, 52])
    rewound.events = [
      Event(t: day + 8, kind: "task_started", turn: "b", ordinal: 5),
      metered(9, "b", 155, 55, 6), metered(10, "b", 165, 10, 7),
    ]
    let report = compute([proof, old, rewound], now)
    try check(
      report.all.tokens == 125 && report.groups[P]?.tokens == 125
        && report.confirmed == 2 && report.confirmedToday == 2
        && report.confirmedTokensToday == 105 && report.gaps == 0
        && report.retained == 0 && report.skipped == 0 && report.duplicate == 0,
      "rewound tail and restarted attempt remain independently billed")
    let P2 = UUID().uuidString.lowercased()
    var proof2 = Log(id: P2, origin: true)
    proof2.proofStamp = "rootProof2"
    proof2.page = Page(first: 0, fork: "", cutoff: nil, source: "", end: nil, bytes: nil,
      ends: [10, 20, 36])
    proof2.events = [metered(2, "root", 1000, 1000, 2)]
    var tail = Log(id: P2, origin: true)
    tail.rollout = "rolloutC"
    tail.offset = 60
    tail.page = Page(first: 3, fork: "", cutoff: nil, source: P2, end: 3, bytes: 36,
      ends: [12, 24, 36, 48, 60])
    tail.events = [
      Event(t: day + 4, kind: "task_started", turn: "a2", ordinal: 4),
      metered(5, "a2", 1200, 200, 5), metered(6, "a2", 1450, 250, 6),
      Event(t: day + 7, kind: "turn_aborted", turn: "a2", ordinal: 7),
    ]
    var restart = Log(id: P2, origin: true)
    restart.rollout = "rolloutD"
    restart.offset = 52
    restart.page = Page(first: 4, fork: "", cutoff: nil, source: "rolloutC", end: 4,
      bytes: 12, ends: [16, 28, 40, 52])
    restart.events = [
      Event(t: day + 8, kind: "task_started", turn: "b2", ordinal: 5),
      metered(9, "b2", 1500, 500, 6), metered(10, "b2", 1600, 100, 7),
    ]
    let reset = compute([proof2, tail, restart], now)
    try check(
      reset.all.tokens == 1050 && reset.groups[P2]?.tokens == 1050
        && reset.confirmed == 2 && reset.confirmedTokensToday == 700
        && reset.gaps == 0 && reset.retained == 0 && reset.skipped == 0 && reset.duplicate == 0,
      "new page baseline resets above rewound tail total without dropping tail calls")
    // A structurally linked page chain without any metered snapshot before the
    // cut cannot prove a cut baseline: refuse confirmation and keep gaps.
    let M = UUID().uuidString.lowercased()
    var bare = Log(id: M, origin: true)
    bare.rollout = "bareA"
    bare.offset = 30
    bare.page = Page(first: 5, fork: "", cutoff: nil, source: "", end: nil, bytes: nil,
      ends: [10, 20, 30])
    bare.events = [
      Event(t: day + 4, kind: "task_started", turn: "x", ordinal: 6),
      metered(5, "x", 160, 10, 7),
    ]
    var later = Log(id: M, origin: true)
    later.rollout = "bareB"
    later.offset = 50
    later.page = Page(first: 7, fork: "", cutoff: nil, source: "bareA", end: 7, bytes: 20,
      ends: [40, 50])
    later.events = [metered(6, "x", 170, 20, 8)]
    let unprovenCut = compute([bare, later], now)
    try check(
      unprovenCut.all.tokens == 30 && unprovenCut.confirmed == 0
        && unprovenCut.retained == 2 && unprovenCut.skipped == 0 && unprovenCut.gaps == 2
        && unprovenCut.issues.map(\.reason) == ["firstRetainLast", "firstRetainLast"],
      "missing cut snapshot refuses confirmation and keeps retained gaps")
    // Verified page order, not timestamp order, owns each cumulative sequence:
    // the rewound tail occurs later in time than the next page's first request.
    let P3 = UUID().uuidString.lowercased()
    var proof3 = Log(id: P3, origin: true)
    proof3.proofStamp = "rootProof3"
    proof3.page = Page(first: 0, fork: "", cutoff: nil, source: "", end: nil, bytes: nil,
      ends: [10, 20, 36])
    proof3.events = [metered(2, "root", 100, 100, 2)]
    var old3 = Log(id: P3, origin: true)
    old3.rollout = "rolloutE"
    old3.offset = 60
    old3.page = Page(first: 3, fork: "", cutoff: nil, source: P3, end: 3, bytes: 36,
      ends: [12, 24, 36, 48, 60])
    let lateTail = metered(20, "a", 160, 10, 6)
    old3.events = [
      Event(t: day + 4, kind: "task_started", turn: "a", ordinal: 4),
      metered(5, "a", 150, 50, 5), lateTail,
    ]
    var nextPage = Log(id: P3, origin: true)
    nextPage.rollout = "rolloutF"
    nextPage.offset = 52
    nextPage.page = Page(first: 6, fork: "", cutoff: nil, source: "rolloutE", end: 6, bytes: 36,
      ends: [16, 28, 40, 52])
    nextPage.events = [
      Event(t: day + 8, kind: "task_started", turn: "b", ordinal: 7),
      metered(10, "b", 170, 20, 8),
    ]
    let outOfOrder = compute([proof3, old3, nextPage], now)
    try check(
      outOfOrder.all.tokens == 80 && outOfOrder.groups[P3]?.tokens == 80
        && outOfOrder.groups[P3]?.latest == day + 20
        && outOfOrder.confirmed == 2 && outOfOrder.confirmedTokensToday == 70
        && outOfOrder.gaps == 0 && outOfOrder.retained == 0 && outOfOrder.skipped == 0
        && outOfOrder.zero == 0,
      "page chain order owns baselines even when tail timestamps are later")
    // Same-thread history_base resolves the closest preceding page snapshot
    // directly instead of only a compressed root. Event offsets (2) exceed the
    // page index (1) and page count (2), so page/event indices must stay apart.
    let T = UUID().uuidString.lowercased()
    var rootProof = Log(id: T, origin: true)
    rootProof.proofStamp = "sameThreadRoot"
    rootProof.page = Page(first: 0, fork: "", cutoff: nil, source: "", end: nil, bytes: nil,
      ends: [8, 16])
    rootProof.events = [metered(1, "root", 100, 100, 1)]
    var firstPage = Log(id: T, origin: true)
    firstPage.rollout = T
    firstPage.offset = 30
    firstPage.page = Page(first: 5, fork: "", cutoff: nil, source: "", end: nil, bytes: nil,
      ends: [10, 20, 30])
    firstPage.events = [
      Event(t: day + 4, kind: "task_started", turn: "same", ordinal: 6),
      metered(5, "same", 500, 500, 7),
    ]
    var secondPage = Log(id: T, origin: true)
    secondPage.rollout = "sameRolloutTail"
    secondPage.offset = 50
    secondPage.page = Page(first: 8, fork: "", cutoff: nil, source: T, end: 8, bytes: 30,
      ends: [40, 50])
    secondPage.events = [
      Event(t: day + 8, kind: "task_started", turn: "same", ordinal: 9),
      metered(9, "same", 550, 50, 10),
    ]
    let sameThread = compute([rootProof, firstPage, secondPage], now)
    try check(
      sameThread.all.tokens == 550 && sameThread.groups[T]?.tokens == 550
        && sameThread.confirmed == 1 && sameThread.confirmedTokensToday == 50
        && sameThread.gaps == 0 && sameThread.retained == 0 && sameThread.skipped == 0,
      "same-thread cut reads preceding page snapshot instead of compressed root")
    // Same-thread source without a page whose rollout equals the thread id:
    // the cut still uses the preceding page's ordinal < end snapshot, not the
    // compressed root alone.
    let Q = UUID().uuidString.lowercased()
    var rootQ = Log(id: Q, origin: true)
    rootQ.proofStamp = "rootQ"
    rootQ.page = Page(first: 0, fork: "", cutoff: nil, source: "", end: nil, bytes: nil,
      ends: [8, 16])
    rootQ.events = [metered(1, "root", 100, 100, 1)]
    var chained = Log(id: Q, origin: true)
    chained.rollout = "chainTailQ"
    chained.page = Page(first: 5, fork: "", cutoff: nil, source: "", end: nil, bytes: nil,
      ends: [10, 20, 30, 40, 50])
    chained.pageRollouts = ["chainHeadQ", "chainTailQ"]
    chained.pageBreaks = [
      PageBreak(index: 2, page: Page(first: 8, fork: "", cutoff: nil, source: Q, end: 8,
        bytes: 30, ends: [35, 40, 45, 50]), rollout: "chainTailQ")
    ]
    chained.events = [
      Event(t: day + 4, kind: "task_started", turn: "q", ordinal: 6),
      metered(5, "q", 500, 500, 7),
      Event(t: day + 8, kind: "task_started", turn: "q", ordinal: 9),
      metered(9, "q", 550, 50, 10),
    ]
    let noRolloutMatch = compute([rootQ, chained], now)
    try check(
      noRolloutMatch.all.tokens == 550 && noRolloutMatch.groups[Q]?.tokens == 550
        && noRolloutMatch.confirmed == 1 && noRolloutMatch.confirmedTokensToday == 50
        && noRolloutMatch.gaps == 0 && noRolloutMatch.retained == 0 && noRolloutMatch.skipped == 0,
      "same-thread cut without rollout match still reads prior page snapshot")
  }
  print("PASS", count, "synthetic checks")
}
func stress() throws {
  let tmp = try scratch()
  defer { try? fm.removeItem(at: tmp) }
  let dir = tmp.appendingPathComponent("sessions")
  try fm.createDirectory(at: dir, withIntermediateDirectories: false)
  let db = tmp.appendingPathComponent("stress.db").path
  let index = try Index(db)
  let now = priceStart + 43200
  let stamp = simple.string(from: Date(timeIntervalSince1970: now - 10))
  var handles = [FileHandle]()
  var times = [Double]()
  var written = 0
  for i in 0..<4 {
    let url = dir.appendingPathComponent("s\(i).jsonl")
    let header = Data("{\"type\":\"session_meta\",\"payload\":{\"id\":\"s\(i)\"}}\n".utf8)
    try header.write(to: url)
    written += header.count
    let f = try FileHandle(forWritingTo: url)
    try f.seekToEnd()
    handles.append(f)
  }
  let padding = Data(
    (#"{"type":"response_item","payload":""# + String(repeating: "a", count: 8192) + "\"}\n").utf8)
  let start = ProcessInfo.processInfo.systemUptime
  for batch in 0..<100 {
    try autoreleasepool {
      var data = Data()
      for n in (batch * 32 + 1)...(batch * 32 + 32) {
        data.append(padding)
        data.append(
          Data(
            "{\"timestamp\":\"\(stamp)\",\"type\":\"event_msg\",\"payload\":{\"type\":\"token_count\",\"turn_id\":\"t\",\"info\":{\"total_token_usage\":{\"total_tokens\":\(n)},\"last_token_usage\":{\"total_tokens\":1}}}}\n"
              .utf8))
      }
      for h in handles {
        try h.write(contentsOf: data)
        written += data.count
      }
      let t = ProcessInfo.processInfo.systemUptime
      let result = compute(try index.scan(tmp), now)
      times.append((ProcessInfo.processInfo.systemUptime - t) * 1000)
      guard result.all.tokens == (batch + 1) * 128, result.gaps == 0, result.bad == 0 else {
        throw Failure.check
      }
    }
  }
  let duration = ProcessInfo.processInfo.systemUptime - start
  for h in handles { try h.close() }
  let final = compute(try index.scan(tmp), now)
  guard try final == compute(Index(db).scan(tmp), now), try final == compute(Index().scan(tmp), now)
  else { throw Failure.check }
  print(
    "PASS 100 batches 4 files", written, "bytes", duration, "seconds p95 ms", times.sorted()[94],
    "max ms", times.max()!, "tokens", final.all.tokens)
}
#if CHECKS
  @main struct Runner {
    static func main() {
      do {
        if CommandLine.arguments.contains("--at") {
          let args = CommandLine.arguments
          guard args.count == 3, args[1] == "--at", let date = precise.date(from: args[2]) ?? simple.date(from: args[2]) else { throw Failure.check }
          let t = date.timeIntervalSince1970, index = try Index()
          let logs = try index.scan(home)
          guard !logs.isEmpty, index.errors == 0 else { throw Failure.read }
          var ledger = SleepLedger()
          let window = ledger.snapshot(t)
          print("sleepReadSegments", ledger.history?.spans.count ?? 0, "windowSegments", window.spans.count)
          guard ledger.history?.spans.isEmpty == false || window.estimated else { throw Failure.check }
          let before = compute(logs, t, recoverForeign: false)
          var gaps = [(String, Log, Event)]()
          let r = compute(logs, t, sleep: window) { gaps.append(($0, $1, $2)) }
          guard gaps.count == r.retained + r.skipped,
            r == compute(logs, t, sleep: window) else { throw Failure.check }
          for byEffort in [false,true] {
            let d = Consumption(t,Selection(byEffort:byEffort))
            d.collect(logs,window)
            guard d.total.stats.tokens == r.all.tokens, d.total.stats.usd == r.all.usd,
              d.total.stats.priced == r.all.priced, abs(d.total.stats.time - r.all.time) < 0.001,
              d.rows.values.reduce(0, { $0 + $1.stats.tokens }) == r.all.tokens,
              d.rows.values.reduce(Decimal(), { $0 + $1.stats.usd }) == r.all.usd,
              d.bins.reduce(0,+) == r.all.tokens else { throw Failure.check }
            print("detail parity", byEffort ? "effort" : "model", d.rows.count, "priced",d.total.stats.priced)
          }
          let control = compute(logs, t)
          guard control.all.tokens == r.all.tokens, control.all.usd == r.all.usd,
            r.all.tokens - before.all.tokens == r.foreignTokens, r.all.usd - before.all.usd == r.foreignUSD else { throw Failure.check }
          print("raw", control.all.time, "removed", r.sleepRemoved, "awake", r.all.time, "sum", r.sum, "sleepEstimated", r.sleepEstimated)
          print("gaps", before.gaps, r.gaps, "retained", r.retained, r.recoveredToday, "skipped", r.skipped, "delta", r.foreignTokens, r.foreignUSD, "tokens", r.all.tokens, "usd", r.all.usd)
          // Read-only evidence classification; never pass indirect matches to Stats.add.
          var indirect = 0, unresolved = 0
          for (reason, branch, e) in gaps where reason == "firstRetainLast" && e.t >= r.day {
            guard branch.origin, !branch.fork.isEmpty, let u = e.total, u.valid,
              let v = e.last, v.valid, let start = branch.events.first(where: { $0.kind == "task_started" && $0.turn == e.turn && $0.t < e.t })
            else { unresolved += 1; continue }
            let linked = logs.contains { source in
              source.id != branch.id && source.foreignMeta == 1 && source.foreignID == branch.fork &&
                source.events.contains { x in x.t < start.t && x.total.map { $0.valid && u.diff($0) == v } == true }
            }
            if linked { indirect += 1 } else { unresolved += 1 }
          }
          print("retainedIndirect", indirect, "retainedUnresolved", unresolved)
          var proofs = [String:Int]()
          for (reason, l, e) in gaps where reason == "noOrigin" {
            guard let u = e.total else { throw Failure.check }
            let why: String
            if l.foreignMeta != 1 || l.foreignID == nil { why = "missingOrAmbiguousMeta" }
            else if let source = logs.first(where: { $0.id == l.foreignID && $0.origin }) {
              if let v = e.last, v.valid, u.valid, v.n > 0, u.n > v.n {
                if let start = l.events.first(where: { $0.kind == "task_started" && $0.turn == e.turn && $0.t < e.t && !e.turn.isEmpty }) {
                  why = source.events.contains(where: { x in x.t < start.t && x.total.map { $0.valid && u.diff($0) == v } == true }) ? "vectorAndStart" : "noPriorVector"
                } else { why = "noNewStart" }
              } else { why = "noValidDelta" }
            } else { why = "noVerifiedSource" }
            proofs[why,default:0] += 1
          }
          for k in proofs.keys.sorted() { print(k, proofs[k]!) }
          for reason in ["firstRetainLast", "rollbackRetainLast", "noOrigin", "firstMismatch", "rollback", "missingTurn", "pendingForkParent"] {
            let group = r.issues.filter { $0.reason == reason }
            if !group.isEmpty { print(reason, group.count, "today", group.filter { ($0.time ?? 0) >= r.day }.count) }
          }
        } else if CommandLine.arguments.contains("--stress") {
          try stress()
        } else if CommandLine.arguments.contains("--audit") {
          try audit()
        } else {
          try tests()
        }
      } catch {
        print("FAILED", error as? Failure ?? Failure.check)
        exit(1)
      }
    }
  }
#endif
