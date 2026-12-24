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
  // Serialize writers, including two instances recovering the same stale lease.
  // Taking LOCK_EX on the journal during recovery would falsely signal "enabled".
  private func transact(_ action: () throws -> Void) throws {
    let fd = open(file.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard fd >= 0 else { throw Failure.conflict }
    defer { close(fd) }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw Failure.conflict }
    try action()
  }

  private func read(_ url: URL, backup: Bool = false) throws -> Data? {
    let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else {
      if errno == ENOENT { return nil }
      throw Failure.conflict
    }
    let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? h.close() }
    var st = stat()
    let limit = backup ? 3_145_728 : 1_048_576
    guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_uid == getuid(),
      st.st_nlink == 1, st.st_mode & (backup ? 0o077 : 0o022) == 0,
      st.st_size < limit
    else { throw Failure.conflict }
    if backup, flock(fd, LOCK_SH | LOCK_NB) != 0 { throw Failure.conflict }
    let data = try h.read(upToCount: limit) ?? Data()
    guard data.count == st.st_size else { throw Failure.conflict }
    return data
  }

  private func entry(_ command: String) -> Object {
    [
      "matcher": "Bash",
      "hooks": [["type": "command", "command": command, "timeout": 3] as Object],
    ]
  }

  // Publish only complete, synchronized files. An interrupted write must never
  // leave an undecodable journal in place or replace a newly created config.
  private func publish(_ data: Data, at url: URL, replacing prior: Data?) throws -> FileHandle {
    let tmp = url.deletingLastPathComponent().appendingPathComponent(
      ".jianwei-" + UUID().uuidString)
    let fd = open(tmp.path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw Failure.conflict }
    let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { unlink(tmp.path) }
    if url == journal, flock(fd, LOCK_EX | LOCK_NB) != 0 { throw Failure.conflict }
    try h.write(contentsOf: data)
    if prior != nil {
      var st = stat()
      guard lstat(url.path, &st) == 0, st.st_mode & 0o022 == 0,
        fchmod(fd, st.st_mode & 0o777) == 0
      else { throw Failure.conflict }
    }
    try h.synchronize()
    if let prior {
      guard try read(url) == prior, rename(tmp.path, url.path) == 0 else { throw Failure.conflict }
    } else {
      guard renamex_np(tmp.path, url.path, UInt32(RENAME_EXCL)) == 0 else { throw Failure.conflict }
    }
    return h
  }

  private func parse(_ data: Data?) throws -> Object {
    guard let root = try JSONSerialization.jsonObject(with: data ?? Data("{}".utf8)) as? Object
    else { throw Failure.conflict }
    return root
  }

  private func configured(_ before: Data?, command: String) throws -> Data {
    var root = try parse(before)
    guard var hooks = (root["hooks"] ?? Object()) as? Object,
      var list = (hooks["PreToolUse"] ?? [Object]()) as? [Object],
      !list.contains(where: Self.hasRule)
    else { throw Failure.conflict }
    list.append(entry(command))
    hooks["PreToolUse"] = list
    root["hooks"] = hooks
    let after = try JSONSerialization.data(
      withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
    guard after.count < 1_048_576 else { throw Failure.conflict }
    return after
  }

  private static func hasRule(_ item: Object) -> Bool {
    (item["hooks"] as? [Object] ?? []).contains {
      ($0["command"] as? String)?.contains(" --jianwei-hook ") == true
    }
  }

  func enable(executable: String) throws {
    try transact {
      guard !active, !pending, executable.hasPrefix("/") else { throw Failure.conflict }
      let before = try read(file)
      func quote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
      }
      let command = quote(executable) + " --jianwei-hook " + quote(journal.path)
      let after = try configured(before, command: command)
      let record = try JSONEncoder().encode(Journal(before: before, after: after, command: command))
      let h = try publish(record, at: journal, replacing: nil)
      do {
        _ = try publish(after, at: file, replacing: before)
        lease = h
      } catch {
        // No config changes were published. Only remove our own journal.
        var disk = stat()
        var ours = stat()
        if lstat(journal.path, &disk) == 0, fstat(h.fileDescriptor, &ours) == 0,
          disk.st_ino == ours.st_ino, disk.st_dev == ours.st_dev
        {
          unlink(journal.path)
        }
        throw error
      }
    }
  }

  private func restore(_ record: Journal) throws {
    guard record.command.contains(" --jianwei-hook "),
      try configured(record.before, command: record.command) == record.after
    else { throw Failure.conflict }
    guard let current = try read(file), current != record.before else { return }
    if current == record.after {
      if let original = record.before {
        _ = try publish(original, at: file, replacing: current)
      } else {
        guard try read(file) == current, unlink(file.path) == 0 else { throw Failure.conflict }
      }
      return
    }

    // Respect intervening edits. A user may already have removed the entire rule.
    var root = try parse(current)
    guard var hooks = (root["hooks"] ?? Object()) as? Object,
      var list = (hooks["PreToolUse"] ?? [Object]()) as? [Object]
    else { throw Failure.conflict }
    let indices = list.indices.filter { Self.hasRule(list[$0]) }
    guard let i = indices.first else { return }
    guard indices.count == 1, (entry(record.command) as NSDictionary).isEqual(to: list[i])
    else { throw Failure.conflict }
    list.remove(at: i)
    let original = try parse(record.before)["hooks"] as? Object
    hooks["PreToolUse"] = list.isEmpty && original?["PreToolUse"] == nil ? nil : list
    root["hooks"] = hooks.isEmpty && original == nil ? nil : hooks
    let updated = try JSONSerialization.data(withJSONObject: root, options: .prettyPrinted)
    guard updated.count < 1_048_576 else { throw Failure.conflict }
    _ = try publish(updated, at: file, replacing: current)
  }

  func disable() throws {
    // Drop the live signal even if a conflicted configuration requires manual recovery.
    let held = lease
    lease = nil
    if let held { flock(held.fileDescriptor, LOCK_UN) }
    try transact {
      if let held {
        var disk = stat()
        var ours = stat()
        guard fstat(held.fileDescriptor, &ours) == 0 else { throw Failure.conflict }
        if lstat(journal.path, &disk) != 0 {
          guard errno == ENOENT else { throw Failure.conflict }
          // An external cleaner deleted the backup while active. Recover via our open fd.
          try held.seek(toOffset: 0)
          let data = try held.read(upToCount: 3_145_728) ?? Data()
          try restore(JSONDecoder().decode(Journal.self, from: data))
          return
        }
        guard disk.st_ino == ours.st_ino, disk.st_dev == ours.st_dev else { throw Failure.conflict }
      }
      guard let data = try read(journal, backup: true) else { return }
      try restore(JSONDecoder().decode(Journal.self, from: data))
      guard try read(journal, backup: true) == data, unlink(journal.path) == 0 else {
        throw Failure.conflict
      }
    }
  }
  // Codex may run the hook from the session directory instead of the tool workdir.
  static func ordinaryCheckout(_ cwd: String) -> Bool {
    guard cwd.hasPrefix("/"), ProcessInfo.processInfo.environment["GIT_DIR"] == nil,
      ProcessInfo.processInfo.environment["GIT_WORK_TREE"] == nil
    else { return false }
    let git = URL(fileURLWithPath: cwd).appendingPathComponent(".git")
    var st = stat()
    guard lstat(git.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR,
      let entries = try? FileManager.default.contentsOfDirectory(atPath: git.path),
      entries.contains("HEAD")
    else { return false }
    let special: Set<String> = [
      "MERGE_HEAD", "CHERRY_PICK_HEAD", "REVERT_HEAD", "REBASE_HEAD", "BISECT_LOG",
      "sequencer", "rebase-merge", "rebase-apply", "index.lock", "MERGE_MSG",
    ]
    return special.isDisjoint(with: entries)
  }
  static func handle(_ path: String) {
    let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { return }
    defer { close(fd) }
    var st = stat()
    guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_uid == getuid(),
      st.st_mode & 0o077 == 0,
      flock(fd, LOCK_SH | LOCK_NB) != 0, errno == EWOULDBLOCK,
      let data = try? FileHandle.standardInput.readToEnd(), data.count < 1_048_576,
      let payload = try? JSONSerialization.jsonObject(with: data) as? Object,
      payload["hook_event_name"] as? String == "PreToolUse",
      payload["tool_name"] as? String == "Bash",
      let input = payload["tool_input"] as? Object, let command = input["command"] as? String,
      let family = Savings.family(of: command),
      let cwd = payload["cwd"] as? String,
      family != "git status" || ordinaryCheckout(cwd),
      let exe = Bundle.main.executableURL?.path, exe.hasPrefix("/")
    else { return }
    let quoted = "'" + exe.replacingOccurrences(of: "'", with: "'\\''") + "'"
    let updated = quoted + " --jianwei-run '" + command + "'"
    let output: Object = [
      "hookEventName": "PreToolUse", "permissionDecision": "allow",
      "updatedInput": ["command": updated],
    ]
    if let response = try? JSONSerialization.data(withJSONObject: ["hookSpecificOutput": output]) {
      FileHandle.standardOutput.write(response)
    }
  }
}
