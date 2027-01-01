// SPDX-License-Identifier: MIT
import Foundation
import Testing
@testable import RadioBackend

struct OpeningPlacementTests {
  @Test func highScoringOffPhraseChoicesCannotExhaustTheAuditionBudget() throws {
    let grid = BeatGridMap(nominalBPM:120,downbeatBeatIndex:0,
      anchors:[.init(beat:0,time:0,confidence:1),.init(beat:1024,time:512,confidence:1)],
      confidence:1,downbeatConfidence:1)
    func pair(_ exit: Double, _ entry: Double, _ score: Double) -> MixPlanner.MusicalPlacement {
      .init(bars:32,start:exit,entry:entry,handoff:0.75,outgoingKind:.verse,incomingKind:.verse,
            style:.layeredBlend,vocals:(0,0,0),heatLift:0,score:score)
    }
    var ranked = (0..<40).map { pair(32 * Double($0 / 5),32 * Double($0 % 5) + 8,0.95) }
    ranked += [pair(12,12.5,0.91),pair(288,256,0.82)]
    var unknown = ranked
    MixHandoffRules.retainAligned(&unknown,outgoing:grid,incoming:nil)
    #expect(unknown.count == ranked.count)
    MixHandoffRules.retainAligned(&ranked,outgoing:grid,incoming:grid)
    #expect(ranked.map(\.start) == [288])
    #expect(MixHandoffRules.phraseAlignmentRejection(outgoingGrid:grid,outgoingTime:0,
      incomingGrid:grid,incomingTime:8)?.contains("4 bars") == true)
  }
}
