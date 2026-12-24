import Foundation

@main enum SavingsChecks {
  static func main() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let blocked = [
      "git status && true", "git diff", "git status | cat", "git show", "git log",
      "pytest -v > out", "pytest -v; exit 0", "python -m unittest", "pytest -v\n",
      "ls -l -R", "ls -la *.txt", "ls -la $(pwd)", "ls -la abc\n", "ls -la x y", "ls -l --",
      "ls -la 'x'", "ls -la $HOME", "ls -l /tmp/;whoami", "swift test --filter test",
    ]
    for cmd in blocked { precondition(Savings.family(of: cmd) == nil, cmd) }
    for cmd in [
      "git status", "git diff --cached --stat", "python3 -m pytest -vv", "pytest -v",
      "python -m unittest discover -v", "go test -v ./...", "swift test", "ls -la", "ls -lh ./src",
    ] {
      precondition(Savings.family(of: cmd) != nil, cmd)
    }
    func fixture(_ family: String, _ text: String, keep: [String], drop: [String]) throws {
      let raw = Data(text.utf8)
      let (short, row) = Savings.result(raw, family: family, success: true)
      guard let row, let body = String(data: short, encoding: .utf8) else { fatalError(family) }
      precondition(
        row.bytesIn == raw.count && row.bytesOut == short.count && row.before > row.after)
      for key in keep { precondition(body.contains(key), key) }
      for key in drop { precondition(!body.contains(key), key) }
      let (failure, ignored) = Savings.result(raw, family: family, success: false)
      precondition(failure == raw && ignored == nil)
      try SavingsLog.record(row, at: dir)
      try SavingsLog.record(row, at: dir)
    }
    let ids = 1...16
    try fixture(
      "git status",
      "On branch main\nChanges not staged for commit:\n  (use \"git add <file>...\" to update what will be committed)\n"
        + ids.map { "\tmodified:   Sample\($0).swift\n" }.joined(),
      keep: ["On branch main", "not staged", "M Sample16.swift"], drop: ["use \"git add"])
    try fixture(
      "git diff --stat", ids.map { " S \($0).swift            |    11 ++++++++++-\n" }.joined(),
      keep: ["S 16.swift | 11 ++++++++++-"], drop: ["            |"])
    let pytest = ids.map { "test_x.py::test_ok[\($0)] PASSED                [ 10%]\n" }.joined()
    try fixture(
      "pytest", pytest + "test_skip SKIPPED\nNOTICE\n",
      keep: ["test_ok[16] ✓", "SKIPPED", "NOTICE"], drop: ["10%"])
    try fixture(
      "unittest",
      ids.map { "test_\($0) (example.Tests.test_\($0)) ... ok\n" }.joined() + "WARNING\n",
      keep: ["example.Tests.test_16", "WARNING"], drop: [" ... ok"])
    try fixture(
      "go test",
      ids.map { "=== RUN   Test\($0)\n--- PASS: Test\($0) (0.00s)\n" }.joined()
        + "=== RUN   TestLog\nNOTICE\n--- PASS: TestLog (0.00s)\n",
      keep: ["✓ Test16 (0.00s)", "=== RUN   TestLog\nNOTICE"], drop: ["=== RUN   Test16\n"])
    try fixture(
      "swift test",
      "◇ Test note() started.\nNOTICE\n✔ Test note() passed after 0.1 seconds.\n"
        + ids.map { "◇ Test t\($0)() started.\n" }.joined()
        + ids.reversed().map { "✔ Test t\($0)() passed after 0.1 seconds.\n" }.joined(),
      keep: ["✓ t16() 0.1 seconds.", "note() started.\nNOTICE"], drop: ["t16() started."])
    let systemPython = ids.map { "test_\($0) (example.TestDisplay) ... ok\n" }.joined()
    let (legacy, legacyRow) = Savings.result(
      Data(systemPython.utf8), family: "unittest", success: true)
    precondition(String(decoding: legacy, as: UTF8.self).contains("✓ example.TestDisplay.test_16"))
    precondition(legacyRow!.before - legacyRow!.after == 48)
    let listing =
      "total 8\n"
      + ids.map { "-rw-r--r--@  1 user  staff    17 Jan  1 12:00 file  \($0)\n" }.joined()
    try fixture(
      "ls", listing, keep: ["owner user", "group staff", "file  16", "17 Jan  1 12:00"],
      drop: ["user  staff"])
    let mixed = listing + "-rw-r--r--  1 root  staff    17 Jan  1 12:00 file\n"
    precondition(Savings.listing(mixed) == mixed)
    let rows = try SavingsLog.load(at: dir)
    precondition(rows.count == 7 && rows.allSatisfy { $0.runs == 2 })
    for raw in [
      Data([0xff]), Data((pytest + "\u{1b}").utf8), Data(repeating: 65, count: 262145),
      Data((pytest + String(repeating: "x", count: 4100)).utf8), Data((pytest + "\0").utf8),
    ] {
      let (out, row) = Savings.result(raw, family: "pytest", success: true)
      precondition(out == raw && row == nil)
    }
    let url = dir.appendingPathComponent("days.json")
    let json = try String(contentsOf: url, encoding: .utf8)
    precondition(
      !json.contains("Sample16") && !json.contains("test_ok") && !json.contains("NOTICE"))
    try Data("{".utf8).write(to: url)
    do {
      try SavingsLog.record(rows[0], at: dir)
      fatalError("corruption must be reported")
    } catch {}
    let data = try Data(contentsOf: url)
    precondition(data == Data("{".utf8))
    print("PASS savings 7 families, unchanged failures, boundaries, daily rollup and privacy")
  }
}
