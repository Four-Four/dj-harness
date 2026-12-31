import AVFAudio
import SwiftUI

struct RecordingsBrowser: View {
  let station: Station
  @State private var library: URL?
  @State private var entries = [PerformanceLog.Entry]()
  @State private var selected: UUID?
  @State private var refreshID = UUID()
  @State private var loading = true
  @Environment(\.colorScheme) private var scheme

  var body: some View {
    HStack(spacing:0) {
      VStack(spacing:0) {
        HStack {
          Text("Recorded sets").font(.headline)
          Spacer()
          if loading { ProgressView().controlSize(.small) }
          Button { refreshID = UUID() } label: { Image(systemName:"arrow.clockwise") }
            .buttonStyle(.plain).disabled(loading).help("Refresh recordings")
        }.padding(16)
        List(entries,selection:$selected) { entry in
          VStack(alignment:.leading,spacing:5) {
            Text(verbatim:entry.title).fontWeight(.medium).lineLimit(2).truncationMode(.middle)
            Text(entry.date,format:.dateTime.month().day().year().hour().minute())
            Text("\(radioTime(entry.seconds))  ·  \(entry.tracks) tracks").monospacedDigit()
            if !entry.available { Label("Audio unavailable",systemImage:"exclamationmark.triangle") }
          }.font(.callout).padding(.vertical,6).tag(entry.id)
        }.listStyle(.sidebar)
      }.frame(width:235)
      Divider()
      Group {
        if let library, let selected, let entry = entries.first(where:{ $0.id == selected }) {
          RecordingTimeline(station:station,spending:station.spending,library:library,entry:entry)
            .id(selected)
        } else if loading { ProgressView() }
        else {
          ContentUnavailableView("No set selected",systemImage:"waveform",description:
            Text(entries.isEmpty ? "Finished recordings from this library will appear here." : "Select a recording to see its timeline."))
        }
      }.frame(maxWidth:.infinity,maxHeight:.infinity)
    }
    .tint(RadioPalette(scheme:scheme).accent)
    .onReceive(station.$catalog.map(\.memoryURL).removeDuplicates()) { url in
      // SwiftUI can resubscribe and deliver the current catalogue after a refresh.
      guard url != library else { return }
      library = url
      selected = nil
      entries = []
      refreshID = UUID()
    }
    .task(id:refreshID) {
      guard let library else { loading = false; return }
      loading = true
      let scan = Task.detached(priority:.utility) { PerformanceLog.entries(library) }
      let result = await withTaskCancellationHandler(operation:{ await scan.value },onCancel:{ scan.cancel() })
      guard !Task.isCancelled else { return }
      entries = result
      if !result.contains(where:{ $0.id == selected }) { selected = result.first?.id }
      loading = false
    }
  }
}

private struct RecordingTimeline: View {
  let station: Station
  @ObservedObject var spending: DJSpending
  let library: URL
  @State private var studioOpen = false
  let entry: PerformanceLog.Entry
  @State private var show: PerformanceLog.Show?
  private enum Lane { case all, handovers, levels }
  @State private var lane: Lane = .all
  @State private var changes = [PerformanceMoment]()
  @State private var handovers = [PerformanceLog.Show.Change]()
  @State private var scan: RecordingScan?
  @State private var scanID: UUID?
  @State private var progress = 0
  @State private var excerpt: Double?
  @State private var position = 0.0
  @State private var preview: AVAudioPlayer?
  @State private var error: String?
  @State private var playing = false
  @State private var busy = false
  @State private var reviewing = false
  @State private var allowance = 0
  @Environment(\.colorScheme) private var scheme
  private var accent: Color { RadioPalette(scheme:scheme).accent }
  private var explanation: String {
    if playing { return "Pause the live set to request a review." }
    if reviewing { return "Review in progress. The report will appear in chat." }
    if busy { return "Wait for the current request to finish." }
    if spending.policy == .local { return "DJ review is off in local mode." }
    if !entry.available { return "The recording has moved or changed. The timeline is still available." }
    return (allowance > 0 ? "Up to \(allowance)s of audio." : "Timeline and measurements only.") + " Uses the current DJ budget. Results appear in chat."
  }

  var body: some View {
    VStack(alignment:.leading,spacing:0) {
      VStack(alignment:.leading,spacing:12) {
        HStack {
          Text(verbatim:entry.title).font(.title2.bold()).lineLimit(1).truncationMode(.middle)
          Spacer()
          if let show, show.studio != nil {
            Button("Studio…") { studioOpen = true }
              .disabled(!entry.available)
              .sheet(isPresented:$studioOpen) { StudioExport(show:show) }
          } else if let issue = show?.studioError {
            Label("Master only",systemImage:"exclamationmark.triangle").help(issue)
          }
          Button {
            if let show, let url = PerformanceLog.locate(show) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            else { error = "Recording unavailable. Refresh the list." }
          } label: { Image(systemName:"folder") }.help("Show in Finder").disabled(show == nil || !entry.available)
        }
        HStack {
          Button { toggle() } label: {
            Image(systemName:preview == nil ? "play.fill" : "pause.fill").frame(width:16)
          }.disabled(playing || show == nil || !entry.available).help("Preview through the Mac output")
          Text(radioTime(position)).monospacedDigit()
          Slider(value:Binding(get:{ position },set:seek),in:0...max(0.01,entry.seconds))
            .accessibilityLabel("Review position")
          Text(radioTime(entry.seconds)).monospacedDigit().foregroundStyle(.secondary)
        }
        if let scan {
          RecordingStrip(scan:scan,duration:entry.seconds,handovers:handovers,
                         position:position,accent:accent,seek:seek)
        }
        HStack(spacing:10) {
          Picker("Timeline",selection:$lane) {
            Text("All").tag(Lane.all)
            Text("Lead changes").tag(Lane.handovers)
            if scan != nil { Text("Levels").tag(Lane.levels) }
          }.labelsHidden().pickerStyle(.segmented).fixedSize()
          Spacer(minLength:0)
          if scanID != nil {
            Text("\(progress)%").monospacedDigit()
            Button("Cancel") { scanID = nil }
          } else if scan == nil {
            Button { progress = 0; error = nil; scanID = UUID() } label: {
              Label("Scan levels",systemImage:"waveform")
            }.disabled(show == nil || !entry.available || playing)
              .help("Scan this recording on the Mac for level changes, bass changes and quiet gaps. Uses no model requests.")
          }
        }
        if let error { Text(error).foregroundStyle(.secondary) }
      }.padding(18)
      Divider()
      if show == nil && error == nil {
        ProgressView().frame(maxWidth:.infinity,maxHeight:.infinity)
      } else if lane == .handovers && handovers.isEmpty {
        unavailable("No lead changes identified.")
      } else if lane == .levels && (scan?.changes.isEmpty ?? true) {
        unavailable("No large changes detected in the scanned audio.")
      } else if changes.isEmpty && lane == .all {
        ContentUnavailableView("Timeline unavailable",systemImage:"music.note.list")
      } else {
        ScrollView {
          LazyVStack(alignment:.leading,spacing:3) {
            switch lane {
            case .all:
              ForEach(changes.indices,id:\.self) { index in row(index) }
            case .handovers:
              ForEach(handovers.indices,id:\.self) { index in
                let change = handovers[index]
                marker(change.time,title:title(change.from) + " → " + title(change.to),
                       detail:change.inferred ? "First confirmed solo · earlier timeline" : "Lead change")
              }
            case .levels:
              if let scan {
                Text("Two seconds before and after. Changes can be intentional. Protected intervals are omitted.")
                  .font(.caption).foregroundStyle(.secondary).padding(8)
                ForEach(scan.changes.indices,id:\.self) { index in
                  let point = scan.changes[index]
                  marker(point.time,title:point.text,detail:sources(at:point.time))
                }
              }
            }
          }.padding(12)
        }
      }
      Divider()
      HStack(spacing:16) {
        Text(explanation).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        Spacer(minLength:0)
        if reviewing {
          ProgressView().controlSize(.small)
          Button("Stop review") { station.stopRecordingReview(entry.id) }
        } else {
          Button("Review with DJ") {
            stop()
            error = nil
            if let show { station.reviewRecording(show,at:position,library:library,scan:scan) }
            if station.reviewID == nil { error = station.issue }
          }.buttonStyle(.borderedProminent)
            .disabled(show == nil || busy || playing || spending.policy == .local || !entry.available)
        }
      }.padding(18)
    }
    .task {
      let id = entry.id, source = library
      let (loaded,cached) = await Task.detached(priority:.utility) {
        let timeline = PerformanceLog.load(id,library:source)
        return (timeline,timeline.flatMap { RecordingScan.cached($0,library:source) })
      }.value
      guard !Task.isCancelled else { return }
      guard let loaded else { error = "Could not read this set."; return }
      changes = loaded.trackChanges
      handovers = loaded.handovers
      scan = cached
      show = loaded
    }
    .task(id:scanID) {
      guard let token = scanID, let show, !playing else { return }
      let source = library
      let job = Task.detached(priority:.utility) {
        try RecordingScan.run(show,library:source) { percent in
          Task { @MainActor in
            if token == scanID { progress = percent }
          }
        }
      }
      do {
        let result = try await withTaskCancellationHandler(operation:{ try await job.value },onCancel:{ job.cancel() })
        guard !Task.isCancelled, token == scanID else { return }
        scan = result
        lane = .levels
      } catch {
        guard !Task.isCancelled, token == scanID else { return }
        self.error = error.localizedDescription
      }
      scanID = nil
    }
    .onReceive(station.$audio.map(\.playing).removeDuplicates()) { active in
      playing = active
      if active {
        if scanID != nil { scanID = nil }
        if preview != nil { stop() }
      }
    }
    .onReceive(station.$working.removeDuplicates()) { busy = $0 }
    .onReceive(station.$reviewID.removeDuplicates()) { id in
      if reviewing && id == nil { error = station.issue }
      reviewing = id == entry.id
    }
    .onReceive(station.$playbackClipSeconds.removeDuplicates()) { allowance = $0 }
    .task(id:preview.map(ObjectIdentifier.init)) {
      while let preview, !Task.isCancelled {
        if let excerpt, !preview.isPlaying || preview.currentTime >= excerpt+8 {
          stop()
          position = excerpt
          break
        }
        guard preview.isPlaying else { position = entry.seconds; stop(); break }
        position = min(entry.seconds,preview.currentTime)
        try? await Task.sleep(for:.milliseconds(100))
      }
    }
    .onDisappear { stop() }
  }

  private func unavailable(_ message:String) -> some View {
    Text(message).foregroundStyle(.secondary).frame(maxWidth:.infinity,maxHeight:.infinity)
  }

  private func title(_ id:String) -> String { station.catalog.byID[id]?.title ?? id }

  private func sources(at time:Double) -> String {
    changes.last(where:{ $0.time <= time })?.ids.map(title).joined(separator:"  +  ") ?? ""
  }

  private func marker(_ time:Double,title:String,detail:String) -> some View {
    let active = excerpt == time || abs(position-time) < 0.05
    return HStack(spacing:12) {
      Button { seek(time) } label: {
        HStack(spacing:12) {
          Text(radioTime(time)).monospacedDigit().foregroundStyle(active ? accent : .secondary)
          VStack(alignment:.leading,spacing:3) {
            Text(verbatim:title).fontWeight(.medium).lineLimit(2)
            Text(verbatim:detail).font(.callout).foregroundStyle(.secondary).lineLimit(1)
          }
          Spacer(minLength:0)
        }.contentShape(Rectangle())
      }.buttonStyle(.plain).help("Go to this time")
      Button {
        if excerpt == time { stop(); position = time }
        else { stop(); position = max(0,time-4); toggle(); if preview != nil { excerpt = time } }
      } label: {
        Image(systemName:excerpt == time ? "stop.fill" : "play.fill").frame(width:18)
      }.disabled(playing || !entry.available)
        .help("Play from four seconds before to eight seconds after, then return to this point.")
        .accessibilityLabel(excerpt == time ? "Stop excerpt" : "Preview change")
    }.padding(9).background(active ? accent.opacity(0.12) : .clear,in:.rect(cornerRadius:8))
  }

  private func row(_ index: Int) -> some View {
    let point = changes[index]
    let current = point.time <= position && (index+1 == changes.count || position < changes[index+1].time)
    let songs = point.ids.map { station.catalog.byID[$0].map { $0.title + " · " + $0.artist } ?? $0 }
    return Button { seek(point.time) } label: {
      HStack(alignment:.firstTextBaseline,spacing:12) {
        Text(radioTime(point.time)).monospacedDigit().foregroundStyle(current ? accent : .secondary)
          .frame(width:68,alignment:.trailing)
        VStack(alignment:.leading,spacing:3) {
          Text(verbatim:songs.first ?? "Break").fontWeight(.medium).lineLimit(2)
          if songs.count > 1 {
            Text(verbatim:songs.dropFirst().joined(separator:"  +  ")).foregroundStyle(.secondary).font(.callout)
          }
          if let passage = point.passage { Text(verbatim:passage).font(.caption).foregroundStyle(accent).lineLimit(2) }
        }
        Spacer(minLength:0)
      }.padding(9).background(current ? accent.opacity(0.12) : .clear,in:.rect(cornerRadius:8)).contentShape(Rectangle())
    }.buttonStyle(.plain)
  }

  private func seek(_ value: Double) {
    excerpt = nil
    position = min(entry.seconds,max(0,value))
    preview?.currentTime = position
  }
  private func stop() { preview?.stop(); preview = nil; excerpt = nil }
  private func toggle() {
    if preview != nil { stop(); return }
    guard !station.audio.playing, let show, let file = PerformanceLog.locate(show),
          let player = try? AVAudioPlayer(contentsOf:file) else { error = "Recording unavailable."; return }
    if position >= entry.seconds { position = 0 }
    player.currentTime = position
    player.volume = Float(station.volume)
    if player.play() { preview = player; error = nil }
    else { error = "Mac audio output unavailable." }
  }
}
