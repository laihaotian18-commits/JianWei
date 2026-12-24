import Foundation

// The journal doubles as a lease. Process death releases the lock even on SIGKILL.
final class Throttle {
  typealias Object = [String: Any]
  struct Journal: Codable {
    let before: Data?
    let after: Data
    let command: String
  }
  enum Failure: Error { case conflict }
  let file: URL, journal: URL
  private var lease: FileHandle?
  var active: Bool { lease != nil }
  var pending: Bool { FileManager.default.fileExists(atPath: journal.path) }
  init(_ home: URL) {
    file = home.appendingPathComponent("hooks.json")
    journal = home.appendingPathComponent(".jianwei-hook-backup")
  }
  static var home: URL {
    if let path = ProcessInfo.processInfo.environment["CODEX_HOME"], path.hasPrefix("/") {
      return URL(fileURLWithPath: path)
    }
    return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
  }
  private func read() throws -> Data? {
    var st = stat()
    if lstat(file.path, &st) != 0 {
      if errno == ENOENT { return nil }
      throw Failure.conflict
    }
    guard st.st_mode & S_IFMT == S_IFREG, st.st_uid == getuid(), st.st_nlink == 1,
          st.st_size < 1048576 else { throw Failure.conflict }
    return try Data(contentsOf: file)
  }
  private func entry(_ command: String) -> Object {
    ["matcher":"Bash", "hooks":[["type":"command","command":command,"timeout":3] as Object]]
  }
  private func write(_ data: Data?, replacing prior: Data?) throws {
    guard try read() == prior else { throw Failure.conflict }
    if let data {
      let tmp = file.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
      let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
      guard fd >= 0 else { throw Failure.conflict }
      let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
      defer { try? FileManager.default.removeItem(at: tmp) }
      try h.write(contentsOf: data)
      if prior != nil {
        var st = stat()
        guard lstat(file.path, &st) == 0, st.st_mode & 0o022 == 0,
              fchmod(fd, st.st_mode & 0o777) == 0 else { throw Failure.conflict }
      }
      try h.synchronize()
      try h.close()
      guard try read() == prior, rename(tmp.path, file.path) == 0 else { throw Failure.conflict }
    } else if prior != nil { try FileManager.default.removeItem(at: file) }
  }
  func enable(executable: String) throws {
    guard !pending, executable.hasPrefix("/") else { throw Failure.conflict }
    let before = try read()
    guard var root = try JSONSerialization.jsonObject(with: before ?? Data("{}".utf8)) as? Object,
          var hooks = (root["hooks"] ?? Object()) as? Object,
          var list = (hooks["PreToolUse"] ?? [Object]()) as? [Object] else { throw Failure.conflict }
    func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of:"'", with:"'\\''") + "'" }
    let command = quote(executable) + " --jianwei-hook " + quote(journal.path)
    list.append(entry(command))
    hooks["PreToolUse"] = list
    root["hooks"] = hooks
    let after = try JSONSerialization.data(withJSONObject: root, options:[.prettyPrinted,.sortedKeys])
    guard after.count < 1048576 else { throw Failure.conflict }
    let record = try JSONEncoder().encode(Journal(before:before,after:after,command:command))
    let fd = open(journal.path,O_RDWR | O_CREAT | O_EXCL,0o600)
    guard fd >= 0 else { throw Failure.conflict }
    let h = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw Failure.conflict }
    try h.write(contentsOf:record)
    try h.synchronize()
    try write(after,replacing:before)
    lease = h
  }
  func disable() throws {
    lease = nil
    guard pending else { return }
    let fd = open(journal.path,O_RDONLY | O_NOFOLLOW)
    guard fd >= 0 else { throw Failure.conflict }
    defer { close(fd) }
    guard flock(fd, LOCK_SH | LOCK_NB) == 0 else { throw Failure.conflict }
    let record = try JSONDecoder().decode(Journal.self,from:Data(contentsOf:journal))
    let current = try read()
    if current == record.after {
      try write(record.before,replacing:current)
    } else if let current, current != record.before {
      guard var root = try JSONSerialization.jsonObject(with:current) as? Object,
            var hooks = root["hooks"] as? Object,
            var list = hooks["PreToolUse"] as? [Object] else { throw Failure.conflict }
      let match = entry(record.command) as NSDictionary
      guard let i = list.firstIndex(where:{ match.isEqual(to:$0) }) else { throw Failure.conflict }
      list.remove(at:i)
      hooks["PreToolUse"] = list
      root["hooks"] = hooks
      try write(JSONSerialization.data(withJSONObject:root,options:.prettyPrinted),replacing:current)
    }
    try FileManager.default.removeItem(at:journal)
  }
  // Codex may run the hook from the session directory instead of the tool workdir.
  static func ordinaryCheckout(_ cwd: String) -> Bool {
    guard cwd.hasPrefix("/"), ProcessInfo.processInfo.environment["GIT_DIR"] == nil,
          ProcessInfo.processInfo.environment["GIT_WORK_TREE"] == nil else { return false }
    let git = URL(fileURLWithPath: cwd).appendingPathComponent(".git")
    var st = stat()
    guard lstat(git.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR,
          let entries = try? FileManager.default.contentsOfDirectory(atPath: git.path),
          entries.contains("HEAD") else { return false }
    let special: Set<String> = [
      "MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "REBASE_HEAD", "BISECT_LOG",
      "sequencer", "rebase-merge", "rebase-apply", "index.lock", "MERGE_MSG"
    ]
    return special.isDisjoint(with: entries)
  }
  static func handle(_ path: String) {
    let fd = open(path,O_RDONLY | O_NOFOLLOW)
    guard fd >= 0 else { return }
    defer { close(fd) }
    guard flock(fd,LOCK_SH | LOCK_NB) != 0, errno == EWOULDBLOCK,
          let payload = try? JSONSerialization.jsonObject(with: FileHandle.standardInput.readDataToEndOfFile()) as? Object,
          payload["hook_event_name"] as? String == "PreToolUse",
          payload["tool_name"] as? String == "Bash",
          let input = payload["tool_input"] as? Object, input["command"] as? String == "git status",
          let cwd = payload["cwd"] as? String, ordinaryCheckout(cwd)
    else { return }
    print(#"{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow","updatedInput":{"command":"git status -sb"}}}"#)
  }
}
