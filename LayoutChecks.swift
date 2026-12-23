#if LAYOUT
  import SwiftUI
  // Standalone fixture; intentionally linked without App.swift or any directory watcher.
  final class Store: ObservableObject {
    var openUsage: (() -> Void)?
    var checked = priceStart + 36068
    @Published var detail = ""
    var timeline = false, draft = "", message = ""
    var report: Report?, visibleNames = [String: String]()
    func refresh() { fatalError("fixture must not refresh") }
  }
  @main struct LayoutChecks {
    @MainActor static func main() {
      let store = Store()
      var report = Report()
      report.now = priceStart + 36000
      report.day = priceStart
      for n in 0..<4 {
        let id = "s\(n)"
        report.rows.append(id)
        var s = Stats()
        s.latest = report.now
        s.input = 12_345_678
        s.output = 54_321
        s.cache = 9_876_543
        s.unknown = n == 3 ? 1234 : 0
        s.tokens = s.input + s.output + s.unknown
        s.priced = s.tokens - s.unknown
        s.usd = 25.87
        s.running = n == 3
        s.spans = [Span(report.now - 3600, report.now)]
        s.bins[n + 12] = 500
        report.groups[id] = s
        store.visibleNames[id] =
          ["构建工具与依赖整理", "日志归属与统计回归", "界面细节检查", "山际双主题会话行内详情布局 · 超长标题与数字对齐专项验证（第四行）"][n]
      }
      report.all = report.groups["s0"]!
      report.sum = 14400
      report.all.tokens = 49_601_230
      report.all.priced = 49_599_996
      report.all.usd = 103.48
      report.all.cache = 39_506_172
      report.all.unknown = 1234
      report.gaps = 9
      report.all.input = 49_382_712
      report.all.output = 217_284
      report.forecasts = [300, 10080].map { minutes in
        Forecast(
          q: Sample(
            t: report.now, pool: "test", slot: "fixture", minutes: minutes,
            reset: report.now + 3600, used: 36), rate: 1, seconds: 3200, stale: false,
          expired: false, count: 12, active: 3600)
      }
      store.report = report
      var count = 0
      for light in [false, true] {
        for timeline in [false, true] {
          store.timeline = timeline
          for height in [540, 708] {
            for detail in ["", "quota", "tokens", "time", "money", "help", "row:s0", "row:s3"] {
              autoreleasepool {
                store.detail = detail
                let panel = Panel(
                  store: store, light: .constant(light), fx: .constant(""), fxDate: .constant(0))
                let host = NSHostingView(rootView: panel.frame(height: CGFloat(height)))
                host.layoutSubtreeIfNeeded()
                let size = host.fittingSize
                precondition(size.width == 454 && size.height == CGFloat(height))
                let row = NSHostingView(
                  rootView: panel.row("s0", 0, report.all).buttonStyle(.plain).frame(width: 412))
                precondition(row.fittingSize.height == 55)
                count += 1
              }
            }
          }
        }
      }
      let dir = Bundle.main.executableURL!.deletingLastPathComponent()
      _ = NSApplication.shared
      for light in [false, true] {
        for timeline in [false, true] {
          store.timeline = timeline
          store.detail = ""
          let panel = Panel(
            store: store, light: .constant(light), fx: .constant(""), fxDate: .constant(0))
          precondition(
            panel.grouped(12_345_678) == "12,345,678" && panel.grouped(54321) == "54,321")
          panel.toggle("row:s1")
          panel.toggle("row:s2")
          precondition(store.detail == "row:s2")
          panel.toggle("row:s2")
          precondition(store.detail.isEmpty)
          for key in ["row:s3", "quota", "tokens", "time", "money", "help"] {
            for h in [key == "row:s3" ? 874 : 708, 540] {
              store.detail = ""
              let rect = NSRect(x: 0, y: 0, width: 454, height: CGFloat(h))
              let win = NSWindow(
                contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
              let host = NSHostingView(rootView: panel.frame(width: 454, height: CGFloat(h)))
              win.contentView = host
              host.frame = rect
              host.layoutSubtreeIfNeeded()
              panel.toggle(key)
              RunLoop.main.run(until: Date().addingTimeInterval(0.15))
              host.layoutSubtreeIfNeeded()
              let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
              host.cacheDisplay(in: host.bounds, to: bitmap)
              let name =
                (light ? "light" : "dark") + (timeline ? "-timeline" : "-usage")
                + (key == "row:s3" ? "" : "-" + key) + (h == 540 ? "-small" : "") + ".png"
              try! bitmap.representation(using: .png, properties: [:])!.write(
                to: dir.appendingPathComponent(name))
              print(name, bitmap.pixelsWide, bitmap.pixelsHigh)
              panel.toggle(key)
              precondition(store.detail.isEmpty)
              RunLoop.main.run(until: Date().addingTimeInterval(0.04))
              host.layoutSubtreeIfNeeded()
              win.contentView = nil
            }
          }
        }
      }
      for light in [false,true] {
        for mode in 0...3 {
          let state = UsageModel()
          state.choice = Selection(period:mode,byEffort:mode == 2)
          let d = Consumption(priceStart + 3*86400 + 19*3600,state.choice)
          if mode != 1 {
            for i in 0..<d.dates.count where d.dates[i] < d.now {
              let m = i % 5 == 1 ? "experimental-long-model-name-for-truncation-test-2026" : "gpt-6.3-astra"
              let input = (i*19731)%130000+24000
              let u = Usage(["total_tokens":input+4000,"input_tokens":input,"cached_input_tokens":12000,"output_tokens":4000])!
              let t = d.dates[i], turn = "t\(i)"
              let e = Event(t:t,kind:"token_count",turn:turn,model:m,last:u,effort:["high","medium","ultra","low",""][i%5],reasoning:2048)
              d.record("example",e,u); d.recordTime("example",[e],[Span(t,t+840)][...])
            }
          }
          d.earliest = d.start; d.finish(SleepWindow()); state.result = d
          state.expanded = mode == 2 ? "high" : "gpt-6.3-astra"
          let rect = NSRect(x:0,y:0,width:mode == 3 ? 620 : 900,height:mode == 3 ? 400 : 780)
          let w = NSWindow(contentRect:rect,styleMask:.borderless,backing:.buffered,defer:false)
          let host = NSHostingView(rootView: ConsumptionView(state:state,light:light).frame(width:rect.width,height:rect.height))
          w.contentView = host; host.frame = rect
          RunLoop.main.run(until:Date().addingTimeInterval(0.15)); host.layoutSubtreeIfNeeded()
          precondition(host.fittingSize == rect.size && d.bins.reduce(0,+) == d.total.stats.tokens)
          let image = host.bitmapImageRepForCachingDisplay(in:rect)!
          host.cacheDisplay(in:rect,to:image)
          let name = "consumption-" + (light ? "light" : "dark") + "-\(mode).png"
          try! image.representation(using:.png,properties:[:])!.write(to:dir.appendingPathComponent(name))
          print(name); w.contentView = nil
        }
      }
      print("PASS layout", count, "viewport 454x540/708 row 55; consumption 8")
    }
  }
#endif
