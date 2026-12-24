import CoreServices
import SwiftUI

func selfSample() -> (Double, Double, Double) {
  var ru = rusage()
  guard getrusage(RUSAGE_SELF, &ru) == 0 else { exit(5) }
  var info = mach_task_basic_info()
  var n = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / 4)
  let capacity = Int(n)
  let code = withUnsafeMutablePointer(to: &info) { p in
    p.withMemoryRebound(to: integer_t.self, capacity: capacity) {
      task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &n)
    }
  }
  guard code == KERN_SUCCESS else { exit(6) }
  return (
    Double(ru.ru_utime.tv_sec + ru.ru_stime.tv_sec) + Double(
      ru.ru_utime.tv_usec + ru.ru_stime.tv_usec) / 1e6, Double(info.resident_size) / 1_048_576,
    Double(ru.ru_maxrss) / 1_048_576
  )
}
final class Steady {
  let start = ProcessInfo.processInfo.systemUptime, base = selfSample()
  var samples = [Double]()
  func tick() {
    let s = selfSample()
    samples.append(s.1)
    let d = ProcessInfo.processInfo.systemUptime - start
    if d >= 600 || samples.count % 12 == 1 {
      print(
        "seconds", d, "samples", samples.count, "cpu_pct", 100 * (s.0 - base.0) / d,
        "RSS_MiB mean max end", samples.reduce(0, +) / Double(samples.count), samples.max()!, s.1)
      fflush(stdout)
      if d >= 600 { exit(0) }
    }
    DispatchQueue.main.asyncAfter(deadline: .now() + 5) { self.tick() }
  }
}
func measureClosed() {
  print("startup_peak_MiB", selfSample().2)
  DispatchQueue.main.asyncAfter(deadline: .now() + 15) { Steady().tick() }
}
final class Store: ObservableObject {
  @Published var report: Report?
  @Published var readState: ReadState = .loading
  var message: String { readState.text }
  var resize: (() -> Void)?
  var openUsage: (() -> Void)?
  var openSavings: (() -> Void)?
  func breakdown(_ choice: Selection, completion: @escaping (Consumption) -> Void) {
    let now = report?.now ?? Date().timeIntervalSince1970
    worker.async { [self] in
      autoreleasepool {
        let result = Consumption(now,choice)
        let history = sleepLedger.history
        let rest = SleepWindow(spans:(history?.spans ?? []) + sleepLedger.live,
          estimated: history?.invalid != false || (history?.earliest ?? .infinity) > result.start || !sleepLedger.live.isEmpty)
        if let index { result.collect(index.files.keys.sorted().compactMap { index.files[$0] },rest) }
        DispatchQueue.main.async { completion(result) }
      }
    }
  }
  @Published var detail = "" {
    didSet { if oldValue.hasPrefix("row:") != detail.hasPrefix("row:") { resize?() } }
  }
  @Published var draft = ""
  @Published var timeline = false
  @Published private(set) var visibleNames = [String: String]()
  private var titleRequest: Task<Void, Never>?
  func clearNames() {
    titleRequest?.cancel()
    titleRequest = nil
    visibleNames = [:]
  }
  func showNames() {
    titleRequest?.cancel()
    guard let ids = report?.rows, !ids.isEmpty else {
      clearNames()
      return
    }
    visibleNames = visibleNames.filter { ids.contains($0.key) }
    titleRequest = Task { @MainActor [weak self] in
      let result = await Task.detached(priority: .utility) { readNames(home, ids) }.value
      guard !Task.isCancelled, self?.report?.rows == ids else { return }
      self?.visibleNames = result
    }
  }
  let source: URL
  init(source: URL = home, cache: Index? = nil) {
    self.source = source
    self.index = cache
  }
  #if WATCHCHECK
    var scanned = 0
  #endif
  private let worker = DispatchQueue(label: "local.qike.index", qos: .utility)
  private var index: Index?, busy = false, again = false
  private var sleepLedger = SleepLedger()
  func wake(_ start: Double?, _ end: Double) {
    if let start, start < end {
      worker.async { self.sleepLedger.live.append(Span(start, end)) }
    }
    refresh(force: true)
  }
  var changed: (() -> Void)?
  @Published var checked: Double = 0
  var lastWrite = ProcessInfo.processInfo.systemUptime, forceAgain = false
  func refresh(force: Bool = false) {
    if busy {
      forceAgain = forceAgain || force
      again = true
      return
    }
    busy = true
    worker.async { [self] in
      autoreleasepool {
        do {
          if index == nil {
            let dir = try fm.url(
              for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil,
              create: true
            ).appendingPathComponent("local.qike.skyline")
            try fm.createDirectory(
              at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            guard (try dir.resourceValues(forKeys: [.isSymbolicLinkKey])).isSymbolicLink != true
            else { throw Failure.storage }
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            index = try Index(dir.appendingPathComponent("metadata-v2.4.sqlite").path)
          }
          let index = self.index!
          index.checkpointInterval = 30
          #if OFFLINE_MEASURE
          let begin = selfSample().0
          #endif
          let diff = try index.poll(source)
          let wrote = index.bytes > 0
          #if OFFLINE_MEASURE
          let afterPoll = selfSample().0
          defer {
            print("poll", wrote ? "append" : "quiet", "compute", diff != nil || force,
              "bytes", index.bytes, "saves", index.saveCount, "poll_ms", (afterPoll-begin)*1000,
              "compute_ms", (selfSample().0-afterPoll)*1000)
          }
          #endif
          if diff == nil && !force {
            DispatchQueue.main.async {
              if wrote { self.lastWrite = ProcessInfo.processInfo.systemUptime }
              self.finish()
            }
            return
          }
          let files = diff ?? index.files.keys.sorted().compactMap { index.files[$0] }
          #if WATCHCHECK
            scanned += index.bytes
          #endif
          let now = Date().timeIntervalSince1970
          #if WATCHCHECK
            let window = sleepLedger.snapshot(now, load: { nil })
          #else
            let window = sleepLedger.snapshot(now)
          #endif
          let snapshot = files.isEmpty ? nil : compute(files, now, sleep: window)
          let state: ReadState =
            files.isEmpty ? .noRecords : index.errors > 0 ? .partial : .ready
          DispatchQueue.main.async {
            if wrote { self.lastWrite = ProcessInfo.processInfo.systemUptime }
            self.end(snapshot, state)
          }
        } catch {
          let state: ReadState = (error as? Failure) == Failure.read ? .directoryUnreadable : .indexUnavailable
          DispatchQueue.main.async { self.end(nil, state) }
        }
      }
    }
  }
  func end(_ snapshot: Report?, _ state: ReadState) {
    readState = state
    if detail.hasPrefix("row:"), snapshot?.rows.contains(String(detail.dropFirst(4))) != true {
      detail = ""
    }
    report = snapshot
    changed?()
    finish(success: state == .ready)
  }
  func finish(success: Bool = true) {
    if success { checked = Date().timeIntervalSince1970 }
    busy = false
    if again {
      again = false
      let f = forceAgain
      forceAgain = false
      refresh(force: f)
    }
  }
}
final class Watch {
  var stream: FSEventStreamRef?, fallback: DispatchSourceTimer?
  var visible = false { didSet { schedule() } }
  var activity: NSObjectProtocol?
  var events = 0, ticks = 0
  #if WATCHCHECK
    var suppressEventRefresh = false
  #endif
  func event() {
    events += 1
    #if WATCHCHECK
      if suppressEventRefresh { return }
    #endif
    // Coalesce closed-panel notifications only when the active poll is already due within 5 s.
    if !visible && nextPoll <= ProcessInfo.processInfo.systemUptime + 5 { return }
    store.refresh()
  }
  private var nextPoll = Double.infinity
  func schedule() {
    fallback?.cancel()
    if visible && activity == nil {
      activity = ProcessInfo.processInfo.beginActivity(
        options: .userInitiatedAllowingIdleSystemSleep, reason: "见微面板可见")
    }
    if !visible, let a = activity {
      ProcessInfo.processInfo.endActivity(a)
      activity = nil
    }
    let idle = ProcessInfo.processInfo.systemUptime - store.lastWrite
    let delay = visible ? 2 : stream == nil || idle < 60 ? 5 : idle < 300 ? 10 : 20
    nextPoll = ProcessInfo.processInfo.systemUptime + Double(delay)
    let t = DispatchSource.makeTimerSource(queue: .main)
    t.schedule(deadline: .now() + Double(delay), leeway: .milliseconds(80))
    t.setEventHandler { [weak self] in
      guard let self else { return }
      self.ticks += 1
      self.store.refresh()
      self.schedule()
    }
    fallback = t
    t.resume()
  }
  let store: Store
  init(_ store: Store) { self.store = store }
  func start(launch: (FSEventStreamRef) -> Bool = { FSEventStreamStart($0) }) {
    stop()
    var context = FSEventStreamContext(
      version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil,
      copyDescription: nil)
    let paths = ["sessions", "archived_sessions"].map {
      store.source.appendingPathComponent($0).path
    }
    if let s = FSEventStreamCreate(
      nil,
      { _, info, _, _, _, _ in
        if let info { Unmanaged<Watch>.fromOpaque(info).takeUnretainedValue().event() }
      }, &context, paths as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1,
      FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents))
    {
      FSEventStreamSetDispatchQueue(s, .main)
      if launch(s) {
        stream = s
        schedule()
        return
      }
      FSEventStreamInvalidate(s)
      FSEventStreamRelease(s)
    }
    schedule()
  }
  func stop() {
    if let a = activity {
      ProcessInfo.processInfo.endActivity(a)
      activity = nil
    }
    fallback?.cancel()
    fallback = nil
    if let s = stream {
      FSEventStreamStop(s)
      FSEventStreamInvalidate(s)
      FSEventStreamRelease(s)
      stream = nil
    }
  }
}
#if OFFLINE_MEASURE
  // Use the production worker and watcher without creating NSApplication or a status item.
  @main enum OfflineMeasure {
    static func main() throws {
      let store = Store(cache: try Index("")) // private temporary SQLite database
      let watch = Watch(store)
      var started = false
      store.changed = {
        guard store.report != nil, store.message.isEmpty else { exit(2) }
        guard !started else { return }
        started = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
          malloc_zone_pressure_relief(nil, 0)
          measureClosed()
        }
      }
      watch.start()
      store.refresh(force: true)
      withExtendedLifetime(watch) { RunLoop.main.run() }
      exit(4)
    }
  }
#elseif !WATCHCHECK
  @main final class App: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    static func main() {
      if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--jianwei-hook" {
        Throttle.handle(CommandLine.arguments[2])
        return
      }
      if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--jianwei-run" {
        Savings.run(CommandLine.arguments[2])
      }
      let ns = NSApplication.shared
      let delegate = App()
      ns.setActivationPolicy(.accessory)
      ns.delegate = delegate
      withExtendedLifetime(delegate) { ns.run() }
    }
    let store = Store(), pop = NSPopover(),
      item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    lazy var watch = Watch(store)
    lazy var usage = UsageWindow(store)
    lazy var savings = SavingsWindow(throttle: throttle) { [weak self] in self?.toggleThrottle() }
    var timer: Timer?, expiry: Timer?, monitor: Any?
    let smoke = CommandLine.arguments.contains("--smoke")
    func applicationDidFinishLaunching(_ notification: Notification) {
      if CommandLine.arguments.count == 1 && throttle.pending { toggleThrottle() }
      let button = item.button!
      button.image = NSImage(systemSymbolName: "mountain.2", accessibilityDescription: "见微")
      button.imagePosition = .imageLeading
      button.title = " —"
      button.target = self
      button.action = #selector(click)
      button.sendAction(on: [.leftMouseUp, .rightMouseUp])
      pop.behavior = .transient
      pop.delegate = self
      if smoke { pop.contentViewController = NSHostingController(rootView: Panel(store: store)) }
      monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
        guard let self = self, self.pop.isShown, e.keyCode == 53 else { return e }
        if self.store.detail.isEmpty { self.pop.close() } else { self.store.detail = "" }
        return nil
      }
      store.resize = { [weak self] in
        guard let self, self.pop.isShown else { return }
        self.pop.contentSize = NSSize(width: 454, height: self.heightLimit())
      }
      store.openSavings = { [weak self] in self?.showSavings() }
      store.openUsage = { [weak self] in
        self?.pop.performClose(nil)
        self?.usage.show()
      }
      store.changed = { [weak self] in self?.update(); self?.usage.reload() }
      let nc = NotificationCenter.default
      for event in [
        Notification.Name.NSCalendarDayChanged, Notification.Name.NSSystemTimeZoneDidChange,
        Notification.Name.NSSystemClockDidChange,
      ] { nc.addObserver(self, selector: #selector(reload), name: event, object: nil) }
      NSWorkspace.shared.notificationCenter.addObserver(
        self, selector: #selector(sleeping), name: NSWorkspace.willSleepNotification, object: nil)
      NSWorkspace.shared.notificationCenter.addObserver(
        self, selector: #selector(waking), name: NSWorkspace.didWakeNotification, object: nil)
      watch.start()
      reload()
    }
    private var sleepStart: Double?
    @objc func sleeping() { sleepStart = Date().timeIntervalSince1970 }
    @objc func waking() {
      store.wake(sleepStart, Date().timeIntervalSince1970)
      sleepStart = nil
    }
    @objc func reload() { store.refresh(force: true) }
    var measured = false
    func update() {
      if pop.isShown { store.showNames() }
      if !measured {
        measured = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
          malloc_zone_pressure_relief(nil, 0)
          if CommandLine.arguments.contains("--measure") {
            guard self.store.report != nil else { exit(2) }
            measureClosed()
            print("READY")
            fflush(stdout)
          }
        }
      }
      expiry?.invalidate()
      let f = store.report?.forecasts.first
      item.button?.title =
        " " + (f.flatMap { $0.stale || $0.expired ? nil : percent($0.left) } ?? "—")
      let now = Date().timeIntervalSince1970
      if let t = store.report?.forecasts.flatMap({ [$0.q.reset, $0.q.t + 901] }).filter({ $0 > now }
      )
      .min() {
        expiry = Timer.scheduledTimer(withTimeInterval: t - now + 0.1, repeats: false) {
          [weak self] _ in self?.reload()
        }
      }
      if smoke {
        let height = heightLimit()
        pop.contentSize = NSSize(width: 454, height: height)
        let view = pop.contentViewController!.view
        view.frame = NSRect(x: 0, y: 0, width: 454, height: height)
        view.layoutSubtreeIfNeeded()
        guard view.fittingSize.width >= 454, store.report != nil else { exit(2) }
        print("PASS native hosting, index and status item")
        exit(0)
      }
    }
    func heightLimit() -> CGFloat {
      min(
        store.detail.hasPrefix("row:") ? 874 : 708,
        (item.button?.window?.screen?.visibleFrame.height ?? 800) * 0.94)
    }
    @objc func click() {
      guard let b = item.button else { return }
      if NSApp.currentEvent?.type == .rightMouseUp {
        pop.close()
        let menu = NSMenu()
        for (label, act) in [
          ("节省量统计…", #selector(showSavings)),
          (throttle.pending || throttle.active ? "关闭智能节流并恢复配置" : "开启智能节流（试验）", #selector(toggleThrottle)),
          ("统计说明", #selector(help)), ("汇率设置", #selector(settings)), ("退出见微", #selector(quit)),
        ] { menu.addItem(withTitle: label, action: act, keyEquivalent: "").target = self }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: b.bounds.height), in: b)
      } else if pop.isShown {
        pop.close()
      } else {
        show("")
      }
    }
    @objc func showSavings() {
      pop.performClose(nil)
      savings.show()
    }
    let throttle = Throttle(Throttle.home)
    @objc func toggleThrottle() {
      defer { savings.reload() }
      let alert = NSAlert()
      do {
        if throttle.pending || throttle.active {
          try throttle.disable()
          return
        }
        alert.messageText = "开启智能节流？"
        alert.informativeText = "在用户级 hooks.json 添加规则，作用于所有项目。匹配的 Git 状态、差异统计、ls 长列表及 Python、Swift、Go 测试命令将返回 allow，交由见微在原执行环境运行一次。精简成功输出，省略部分提示。请在 Codex 中审核信任后新开会话。关闭或正常退出时移除规则。"
        alert.addButton(withTitle:"取消")
        alert.addButton(withTitle:"添加规则")
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        try throttle.enable(executable:Bundle.main.executableURL!.path)
      } catch {
        let warning = NSAlert()
        warning.messageText = "节流配置操作未完成"
        warning.informativeText = "请检查 hooks.json 与同目录的 .jianwei-hook-backup，关闭其他见微实例后重试。"
        warning.runModal()
      }
    }
    @objc func quit() { NSApp.terminate(nil) }
    @objc func help() { show("help") }
    @objc func settings() { show("money") }
    func show(_ d: String) {
      guard let b = item.button else { return }
      if CommandLine.arguments.contains("--measure") { exit(3) }
      pop.contentViewController = NSHostingController(rootView: Panel(store: store))
      store.detail = d
      store.showNames()
      pop.contentSize = NSSize(width: 454, height: heightLimit())
      pop.show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
      pop.contentViewController?.view.window?.makeKey()
      reload()
      watch.visible = true
    }
    func popoverDidClose(_ notification: Notification) {
      watch.visible = false
      store.detail = ""
      store.clearNames()
      pop.contentViewController = nil
    }
    func applicationWillTerminate(_ notification: Notification) {
      if throttle.active { toggleThrottle() }
      watch.stop()
    }
  }
#endif
