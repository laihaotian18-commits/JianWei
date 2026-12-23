import Foundation

struct Breakdown {
  var stats = Stats(), turns = Set<String>(), reasoning = 0, incomplete = false
  mutating func add(_ id: String, _ event: Event, _ usage: Usage, _ day: Double, _ now: Double) {
    stats.add(usage, event, day, now, costUnits(usage,event.model,event.t))
    if !event.turn.isEmpty { turns.insert(id + "|" + event.turn) }
    if event.last == usage, let n = event.reasoning, n <= usage.o { reasoning += n }
    else { incomplete = true }
  }
}
struct Selection: Equatable {
  var period = 0, byEffort = false, model = "", effort = ""
}
// A short-lived observer of accepted deltas, never a second accounting path.
final class Consumption {
  let start, end, now: Double
  let selection: Selection
  var total = Breakdown(), rows = [String:Breakdown](), models = Set<String>(), efforts = Set<String>()
  var bins = [Int](), dates = [Double](), earliest: Double?, estimated = false
  init(_ now: Double, _ selection: Selection, calendar: Calendar = .current) {
    self.now = now; self.selection = selection
    let day = calendar.startOfDay(for: Date(timeIntervalSince1970: now))
    let first = calendar.date(byAdding: .day, value: [0,-1,-6,-29][selection.period], to: day)!
    start = first.timeIntervalSince1970
    end = selection.period == 1 ? day.timeIntervalSince1970 : now.nextUp
    let limit = selection.period == 1 ? day : calendar.date(byAdding:.day,value:1,to:day)!
    var date = first
    while date < limit {
      dates.append(date.timeIntervalSince1970); bins.append(0)
      date = calendar.date(byAdding: selection.period < 2 ? .hour : .day, value:1, to:date)!
    }
  }
  func group(_ m: String, _ e: String) -> String? {
    let model = m.isEmpty ? "未知" : m, effort = e.isEmpty ? "未知" : e
    models.insert(model); efforts.insert(effort)
    guard selection.model.isEmpty || selection.model == model,
      selection.effort.isEmpty || selection.effort == effort else { return nil }
    return selection.byEffort ? effort : model
  }
  func record(_ id: String, _ event: Event, _ usage: Usage) {
    guard event.t >= start, event.t < end, let key = group(event.model,event.effort ?? "") else { return }
    total.add(id,event,usage,start,end)
    rows[key,default:Breakdown()].add(id,event,usage,start,end)
    if let i = dates.lastIndex(where: { $0 <= event.t }) { bins[i] += usage.n }
  }
  func recordTime(_ id: String, _ task: [Event], _ spans: ArraySlice<Span>) {
    let clipped = union(Array(spans), start, end)
    guard let first = task.first, !clipped.isEmpty || task.contains(where: { $0.t >= start && $0.t < end }) else { return }
    let models = Set(task.map(\.model).filter { !$0.isEmpty })
    let efforts = Set(task.compactMap(\.effort).filter { !$0.isEmpty })
    // Ambiguous within-turn changes cannot be allocated proportionally.
    guard let key = group(models.count == 1 ? models.first! : "", efforts.count == 1 ? efforts.first! : "") else { return }
    let turn = id + "|" + first.turn
    total.turns.insert(turn); rows[key,default:Breakdown()].turns.insert(turn)
    total.stats.spans += clipped; rows[key]!.stats.spans += clipped
    if !task.contains(where: { $0.kind == "task_started" }) || !task.contains(where: { $0.kind == "task_complete" || $0.kind == "turn_aborted" }) { estimated = true }
  }
  func finish(_ sleep: SleepWindow) {
    estimated = estimated || sleep.estimated
    let rest = union(sleep.spans,start,end)
    total.stats.spans = awake(union(total.stats.spans,start,end),rest)
    for key in Array(rows.keys) {
      let spans = rows[key]!.stats.spans
      rows[key]!.stats.spans = awake(union(spans,start,end),rest)
    }
  }
  func collect(_ files: [Log], _ sleep: SleepWindow) {
    earliest = files.lazy.filter { $0.proofStamp == nil }.flatMap(\.events).map(\.t).min()
    _ = compute(files,now,sleep:sleep,detail:self)
    finish(sleep)
  }
}
