import SwiftUI

final class UsageModel: ObservableObject {
  @Published var choice = Selection() { didSet { if choice != oldValue { refresh?() } } }
  @Published var result: Consumption?
  @Published var expanded = ""
  var refresh: (() -> Void)?
}
#if !LAYOUT
final class UsageWindow: NSObject, NSWindowDelegate {
  let store: Store
  var window: NSWindow?, model: UsageModel?
  var pending = false, again = false
  init(_ store: Store) { self.store = store }
  func show() {
    if window == nil {
      let state = UsageModel()
      state.refresh = { [weak self] in self?.reload() }
      let w = NSWindow(contentRect: NSRect(x:0,y:0,width:900,height:710), styleMask:[.titled,.resizable,.closable,.miniaturizable],backing:.buffered,defer:false)
      w.isReleasedWhenClosed = false; w.title = "见微 · 消耗详情"; w.delegate = self
      w.contentView = NSHostingView(rootView: ConsumptionView(state:state))
      w.contentMinSize = NSSize(width:620,height:360); w.center()
      model = state; window = w; reload()
    }
    NSApp.activate(ignoringOtherApps:true); window?.makeKeyAndOrderFront(nil)
  }
  func reload() {
    guard let model else { return }
    if pending { again = true; return }
    pending = true
    store.breakdown(model.choice) { [weak self, weak model] data in
      guard let self, let model, self.model === model else { return }
      self.pending = false
      if model.choice == data.selection { model.result = data }
      if self.again { self.again = false; self.reload() }
    }
  }
  func windowWillClose(_ notification: Notification) {
    window?.contentView = nil; window = nil; model = nil; pending = false; again = false
  }
}
#endif
struct ConsumptionView: View {
  @ObservedObject var state: UsageModel
  #if LAYOUT
  var light: Bool
  #else
  @AppStorage("light") var light = false
  #endif
  var p: Palette { Palette(light:light,low:false) }
  func dollars(_ s: Stats) -> String { s.priced == 0 ? "未定价" : "$" + money(s.usd) + (s.priced < s.tokens ? "*" : "") }
  func metric(_ title:String,_ number:String) -> some View {
    VStack(alignment:.leading,spacing:7) {
      Text(title).font(.callout).foregroundStyle(p.sub)
      Text(number).font(.system(size:23,weight:.semibold,design:.rounded)).lineLimit(1).minimumScaleFactor(0.55).help(number)
    }.frame(maxWidth:.infinity,alignment:.leading)
  }
  func trend(_ d:Consumption) -> some View {
    let peak = d.bins.max() ?? 0
    return VStack(spacing:12) {
      HStack { Text(state.choice.period < 2 ? "分时消耗" : "每日消耗").font(.headline); Spacer(); Text("峰值  \(peak.formatted()) Token").foregroundStyle(p.sub) }
      HStack(alignment:.bottom,spacing:5) {
        ForEach(d.bins.indices,id:\.self) { i in
          let n = d.bins[i]
          RoundedRectangle(cornerRadius:4).fill(n == 0 ? p.line : p.accent)
            .frame(height:max(2,96 * CGFloat(n) / CGFloat(max(1,peak))))
            .help(formatTime(d.dates[i],"M/d HH:mm Z") + " · " + n.formatted() + " Token")
        }
      }.frame(height:96,alignment:.bottom)
      HStack { ForEach([0,d.dates.count/2,d.dates.count-1],id:\.self) { i in
        if i != 0 { Spacer() }; Text(formatTime(d.dates[i], d.selection.period < 2 ? "HH:mm" : "M/d"))
      } }.foregroundStyle(p.sub).font(.caption)
    }.padding(16).background(p.line.opacity(0.5),in:RoundedRectangle(cornerRadius:16))
  }
  func filter(_ title:String,_ options:Set<String>,_ value:Binding<String>) -> some View {
    Picker(title,selection:value) {
      Text("全部" + title).tag("")
      ForEach(options.union([value.wrappedValue]).filter { !$0.isEmpty }.sorted(),id:\.self) { Text($0).tag($0) }
    }.labelsHidden().frame(maxWidth:165).help(value.wrappedValue)
  }
  func row(_ key:String,_ b:Breakdown,_ count:Int) -> some View {
    let s = b.stats, open = state.expanded == key
    let share = Double(s.tokens)/Double(max(count,1))
    return VStack(alignment:.leading,spacing:9) {
      Button { state.expanded = open ? "" : key } label: {
        HStack(spacing:8) {
          Image(systemName:open ? "chevron.down" : "chevron.right").frame(width:12)
          Text(key).lineLimit(1).truncationMode(.middle).help(key).frame(maxWidth:.infinity,alignment:.leading)
          VStack(spacing:4) {
            Text(String(format:"%.1f%%",100*share)).font(.caption)
            GeometryReader { g in Capsule().fill(p.accent).frame(width:g.size.width*share) }.frame(height:4).background(p.line,in:Capsule())
          }.frame(width:60)
          Text(s.tokens.formatted()).frame(width:104,alignment:.trailing)
          Text(dollars(s)).frame(width:88,alignment:.trailing)
          Text(hm(s.time)).frame(width:60,alignment:.trailing)
          Text("\(b.turns.count) 轮").frame(width:58,alignment:.trailing)
        }.lineLimit(1).minimumScaleFactor(0.65).contentShape(Rectangle())
      }.buttonStyle(.plain)
      if open {
        let reasoning = b.incomplete ? (b.reasoning == 0 ? "未知" : "≥" + b.reasoning.formatted()) : b.reasoning.formatted()
        Text("输入 \(s.input.formatted())（含缓存 \(s.cache.formatted())）    输出 \(s.output.formatted())（含推理 \(reasoning)）    未定价 \((s.tokens-s.priced).formatted())    拆分待核 \(s.unknown.formatted())")
          .font(.callout).foregroundStyle(p.sub).fixedSize(horizontal:false,vertical:true).padding(.leading,20)
      }
      Divider()
    }.padding(.vertical,3)
  }
  @ViewBuilder func content(_ d:Consumption) -> some View {
    let s = d.total.stats
    HStack {
      metric("Token",s.tokens.formatted()); metric("API 等价 · USD",dollars(s))
      metric(d.estimated ? "去重活跃 · 估算" : "去重活跃 · 时:分",hm(s.time))
      metric("计价覆盖率",s.tokens == 0 ? "—" : String(format:"%.2f%%",Double(s.priced)*100/Double(s.tokens)))
    }
    trend(d)
    HStack {
      Picker("分组",selection:$state.choice.byEffort) { Text("按模型").tag(false); Text("按思考强度").tag(true) }.pickerStyle(.segmented).labelsHidden().frame(width:176)
      Spacer(); filter("模型",d.models,$state.choice.model); filter("强度",d.efforts,$state.choice.effort)
      Button("清除筛选") { state.choice.model = ""; state.choice.effort = "" }
    }
    if d.rows.isEmpty { Text("这个范围内没有匹配的索引记录").frame(maxWidth:.infinity).padding(22) }
    else {
      HStack(spacing:8) {
        Text(d.selection.byEffort ? "思考强度" : "模型"); Spacer()
        Text("占比").frame(width:60); Text("Token").frame(width:104,alignment:.trailing); Text("API 等价").frame(width:88,alignment:.trailing); Text("活跃").frame(width:60,alignment:.trailing); Text("轮次").frame(width:58,alignment:.trailing)
      }.font(.caption).foregroundStyle(p.sub)
      ForEach(d.rows.keys.sorted { a,b in let x=d.rows[a]!.stats.tokens,y=d.rows[b]!.stats.tokens; return x == y ? a < b : x > y },id:\.self) { k in row(k,d.rows[k]!,s.tokens) }
    }
    VStack(alignment:.leading,spacing:5) {
      Text("各组独立去重并扣除已知睡眠，并发时长不可相加。活跃时间不代表实际推理耗时。")
      Text("* 仅汇总已计价请求。缓存已含在输入中，推理已含在输出中。")
      Text("仅已索引日志 · 最早 " + (d.earliest.map { formatTime($0,"yyyy/M/d") } ?? "未知") + " · 截至 " + formatTime(d.now,"M/d HH:mm") + " · 未全量解压归档，历史可能不完整。")
    }.font(.callout).foregroundStyle(p.sub).fixedSize(horizontal:false,vertical:true)
  }
  var body: some View {
    VStack(spacing:0) {
      HStack {
        Image(systemName:"chart.bar.xaxis").foregroundStyle(p.accent); Text("消耗详情").font(.title2.bold()); Spacer()
        Picker("日期",selection:$state.choice.period) { Text("今日").tag(0);Text("昨日").tag(1);Text("近7天").tag(2);Text("近30天").tag(3) }.labelsHidden().pickerStyle(.segmented).frame(width:300)
      }.padding(20)
      Divider()
      ScrollView {
        VStack(alignment:.leading,spacing:16) {
          if let d = state.result, d.selection == state.choice { content(d) } else { ProgressView("正在汇总索引").frame(maxWidth:.infinity) }
        }.padding(22)
      }
    }.monospacedDigit().foregroundStyle(p.ink).background(p.bg).environment(\.colorScheme,light ? .light : .dark)
  }
}
