import SwiftUI

// Read-only summaries of successfully shortened tool output. Never sum percentages.
struct SavingsTotal {
  var runs = 0, before = 0, after = 0, bytesIn = 0, bytesOut = 0
  var saved: Int { before - after }
  var ratio: Double { before > 0 ? Double(saved) / Double(before) : 0 }
  var percent: String {
    guard before > 0 else { return "—" }
    return ratio > 0 && ratio < 0.001 ? "<0.1%" : String(format: "%.1f%%", 100 * ratio)
  }
  mutating func add(_ row: SavingDay) {
    runs += row.runs
    before += row.before
    after += row.after
    bytesIn += row.bytesIn
    bytesOut += row.bytesOut
  }
}

struct SavingsReport {
  var total = SavingsTotal()
  var groups = [String: SavingsTotal]()
  var families: [String] {
    groups.keys.sorted {
      let a = groups[$0]!.saved
      let b = groups[$1]!.saved
      return a == b ? $0 < $1 : a > b
    }
  }

  init(_ rows: [SavingDay], days: Int, now: Date) {
    let calendar = Calendar(identifier: .gregorian)
    let end = SavingsLog.day(now)
    let start =
      days > 0
      ? SavingsLog.day(calendar.date(byAdding: .day, value: 1 - days, to: now) ?? now) : ""
    for row in rows where row.day >= start && row.day <= end && row.runs > 0 {
      total.add(row)
      groups[row.family, default: SavingsTotal()].add(row)
    }
  }
}

final class SavingsModel: ObservableObject {
  enum Rule {
    case off, configured, recovery
    var label: String {
      switch self {
      case .off: return "已关闭"
      case .configured: return "已配置"
      case .recovery: return "待恢复"
      }
    }
    var action: String {
      switch self {
      case .off: return "开启智能节流…"
      case .configured: return "关闭并恢复配置"
      case .recovery: return "重试恢复"
      }
    }
    var hint: String {
      switch self {
      case .off: return "开启后，请在 Codex 中审核并信任规则，再新开会话。"
      case .configured: return "请在 Codex 中确认规则已获信任，再新开会话验证。"
      case .recovery: return "配置尚未恢复，请先关闭其他见微实例，再重试。"
      }
    }
  }
  @Published var rule = Rule.off
  @Published var days = 1
  @Published var snapshot: Result<[SavingDay], Error>?
  var asOf = Date()
  var toggle: (() -> Void)?
  var retry: (() -> Void)?
}

final class SavingsWindow: NSObject, NSWindowDelegate {
  private let throttle: Throttle
  private let toggle: () -> Void
  private var window: NSWindow?, model: SavingsModel?, timer: Timer?
  private var reading = false

  init(throttle: Throttle, toggle: @escaping () -> Void) {
    self.throttle = throttle
    self.toggle = toggle
  }

  func show() {
    if window == nil {
      let state = SavingsModel()
      state.toggle = { [weak self] in
        self?.toggle()
        self?.reload()
      }
      state.retry = { [weak self] in self?.reload() }
      let w = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 810, height: 650),
        styleMask: [.titled, .resizable, .closable, .miniaturizable],
        backing: .buffered, defer: false)
      w.isReleasedWhenClosed = false
      w.delegate = self
      w.title = "见微 · 节省量统计"
      let view = NSHostingView(rootView: SavingsView(state: state))
      view.sizingOptions = []
      w.contentView = view
      w.contentMinSize = NSSize(width: 630, height: 380)
      w.center()
      window = w
      model = state
      timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
        if self?.window?.occlusionState.contains(.visible) == true { self?.reload() }
      }
      timer?.tolerance = 1
    }
    reload()
    NSApp.activate(ignoringOtherApps: true)
    window?.makeKeyAndOrderFront(nil)
  }

  func reload() {
    guard let model else { return }
    let rule: SavingsModel.Rule =
      throttle.active ? .configured : throttle.pending ? .recovery : .off
    if rule != model.rule { model.rule = rule }
    guard !reading else { return }
    reading = true
    DispatchQueue.global(qos: .utility).async { [weak self, weak model] in
      let result = Result { try SavingsLog.load() }
      DispatchQueue.main.async { [weak self, weak model] in
        guard let self, let model, self.model === model else { return }
        self.reading = false
        model.asOf = Date()
        model.snapshot = result
      }
    }
  }

  func windowWillClose(_ notification: Notification) {
    timer?.invalidate()
    timer = nil
    window?.contentView = nil
    window = nil
    model = nil
    reading = false
  }
}

struct SavingsView: View {
  @ObservedObject var state: SavingsModel
  #if SAVINGS_LAYOUT
    var light = false
  #else
    @AppStorage("light") var light = false
  #endif
  private var p: Palette { Palette(light: light, low: false) }

  private func number(_ n: Int) -> String {
    n.formatted(.number.locale(Locale(identifier: "en_US")))
  }

  private var header: some View {
    HStack(spacing: 9) {
      Image(systemName: "leaf.fill").foregroundStyle(p.accent)
      Text("节省量统计").font(.title2.bold())
      Spacer()
      Picker("统计周期", selection: $state.days) {
        Text("今日").tag(1)
        Text("近 7 天").tag(7)
        Text("近 30 天").tag(30)
        Text("累计").tag(0)
      }.labelsHidden().pickerStyle(.segmented).frame(width: 294)
    }.padding(20)
  }

  private var settings: some View {
    HStack(spacing: 9) {
      Circle()
        .fill(state.rule == .configured ? p.accent : state.rule == .recovery ? p.colors[3] : p.sub)
        .frame(width: 7, height: 7)
      Text("智能节流 · " + state.rule.label).font(.headline)
      Text(state.rule.hint).font(.callout).foregroundStyle(p.sub).fixedSize(
        horizontal: false, vertical: true)
      Spacer(minLength: 0)
      Button(state.rule.action) { state.toggle?() }.fixedSize()
    }
  }

  private func metric(_ label: String, _ value: String, hero: Bool = false) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(label).font(.callout).foregroundStyle(p.sub)
      Text(value).font(.system(size: hero ? 32 : 27, weight: .semibold, design: .rounded))
        .foregroundStyle(hero ? p.accent : p.ink)
        .lineLimit(1).minimumScaleFactor(0.5).help(value)
    }.frame(maxWidth: .infinity, alignment: .leading)
  }

  private func summary(_ s: SavingsTotal) -> some View {
    let bytes = ByteCountFormatter.string(
      fromByteCount: Int64(s.bytesIn - s.bytesOut), countStyle: .file)
    return VStack(alignment: .leading, spacing: 15) {
      HStack(alignment: .top, spacing: 12) {
        metric("预计节省 Token", number(s.saved), hero: true)
        metric("输出缩减率", s.percent)
        metric("精简次数", number(s.runs))
        metric("实测减少", bytes).help(number(s.bytesIn - s.bytesOut) + " 字节")
      }
      GeometryReader { g in
        HStack(spacing: 0) {
          p.colors[1].opacity(0.52)
          p.accent.frame(width: g.size.width * min(1, max(0, s.ratio)))
        }
      }.frame(height: 10).clipShape(Capsule())
      HStack(spacing: 6) {
        Circle().fill(p.colors[1]).frame(width: 7, height: 7)
        Text("保留 " + number(s.after))
        Circle().fill(p.accent).frame(width: 7, height: 7).padding(.leading, 10)
        Text("节省 " + number(s.saved))
        Spacer()
        Text("原始输出 " + number(s.before) + " Token")
      }.font(.callout).foregroundStyle(p.sub).lineLimit(1).minimumScaleFactor(0.65)
    }
    .padding(18)
    .background(
      LinearGradient(
        colors: [p.accent.opacity(0.095), p.colors[1].opacity(0.05)],
        startPoint: .topLeading, endPoint: .bottomTrailing),
      in: RoundedRectangle(cornerRadius: 16))
  }

  private func columns(_ family: String, _ s: SavingsTotal? = nil) -> some View {
    HStack(spacing: 10) {
      Text(family).font(s == nil ? .caption : .system(.callout, design: .monospaced))
        .frame(maxWidth: .infinity, alignment: .leading)
      Text(s.map { number($0.runs) } ?? "次数").frame(width: 52, alignment: .trailing)
      Text(s.map { number($0.before) } ?? "精简前").frame(width: 86, alignment: .trailing)
      Text(s.map { number($0.after) } ?? "精简后").frame(width: 86, alignment: .trailing)
      Text(s.map { number($0.saved) } ?? "节省 Token").frame(width: 88, alignment: .trailing)
        .foregroundStyle(s == nil ? p.sub : p.accent)
      VStack(alignment: .trailing, spacing: 4) {
        Text(s?.percent ?? "缩减率")
        if let s {
          GeometryReader { g in
            Capsule().fill(p.accent).frame(width: g.size.width * min(1, max(0, s.ratio)))
          }.frame(height: 3).background(p.line, in: Capsule())
        }
      }.frame(width: 62, alignment: .trailing)
    }
    .font(s == nil ? .caption : .body)
    .foregroundStyle(s == nil ? p.sub : p.ink)
    .lineLimit(1).minimumScaleFactor(0.65)
    .help(
      s.map { "实测输出 " + number($0.bytesIn) + " → " + number($0.bytesOut) + " 字节" } ?? "按预计节省量排序")
  }

  private var examples: some View {
    let commands = [
      ("git status", "精简常规提示，保留文件与分组"),
      ("git diff --stat", "压缩对齐空格，保留变动行数"),
      ("pytest -v", "精简通过项的进度信息"),
      ("python -m unittest -v", "精简通过标记"),
      ("swift test", "合并同一用例的开始与通过记录"),
      ("go test -v ./...", "合并连续的运行与通过记录"),
    ]
    return VStack(alignment: .leading, spacing: 0) {
      Text("可精简的命令示例").font(.headline).padding(.bottom, 12)
      ForEach(commands.filter { Savings.commands[$0.0] != nil }, id: \.0) { command, explanation in
        Divider()
        HStack {
          Text(command).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
          Spacer()
          Text(explanation).font(.callout).foregroundStyle(p.sub)
        }.frame(height: 32)
      }
    }
  }

  @ViewBuilder private func report(_ r: SavingsReport) -> some View {
    if r.groups.isEmpty {
      VStack(spacing: 10) {
        Image(systemName: "leaf").font(.system(size: 30)).foregroundStyle(p.accent)
        Text("这段时间暂无精简记录").font(.headline)
        Text("有命令成功缩短输出后，这里会按命令显示节省量。")
          .foregroundStyle(p.sub)
      }.frame(maxWidth: .infinity).padding(.vertical, 24)
        .background(p.line.opacity(0.4), in: RoundedRectangle(cornerRadius: 16))
      examples
    } else {
      summary(r.total)
      VStack(alignment: .leading, spacing: 0) {
        Text("按命令查看").font(.headline).padding(.bottom, 14)
        columns("命令").padding(.bottom, 7)
        ForEach(r.families, id: \.self) { family in
          Divider()
          columns(family, r.groups[family]).frame(height: 39)
        }
      }
    }
    VStack(alignment: .leading, spacing: 5) {
      Text("仅统计精简成功的工具输出。Token 和缩减率为估算值，不能推算整场会话的用量或费用。")
      Text("字节数按输出实测。节省量统计仅在本机保存汇总，不记录命令正文。")
    }.font(.callout).foregroundStyle(p.sub).fixedSize(horizontal: false, vertical: true)
  }

  var body: some View {
    VStack(spacing: 0) {
      header
      Divider()
      ScrollView {
        VStack(alignment: .leading, spacing: 16) {
          settings
          switch state.snapshot {
          case .none: ProgressView("正在读取本机记录").frame(maxWidth: .infinity)
          case .failure:
            VStack(spacing: 10) {
              Text("无法读取本机节省记录").font(.headline)
              Button("重新读取") { state.retry?() }
            }.frame(maxWidth: .infinity).padding(.vertical, 40)
          case .success(let rows): report(SavingsReport(rows, days: state.days, now: state.asOf))
          }
        }.padding(20)
      }
    }.monospacedDigit().foregroundStyle(p.ink).background(p.bg).environment(
      \.colorScheme, light ? .light : .dark)
  }
}
