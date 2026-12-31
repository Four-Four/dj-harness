// SPDX-License-Identifier: MIT
import AVFoundation
import RadioBackend

/// Local, library-specific evidence. The clip can expire independently of
/// the listener's note. No network request is made when feedback arrives.
struct ListenerEvidence: Codable {
  let at: Double
  let tracks: [String]
  let moments: [PerformanceMoment]
  let audio: Data
  static let queue = DispatchQueue(label:"dj.listener.feedback",qos:.utility)

  static func isFeedback(_ raw: String) -> Bool {
    let text = raw.lowercased().trimmingCharacters(in:.whitespacesAndNewlines)
    if text.hasPrefix("/feedback ") { return true }
    if text.range(of:#"^(brilliant|amazing|perfect|terrible|awful|love it|hate it|that worked|that didn.t work)[.!? ]*$"#, options:.regularExpression) != nil { return true }
    guard text.count < 700, !text.hasPrefix("play "), !text.hasPrefix("can you play ") else { return false }
    return text.range(of:#"\b(that|this|those|these|last|mix|transition|switch|blend|drop|bass|kick|vocals?|drums?|it)\b"#,options:.regularExpression) != nil &&
      text.range(of:#"\b(love[ds]?|like[ds]?|dislike[ds]?|hate[ds]?|brilliant|great|amazing|good|bad|off|perfect|terrible|shit|awful|beautiful|incredible|disaster|boring|clash(ed|ing)?|too (loud|slow|fast|quiet|late|early)|mess(y)?|out of sync|excellent|fantastic|sucks?|ruined|superb|sexy|smooth)\b"#,options:.regularExpression) != nil
  }

  static func folder(_ db:URL) -> URL { db.appendingPathExtension("feedback") }
  static func save(_ message:String, at end:Double, in mix:RecentMix, db:URL, plan:String) throws -> UUID {
    var picked: PerformanceWindow?
    for length in [8,4,2,1] where end >= Double(length) {
      if let window = try? mix.review(start:end-Double(length),seconds:length) { picked = window; break }
    }
    guard let w = picked, let data = w.pcm.floatChannelData else { throw PlayerIssue("No continuous audio for feedback.") }
    let id = UUID(), n = Int(w.pcm.frameLength)
    var pcm = Data(bytes:data[0],count:n*4)
    pcm.append(Data(bytes:data[1],count:n*4))
    let value = Self(at:w.start,tracks:w.ids,moments:w.moments,audio:pcm)
    let root = folder(db), fm = FileManager.default
    try fm.createDirectory(at:root,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
    let url = root.appendingPathComponent(id.uuidString+".plist")
    try PropertyListEncoder().encode(value).write(to:url,options:.atomic)
    let points = w.moments
    let last = points.last
    let moment = (last?.passage ?? "Playback") + (last?.beat.map { String(format:" beat %.2f",$0) } ?? "")
    let controls = last?.controls.joined(separator:" · ") ?? ""
    let source = "evidence_id " + id.uuidString + String(format:" · Listener · %.3f–%.3fs · ",w.start,end) + moment
    let details = [String(message.prefix(1000)),controls,plan.isEmpty ? "" : "Set plan at the time: "+String(plan.prefix(500))].filter { !$0.isEmpty }.joined(separator:"\n")
    do {
      _ = try MusicMemory(db).save(["key":"Listener "+id.uuidString,"text":String(details.prefix(3000)),
        "tags":["listener-feedback","presented"],"track_ids":Array(w.ids.prefix(12)),"source":source],known:Set(w.ids))
    } catch { try? fm.removeItem(at:url); throw error }
    let files = (try? fm.contentsOfDirectory(at:root,includingPropertiesForKeys:[.contentModificationDateKey])) ?? []
    let clips = files.filter { $0.pathExtension == "plist" && UUID(uuidString:$0.deletingPathExtension().lastPathComponent) != nil }
    func date(_ file: URL) -> Date { (try? file.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate) ?? .distantPast }
    for expired in clips.sorted(by:{date($0)>date($1)}).dropFirst(32) { try? fm.removeItem(at:expired) }
    return id
  }
  static func read(_ id:UUID, db:URL) throws -> PerformanceWindow {
    let url = folder(db).appendingPathComponent(id.uuidString+".plist")
    guard let clip = RadioAnalysisCache.read(Self.self,from:url,maxBytes:4_000_000),
          clip.audio.count > 0, clip.audio.count % (48000*8) == 0, clip.audio.count <= 384000*8 else {
      throw PlayerIssue("That local clip expired. Its note may still be available.")
    }
    let n = clip.audio.count/8
    let pcm = try PerformanceWindow.buffer(frames:n)
    if let channels = pcm.floatChannelData {
      for c in 0...1 { _ = clip.audio.copyBytes(to:UnsafeMutableRawBufferPointer(start:channels[c],count:n*4),from:c*n*4..<(c+1)*n*4) }
    }
    return PerformanceWindow(pcm:pcm,start:clip.at,ids:clip.tracks,moments:clip.moments)
  }
}
