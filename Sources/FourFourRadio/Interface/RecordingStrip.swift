import SwiftUI

/// The rail spans the whole recording. Blue ticks mark lead changes.
struct RecordingStrip: View {
  let scan: RecordingScan
  let duration: Double
  let handovers: [PerformanceLog.Show.Change]
  let position: Double
  let accent: Color
  let seek: (Double) -> Void

  var body: some View {
    GeometryReader { geo in
      Canvas { context,size in
        let columns = max(1,Int(size.width/2))
        let values = scan.envelope
        guard !values.isEmpty, duration > 0 else { return }
        let center = size.height*0.5
        for i in 0..<columns {
          let lo = i*values.count/columns
          let hi = max(lo+1,(i+1)*values.count/columns)
          guard let level = values[lo..<hi].max(), level > 0 else { continue }
          let height = max(1,pow(Double(level)/255,2)*size.height)
          let color = Double(i)/Double(columns) <= position/duration ? accent : Color.secondary
          context.fill(Path(CGRect(x:Double(i*2),y:center-height/2,width:1.5,height:height)),
                       with:.color(color.opacity(0.64)))
        }
        func tick(_ time:Double, _ y:Double, _ height:Double, _ color:Color, width:Double = 1.5) {
          context.fill(Path(CGRect(x:min(size.width-width,size.width*time/duration),y:y,width:width,height:height)),
                       with:.color(color))
        }
        for point in handovers { tick(point.time,0,7,accent) }
        for note in scan.changes { tick(note.time,size.height-5,5,.orange,width:2) }
        tick(position,0,size.height,.primary,width:2)
      }
      .contentShape(Rectangle())
      .gesture(DragGesture(minimumDistance:0).onChanged { event in
        seek(max(0,min(1,event.location.x/max(1,geo.size.width)))*duration)
      })
    }.frame(height:46)
      .help("Track level across the set. Lead changes are above. Level and bass changes are below. Drag to seek.")
      .accessibilityLabel("Set level overview")
      .accessibilityValue(radioTime(position))
      .accessibilityAdjustableAction { direction in seek(position + (direction == .increment ? 5 : -5)) }
  }
}
