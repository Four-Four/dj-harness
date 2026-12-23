import CoreGraphics
import CoreText
import Foundation
import ImageIO

/// Printable US Letter. The only raster asset is the blank sheet. Pen strokes,
/// timing marks and the four-deck diagram are generated locally in PDF space.
enum SetNotebookPDF {
  static func export(_ notes: SetNotes) throws -> URL {
    let fm = FileManager.default
    let folder = try fm.url(for: .musicDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
      .appendingPathComponent(RadioIdentity.folder + " Set Notes", isDirectory: true)
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    let date = notes.set.date.ISO8601Format().prefix(10)
    let pdf = folder.appendingPathComponent("Set \(date) \(UUID().uuidString.prefix(8)).pdf")
    try write(notes, to: pdf)
    return pdf
  }

  static func pages(_ set: PlayedSet) -> [Range<Int>] {
    // Aim for 40 minutes. Balance pages and keep at most nine entries per
    // margin. A cluster of simultaneous cues may cross a page boundary.
    let n = set.cues.count
    guard n > 0 else { return [] }
    let count = min(n, max((n + 17) / 18, Int((set.duration / 2400).rounded())))
    var start = 0
    return (0..<count).map { sheet in
      let remaining = count - sheet
      let end = start + (n - start + remaining - 1) / remaining
      let range = start..<end
      start = end
      return range
    }
  }

  static func write(_ draft: SetNotes, to url: URL) throws {
    let pages = pages(draft.set)
    guard !pages.isEmpty else { throw PlayerIssue("Play a record first.") }
    let packaged = Bundle.main.resourceURL?.appendingPathComponent("SetNotes")
    let root: URL
    if let packaged, FileManager.default.fileExists(atPath: packaged.path) { root = packaged }
    else if Bundle.main.bundleURL.pathExtension == "app" {
      throw PlayerIssue("Missing notebook paper in the app.")
    } else { root = Bundle.module.bundleURL.appendingPathComponent("SetNotes") }
    let glyphs = try String(contentsOf: root.appendingPathComponent("pen.txt"), encoding: .utf8)
    var box = CGRect(x: 0, y: 0, width: 612, height: 792)
    let data = NSMutableData()
    guard let sink = CGDataConsumer(data: data), let pdf = CGContext(consumer: sink, mediaBox: &box, nil)
    else { throw PlayerIssue("Could not start the PDF.") }
    let pen = NotebookPen(pdf, glyphs: glyphs)
    var stock: [Int:CGImage] = [:]
    for (index, range) in pages.enumerated() {
      try autoreleasepool {
        let number = index % 3 + 1
        if stock[number] == nil {
          let url = root.appendingPathComponent("sheet\(number).jpg")
          if let file = CGImageSourceCreateWithURL(url as CFURL, nil) {
            stock[number] = CGImageSourceCreateImageAtIndex(file, 0, nil)
          }
        }
        guard let paper = stock[number] else { throw PlayerIssue("Missing notebook paper.") }
        pdf.beginPDFPage(nil)
        pdf.draw(paper, in: box)
        pdf.translateBy(x: 0, y: 792)
        pdf.scaleBy(x: 0.72, y: -0.72)
        pen.sheet(draft, range, index + 1, pages.count)
        pdf.endPDFPage()
      }
    }
    pdf.closePDF()
    guard let provider = CGDataProvider(data: data), let proof = CGPDFDocument(provider), proof.numberOfPages == pages.count
    else { throw PlayerIssue("Incomplete notebook.") }
    try (data as Data).write(to: url, options: [.atomic])
  }
}

private final class NotebookPen {
  typealias Point = CGPoint
  private struct Stroke {
    var nodes = [Point]()
    var corners = Set<Int>()
  }
  private struct Glyph {
    var width: Double
    var strokes: [Stroke]
  }
  private let g: CGContext
  private var alphabet = [Character:[Glyph]]()
  private let black = CGColor(red:0.08,green:0.12,blue:0.20,alpha:0.98)
  private let blue = CGColor(red:0.05,green:0.24,blue:0.67,alpha:0.98)
  private let red = CGColor(red:0.84,green:0.16,blue:0.06,alpha:0.98)
  private var seed: UInt64 = 8
  private func drift(_ size: Double) -> Double {
    seed = seed &* 6364136223846793005 &+ 1
    return (Double(seed >> 48) / 32768 - 1) * size
  }

  init(_ pdf: CGContext, glyphs: String) {
    g = pdf
    alphabet[" "] = [Glyph(width: 3.28, strokes: [])]
    for line in glyphs.split(whereSeparator: \.isNewline) {
      let fields = line.split(separator: " ", maxSplits: 2)
      guard fields.count == 3, let ch = fields[0].first, let w = Double(fields[1]) else { continue }
      let strokes = fields[2].split(separator: "|").map { path -> Stroke in
        var stroke = Stroke()
        for item in path.replacingOccurrences(of:"!",with:" ! ").split(separator:" ") {
          if item == "!" { stroke.corners.insert(stroke.nodes.count - 1); continue }
          let xy = item.split(separator:",")
          if xy.count == 2, let x = Double(xy[0]), let y = Double(xy[1]) {
            stroke.nodes.append(Point(x:x,y:y))
          }
        }
        return stroke
      }
      alphabet[ch, default: []].append(Glyph(width:w, strokes:strokes))
    }
  }

  private func line(_ points: [Point], _ ink: CGColor, _ width: Double, _ corners: Set<Int> = []) {
    guard let first = points.first else { return }
    g.setStrokeColor(ink)
    g.setLineWidth(width)
    g.move(to:first)
    for j in 1..<points.count {
      let p = points[j-1], q = points[j]
      let a = j < 2 || corners.contains(j-1) ? p : points[j-2]
      let b = j+1 == points.count || corners.contains(j) ? q : points[j+1]
      g.addCurve(to:q, control1:Point(x:p.x + (q.x-a.x)*0.175, y:p.y + (q.y-a.y)*0.175),
        control2:Point(x:q.x - (b.x-p.x)*0.175, y:q.y - (b.y-p.y)*0.175))
    }
    g.strokePath()
  }

  private func ring(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ ink: CGColor, _ width: Double = 1.5) {
    line((0...16).map { i in
      let a = Double(i)*Double.pi/8
      return Point(x:x+w*cos(a)+drift(0.7),y:y+h*sin(a)-w*cos(a)*0.08+drift(0.55))
    }, ink, width)
  }

  // Preserve spelling in scripts outside the hand-drawn alphabet.
  private func typeset(_ s: String, _ height: Double, _ width: Double, _ ink: CGColor) -> Double {
    let attributes: [NSAttributedString.Key:Any] = [
      .init(kCTFontAttributeName as String): CTFontCreateWithName("Noteworthy" as CFString, height*1.33, nil),
      .init(kCTForegroundColorAttributeName as String): ink]
    let row = CTLineCreateWithAttributedString(NSAttributedString(string:s,attributes:attributes))
    let length = CTLineGetTypographicBounds(row, nil, nil, nil)
    g.translateBy(x:0, y:height)
    g.scaleBy(x:min(1,width/max(1,length)), y:-1)
    g.textMatrix = .identity
    g.textPosition = .zero
    CTLineDraw(row, g)
    return min(length,width)
  }

  @discardableResult private func label(_ raw: String, _ x: Double, _ y: Double, _ height: Double,
                                         _ ink: CGColor, _ width: Double, tilt: Double = 0) -> Double {
    g.saveGState()
    defer { g.restoreGState() }
    g.translateBy(x:x,y:y)
    g.rotate(by:tilt)
    let s = raw.replacingOccurrences(of:"’", with:"'").replacingOccurrences(of:"–",with:"-")
    var shapes = [Glyph]()
    var length = 0.0
    for ch in s {
      guard let options = alphabet[ch] else { return typeset(s,height,width,ink) }
      let glyph = options[Int((seed &+ UInt64(shapes.count)) % UInt64(options.count))]
      length += glyph.width + 0.73
      shapes.append(glyph)
    }
    let sx = min(height/10, width/max(1,length))
    let sy = min(height/10, max(height/12, sx*1.18))
    var dx = 0.0
    for glyph in shapes {
      let lean = 0.15 + drift(0.06), rise = drift(0.55), scale = sy * (1 + drift(0.045))
      for stroke in glyph.strokes {
        let points = stroke.nodes.map { p in
          Point(x:dx + (p.x + (10-p.y)*lean + drift(0.115))*sx, y:rise + p.y*scale + drift(0.12))
        }
        line(points, ink, max(0.9, min(sy, sx*1.5)*(1.04+drift(0.10))), stroke.corners)
      }
      dx += (glyph.width + 0.73)*sx
    }
    return dx
  }

  private func dot(_ x: Double, _ y: Double, _ color: CGColor, open: Bool) {
    g.setFillColor(open ? CGColor(gray:0.98,alpha:1) : color)
    g.fillEllipse(in:.init(x:x-4,y:y-4,width:8,height:8))
    ring(x,y,4.4,4.4,color,1.55)
  }

  private func header(_ draft: SetNotes, _ page: Int, _ total: Int) {
    let width = label(draft.title,92,39,44,black,341,tilt:-0.042)
    for i in 0...1 {
      line([Point(x:90+drift(4),y:97+Double(i)*2),Point(x:93+width/2,y:91+drift(2)),
            Point(x:96+width,y:86+drift(2))],blue,1.72)
    }
    let glint = min(442, 104+width)
    for (cx, cy, radius, ink) in [(glint,42.0,10.0,blue),(glint+12,58.0,5.5,red)] {
      var star = [Point]()
      for j in 0...8 {
        let angle = Double(j)*Double.pi/4 - 0.14
        let length = j % 2 == 0 ? radius : radius*0.22
        star.append(Point(x:cx+cos(angle)*length, y:cy+sin(angle)*length*1.25))
      }
      line(star,ink,1.35,[0,2,4,6,8])
    }
    for r in stride(from: 8.0, through: 22.0, by: 3) { ring(492,61,r,r,black,0.95) }
    dot(492,61,red,open:false)
    line([Point(x:519,y:40),Point(x:522,y:54),Point(x:508,y:64)],black,2.4,[1])
    label(RadioIdentity.title,586,38,21,black,132,tilt:-0.04)
    label(draft.set.date.formatted(date:.abbreviated,time:.omitted),584,69,15,blue,145,tilt:-0.03)
    ring(776,62,31,25,black,1.9)
    label("\(page)/\(total)",755,54,17,black,43,tilt:-0.03)
  }

  func sheet(_ draft: SetNotes, _ range: Range<Int>, _ page: Int, _ total: Int) {
    g.setLineCap(.round)
    g.setLineJoin(.round)
    header(draft,page,total)
    let cues = draft.set.cues
    let start = range.lowerBound == 0 ? 0 : cues[range.lowerBound].seconds
    let end = range.upperBound == cues.count ? draft.set.duration : cues[range.upperBound].seconds
    let span = max(1, end-start)
    let minuteStep = max(1, Int(ceil(span/3600)))
    func y(_ t: Double) -> Double { 151 + 850*(t-start)/span }
    let lanes = cues.contains { $0.deck == 5 } ? 5 : 4
    func x(_ lane: Int) -> Double { 381 + Double(lane-1)*(lanes == 5 ? 29 : 38) }
    for lane in 1...lanes {
      let cx = x(lane)
      ring(cx,122,12.6,12.6,blue)
      label(String(lane),cx-4.6,115,13.5,blue,9)
      line((0...28).map { k in Point(x:cx+drift(1.3),y:150+30.5*Double(k)) },black,1.4)
      for k in 0...Int(span / Double(minuteStep*60)) {
        let cy = y(start + Double(k*minuteStep*60))
        let r = k % 5 == 0 ? 7.0 : 3.4
        line([Point(x:cx-r,y:cy+drift(1)), Point(x:cx+r,y:cy+drift(1))],black,1)
      }
      line([Point(x:cx-4,y:999),Point(x:cx,y:1006),Point(x:cx+4,y:999)],black,1.35,[1])
    }
    // Entries retain their true dot even when a group starts on one beat.
    var last = [42.0,42.0]
    for (offset,index) in range.enumerated() {
      let cue = cues[index]
      // Send close pairs to their nearest margins to avoid crossing arrows.
      let pair = index - offset % 2
      let swap = pair+1 < range.upperBound && cues[pair].deck > cues[pair+1].deck
        && y(cues[pair+1].seconds) - y(cues[pair].seconds) < 65
      let side = (offset + (swap ? 1 : 0)) % 2, left = side == 0
      let remaining = (range.count - side - 1)/2 - offset/2
      let cy = y(cue.seconds)
      let ty = min(952-Double(remaining)*95, max(150,cy,last[side]+95))
      last[side] = ty
      let cx = x(cue.deck), tx = left ? 92.0 : 560.0
      let tip = left ? 338.0 : 542.0, direction = left ? 1.0 : -1.0
      let ink = cue.layer ? red : blue
      let accent = cue.layer ? blue : red
      let highlight = cue.layer ? CGColor(red:1,green:0.35,blue:0.22,alpha:0.44)
                                : CGColor(red:1,green:0.82,blue:0,alpha:0.45)
      line([Point(x:cx-1,y:cy-2),Point(x:cx+drift(2),y:min(cy+34,1005))],highlight,8.5)
      line([Point(x:cx,y:cy), Point(x:cx+(tip-cx)*0.32,y:cy+drift(11)),
            Point(x:tip+22*direction,y:ty+drift(5)),Point(x:tip,y:ty)],ink,1.42)
      line([Point(x:tip+10*direction,y:ty-4),Point(x:tip,y:ty),
            Point(x:tip+10*direction,y:ty+4.5)],ink,1.55,[1])
      dot(cx,cy,ink,open:cue.layer)
      let time = PlayedSet.clock(cue.seconds), tw = time.count > 5 ? 62.0 : 40.0
      label(time,tx,ty-8,14.6,ink,tw,tilt:-0.058)
      if index % 3 == 0 { ring(tx+tw/2,ty,tw/2+3,11,ink,1.18) }
      let title = SetNotes.line(cue.title,limit:34) ?? "Untitled"
      let h = min(19.5, max(14, (226-tw)*1.95/Double(title.count)))
      let w = label(title,tx+tw+9,ty+8-h,h,black,226-tw,tilt:drift(0.027))
      if index % 3 == 0 {
        line([Point(x:tx+tw+8,y:ty+14), Point(x:tx+tw+11+w,y:ty+12+drift(2))],black,0.92)
      }
      label(SetNotes.line(cue.artist,limit:39) ?? "",tx+12,ty+17,16,black,224,tilt:drift(0.025))
      let foot = draft.comments[index+1] ?? cue.caption
      label(SetNotes.line(foot,limit:42) ?? "",tx+9,ty+43,14.4,accent,229,tilt:drift(0.04))
    }
    dot(106,1046,blue,open:false)
    label("lead",116,1037,13,blue,42)
    dot(177,1046,red,open:true)
    label("layer",187,1037,13,red,60)
    label("1 tick = \(minuteStep) min",314,1037,13,black,130,tilt:-0.024)
    label(PlayedSet.clock(start)+" - "+PlayedSet.clock(end),619,1037,14,black,185,tilt:-0.015)
  }
}
