// SPDX-License-Identifier: MIT
import AVFoundation

struct StudioMove: Codable {
  let frame: Int
  let change: DelayEdit
}

/// The recorder's acceptance hook runs on the producer. Hand immutable
/// buffers to a separate bounded writer. Losing the multitrack must never
/// stall the WAV, either on a slow disk or when storage runs out.
final class StudioArchive: @unchecked Sendable {
  struct Section: Codable {
    var frame: Int
    let id: String?
    let cue: Double
    let rate: Double
    let lead: Int
    let incoming: String?
    let name: String?
    let beat: Double?
    var recipe: UUID?
    var moves: [StudioMove]
    var pair: SavedHandover?
  }
  struct Index: Codable {
    var sections: [Section]
    let audio: RadioAnalysisCache.FileVersion
    let revision: Int
  }
  let folder: URL
  private let queue = DispatchQueue(label:"DJHarness.multitrack",qos:.utility)
  private let slots = DispatchSemaphore(value:64)
  private var audio: StudioAudio.Writer?
  private var sections = [Section]()
  private var failure: String?
  private var frames = 0
  private var created = false
  private var lastPosition: Double?
  private var lastPlay: UUID?
  private var finalized = false

  init(show: PerformanceLog.Show, root: URL) {
    folder = Self.url(show,root:root)
  }
  static func url(_ show: PerformanceLog.Show, root: URL) -> URL {
    root.appendingPathComponent(show.file+"-"+String(show.id.uuidString.prefix(8))+".djset",isDirectory:true)
  }

  func submit(_ pcm: AVAudioPCMBuffer,taps:DeckCapture?,head:Playhead,first:Int,protected:Bool,
              score:DeckPassage?,moves:[StudioMove]) {
    guard slots.wait(timeout:.now()) == .success else { return }
    queue.async { [self] in
      defer { slots.signal() }
      guard failure == nil else { return }
      do {
        guard !protected else { throw PlayerIssue("This recording contains a protected interval.") }
        guard frames == first else { throw PlayerIssue("Disk could not keep up with channel capture.") }
        if audio == nil {
          try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
          created = true
          audio = try StudioAudio.Writer(folder.appendingPathComponent("decks.pcm"))
        }
        try audio?.append(pcm,taps:taps,lead:head.leadChannel)
        let last = sections.last
        let incoming = head.mix.isEmpty ? nil : head.incoming?.id
        let seek = abs((lastPosition ?? head.position)-head.position)>0.2
        if last == nil || last?.name != score?.name ||
             (score == nil && (lastPlay != head.playID || last?.incoming != incoming || seek)) {
          var section = Section(frame:first,id:head.song?.id,cue:head.position,rate:head.rate,
            lead:head.leadChannel,incoming:incoming,name:score?.name,beat:head.decks?.beat,moves:moves)
          if let score {
            section.recipe = try Self.store(score,folder:folder)
          } else if let plan = head.schedule, let from = head.song?.id, let to = head.incoming?.id {
            section.pair = SavedHandover(TransitionTake(from:from,to:to,analysed:true,mix:plan))
          }
          sections.append(section)
        } else if moves.count > (last?.moves.count ?? 0) { sections[sections.count-1].moves = moves }
        lastPosition = head.position+Double(pcm.frameLength)*head.rate/MixDeck.hz
        lastPlay = head.playID
        frames += Int(pcm.frameLength)
      } catch { failure = error.localizedDescription; discard() }
    }
  }

  static func store(_ score: DeckPassage,folder: URL) throws -> UUID {
    var samples = [String:RadioSample](), files = [String:RadioAnalysisCache.FileVersion]()
    var credits = [String:String]()
    for clip in score.clips {
      if let pad = clip.sample { samples[pad.cut.key] = pad }
      let song = clip.song
      guard song.url.isFileURL else { continue }
      files[song.id] = RadioAnalysisCache.FileVersion(song.url)
      credits[song.id] = song.title
    }
    let saved = Repertoire.Entry(name:score.name,notes:"",feedback:"",adapt:"",draft:score.draft,
      cuts:samples.values.map(\.cut),bpm:score.bpm,files:files,credits:credits)
    try Repertoire(folder:folder).store(saved,new:samples)
    return saved.id
  }

  func finish(_ show: inout PerformanceLog.Show) {
    queue.sync {
      guard let audio, failure == nil, show.frames == frames,
            let version = try? audio.finish() else {
        show.studioError = failure ?? (frames > 0 ? "Channel capture incomplete." : nil)
        discard()
        return
      }
      show.studio = Index(sections:sections,audio:version,revision:1)
      finalized = true
      self.audio = nil
    }
  }
  private func discard() {
    audio = nil
    if created && !finalized { try? FileManager.default.removeItem(at:folder); created = false }
  }
  deinit { discard() }
}

/// Each block stores its frame count, channel mask and stereo float
/// contributions. Silence costs no payload. Apply the common limiter trim
/// to each tap. The residual goes to the lead so summing reproduces the
/// presented 48 kHz mix even during release, gain ramps and bus tails.
enum StudioAudio {
  typealias Frame = SIMD2<Float>
  static let ids = 1...6
  static let header = Data("DJH48v01".utf8)
  static var invalid: PlayerIssue { PlayerIssue("Missing or damaged multitrack audio.") }
  static func space(_ url: URL, bytes: Int64 = 0) throws {
    if let left = try url.resourceValues(forKeys:[.volumeAvailableCapacityKey]).volumeAvailableCapacity,
       Int64(left) < bytes+1_000_000_000 { throw PlayerIssue("Not enough disk space for separate channels.") }
  }
  final class Writer {
    let file: FileHandle
    let url: URL
    var freeCheck = 0
    init(_ url: URL) throws {
      self.url = url
      try header.write(to:url,options:.withoutOverwriting)
      file = try FileHandle(forWritingTo:url)
      try file.seekToEnd()
    }
    func finish() throws -> RadioAnalysisCache.FileVersion {
      try file.close()
      guard let version = RadioAnalysisCache.FileVersion(url,followLinks:false) else { throw invalid }
      return version
    }
    func append(_ pcm: AVAudioPCMBuffer,taps: DeckCapture?,lead:Int) throws {
      let n = Int(pcm.frameLength)
      guard (1...4096).contains(n), ids.contains(lead), pcm.format.channelCount == 2,
            let data = pcm.floatChannelData, (taps?.frames ?? n) >= n else { throw invalid }
      if freeCheck <= 0 { try space(url); freeCheck = 480_000 }
      freeCheck -= n
      var parts = [Int:[Frame]]()
      var master = (0..<n).map { Frame(data[0][$0],data[1][$0]) }
      if let taps, taps.channels.count > 1 || taps.channels.first != lead {
        var sum = [Frame](repeating:.zero,count:n)
        for id in taps.channels {
          taps.withChannel(id,frames:n) { lane in
            for i in 0..<n { sum[i] += lane[i] }
          }
        }
        for id in taps.channels where id != lead {
          var part = [Frame](repeating:.zero,count:n)
          taps.withChannel(id,frames:n) { lane in
            for i in 0..<n {
              let x = sum[i]
              let peak = max(abs(x.x),abs(x.y))
              let trim: Float = peak > 1.3 ? (1.3+0.12*(peak-1.3)/(0.12+peak-1.3))/peak : 1
              part[i] = lane[i]*(0.70*trim)
              master[i] -= part[i]
            }
          }
          if part.contains(where:{$0 != .zero}) { parts[id] = part }
        }
      }
      parts[lead] = master
      var code = UInt32(n | parts.keys.reduce(0) { $0 | (1 << (15+$1)) }).littleEndian
      var block = withUnsafeBytes(of:&code) { Data($0) }
      for id in ids {
        if let row = parts[id] { row.withUnsafeBytes { block.append(contentsOf:$0) } }
      }
      try file.write(contentsOf:block)
    }
  }

  final class Reader {
    let handle: FileHandle
    var left: Int
    private var parts = [[Frame]](repeating:[],count:7)
    private var index = 0, n = 0

    init(_ url: URL, version: RadioAnalysisCache.FileVersion, frames: Int) throws {
      guard let actual = RadioAnalysisCache.FileVersion(url,followLinks:false),
            version.matchesAtSamePath(actual),frames > 0 else { throw invalid }
      handle = try FileHandle(forReadingFrom:url)
      left = frames
      guard try handle.read(upToCount:8) == header else { throw invalid }
    }
    func next() throws -> SIMD16<Float> {
      guard left > 0 else { throw invalid }
      if index == n {
        guard let bytes = try handle.read(upToCount:4), bytes.count == 4 else { throw invalid }
        let code = Int(UInt32(littleEndian:bytes.withUnsafeBytes { $0.loadUnaligned(as:UInt32.self) }))
        n = code & 65535
        guard (1...min(max(1,left),4096)).contains(n), (1...63).contains(code>>16) else { throw invalid }
        index = 0
        for id in ids {
          parts[id].removeAll(keepingCapacity:true)
          if code & (1 << (15+id)) == 0 { continue }
          guard let data = try handle.read(upToCount:n*8), data.count == n*8 else { throw invalid }
          parts[id] = [Frame](repeating:.zero,count:n)
          _ = parts[id].withUnsafeMutableBytes { data.copyBytes(to:$0) }
        }
      }
      var x = SIMD16<Float>.zero
      for id in ids where !parts[id].isEmpty {
        let a = parts[id][index]
        guard a.x.isFinite, a.y.isFinite else { throw invalid }
        x[id*2] = a.x
        x[id*2+1] = a.y
      }
      index += 1
      left -= 1
      return x
    }
  }
}
