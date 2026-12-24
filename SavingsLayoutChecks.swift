#if SAVINGS_LAYOUT
  import SwiftUI

  // Synthetic only. No windows are ordered on screen, no user files are read.
  @main enum SavingsLayoutChecks {
    @MainActor static func main() throws {
      let _ = NSApplication.shared
      let calendar = Calendar(identifier: .gregorian)
      let now = calendar.date(from: DateComponents(year: 2026, month: 1, day: 2, hour: 12))!
      func example(_ ago: Int, _ family: String, _ runs: Int, _ before: Int, _ after: Int)
        -> SavingDay
      {
        let date = calendar.date(byAdding: .day, value: -ago, to: now)!
        return SavingDay(
          day: SavingsLog.day(date), family: family, runs: runs, before: before,
          after: after, bytesIn: before * 4, bytesOut: after * 4)
      }
      let rows = [
        example(0, "git status", 16, 8000, 3500),
        example(6, "git status", 4, 2000, 1000),
        example(7, "git diff --stat", 9, 2500, 2100),
        example(29, "pytest", 9, 32000, 6000),
        example(30, "go test", 2, 1200, 1100),
        example(21, "swift test", 4, 7250, 1650),
        example(18, "unittest", 3, 4830, 860),
        example(-1, "pytest", 12, 50000, 25000),
      ]
      let today = SavingsReport(rows, days: 1, now: now)
      precondition(today.total.runs == 16 && today.total.saved == 4500)
      let week = SavingsReport(rows, days: 7, now: now)
      precondition(week.groups.count == 1 && week.total.runs == 20 && week.total.ratio == 0.55)
      let month = SavingsReport(rows, days: 30, now: now)
      precondition(
        month.total.runs == 45 && month.groups.count == 5 && month.families.first == "pytest")
      let all = SavingsReport(rows, days: 0, now: now)
      precondition(all.groups.count == 6 && all.total.runs == 47)
      precondition(all.total.bytesIn - all.total.bytesOut == all.total.saved * 4)
      precondition(SavingsReport([], days: 1, now: now).total.percent == "—")
      var count = 0
      for light in [false, true] {
        for mode in [0, 1, 2, 3] {
          let state = SavingsModel()
          state.asOf = now
          state.days = 0
          switch mode {
          case 1:
            state.snapshot = .success([])
          case 2:
            state.rule = .recovery
            state.snapshot = .failure(CocoaError(.fileReadCorruptFile))
          default:
            state.rule = .configured
            state.snapshot = .success(rows)
          }
          let rect = NSRect(x: 0, y: 0, width: mode == 3 ? 630 : 810, height: mode == 3 ? 380 : 650)
          let win = NSWindow(
            contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
          let host = NSHostingView(rootView: SavingsView(state: state, light: light))
          host.sizingOptions = []
          win.contentView = host
          host.frame = rect
          RunLoop.main.run(until: Date().addingTimeInterval(0.07))
          host.layoutSubtreeIfNeeded()
          precondition(host.fittingSize.width <= rect.width && host.frame.size == rect.size)
          precondition(host.fittingSize.height <= 730)

          if let directory = ProcessInfo.processInfo.environment["SAVINGS_SHOTS"] {
            let image = host.bitmapImageRepForCachingDisplay(in: rect)!
            host.cacheDisplay(in: rect, to: image)
            let name = (light ? "light" : "dark") + "-\(mode).png"
            try image.representation(using: .png, properties: [:])!.write(
              to: URL(fileURLWithPath: directory).appendingPathComponent(name))
          }
          win.contentView = nil
          count += 1
        }
      }
      print("PASS savings periods, weighted totals, empty and error states, layouts", count)
    }
  }
#endif
