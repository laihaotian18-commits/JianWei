import Foundation

@main enum ThrottleChecks {
  static func main() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let t = Throttle(dir)
    let exe = "/Applications/见微.app/Contents/MacOS/Jianwei"
    try t.enable(executable: exe)
    try t.disable()
    precondition(!FileManager.default.fileExists(atPath: t.file.path))
    let original = Data(
      #"{"hooks": {"Stop":[],"PreToolUse":[{"matcher":"Other","hooks":[]}]}}"#.utf8)
    try original.write(to: t.file)
    precondition(chmod(t.file.path, 0o644) == 0)
    try t.enable(executable: exe)
    do {
      try Throttle(dir).disable()
      fatalError()
    } catch Throttle.Failure.conflict {}
    try t.disable()
    var st = stat()
    precondition(stat(t.file.path, &st) == 0 && st.st_mode & 0o777 == 0o644)
    let git = dir.appendingPathComponent(".git")
    precondition(!Throttle.ordinaryCheckout(dir.path))
    try FileManager.default.createDirectory(at: git, withIntermediateDirectories: false)
    try Data().write(to: git.appendingPathComponent("HEAD"))
    precondition(Throttle.ordinaryCheckout(dir.path))
    for marker in ["MERGE_HEAD", "rebase-merge", "sequencer", "BISECT_LOG", "CHERRY_PICK_HEAD"] {
      let url = git.appendingPathComponent(marker)
      try Data().write(to: url)
      precondition(!Throttle.ordinaryCheckout(dir.path))
      try FileManager.default.removeItem(at: url)
    }
    let restored = try Data(contentsOf: t.file)
    precondition(restored == original && !t.pending)
    do {
      let crashed = Throttle(dir)
      try crashed.enable(executable: exe)
      var root =
        try JSONSerialization.jsonObject(with: Data(contentsOf: t.file)) as! Throttle.Object
      root["extra"] = "keep"
      try JSONSerialization.data(withJSONObject: root).write(to: t.file)
    }
    try t.disable()
    let result =
      try JSONSerialization.jsonObject(with: Data(contentsOf: t.file)) as! Throttle.Object
    precondition(result["extra"] as? String == "keep")
    let hooks = result["hooks"] as! Throttle.Object
    precondition((hooks["PreToolUse"] as! [Throttle.Object]).count == 1 && hooks["Stop"] != nil)
    try Data("{".utf8).write(to: t.file)
    do {
      try t.enable(executable: exe)
      fatalError()
    } catch {}
    precondition(!t.pending)
    try lifecycle(t, original, exe)
    print("PASS throttle restore, contention, crash, external edits, invalid files, repeat toggles")
  }

  static func lifecycle(_ t: Throttle, _ original: Data, _ exe: String) throws {
    func expectConflict(_ action: () throws -> Void) throws {
      do {
        try action()
        fatalError("conflicting edit was accepted")
      } catch Throttle.Failure.conflict {}
    }
    func verify(_ expected: Data) throws {
      let actual = try Data(contentsOf: t.file)
      precondition(actual == expected && !t.pending && !t.active)
    }

    // Do not leave an unusable journal on a rejected configuration.
    try original.write(to: t.file)
    precondition(chmod(t.file.path, 0o666) == 0)
    try expectConflict { try t.enable(executable: exe) }
    try verify(original)
    precondition(chmod(t.file.path, 0o600) == 0)
    try FileManager.default.linkItem(at: t.file, to: t.journal)
    try expectConflict { try t.disable() }
    try FileManager.default.removeItem(at: t.journal)
    try verify(original)

    for _ in 0..<3 {
      try t.enable(executable: exe)
      try expectConflict { try t.enable(executable: exe) }
      try expectConflict {
        try Throttle(t.file.deletingLastPathComponent()).enable(executable: exe)
      }
      var st = stat()
      precondition(stat(t.journal.path, &st) == 0 && st.st_mode & 0o777 == 0o600)
      try t.disable()
      try t.disable()
      try verify(original)
    }

    // An external tool may independently remove the rule or the backup.
    try t.enable(executable: exe)
    let external = Data(#"{"hooks":{"Stop":[]},"extra":"keep"}"#.utf8)
    try external.write(to: t.file)
    try t.disable()
    try verify(external)
    try t.enable(executable: exe)
    try FileManager.default.removeItem(at: t.journal)
    try t.disable()
    try verify(external)

    // Leave ambiguous edits untouched and allow a manual correction/retry.
    try t.enable(executable: exe)
    let installed = try Data(contentsOf: t.file)
    let altered = Data(
      String(decoding: installed, as: UTF8.self)
        .replacingOccurrences(of: "Bash", with: "Other").utf8)
    try altered.write(to: t.file)
    try expectConflict { try t.disable() }
    let retained = try Data(contentsOf: t.file)
    precondition(retained == altered && t.pending && !t.active)
    try installed.write(to: t.file)
    try t.disable()
    try verify(external)
    try installed.write(to: t.file)
    try expectConflict { try t.enable(executable: exe) }
    try verify(installed)
    try external.write(to: t.file)

    // Preserve unrelated additions without introducing empty event arrays.
    try t.enable(executable: exe)
    var edit = try JSONSerialization.jsonObject(with: Data(contentsOf: t.file)) as! Throttle.Object
    edit["extra"] = "updated"
    try JSONSerialization.data(withJSONObject: edit).write(to: t.file)
    try t.disable()
    let result =
      try JSONSerialization.jsonObject(with: Data(contentsOf: t.file)) as! Throttle.Object
    let hooks = result["hooks"] as! Throttle.Object
    precondition(hooks["PreToolUse"] == nil && hooks["Stop"] != nil)
    precondition(result["extra"] as? String == "updated" && !t.pending)
  }
}
