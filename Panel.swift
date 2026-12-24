import SwiftUI

func formatTime(_ t: Double, _ fmt: String = "HH:mm") -> String {
  let f = DateFormatter()
  f.dateFormat = fmt
  return f.string(from: Date(timeIntervalSince1970: t))
}
func hm(_ d: Double) -> String {
  let m = Int(d / 60)
  return String(format: "%d:%02d", m / 60, m % 60)
}
func compact(_ n: Int) -> String {
  for (v, s) in [(1_000_000_000, "B"), (1_000_000, "M"), (1000, "K")] where n >= v {
    return String(format: "%.2f", Double(n) / Double(v)) + s
  }
  return String(n)
}
func percent(_ n: Double) -> String { n > 0 && n < 1 ? "<1%" : String(format: "%.0f%%", floor(n)) }
func countdown(_ s: Double) -> String {
  let m = Int(ceil(s / 60))
  return m >= 1440 ? "\(m/1440) 天 \(m%1440/60) 小时" : "\(m/60) 小时 \(m%60) 分"
}
struct Panel: View {
  @ObservedObject var store: Store
  #if LAYOUT
    @Binding var light: Bool
    @Binding var fx: String
    @Binding var fxDate: Double
  #else
    @AppStorage("light") var light = false
    @AppStorage("fx") var fx = ""
    @AppStorage("fxDate") var fxDate = 0.0
  #endif
  var draft: String {
    get { store.draft }
    nonmutating set { store.draft = newValue }
  }
  var timeline: Bool { store.timeline }
  var r: Report { store.report ?? Report() }
  var q: Forecast? { r.forecasts.first }
  // Store.checked advances on every successful poll (including no-change
  // checks), so relative age stays current without adding any UI timer.
  var quotaClock: Double { max(r.now, store.checked) }
  var heroMode: QuotaHeroMode {
    quotaHeroMode(store.readState, r.forecasts, hasReport: store.report != nil)
  }
  var p: Palette {
    Palette(light: light, low: heroMode == .live && (q.map { $0.left < 15 } ?? false))
  }
  var rate: Decimal? { Decimal(string: fx, locale: Locale(identifier: "en_US_POSIX")) }
  var currency: String { rate == nil ? "$" : "¥" }
  func amount(_ s: Stats) -> String {
    guard s.priced > 0 else { return "—" }
    return money(s.usd * (rate ?? 1)) + (s.priced < s.tokens ? "*" : "")
  }
  func toggle(_ id: String) { store.detail = store.detail == id ? "" : id }
  var quotaTitle: String {
    switch heroMode {
    case .loading, .noSnapshot, .expired: return "预计还可活跃使用"
    case .readError: return "额度读取异常"
    case .staleInsufficient: return "上次记录 · 暂无有效试算"
    case .historical: return q.map { quotaHistoricalTitle(updated: quotaClock - $0.q.t) } ?? "历史估算"
    case .live: return p.low ? "低额度 · 预计还可活跃使用" : "预计还可活跃使用"
    }
  }
  var quotaMessage: String {
    switch heroMode {
    case .loading, .readError: return store.readState.text
    case .noSnapshot: return store.report == nil ? store.readState.text : "暂无额度快照"
    case .staleInsufficient: return q.map { $0.left <= 0 ? "额度已用尽" : "样本不足" } ?? "样本不足"
    case .expired: return "已过重置点"
    case .historical: return ""
    case .live:
      guard let f = q else { return "暂无额度快照" }
      if f.left <= 0 { return "额度已用尽" }
      guard let d = f.seconds else { return "样本不足" }
      return d >= f.q.reset - quotaClock ? "按当前速度可用至重置" : ""
    }
  }
  var quotaShowsDuration: Bool {
    guard let f = q, f.seconds != nil else { return false }
    return heroMode == .historical || heroMode == .live && quotaMessage.isEmpty
  }
  var quotaSubline: String {
    switch heroMode {
    case .readError: return "等待重新读取"
    case .expired: return "等待新额度记录"
    case .historical, .staleInsufficient, .live:
      guard let f = q else { return "仅使用本机记录" }
      return countdown(f.q.reset - quotaClock) + "后重置"
    case .loading, .noSnapshot: return "仅使用本机记录"
    }
  }
  var quotaRemainingLabel: String {
    guard let f = q else { return "额度剩余" }
    return (heroMode == .live ? "" : "上次记录 · ") + f.cycle + "额度剩余"
  }
  var quotaRateText: String {
    switch heroMode {
    case .live:
      return q?.rate.map { String(format: "试算 · 每活跃小时 %.1f 个百分点", $0) } ?? "等待有效样本"
    case .historical:
      return q?.rate.map { String(format: "当时试算 · 每活跃小时 %.1f 个百分点", $0) } ?? ""
    case .readError: return "读取异常 · 暂不试算"
    case .loading, .noSnapshot, .staleInsufficient, .expired: return "等待有效样本"
    }
  }
  func roundIcon(_ symbol: String, _ help: String, _ action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Image(systemName: symbol).frame(width: 29, height: 29).background(p.line, in: Circle())
    }.help(help).accessibilityLabel(help)
  }
  var hero: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack(spacing: 8) {
        Image(systemName: "mountain.2").font(.system(size: 19))
        Text("见微").font(.system(size: 16, weight: .semibold))
        Text("│  CODEX").font(.system(size: 11, weight: .medium)).opacity(0.76)
        Spacer()
        roundIcon("leaf", "节省量统计") { store.openSavings?() }
        roundIcon("chart.bar.xaxis", "消耗详情") { store.openUsage?() }
        roundIcon(light ? "moon" : "sun.max", "切换晨光或暮色") { light.toggle() }
        roundIcon("ellipsis", "估算说明") { toggle("quota") }
      }
      Text(quotaTitle)
        .foregroundStyle(heroMode == .live ? p.accent : heroMode == .readError ? p.colors[3] : p.sub)
        .fontWeight(.medium).lineLimit(1).minimumScaleFactor(0.85)
        .padding(.top, 18)
      Button {
        toggle("quota")
      } label: {
        if quotaShowsDuration, let d = q?.seconds {
          let m = Int((d / 60).rounded())
          HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text("\(m/60)")
            Text("小时").font(.system(size: 19))
            Text("\(m%60)")
            Text("分").font(.system(size: 19))
          }.font(.system(size: 49, weight: .medium))
            .opacity(heroMode == .historical ? 0.5 : 1)
        } else {
          Text(quotaMessage).font(.system(size: 25, weight: .semibold)).lineLimit(1).minimumScaleFactor(
            0.65
          ).frame(maxWidth: 310, alignment: .leading)
        }
      }.frame(height: 59)
      Text(quotaSubline).foregroundStyle(p.sub)
      Spacer()
      HStack {
        Text(quotaRemainingLabel).opacity(q == nil || heroMode == .live ? 1 : 0.7)
        Text(q.map { percent($0.left) } ?? "—").font(.system(size: 15, weight: .bold))
          .foregroundStyle(p.accent).opacity(heroMode == .live ? 1 : 0.55)
        Spacer()
        Text(quotaRateText).font(.system(size: 11)).foregroundStyle(p.sub)
          .opacity(heroMode == .live ? 1 : 0.7)
      }
      HStack(spacing: 3) {
        ForEach(0..<50, id: \.self) { j in
          Rectangle().fill(Double(j) * 2 < (q?.left ?? 0) ? p.accent : p.line)
        }
      }.frame(height: 6).padding(.top, 9).opacity(heroMode == .live ? 1 : 0.45)
    }.padding(.horizontal, 21).padding(.top, 17).frame(width: 454, height: 248).background(
      Mountain(p: p))
  }
  func metric(
    _ id: String, _ label: String, _ icon: String, _ value: String, _ note: String,
    _ align: HorizontalAlignment
  ) -> some View {
    Button {
      toggle(id)
    } label: {
      VStack(alignment: align, spacing: 5) {
        Label(label, systemImage: icon).foregroundStyle(p.sub)
        Text(store.report == nil ? "—" : value).font(.system(size: 23, weight: .semibold))
          .minimumScaleFactor(0.6)
        Text(store.report == nil ? " " : note).font(.system(size: 11)).foregroundStyle(p.sub)
      }.lineLimit(1).frame(
        maxWidth: .infinity, alignment: Alignment(horizontal: align, vertical: .center)
      ).contentShape(Rectangle())
    }
  }
  var summary: some View {
    let a = r.all
    return HStack(spacing: 12) {
      metric(
        "tokens", "今日 Token", "square.3.layers.3d", compact(a.tokens),
        "缓存 \(compact(a.cache))" + (a.unknown > 0 ? "*" : ""), .leading)
      Divider()
      metric(
        "time", "今日活跃", "clock", hm(a.time), "累计 \(hm(r.sum))" + (a.estimated ? " · 估算" : ""),
        .leading)
      Divider()
      metric(
        "money", "API 等价", "yensign.circle", (a.priced > 0 ? currency : "") + amount(a),
        a.priced > 0 && a.priced < a.tokens
          ? "部分计价*" : rate == nil ? "设置汇率" : a.priced == 0 ? "暂无计价" : "≈ $" + money(a.usd),
        .trailing)
    }.frame(height: 70).padding(.vertical, 18)
  }
  func columns(_ a: String, _ b: String, _ c: String) -> some View {
    Group {
      Text(a).frame(width: 68, alignment: .trailing)
      Text(b).frame(width: 55, alignment: .trailing)
      Text(c).frame(width: 68, alignment: .trailing)
    }.lineLimit(1).minimumScaleFactor(0.65)
  }
  var headings: some View {
    HStack(spacing: 4) {
      if timeline {
        Text("今日 · 近 3 小时").frame(width: 110, alignment: .leading)
        HStack(spacing: 0) {
          ForEach(0..<4, id: \.self) { j in
            if j > 0 { Spacer() }
            Text(formatTime(r.now - Double(3 - j) * 3600))
          }
        }
        Text("活跃").frame(width: 46, alignment: .trailing)
      } else {
        Text("会话 / 用量走势")
        Spacer()
        columns("Token", "时:分", "折合 " + currency)
      }
    }.font(.system(size: 11)).foregroundStyle(p.sub)
  }
  func name(_ id: String) -> String { displayName(id, store.visibleNames) }
  func row(_ id: String, _ j: Int, _ s: Stats) -> some View {
    let title = HStack(spacing: 6) {
      Circle().fill(s.running ? Color(rgb: 0x27caa2) : p.sub).frame(width: 6, height: 6)
      Text(verbatim: name(id)).lineLimit(1).help(Text(verbatim: name(id))).privacySensitive()
      if s.latest < r.day && !timeline {
        Text(formatTime(s.latest, "M/d")).font(.caption).foregroundStyle(p.sub)
      }
    }
    let plot = ActivityPlot(stats: s, color: p.colors[j], timeline: timeline, now: r.now)
    return Button {
      toggle("row:" + id)
    } label: {
      HStack(spacing: 4) {
        if timeline {
          title.frame(width: 110, alignment: .leading)
          plot
          Text(hm(s.time)).frame(width: 46, alignment: .trailing)
        } else {
          VStack(alignment: .leading, spacing: 6) {
            title
            plot.padding(.leading, 12).padding(.trailing, 14)
          }
          columns(compact(s.tokens), hm(s.time), amount(s))
        }
      }.font(.system(size: 13, weight: .medium)).frame(height: 55).contentShape(Rectangle())
    }.help(s.running ? "运行中" : s.status).accessibilityLabel(
      "\(name(id))，\(s.running ? "运行中":s.status)，\(s.tokens) Token，活跃 \(Int(s.time/60)) 分钟")
  }
  func breakdown(_ a: Stats) -> String {
    "\(a.tokens) Token · 输入 \(a.input)（含缓存 \(a.cache)）· 输出 \(a.output)\n拆分待核 \(a.unknown) · 活跃 \(hm(a.time)) · API 等价 \(a.priced>0 ? currency:"")\(amount(a))"
  }
  func quotaDetailLine(_ f: Forecast) -> String {
    let head =
      "\(f.cycle)额度 · 剩余 \(percent(f.left)) · \(formatTime(f.q.t, "M/d HH:mm")) 记录 · \(formatTime(f.q.reset, "M/d HH:mm")) 重置"
    let samples = "\(f.count) 个样本，活跃 \(hm(f.active))"
    let age = quotaAgeText(max(0, quotaClock - f.q.t))
    let state: String
    if f.expired {
      state = "已过重置点，等待新周期记录，不沿用旧试算"
    } else if f.stale {
      if f.left <= 0 {
        state = "上次记录 · \(age) · 额度已用尽"
      } else if let rate = f.rate, f.seconds != nil {
        state =
          "历史估算 · \(age) · 当时每活跃小时 \(String(format: "%.1f", rate)) 个百分点（仅作同周期参考，不代表当前速度）"
      } else {
        state = "上次记录 · \(age) · 样本不足，暂无有效试算"
      }
    } else if f.left <= 0 {
      state = "额度已用尽"
    } else if let rate = f.rate, f.seconds != nil {
      state = "试算 · 每活跃小时 \(String(format: "%.1f", rate)) 个百分点"
    } else {
      state = "样本不足，等待有效样本"
    }
    return head + "\n" + samples + " · " + state
  }
  var quotaDetails: String {
    let rules =
      "仅列已知周期。试算至少需 3 个时间点、30 分钟活跃和 2 个百分点消耗；超过 15 分钟仅保留同周期上次有效试算并标为历史估算，重置后不沿用。"
    if r.forecasts.isEmpty { return "暂无额度记录。" + rules }
    return r.forecasts.map(quotaDetailLine).joined(separator: "\n") + "\n" + rules
  }
  var details: String {
    let a = r.all
    switch store.detail {
    case "quota": return quotaDetails
    case "tokens": return breakdown(a)
    case "time":
      return
        "今日去重 \(Int(a.time)) 秒，累计 \(Int(r.sum)) 秒，重叠 \(Int(r.sum-a.time)) 秒。已扣睡眠交集 \(Int(r.sleepRemoved)) 秒。\(r.sleepEstimated ? "睡眠历史不完整，时长与预测为估算。" : "")完整任务含工具等待；缺起止时只连接 5 分钟内的证据。"
    case "money":
      return
        "2026-12-23 · gpt-6.3-astra 标准 API 等价，非订阅账单。\n每百万 Token：非缓存输入 / 缓存读 / 输出\n单次输入含缓存 ≤ 272,000：$8 / $0.40 / $40\n超过阈值整笔：$16 / $0.80 / $60\n\(a.priced < a.tokens ? (a.priced == 0 ? "未计价" : "部分计价*") : "已计价") · 覆盖 \(a.tokens==0 ? "—":percent(100*Double(a.priced)/Double(a.tokens)))"
        + (a.missing.isEmpty ? "" : " · 未计：")
        + a.missing.sorted().joined(separator: "、")
    default:
      return
        "本地零点切日，合计含归档。最近四个主会话仅在展开时读取本地标题，无标题显示短编号，亮点为运行中。波形按今日至今等分 48 段。\n全索引：解析异常 \(r.bad)，统计缺口 \(r.gaps)（已计待核 \(r.retained)，未计待核 \(r.skipped)，待父日志分支 \(r.issues.filter{$0.reason=="pendingForkParent"}.count)），回放 \(r.replayed)。"
        + (r.firstGap.map {
          "缺口自 " + formatTime($0, "M/d HH:mm") + " 至 " + formatTime(r.lastGap ?? $0, "M/d HH:mm")
        } ?? "")
    }
  }
  var detailBox: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text(
          [
            "quota": "额度与预计时间", "tokens": "今日 Token", "time": "今日活跃", "money": "API 等价与汇率设置",
            "help": "统计说明",
          ][store.detail] ?? "详情"
        ).font(.system(size: 13, weight: .semibold))
        Spacer()
        Button("关闭") { store.detail = "" }.fixedSize().help("关闭详情 (Esc)")
      }
      if store.detail == "tokens" {
        let a = r.all
        HStack(spacing: 22) {
          pair("输入", grouped(a.input))
          pair("输出", grouped(a.output))
        }
        HStack(spacing: 22) {
          pair("含缓存", grouped(a.cache))
          pair("总 Token", grouped(a.tokens))
        }
        if a.unknown > 0 { pair("拆分待核", grouped(a.unknown)) }
      } else {
        Text(verbatim: details).fixedSize(horizontal: false, vertical: true).lineSpacing(3)
      }
      if store.detail == "money" {
        HStack {
          Text("1 美元折人民币")
          TextField("手填汇率", text: $store.draft).frame(width: 80).textFieldStyle(.roundedBorder)
          Button("保存") {
            fx = draft
            fxDate = Date().timeIntervalSince1970
          }.disabled(
            draft.range(of: "^[0-9]{1,3}(\\.[0-9]{1,6})?$", options: .regularExpression) == nil
              || (Double(draft) ?? 0) <= 0)
          Button("清除") {
            fx = ""
            draft = ""
          }
          if !fx.isEmpty { Text(formatTime(fxDate, "M/d HH:mm")) }
        }.onAppear { draft = fx }
      }
    }.padding(12).background(p.line, in: RoundedRectangle(cornerRadius: 10)).id("detail")
  }
  func grouped(_ n: Int) -> String {
    n.formatted(.number.locale(Locale(identifier: "en_US")).grouping(.automatic))
  }
  func pair(_ label: String, _ value: String) -> some View {
    HStack(spacing: 4) {
      Text(label).foregroundStyle(p.sub).fixedSize()
      Spacer(minLength: 1)
      Text(verbatim: value).fontWeight(.medium).minimumScaleFactor(0.72)
    }.lineLimit(1).frame(maxWidth: .infinity)
  }
  func card(_ id: String, _ j: Int, _ s: Stats) -> some View {
    let color = p.colors[j]
    return VStack(spacing: 7) {
      HStack(spacing: 8) {
        Text(verbatim: name(id)).font(.system(size: 13, weight: .semibold)).lineLimit(1)
          .truncationMode(.middle).help(Text(verbatim: name(id))).privacySensitive()
        Spacer(minLength: 0)
        Text(s.running ? "运行中" : s.status).foregroundStyle(color).font(.system(size: 11))
          .fixedSize()
        Button {
          store.detail = ""
        } label: {
          Image(systemName: "xmark.circle.fill").font(.system(size: 16)).foregroundStyle(p.sub)
        }.help("关闭详情 (Esc)").accessibilityLabel("关闭详情")
      }
      Divider()
      HStack(spacing: 22) {
        pair("总 Token", grouped(s.tokens))
        pair("活跃", hm(s.time))
      }
      HStack(spacing: 22) {
        pair("输入", grouped(s.input))
        pair("输出", grouped(s.output))
      }
      HStack(spacing: 22) {
        pair("含缓存", grouped(s.cache))
        pair("最近活动", formatTime(s.latest, "HH:mm:ss"))
      }
      Divider()
      pair(
        "API 等价" + (s.priced > 0 && s.priced < s.tokens ? " · 部分计价" : ""),
        s.priced > 0 ? currency + amount(s) : "未计价")
      if s.unknown > 0 { pair("拆分待核", grouped(s.unknown)) }
    }.font(.system(size: 12)).padding(.horizontal, 12).padding(.vertical, 10).background(
      color.opacity(0.065), in: RoundedRectangle(cornerRadius: 10)
    ).overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(color.opacity(0.27))).padding(
      .vertical, 5)
  }
  var body: some View {
    VStack(spacing: 0) {
      hero
      ScrollViewReader { proxy in
        ScrollView {
          VStack(spacing: 0) {
            VStack(spacing: 0) {
              if store.detail == "quota" { detailBox.padding(.top, 10).id("quota") }
              VStack(spacing: 0) {
                summary
                Divider()
                if ["tokens", "time", "money"].contains(store.detail) {
                  detailBox.padding(.top, 8)
                }
              }.id("metrics")
              HStack {
                Text("最近会话").font(.system(size: 15, weight: .semibold))
                Spacer()
                Picker("模式", selection: $store.timeline) {
                  Text("今日用量").tag(false)
                  Text("时间轴").tag(true)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 162)
              }.padding(.vertical, 13)
              headings
              ForEach(Array(r.rows.enumerated()), id: \.element) { j, id in
                if let s = r.groups[id] {
                  let key = "row:" + id
                  let selected = store.detail == key
                  VStack(spacing: 0) {
                    row(id, j, s).background(
                      RoundedRectangle(cornerRadius: 9).fill(
                        p.colors[j].opacity(selected ? 0.14 : 0)
                      ).padding(.horizontal, -5)
                    ).accessibilityAddTraits(selected ? .isSelected : [])
                    if selected { card(id, j, s) }
                  }.id(key)
                  Divider()
                }
              }
              if !store.message.isEmpty {
                HStack {
                  Text(store.message)
                  Button("重试") { store.refresh() }
                  Button("定位目录") {
                    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: home.path)
                  }
                }.padding()
              }
              VStack(spacing: 0) {
                HStack {
                  Button {
                    store.refresh()
                  } label: {
                    Image(systemName: "arrow.triangle.2.circlepath")
                  }.help("刷新")
                  VStack(alignment: .leading, spacing: 2) {
                    Text(
                      "最近检查 " + (store.checked > 0 ? formatTime(store.checked, "HH:mm:ss") : "—"))
                    Text(
                      "额度快照 "
                        + (r.forecasts.first.map { formatTime($0.q.t, "M/d HH:mm:ss") } ?? "—"))
                  }.fixedSize()
                  if r.bad + r.gaps > 0 {
                    Button("部分记录未计入") { toggle("help") }.foregroundStyle(p.colors[3])
                  }
                  Spacer()
                  Button("统计说明  ⓘ") { toggle("help") }
                }.foregroundStyle(p.sub).font(.system(size: 11)).padding(.vertical, 14)
                if store.detail == "help" { detailBox.padding(.bottom, 14) }
              }.id("help")
            }.padding(.horizontal, 21)
          }
        }.clipped().padding(.top, 5).onChange(of: store.detail, initial: true) { _, d in
          guard !d.isEmpty else { return }
          DispatchQueue.main.async {
            guard store.detail == d else { return }
            if d.hasPrefix("row:") || d == "help" {
              proxy.scrollTo(d)
            } else {
              proxy.scrollTo(d == "quota" ? "quota" : "metrics", anchor: .top)
            }
          }
        }.onChange(of: r.rows) { _, ids in
          let d = store.detail
          guard d.hasPrefix("row:") else { return }
          guard ids.contains(String(d.dropFirst(4))) else {
            store.detail = ""
            return
          }
          DispatchQueue.main.async { if store.detail == d { proxy.scrollTo(d) } }
        }
      }
    }
    .scrollIndicators(.hidden).background(p.bg).foregroundStyle(p.ink).buttonStyle(.plain).font(
      .system(size: 12)
    ).monospacedDigit().environment(\.colorScheme, light ? .light : .dark).frame(width: 454)
    .clipShape(RoundedRectangle(cornerRadius: 24))
  }
}
