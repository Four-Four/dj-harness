// SPDX-License-Identifier: MIT
import AVFoundation

/// Immutable versions. Edits address original recording frames, so an
/// earlier replacement never moves a later cue. Bakes contain audio as well
/// as the recipe. Evicting a temporary stem cannot change an export.
struct SetStudio {
  typealias VersionStamp = RadioAnalysisCache.FileVersion
  struct Bake: Codable {
    let file: UUID
    let recipe: UUID
    let audio: VersionStamp
    let frames: Int
  }
  struct Edit: Codable {
    let start, end: Int
    var deck: Int?
    var gain: Float?
    var bake: Bake?
    var info: Object {
      var row: Object = ["start_seconds":Double(start)/MixDeck.hz,"end_seconds":Double(end)/MixDeck.hz]
      row["deck"] = deck
      row["gain"] = gain
      row["recipe"] = bake?.recipe.uuidString
      row["replacement_seconds"] = bake.map { Double($0.frames)/MixDeck.hz }
      return row
    }
  }
  struct Version: Codable, Identifiable {
    let id: UUID
    let name: String
    let saved: Date
    let edits: [Edit]
    var summary: Object { ["version":id.uuidString,"name":name,"edits":edits.count] }
  }
  let show: PerformanceLog.Show
  let index: StudioArchive.Index
  let folder: URL
  var repository: Repertoire { Repertoire(folder:folder) }
  init(_ show: PerformanceLog.Show,root:URL = PerformanceLog.recordings) throws {
    guard let index = show.studio, index.revision == 1, show.protected.isEmpty,
          PerformanceLog.locate(show,root:root) != nil else {
      throw PlayerIssue("Choose a completed multitrack recording made with Studio.")
    }
    self.show = show
    self.index = index
    folder = StudioArchive.url(show,root:root)
    let flags = try folder.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey])
    guard flags.isDirectory == true, flags.isSymbolicLink != true else { throw StudioAudio.invalid }
  }
  func read(_ key: String) throws -> Version {
    guard let id = UUID(uuidString:key),
          let saved = RadioAnalysisCache.read(Version.self,from:folder.appendingPathComponent(id.uuidString+".mix"),maxBytes:500_000),
          id == saved.id else { throw PlayerIssue("Unknown version for this set.") }
    try validate(saved.edits)
    return saved
  }
  func versions() throws -> [Version] {
    try FileManager.default.contentsOfDirectory(at:folder,includingPropertiesForKeys:nil)
      .filter { $0.pathExtension == "mix" }.compactMap { try? read($0.deletingPathExtension().lastPathComponent) }
      .sorted { $0.saved > $1.saved }
  }
  private func validate(_ edits: [Edit]) throws {
    var cursor = 0
    guard edits.count <= 128 else { throw PlayerIssue("A version can have up to 128 edits.") }
    for edit in edits {
      guard (cursor...show.frames).contains(edit.start), (edit.start...show.frames).contains(edit.end),
            edit.start < edit.end || (edit.start == show.frames && edit.bake != nil) else {
        throw PlayerIssue("Use non-overlapping regions of the original recording.")
      }
      if let bake = edit.bake {
        guard (1...Int(361*MixDeck.hz)).contains(bake.frames), edit.gain == nil, edit.deck == nil else { throw StudioAudio.invalid }
      } else if let deck = edit.deck, let gain = edit.gain, StudioAudio.ids.contains(deck),
                (0...1).contains(gain) {
        // Level edits may only attenuate a channel.
      } else { throw PlayerIssue("Use a passage or a channel 1–6 and gain from 0 to 1.") }
      cursor = edit.end
    }
  }

  func save(_ name: String, base: Version?, start: Double, end: Double?,
            deck: Int?, gain: Float?, passage: DeckPassage?) throws -> Version {
    guard !name.isEmpty, name.count <= 64, (0...show.seconds).contains(start),
          (start...show.seconds).contains(end ?? show.seconds) else {
      throw PlayerIssue("Give the version a short name and a range within the recording.")
    }
    let a = Int((start*MixDeck.hz).rounded()), b = Int(((end ?? show.seconds)*MixDeck.hz).rounded())
    let previous = (base?.edits ?? []).filter { $0.start != a || $0.end != b }
    var edit = Edit(start:a,end:b,deck:deck,gain:gain)
    let id = UUID()
    let audio = folder.appendingPathComponent(id.uuidString+".pcm")
    let versionURL = folder.appendingPathComponent(id.uuidString+".mix")
    var committed = false, created = false
    defer {
      if created && !committed { try? FileManager.default.removeItem(at:audio) }
    }
    if let passage {
      guard gain == nil, deck == nil,
            previous.allSatisfy({ $0.end <= a || $0.start >= b }) else {
        throw PlayerIssue("A replacement needs its own region. Specify only the passage and times.")
      }
      let run = try PassagePlayer(passage)
      let writer = try StudioAudio.Writer(audio)
      created = true
      let pcm = try PerformanceWindow.buffer(frames:4096)
      while run.frame < run.total {
        try Task.checkCancellation()
        let lead = run.lead.channel
        let taps = run.makeCapture(capacity:4096,lanes:run.active)
        try run.render(pcm,capture:taps)
        try writer.append(pcm,taps:taps,lead:lead)
      }
      let stamp = try writer.finish()
      let key = try StudioArchive.store(passage,folder:folder)
      edit.bake = Bake(file:id,recipe:key,audio:stamp,frames:run.total)
    }
    let edits = (previous+[edit]).sorted { $0.start < $1.start }
    try validate(edits)
    let version = Version(id:id,name:name,saved:Date(),edits:edits)
    try Task.checkCancellation()
    try PropertyListEncoder().encode(version).write(to:versionURL,options:.withoutOverwriting)
    committed = true
    return version
  }

  func export(_ version:Version?, to directory:URL, channels:Bool,
              progress:(Double)->Void = {_ in}) throws -> URL {
    let edits = version?.edits ?? []
    try validate(edits)
    let frames = edits.reduce(show.frames) { $0 + ($1.bake?.frames ?? ($1.end-$1.start))-($1.end-$1.start) }
    let names = ["Master"] + (channels ? ["Deck 1","Deck 2","Deck 3","Deck 4","Sampler","Shared FX"] : [])
    guard frames > 0, frames < (Int(UInt32.max)-4096)/8 else {
      throw PlayerIssue("This set is too long for a 48 kHz float WAV.")
    }
    try StudioAudio.space(directory,bytes:Int64(frames*8*names.count))
    let dir = directory.appendingPathComponent("Mix "+UUID().uuidString)
    let fm = FileManager.default
    try fm.createDirectory(at:dir,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
    var committed = false
    defer { if !committed { try? fm.removeItem(at:dir) } }
    let source = try StudioAudio.Reader(folder.appendingPathComponent("decks.pcm"),version:index.audio,frames:show.frames)
    let buffers = try names.map { _ in try PerformanceWindow.buffer(frames:4096) }
    var settings = buffers[0].format.settings
    settings[AVLinearPCMIsNonInterleaved] = false
    let files = try names.map { try AVAudioFile(forWriting:dir.appendingPathComponent($0+".wav"),settings:settings) }
    let pointers = try buffers.map { buffer in
      guard let ptr = buffer.floatChannelData else { throw StudioAudio.invalid }
      return ptr
    }
    var cursor = 0, written = 0, fill = 0, last = -1
    func write(_ raw: SIMD16<Float>) throws {
      var x = raw
      for i in StudioAudio.ids { x[0] += x[2*i]; x[1] += x[2*i+1] }
      let peak = max(abs(x[0]),abs(x[1]))
      if peak > 1 { x /= peak }
      for j in files.indices {
        pointers[j][0][fill] = x[j*2]
        pointers[j][1][fill] = x[j*2+1]
      }
      fill += 1
      written += 1
      if fill == 4096 || written == frames {
        try Task.checkCancellation()
        for j in files.indices {
          buffers[j].frameLength = UInt32(fill)
          try files[j].write(from:buffers[j])
        }
        fill = 0
        let percent = written*100/frames
        if percent != last { progress(Double(percent)/100); last = percent }
      }
    }
    for edit in edits {
      while cursor < edit.start { try write(source.next()); cursor += 1 }
      let n = edit.end-edit.start
      if let bake = edit.bake {
        let replacement = try StudioAudio.Reader(folder.appendingPathComponent(bake.file.uuidString+".pcm"),
                                                  version:bake.audio,frames:bake.frames)
        // Preserve exact cue times. Blend the first and last 5 ms into
        // the original at replacement boundaries, even across length changes.
        let fade = min(240,n/2,bake.frames/2)
        for i in 0..<bake.frames {
          var x = try replacement.next()
          if i < fade {
            let old = try source.next()
            cursor += 1
            x = old + (x-old)*(Float(i)/Float(fade))
          } else if i >= bake.frames-fade && edit.end < show.frames {
            while cursor < edit.end-fade { _ = try source.next(); cursor += 1 }
            let old = try source.next()
            cursor += 1
            x = old + (x-old)*(Float(bake.frames-1-i)/Float(fade))
          } else if n == 0 && i < 240 { x *= Float(i)/240 }
          if edit.end == show.frames && i >= bake.frames-240 { x *= Float(bake.frames-1-i)/240 }
          try write(x)
        }
        while cursor < edit.end { _ = try source.next(); cursor += 1 }
      } else if let deck = edit.deck, let gain = edit.gain {
        for i in 0..<n {
          var x = try source.next()
          let g = 1+(gain-1)*min(1,Float(min(i,n-1-i))/240)
          x[deck*2] *= g
          x[deck*2+1] *= g
          try write(x)
          cursor += 1
        }
      }
    }
    while cursor < show.frames { try write(source.next()); cursor += 1 }
    guard written == frames else { throw StudioAudio.invalid }
    committed = true
    return dir
  }
}
