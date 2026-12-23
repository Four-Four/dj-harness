import AppKit
import SwiftUI
import AVFoundation
import Testing
@testable import FourFourRadio

struct DeckMonitorTests {
  @Test @MainActor func deckButtonRemembersBothChoicesAcrossWindows() async throws {
    _ = NSApplication.shared
    let id = "deck-toggle-" + UUID().uuidString
    let prefs = try #require(UserDefaults(suiteName:id))
    defer { prefs.removePersistentDomain(forName:id) }
    prefs.set(true,forKey:"folderMode")
    let proposal = NSSize(width:660,height:350)
    var closedHeight: CGFloat = 0
    for (step,open) in [false,true,false].enumerated() {
      let output = Output()
      let station = Station(defaults:try #require(UserDefaults(suiteName:id)),output:output)
      output.onChange = nil
      let host = NSHostingController(rootView:NowPlayingBar(station:station))
      host.sizingOptions = []
      let window = NSWindow(contentViewController:host)
      window.isReleasedWhenClosed = false
      defer { window.close() }
      window.setContentSize(host.sizeThatFits(in:proposal))
      window.alphaValue = 0
      window.orderBack(nil)
      try await Task.sleep(for:.milliseconds(100))
      let height = host.sizeThatFits(in:proposal).height
      if step == 0 { closedHeight = height }
      if open { #expect(height > closedHeight + 100) }
      else { #expect(height == closedHeight) }
      for count in [2,4,0] {
        let rows = (0..<count).map { i in
          DeckMonitor.Channel(id:i+1,title:"Track",artist:"Artist",role:i == 0 ? .lead : .layer,
                              seconds:12,bands:.init(repeating:1))
        }
        station.audio.head.decks = count == 0 ? nil : DeckMonitor(channels:rows,name:"Layered mix",
          beat:24,beats:64,remaining:20)
        try await Task.sleep(for:.milliseconds(80))
        #expect(host.sizeThatFits(in:proposal).height == height)
      }
      if step < 2 {
        // Send the click only to the Decks button in this test window.
        let point = NSPoint(x:host.view.bounds.width - StationLayout.margin - 25,y:23)
        let hit = try #require(host.view.hitTest(point))
        for type in [NSEvent.EventType.leftMouseDown,.leftMouseUp] {
          let click = try #require(NSEvent.mouseEvent(with:type,location:point,modifierFlags:[],
            timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:window.windowNumber,context:nil,
            eventNumber:0,clickCount:1,pressure:1))
          if type == .leftMouseDown { hit.mouseDown(with:click) } else { hit.mouseUp(with:click) }
        }
        try await Task.sleep(for:.milliseconds(250))
        #expect(prefs.bool(forKey:"mixingDecksExpanded") == !open)
        #expect((host.sizeThatFits(in:proposal).height > closedHeight + 100) == !open)
      }
    }
  }

  @Test @MainActor func compactAndWideDeckViewsKeepTheTransportInPlace() async throws {
    _ = NSApplication.shared
    let id = "deck-layout-" + UUID().uuidString
    let prefs = try #require(UserDefaults(suiteName:id))
    defer { prefs.removePersistentDomain(forName:id) }
    prefs.set(true,forKey:"folderMode")
    let output = Output()
    let station = Station(defaults:prefs,output:output)
    output.onChange = nil
    let host = NSHostingController(rootView:StationView(station:station, windows:RadioWindows()))
    host.sizingOptions = []
    let window = NSWindow(contentViewController:host)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    let a = Song(id:"a",title:"Ganzfeld (Original Mix)",artist:"Objekt",url:URL(fileURLWithPath:#filePath))
    let b = Song(id:"b",title:"Don’t Stop (Emotional Mix)",artist:"KI/KI",url:URL(fileURLWithPath:#filePath))
    let c = Song(id:"c",title:"Hit The Basement (Original Mix)",artist:"P.E.A.R.L.",url:URL(fileURLWithPath:#filePath))
    let channels: [DeckMonitor.Channel] = [
      .init(id:1,title:a.title,artist:a.artist,role:.outgoing,seconds:167.1,bands:.init(0,0.3,0.7),filter:0.46,peak:0.031),
      .init(id:2,title:b.title,artist:b.artist,role:.lead,seconds:139.6,bands:.init(1,1,1),peak:0.87),
      .init(id:3,title:c.title,artist:c.artist,role:.incoming,seconds:102.7,bands:.init(0,0.5,0.85),peak:0.12),
      .init(id:4,title:"Second voice",artist:"Vocal loop",role:.layer,stem:"vocals",loop:8,loopBeat:2,
            seconds:27,bands:.init(0,0.92,0.7),peak:0.16,trigger:2,reduction:2.6),
      .init(id:5,title:"Drag Queen Interior Design Challenge",artist:"Ariel Zetina",role:.layer,stem:"drums",
            seconds:134,bands:.init(0,0.85,1),echo:0.24,reverb:0.3,peak:0.2,
            sample:.init(name:"Snare rush",key:"beat",source:134,length:0.24,pattern:0x94A1,cell:7,
                         number:3,total:6,repeatBeats:4,playing:true,pitch:3,reverse:true,velocity:0.75))
    ]
    let view = host.view
    let play = UUID()
    try await Task.sleep(for:.milliseconds(80))
    station.catalog = Catalog([a,b,c])
    station.model = "gpt-6.3-astra"
    station.lines = [.init(listener:true,text:"Keep the drums going across both changes.")]
    func tickers(_ v:NSView) -> [RadioTickerClip] {
      if let ticker = v as? RadioTickerClip { return [ticker] }
      return v.subviews.flatMap { tickers($0) }
    }
    for (width,height,dark) in [(490,470,false),(606,620,true),(764,680,true),(960,680,false)] {
      window.appearance = NSAppearance(named:dark ? .darkAqua : .aqua)
      window.setContentSize(.init(width:width,height:height))
      var y: CGFloat?
      for (expanded,n) in [(false,0),(false,4),(false,2),(true,4),(true,2),(true,0)] {
        prefs.set(expanded,forKey:"mixingDecksExpanded")
        var head = Playhead(playID:play,song:b,position:139.6,duration:281.1,bpm:147,incoming:c)
        if n > 0 {
          head.passage = n == 4
          head.mix = n == 4 ? "Passage" : "Relay"
          let decks = n == 4 ? channels : Array(channels[1...2])
          head.decks = DeckMonitor(channels:decks,name:n == 4 ? "Layered mix" : "Relay",
            beat:100,beats:192,remaining:37.5,nextLead:(3,17.9))
        }
        head.leadPeak = 0.58
        head.leadChannel = 2
        station.audio = .init(head:head,upcoming:[c],playing:true,routeStatus:.active("Speakers"))
        try await Task.sleep(for:.milliseconds(130))
        view.layoutSubtreeIfNeeded()
        let labels = tickers(view)
        let title = try #require(labels.first { $0.ticker.accessibilityLabel()?.hasPrefix("Don’t Stop") == true })
        let next = try #require(labels.first { $0.ticker.accessibilityLabel()?.hasPrefix("Hit The Basement") == true })
        #expect(title.bounds.width >= 185 && next.bounds.width >= 110)
        let frame = title.convert(title.bounds,to:view)
        if let y { #expect(abs(frame.minY-y) < 1) }
        y = frame.minY
        if let dir = ProcessInfo.processInfo.environment["RADIO_DECK_PREVIEW"] {
          let rep = try #require(view.bitmapImageRepForCachingDisplay(in:view.bounds))
          view.cacheDisplay(in:view.bounds,to:rep)
          let prefix = expanded ? "decks" : "folded"
          let path = URL(fileURLWithPath:dir).appendingPathComponent("\(prefix)-\(width)-\(n).png")
          try rep.representation(using:.png,properties:[:])?.write(to:path)
          if expanded && n == 4 && (width == 764 || width == 490) {
            let rect = CGRect(x:0,y:view.isFlipped ? view.bounds.height-297 : 0,width:view.bounds.width,height:297)
            let bar = try #require(view.bitmapImageRepForCachingDisplay(in:rect))
            view.cacheDisplay(in:rect,to:bar)
            let name = dark ? "NowPlaying" : "Compact"
            try bar.representation(using:.png,properties:[:])?.write(to:path.deletingLastPathComponent().appendingPathComponent(name+".png"))
          }
        }
      }
    }
  }
}

extension PassageTests {
  @Test func deckMetersFollowThePresentedBeatAndResetBetweenBlocks() throws {
    defer { try? FileManager.default.removeItem(at:root) }
    let songs = try library()
    var rows = parts
    rows[3].stem = "drums"
    rows[3].moves?[0].low = 0
    rows[3].moves?[0].filter = 0.2
    // A deck can leave and re-enter while another song remains the lead.
    rows.append(Part(deck:1,id:"b",start:8,end:10,cue_seconds:4,loop_beats:2))
    let score = try DeckPassage.resolve("review",.init(parts:rows),songs:songs,
      stems:{ _ in ["drums":songs["d"]!.url] })
    let run = try PassagePlayer(score)
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate:48000,channels:2))
    let block = try #require(AVAudioPCMBuffer(pcmFormat:format,frameCapacity:24000))
    var views = [DeckMonitor]()
    for _ in 0..<10 {
      let start = run.frame, lead = run.leadIndex
      try run.render(block)
      let view = run.monitor(from:start,leader:lead)
      views.append(view)
      #expect(view.channels.map(\.id) == [1,2,3,4])
      #expect(view.lead == (start < 96000 ? 1 : start < 192000 ? 2 : 3))
      #expect(view.channels[3].loopBeat == (start / 24000)%2+1)
      #expect(view.channels[3].stem == "drums")
      #expect(view.channels[3].bands.x == 0 && view.channels[3].filter == 0.2)
      #expect(view.channels[3].seconds == ((start / 24000)%2 == 0 ? 0.5 : 1))
    }
    #expect(views[0].count == 2 && views[0].channels[1].state == .waiting(0.5))
    #expect(views[0].channels[1].peak == 0 && views[0].nextLead?.seconds == 2)
    #expect(views[1].channels[1].role == .incoming && views[1].channels[1].gain == 0.2)
    #expect(views[3].count == 4 && views[3].channels.allSatisfy { $0.peak > 0 })
    #expect(views[3].nextLead?.deck == 2 && views[3].nextLead?.seconds == 0.5)
    #expect(views[4].channels[0].role == .outgoing && views[4].bar == 2)
    #expect(views[4].channels[1].gain == 1 && views[4].channels[1].seconds == 3.5)
    #expect(views[6].channels[3].peak == 0 && run.peaks[3] > 0)
    #expect(views[6].channels[0].state == .waiting(1) && views[6].channels[0].title == "b")
    #expect(views[8].channels[0].role == .layer && views[8].channels[0].peak > 0)
    #expect(views[9].nextLead == nil && views[9].channels[1].state == .finished)
    #expect(views[9].channels[1].peak == 0)
    let last = views[9]
    #expect(last.hasOutput(.init(playing:true,routeStatus:.active("Speaker"))))
    #expect(!last.hasOutput(.init(playing:false,routeStatus:.active("Speaker"))))
    #expect(!last.hasOutput(.init(playing:true,routeStatus:.connecting)))
  }

  @Test func ordinaryBlendShowsOnlyTheSoundingPairAndSeekClearsIt() throws {
    defer { try? FileManager.default.removeItem(at:root) }
    let songs = try library(), bus = MixBus()
    let out = try MixDeck(#require(songs["a"])), next = try MixDeck(#require(songs["b"]))
    bus.current = out
    bus.queued = next
    bus.scheduledPoints = .init(exit:0.5,overlap:.init(delay:0,entry:1,rate:1,seconds:4,matched:true,beats:8))
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate:48000,channels:2))
    let block = try #require(AVAudioPCMBuffer(pcmFormat:format,frameCapacity:4800))
    for _ in 0..<4 {
      try bus.render(into:block)
      #expect(bus.renderedDecks == nil)
    }
    for _ in 0..<25 { try bus.render(into:block) }
    let view = try #require(bus.renderedDecks)
    #expect(view.channels.map(\.title) == ["a","b"])
    #expect(view.channels.allSatisfy { $0.peak > 0 })
    #expect(view.channels[0].bands.x == 0 && view.channels[1].bands.x == 0)
    #expect(abs(view.channels[1].seconds-3.3) < 0.001)
    #expect(abs(view.remaining-1.7) < 0.001)
    _ = try bus.seek(to:1,on:out,rate:1)
    try bus.render(into:block)
    #expect(bus.renderedDecks == nil)
  }
}
