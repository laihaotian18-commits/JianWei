import Foundation

struct SavingDay: Codable {
  let day: String
  let family: String
  var runs: Int
  var before: Int
  var after: Int
  var bytesIn: Int
  var bytesOut: Int
}

// Values are local estimates, never subtracted from Codex usage or cost.
enum SavingsLog {
  static var directory: URL {
    let home = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
    return URL(fileURLWithPath: home, isDirectory: true)
      .appendingPathComponent(
        "Library/Application Support/local.qike.skyline/Savings", isDirectory: true)
  }
  enum Fault: Error { case data }
  static func load(at dir: URL = directory) throws -> [SavingDay] {
    let url = dir.appendingPathComponent("days.json")
    let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    if fd < 0 && errno == ENOENT { return [] }
    var st = stat()
    guard fd >= 0 else { throw Fault.data }
    let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? h.close() }
    guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_uid == getuid(),
      st.st_size < 8_000_000, let data = try h.read(upToCount: 8_000_000)
    else { throw Fault.data }
    let rows = try JSONDecoder().decode([SavingDay].self, from: data)
    guard rows.count < 50000,
      rows.allSatisfy({ r in
        r.day.count == 10 && allowed.contains(r.family) && r.runs > 0 && r.runs < 1_000_000_000
          && r.before > r.after && r.after >= 0 && r.before <= r.bytesIn && r.bytesIn > r.bytesOut
          && r.bytesOut >= 0 && r.bytesIn < 100_000_000_000_000
      })
    else { throw Fault.data }
    return rows
  }
  static let allowed = [
    "git status", "git diff --stat", "pytest", "unittest", "swift test", "go test", "ls",
  ]
  static func record(_ row: SavingDay, at dir: URL = directory) throws {
    try FileManager.default.createDirectory(
      at: dir, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    let fd = open(dir.path, O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw Fault.data }
    defer { close(fd) }
    var st = stat()
    guard fstat(fd, &st) == 0, st.st_uid == getuid(), st.st_mode & 0o077 == 0 else {
      throw Fault.data
    }
    // Never let a stuck reader block the command.
    var locked = false
    for _ in 0..<50 {
      if flock(fd, LOCK_EX | LOCK_NB) == 0 {
        locked = true
        break
      }
      usleep(2000)
    }
    guard locked else { throw Fault.data }
    var rows = try load(at: dir)
    if let i = rows.firstIndex(where: { $0.day == row.day && $0.family == row.family }) {
      rows[i].runs += row.runs
      rows[i].before += row.before
      rows[i].after += row.after
      rows[i].bytesIn += row.bytesIn
      rows[i].bytesOut += row.bytesOut
    } else {
      rows.append(row)
    }
    try JSONEncoder().encode(rows).write(
      to: dir.appendingPathComponent("days.json"), options: .atomic)
  }
  static func day(_ date: Date = Date()) -> String {
    let cal = Calendar(identifier: .gregorian)
    let c = cal.dateComponents([.year, .month, .day], from: date)
    return String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
  }
}

// The hook and the runner share this exact allowlist. No shell input from the
// request, working directory, or command output is interpolated into a script.
enum Savings {
  static let commands: [String: String] = {
    var result = [
      "git status": "git status", "git diff --stat": "git diff --stat",
      "git diff --cached --stat": "git diff --stat", "git diff --staged --stat": "git diff --stat",
      "swift test": "swift test", "go test -v": "go test", "go test -v ./...": "go test",
    ]
    result["go test ./... -v"] = "go test"
    for flags in ["-l", "-la", "-al", "-lah", "-lha", "-alh", "-ahl", "-hal", "-hla", "-lh", "-hl"]
    {
      result["ls " + flags] = "ls"
    }
    for py in ["python", "python3"] {
      for suffix in [" -v", " discover -v"] { result[py + " -m unittest" + suffix] = "unittest" }
    }
    for py in ["pytest", "python -m pytest", "python3 -m pytest"] {
      for suffix in [" -v", " -vv", " --verbose"] { result[py + suffix] = "pytest" }
    }
    return result
  }()

  // A path may only be a single literal argv element. Never accept arbitrary
  // options, quoting, expansions, command substitutions, redirects or pipes.
  static func family(of command: String) -> String? {
    if let family = commands[command] { return family }
    guard command.utf8.count < 1024, command.hasPrefix("ls "),
      let split = command.lastIndex(of: " "), commands[String(command[..<split])] == "ls"
    else { return nil }
    let path = command[command.index(after: split)...]
    guard !path.isEmpty, !path.hasPrefix("-"),
      path.utf8.allSatisfy({
        switch $0 {
        case 45...57, 65...90, 95, 97...122: return true
        default: return false
        }
      })
    else { return nil }
    return "ls"
  }

  static func listing(_ text: String) -> String {
    let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
    guard lines.count >= 7, lines.first?.hasPrefix("total ") == true, lines.last == "" else {
      return text
    }
    let pattern = #"^([bcdlps\-][rwxstST\-]{9}[@+]?) +([0-9]+) +([^ ]+) +([^ ]+) +([^ ]+)( +.+)$"#
    guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
    var identity: String?
    var rows = [String]()
    for line in lines.dropFirst().dropLast() {
      let item = String(line)
      guard let match = regex.firstMatch(in: item, range: NSRange(item.startIndex..., in: item))
      else { return text }
      func group(_ i: Int) -> String { (item as NSString).substring(with: match.range(at: i)) }
      let owner = "owner " + group(3) + " · group " + group(4)
      if let identity, identity != owner { return text }
      identity = owner
      rows.append(group(1) + " " + group(2) + " " + group(5) + group(6))
    }
    guard let identity else { return text }
    return String(lines[0]) + "\n" + identity + " (all rows)\n" + rows.joined(separator: "\n")
      + "\n"
  }

  // Approximate code-like text by lexical runs. Account separately for
  // indentation and punctuation so removing padding does not count as words.
  static func estimate(_ s: String) -> Int {
    var count = 0
    var kind = -1
    var n = 0
    var prev: UInt8 = 0
    for b in s.utf8 {
      let k: Int
      switch b {
      case 32: k = 0
      case 48...57: k = 1
      case 65...90, 97...122: k = 2
      case 128...255: k = 3
      default: k = 4
      }
      if k != kind {
        n = 0
        kind = k
      }
      switch k {
      case 0: if n % 64 == 1 { count += 1 }
      case 1:
        if n % 3 == 0 { count += 1 }
        if prev == 32 { count += 1 }
      case 2:
        if n % 8 == 0 && prev != 95 && prev != 46 && prev != 9 { count += 1 }
      case 3: if n % 3 == 0 { count += 1 }
      default:
        if b != prev || n % 8 == 0 { count += 1 }
      }
      prev = b
      n += 1
    }
    return count
  }

  static func reduce(_ text: String, family: String) -> String {
    func sub(_ pattern: String, _ replacement: String) -> String {
      text.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
    }
    switch family {
    case "ls": return listing(text)
    case "git status":
      // Preserve section names, branch tracking, renames, conflict information
      // and unknown hints; shorten only standard English Git boilerplate.
      return sub(#"(?m)^  \(use "git (?:add|restore|reset|rm) [^\n]+\)\n"#, "")
        .replacingOccurrences(of: "\tmodified:   ", with: "\tM ")
        .replacingOccurrences(of: "\tnew file:   ", with: "\tA ")
        .replacingOccurrences(of: "\tdeleted:    ", with: "\tD ")
        .replacingOccurrences(of: "\trenamed:    ", with: "\tR ")
    case "git diff --stat":
      return sub(#"(?m) +\| +([0-9]+) ([+\-]+)$"#, " | $1 $2")
    case "pytest":
      // Only remove the progress column of explicit passes. Do not fold
      // warnings, failures, skipped, xfailed or parametrized test names.
      return sub(#"(?m)^([^\n]*::[^\n]*\S) PASSED +\[ *[0-9]{1,3}%\] *$"#, "$1 ✓")
    case "unittest":
      // Python repeats the short test name before its qualified name.
      let full = sub(#"(?m)^([a-zA-Z_][a-zA-Z_0-9]*) \(([a-zA-Z_0-9.]+\.\1)\) \.\.\. ok$"#, "✓ $2")
      // macOS system Python 3.9 prints the class alone inside parentheses.
      guard full == text else { return full }
      return sub(
        #"(?m)^(test[a-zA-Z_0-9]*) \(([a-zA-Z_0-9.]+\.[A-Z][a-zA-Z_0-9]*)\) \.\.\. ok$"#, "✓ $2.$1")
    case "swift test":
      let classic = sub(
        #"(?m)^Test Case '([^'\n]+)' started\.\nTest Case '\1' passed \(([0-9.]+) seconds\)\."#,
        "✓ $1 ($2s)")
      // Swift Testing can interleave start and finish rows. Only remove
      // starts that have an unambiguous matching successful finish.
      var lines = classic.components(separatedBy: "\n")
      var starts = [String: Int]()
      var ambiguous = Set<String>()
      var removed = Set<Int>()
      for (i, line) in lines.enumerated() {
        if line.hasPrefix("◇ Test "), line.hasSuffix("() started.") {
          let name = String(line.dropFirst(7).dropLast(9))
          if starts.updateValue(i, forKey: name) != nil { ambiguous.insert(name) }
        } else if line.hasPrefix("✔ Test "), let range = line.range(of: " passed after "),
          line.hasSuffix(" seconds.")
        {
          let name = String(line[..<range.lowerBound].dropFirst(7))
          guard !ambiguous.contains(name), let j = starts.removeValue(forKey: name) else {
            continue
          }
          removed.insert(j)
          lines[i] = "✓ " + name + " " + String(line[range.upperBound...])
        } else {
          // A diagnostic between start and finish needs its original context.
          starts.removeAll(keepingCapacity: true)
        }
      }
      return lines.enumerated().compactMap { i, line in
        removed.contains(i) ? nil : line
      }.joined(separator: "\n")
    case "go test":
      return sub(#"(?m)^=== RUN   ([^\n]+)\n--- PASS: \1 \(([0-9.]+s)\)$"#, "✓ $1 ($2)")
    default: return text
    }
  }

  static func result(_ raw: Data, family: String, success: Bool) -> (Data, SavingDay?) {
    guard success, raw.count >= 90, raw.count <= 262144,
      !raw.contains(0), !raw.contains(27), !raw.contains(13),
      let text = String(data: raw, encoding: .utf8),
      !text.contains(String(repeating: " ", count: 257)),
      text.utf8.split(separator: 10).allSatisfy({ $0.count < 4096 })
    else { return (raw, nil) }
    let short = reduce(text, family: family)
    guard short.utf8.count < raw.count else { return (raw, nil) }
    let after = estimate(short)
    var before = estimate(text)
    // Constant suffixes are much cheaper than byte-count heuristics imply.
    // Calibrated on representative English tool output using o200k_base.
    if family == "unittest" {
      // The legacy form removes exactly five UTF-8 bytes per rewritten line.
      let passes =
        text.components(separatedBy: " ... ok").count
        - short.components(separatedBy: " ... ok").count
      if raw.count - short.utf8.count == 5 * passes { before = after + 3 * passes }
    } else if family == "pytest" {
      let passes =
        text.components(separatedBy: " PASSED ").count
        - short.components(separatedBy: " PASSED ").count
      before = after + passes * 5
    } else if family == "swift test" {
      let pairs =
        text.components(separatedBy: "◇ Test ").count
        - short.components(separatedBy: "◇ Test ").count
      before = after + max(0, before - after - pairs * 2)
    }
    guard before - after >= 5 else { return (raw, nil) }
    let out = Data(short.utf8)
    return (
      out,
      SavingDay(
        day: SavingsLog.day(), family: family, runs: 1, before: before, after: after,
        bytesIn: raw.count, bytesOut: out.count)
    )
  }

  static func run(_ command: String) -> Never {
    guard let family = family(of: command) else { exit(64) }
    let args = command.split(separator: " ").map(String.init)
    let child = Process()
    child.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    child.arguments = args
    child.standardInput = FileHandle.standardInput
    let pipe = Pipe()
    let direct =
      isatty(STDOUT_FILENO) != 0 || isatty(STDERR_FILENO) != 0
      || (family == "git status"
        && !Throttle.ordinaryCheckout(FileManager.default.currentDirectoryPath))
    if !direct {
      child.standardOutput = pipe
      child.standardError = pipe
    }
    do { try child.run() } catch {
      fputs("见微无法启动命令，请关闭节流后重试。\n", stderr)
      exit(126)
    }
    let out = FileHandle.standardOutput
    var bytes = Data()
    var passthrough = direct
    if !direct {
      // Keep long-running commands observable. After five seconds pass through
      // everything, including existing progress, without replaying the command.
      let deadline = ProcessInfo.processInfo.systemUptime + 5
      var watch = pollfd(
        fd: pipe.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
      while true {
        if !passthrough {
          let ms = max(0, Int32((deadline - ProcessInfo.processInfo.systemUptime) * 1000))
          if ms == 0 || poll(&watch, 1, ms) <= 0 {
            out.write(bytes)
            bytes.removeAll()
            passthrough = true
          }
        }
        let data = pipe.fileHandleForReading.availableData
        if data.isEmpty { break }
        if !passthrough && bytes.count + data.count > 262144 {
          out.write(bytes)
          bytes.removeAll()
          passthrough = true
        }
        if passthrough { out.write(data) } else { bytes.append(data) }
      }
    }
    child.waitUntilExit()
    let code =
      child.terminationReason == .exit ? child.terminationStatus : 128 + child.terminationStatus
    if !passthrough {
      let (output, row) = result(bytes, family: family, success: code == 0)
      out.write(output)
      if let row { try? SavingsLog.record(row) }
    }
    exit(code)
  }
}
