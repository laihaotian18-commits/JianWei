import Foundation

@main enum ThrottleChecks {
  static func main() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false)
    defer { try? FileManager.default.removeItem(at:dir) }
    let t = Throttle(dir)
    let exe = "/Applications/见微.app/Contents/MacOS/Jianwei"
    try t.enable(executable:exe)
    try t.disable()
    precondition(!FileManager.default.fileExists(atPath:t.file.path))
    let original = Data(#"{"hooks": {"Stop":[],"PreToolUse":[{"matcher":"Other","hooks":[]}]}}"#.utf8)
    try original.write(to:t.file)
    precondition(chmod(t.file.path, 0o644) == 0)
    try t.enable(executable:exe)
    do { try Throttle(dir).disable(); fatalError() } catch Throttle.Failure.conflict {}
    try t.disable()
    var st = stat()
    precondition(stat(t.file.path, &st) == 0 && st.st_mode & 0o777 == 0o644)
    let git = dir.appendingPathComponent(".git")
    precondition(!Throttle.ordinaryCheckout(dir.path))
    try FileManager.default.createDirectory(at:git,withIntermediateDirectories:false)
    try Data().write(to:git.appendingPathComponent("HEAD"))
    precondition(Throttle.ordinaryCheckout(dir.path))
    for marker in ["MERGE_HEAD","rebase-merge","sequencer","BISECT_LOG","CHERRY_PICK_HEAD"] {
      let url = git.appendingPathComponent(marker)
      try Data().write(to:url)
      precondition(!Throttle.ordinaryCheckout(dir.path))
      try FileManager.default.removeItem(at:url)
    }
    let restored = try Data(contentsOf:t.file)
    precondition(restored == original && !t.pending)
    do {
      let crashed = Throttle(dir)
      try crashed.enable(executable:exe)
      var root = try JSONSerialization.jsonObject(with:Data(contentsOf:t.file)) as! Throttle.Object
      root["extra"] = "keep"
      try JSONSerialization.data(withJSONObject:root).write(to:t.file)
    }
    try t.disable()
    let result = try JSONSerialization.jsonObject(with:Data(contentsOf:t.file)) as! Throttle.Object
    precondition(result["extra"] as? String == "keep")
    let hooks = result["hooks"] as! Throttle.Object
    precondition((hooks["PreToolUse"] as! [Throttle.Object]).count == 1 && hooks["Stop"] != nil)
    try Data("{".utf8).write(to:t.file)
    do { try t.enable(executable:exe); fatalError() } catch {}
    precondition(!t.pending)
    print("PASS throttle restore, conflict, crash, external edits, malformed JSON")
  }
}
