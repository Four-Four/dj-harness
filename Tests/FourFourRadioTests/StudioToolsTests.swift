import AVFoundation
import Testing
@testable import FourFourRadio

struct StudioToolsTests {
  let fx = PassageTests()
  typealias Part = PassageDraft.Part
  typealias Move = PassageDraft.Move
  typealias Stereo = SIMD2<Float>

  @Test func delayColoursRecirculationAndRespondsAfterTheSendCloses() throws {
    func response(_ filter: Float, live: Bool, stop: Bool = false) -> [Float] {
      let moves: [DubMove] = live ? [] : [.init(beat:0.0625,feedback:stop ? 0 : 0.9,feedback_filter:filter)]
      let fx = ChannelEffects(echoBeats:0.25,feedback:0.6,decay:nil,echo:true,reverb:false,beat:0.5,moves:moves)
      var x = [Float]()
      for i in 0..<25000 {
        if i == 3000 && live {
          fx.shape(.init(passage:"dub",feedback:stop ? 0 : 0.9,feedback_filter:filter,beats:0.0625),at:0.125)
        }
        let src = i < 480 ? Float(0.1*sin(Double(i)*0.8)) : 0
        let output = fx.sample(.init(src,0),sends:.init(i < 480 ? 1 : 0,0),remaining:30000-i,at:Double(i)/24000)
        x.append(output.x)
      }
      return x
    }
    let open = response(0,live:false)
    let dark = response(-0.9,live:false)
    let edited = response(-0.9,live:true)
    let cut = response(0,live:true,stop:true)
    #expect(open[6000..<6500].elementsEqual(dark[6000..<6500]))
    #expect(open[6000..<6500].max()! > 0.02)
    #expect(open[12000..<12500].max()! > 0.01)
    #expect(dark[12000..<12500].max()! < open[12000..<12500].max()!*0.2)
    #expect(cut[12000..<12500].max()! < 0.00001)
    #expect(zip(dark,edited).allSatisfy { abs($0-$1) < 0.000001 })
  }

  @Test func kickFollowerRecoversAndVocalKeyHoldsThroughShortGaps() throws {
    func trace(_ band: String, _ hz: Double, length: Int) -> [Float] {
      let key = Sidechain(.init(source:2,band:band,depth_db:6,hold_ms:80,release_ms:100))
      return (0..<48000).map { i in
        let x = i < length ? Float(0.2*sin(Double(i)*2*Double.pi*hz/48000)) : 0
        return key.follow(.init(x,-x))
      }
    }
    let hit = trace("kick",75,length:2400)
    #expect(hit[950] < 0.53 && hit[950] > 0.49)
    #expect(hit[4800] < 0.55 && hit[18000] > 0.99)
    #expect(trace("kick",3600,length:24000).min()! > 0.99)
    #expect(trace("kick",75,length:36000)[32000] > 0.99)
    let vocal = trace("full",850,length:24000)
    #expect(vocal[23000] < 0.53 && vocal[27000] < 0.53 && vocal[45000] > 0.99)
  }

  @Test func pairDuckingIsIndependentOfTargetPositionAndReleases() {
    for target in [TransitionFX.Channel.outgoing,.incoming] {
      let trigger = target == .outgoing ? 2 : 1
      let controls = TransitionFX(channel:target,moves:[.init(at:0)],duck:.init(source:trigger,depth_db:6))
      let p = Overlap(delay:0,entry:0,rate:1,seconds:1,matched:true,beats:2,fx:[controls])
      let unit = TransitionEffects(p)
      var lowest: Float = 1, last: Float = 0, unchanged = true
      for i in 0..<48000 {
        let drum = Stereo(repeating:i < 3300 ? Float(0.2*sin(Double(i)*0.009)) : 0)
        let pad = Stereo(repeating:0.2)
        var a = trigger == 1 ? drum : pad, b = trigger == 2 ? drum : pad, c = Stereo.zero
        unit.process(&a,&b,&c,t:Double(i)/48000,frame:i,remaining:48000-i)
        if (trigger == 1 ? a : b) != drum { unchanged = false }
        last = trigger == 1 ? b.x : a.x
        lowest = min(lowest,last)
      }
      #expect(unchanged && lowest > 0.098 && lowest < 0.11 && last == 0.2)
    }
  }

  @Test func pairSettingsRoundTripAndBadRoutingIsRejected() throws {
    let moves: [Object] = [["at":0,"echo":0.7],["at":0.2,"echo":0],["at":0.8,"feedback":0.92,"feedback_filter":0.5]]
    let row: Object = ["channel":"outgoing","duck":["source":2],"moves":moves]
    let parsed = try TransitionFX.parse([row],loop:false)
    #expect(try TransitionFX.parse(parsed.map(\.object),loop:false) == parsed)
    for bad: Object in [["source":1],["source":3],["source":2,"depth_db":20],["source":2,"band":"unknown"]] {
      var wrong = row
      wrong["duck"] = bad
      #expect(throws:PlayerIssue.self) { try TransitionFX.parse([wrong],loop:false) }
    }
    var draft = PassageDraft(parts:fx.parts)
    draft.parts[0].duck = .init(source:5)
    #expect(throws:PlayerIssue.self) { try draft.validate() }
    draft.parts[0].duck = .init(source:2)
    try draft.validate()
    draft.parts[0].deck = 5
    #expect(throws:PlayerIssue.self) { try draft.validate() }
  }

  @Test func independentPadsUsePlayedAccentsAndTradeHitsByCycle() throws {
    defer { try? FileManager.default.removeItem(at:fx.root) }
    let song = try fx.tone("source",400)
    let cut = try RadioSample.read(song,name:"Rhythm",stem:nil,start:0,seconds:2)
    var frames = Array(repeating:Stereo.zero,count:96000)
    for (i,level) in [(0,1.0),(7008,0.3),(24288,0.75),(47328,0.4)] {
      for j in 0..<960 { frames[i+j] = Stereo(repeating:Float(level*sin(Double(j)*0.5))) }
    }
    let groove = RadioSample(cut:cut.cut,frames:frames,peak:1,duration:2)
    let hits = try groove.measureGroove(bpm:120).hits
    try #require(hits.count == 4)
    #expect(abs(hits[1].beat-0.292) < 0.005 && abs(hits[2].beat-1.012) < 0.005)
    #expect(hits[1].velocity! < hits[2].velocity! && hits[2].velocity! < hits[0].velocity!)
    let gated = hits.map { h in var step = h; step.gate = 0.125; return step }
    let rhythm = try SampleSequence(cut,pattern:.init(key:"k",hits:gated),start:0,end:4,beat:0.5)
    let copy = (0..<48000).map { rhythm.sample($0).x }
    #expect(copy[7007] == 0 && copy[7010] != 0)
    let a = SamplePattern(key:"k",hits:[.init(beat:0,gate:1,note:"Bb3",until_cycle:1)],repeat_beats:2,root:"C4")
    let b = SamplePattern(key:"k",hits:[.init(beat:0,note:"F#4",from_cycle:1)],repeat_beats:2,root:"C4")
    #expect(a.pitch(a.steps[0]) == -2 && b.pitch(b.steps[0]) == 6)
    let one = try SampleSequence(cut,pattern:a,start:0,end:4,beat:0.5)
    let two = try SampleSequence(cut,pattern:b,start:0,end:4,beat:0.5)
    #expect(one.sample(200).x != 0 && two.sample(200).x == 0)
    #expect(one.sample(48200).x == 0 && two.sample(48200).x != 0)
    #expect(two.display(from:48100,through:48200).pitch == 6)
    #expect(throws:PlayerIssue.self) { try SamplePattern(key:"k",hits:[.init(beat:0,note:"D8")],root:"C4").validate(length:4) }
  }
}
