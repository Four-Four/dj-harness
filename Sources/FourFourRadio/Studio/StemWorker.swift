// SPDX-License-Identifier: MIT
import AVFoundation

/// One job gets its own directory. Python only sees decoded samples, rate,
/// frame counts and the requested instrument. No network or API credentials.
enum StemWorker {
  enum Failure: LocalizedError {
    case worker(Int32)
    var errorDescription: String? {
      switch self {
      case .worker(let code): "Local separator exited with status \(code). Check the model installation."
      }
    }
  }
  static let root = FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0]
    .appendingPathComponent("DJ Harness/Separation/v1",isDirectory:true)
  static let python = root.appendingPathComponent("venv/bin/python")
  static let script = (Bundle.main.resourceURL ?? Bundle.main.bundleURL).appendingPathComponent("SeparateAudio.py")

  private static func stage(_ input: PCMReader, _ spec: StemSet, _ folder: URL) throws {
    let rate = input.processingFormat.sampleRate
    guard let hz = Int(exactly:rate), hz <= 96000, input.length <= 90_000_000,
          input.length <= Int64(1800*hz) else { throw PlayerIssue("Unsupported recording length or rate.") }
    let start = spec.start ?? 0
    let end = spec.seconds.map { start+$0 } ?? Double(input.length)/rate
    guard end*rate <= Double(input.length)+0.5 else {
      throw PlayerIssue("The requested separation window runs past the end of the track.")
    }
    // Include context at each edge but expose only the requested range.
    let first = max(0,Int64((start*rate).rounded())-Int64(2*hz))
    let last = min(input.length,Int64((end*rate).rounded())+Int64(2*hz))
    var job: Object = ["model":spec.model.rawValue,"rate":hz,"total":input.length,
                       "offset":first,"frames":last-first]
    job["target"] = spec.target
    try JSONSerialization.data(withJSONObject:job).write(to:folder.appendingPathComponent("request.json"))
    let url = folder.appendingPathComponent("source.f32")
    guard FileManager.default.createFile(atPath:url.path,contents:nil),
          let block = AVAudioPCMBuffer(pcmFormat:input.processingFormat,frameCapacity:32768) else {
      throw PlayerIssue("Could not stage audio for separation.")
    }
    let out = try FileHandle(forWritingTo:url)
    defer { try? out.close() }
    var data = [SIMD2<Float>](repeating:.zero,count:Int(block.frameCapacity))
    var index = first
    while index < last {
      try Task.checkCancellation()
      try input.read(from:index,into:block)
      let count = Int(min(Int64(block.frameLength),last-index))
      guard count > 0, let ch = block.floatChannelData else { throw PlayerIssue("Incomplete source audio.") }
      let right = input.processingFormat.channelCount > 1 ? 1 : 0
      for i in 0..<count { data[i] = SIMD2(ch[0][i],ch[right][i]) }
      try data.withUnsafeBytes { bytes in
        try out.write(contentsOf:Data(bytes.prefix(count*MemoryLayout<SIMD2<Float>>.stride)))
      }
      index += Int64(count)
    }
  }

  // The optional Python worker needs Metal and local weights. Pass paths as
  // sandbox parameters so neither spaces nor quotes can alter the policy.
  private static let profile = """
  (version 1)
  (deny default)
  (import "system.sb")
  (allow mach-bootstrap syscall*)
  (allow process-exec (literal (param "INTERPRETER")))
  (allow sysctl-read mach-lookup iokit-open file-read-metadata)
  (allow file-read* file-map-executable
    (subpath "/System") (subpath "/usr/lib") (subpath "/usr/share")
    (subpath "/Library/Apple") (subpath "/private/var/db/dyld")
    (literal "/private/etc/localtime") (subpath "/private/var/db/timezone")
    (subpath (param "PYTHON")) (subpath (param "VENV"))
    (subpath (param "MODELS")) (subpath (param "HUB"))
    (literal (param "WORKER")))
  (allow file-read* file-write* (subpath (param "JOB")))
  (allow file-read* (literal "/dev/random") (literal "/dev/urandom"))
  (allow file-read* file-write* (literal "/dev/null") (literal "/dev/zero"))
  (deny network*)
  """

  static func execute(_ folder: URL, worker: URL, model: StemSet.Model,
                      timeout: Duration = .seconds(900), grace: Duration = .seconds(2)) async throws {
    let process = Process()
    process.currentDirectoryURL = folder
    let launcher = URL(fileURLWithPath:"/usr/bin/sandbox-exec")
    guard FileManager.default.isExecutableFile(atPath:launcher.path) else {
      throw PlayerIssue("Stem isolation is unavailable on this Mac.")
    }
    let runtime = python.resolvingSymlinksInPath()
    let prefix = runtime.deletingLastPathComponent().deletingLastPathComponent()
    guard prefix.pathComponents.count >= 3 else { throw PlayerIssue("Invalid Python runtime.") }
    let script = worker.resolvingSymlinksInPath()
    let paths: [(String, URL)] = [
      ("INTERPRETER",runtime), ("PYTHON",prefix), ("VENV",root.appendingPathComponent("venv")),
      ("HUB",root.appendingPathComponent(model == .bs ? model.rawValue : "hf/hub")), ("MODELS",root.appendingPathComponent(model.rawValue)),
      ("JOB",folder), ("WORKER",script)
    ]
    process.executableURL = launcher
    // Foundation can shorten /private/var to /var. The kernel matches
    // canonical paths, so resolve the physical directory for every rule.
    var arguments = [String]()
    for (name,url) in paths {
      guard let resolved = realpath(url.path,nil) else {
        throw PlayerIssue("Missing local separation resource.")
      }
      defer { free(resolved) }
      arguments += ["-D",name+"="+String(cString:resolved)]
    }
    process.arguments = arguments + ["-p",profile,python.path,"-I","-B",script.path]
    process.qualityOfService = .utility
    process.environment = ["PATH":"/usr/bin:/bin","TMPDIR":folder.path,"HOME":folder.path,
      "HF_HOME":root.appendingPathComponent("hf").path,"HF_HUB_OFFLINE":"1",
      "HF_HUB_DISABLE_TELEMETRY":"1","TOKENIZERS_PARALLELISM":"false",
      "OMP_NUM_THREADS":"1","VECLIB_MAXIMUM_THREADS":"2"]
    process.standardOutput = FileHandle.nullDevice
    process.standardInput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try Task.checkCancellation()
    try process.run()
    let limit = ContinuousClock.now + timeout
    while process.isRunning {
      if Task.isCancelled || ContinuousClock.now >= limit {
        // A cancelled task cannot sleep. Keep the grace period bounded even
        // when Python ignores SIGTERM. Never wait indefinitely while holding
        // the cross-process cache lock.
        await Task.detached(priority:.utility) {
          process.terminate()
          let deadline = ContinuousClock.now + grace
          while process.isRunning && ContinuousClock.now < deadline {
            try? await Task.sleep(for:.milliseconds(25))
          }
          if process.isRunning {
            let pid = process.processIdentifier
            if pid > 1 { _ = kill(pid,SIGKILL) }
            let stop = ContinuousClock.now + .seconds(1)
            while process.isRunning && ContinuousClock.now < stop {
              try? await Task.sleep(for:.milliseconds(25))
            }
          }
        }.value
        try Task.checkCancellation()
        throw PlayerIssue("Local separation timed out.")
      }
      try? await Task.sleep(for:.milliseconds(120))
    }
    try Task.checkCancellation()
    guard process.terminationStatus == 0 else { throw Failure.worker(process.terminationStatus) }
  }

  static func render(_ url: URL, _ spec: StemSet, root: URL = StemSet.folder,
                     worker: URL = script, batch: StemBudget.Batch? = nil) async throws {
    let fm = FileManager.default
    let base = try StemSet.directory(url,root:root)
    if (try? StemSet.open(spec.key,url,root:root)) != nil { return }
    let lease = try await StemBudget.acquire(root)
    defer { close(lease) }
    try Task.checkCancellation()
    if (try? StemSet.open(spec.key,url,root:root)) != nil { return }
    let reader = try PCMReader(url)
    let hz = reader.processingFormat.sampleRate
    guard reader.length > 0, reader.length <= 90_000_000, hz > 0, hz <= 96000, Int(exactly:hz) != nil,
          Double(reader.length) <= 1800*hz else { throw PlayerIssue("Unsupported recording length or rate.") }
    guard ((spec.start ?? 0)+(spec.seconds ?? 0))*hz <= Double(reader.length)+0.5 else {
      throw PlayerIssue("The requested separation window runs past the end of the track.")
    }
    try StemBudget.check(root,frames:reader.length,rate:hz,set:spec,batch:batch)
    let job = base.appendingPathComponent("job-" + UUID().uuidString)
    let final = base.appendingPathComponent(spec.key)
    try fm.createDirectory(at:job,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
    defer { try? fm.removeItem(at:job) }
    try stage(reader,spec,job)
    try await execute(job,worker:worker,model:spec.model)
    for name in spec.model.parts {
      let output = job.appendingPathComponent(name+".wav")
      let attributes = try fm.attributesOfItem(atPath:output.path)
      guard attributes[.type] as? FileAttributeType == .typeRegular else {
        throw PlayerIssue("Invalid separation output.")
      }
      let pcm = try PCMReader(output)
      guard pcm.length == reader.length, pcm.processingFormat.sampleRate == reader.processingFormat.sampleRate,
            pcm.processingFormat.channelCount == 2 else { throw PlayerIssue("Separation changed source timing.") }
    }
    try Task.checkCancellation()
    guard try StemSet.directory(url,root:root) == base else { throw PlayerIssue("Recording changed during separation.") }
    try fm.removeItem(at:job.appendingPathComponent("source.f32"))
    try fm.removeItem(at:job.appendingPathComponent("request.json"))
    try JSONEncoder().encode(spec).write(to:job.appendingPathComponent("set.json"),options:.atomic)
    if fm.fileExists(atPath:final.path) {
      if (try? StemSet.open(spec.key,url,root:root)) != nil { return }
      _ = try fm.replaceItemAt(final,withItemAt:job)
    } else {
      try fm.moveItem(at:job,to:final)
    }
  }
}
