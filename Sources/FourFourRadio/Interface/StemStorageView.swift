import SwiftUI

struct StemStorage: Sendable {
  var used: Int64
  var whole = [String:Int]()
  var extracts = [String:Int]()
  var names: [String] { Set(whole.keys).union(extracts.keys).sorted() }

  static func inspect(_ root: URL = StemSet.folder) throws -> Self {
    var result = Self(used:try StemBudget.used(root))
    guard let files = FileManager.default.enumerator(at:root,includingPropertiesForKeys:[.fileSizeKey],
                                                     options:.skipsHiddenFiles) else { return result }
    for case let url as URL in files where url.lastPathComponent == "set.json" {
      try Task.checkCancellation()
      let folder = url.deletingLastPathComponent()
      guard let size = RadioAnalysisCache.FileVersion(url,followLinks:false)?.size, size < 4096,
            let data = try? Data(contentsOf:url), let spec = try? JSONDecoder().decode(StemSet.self,from:data),
            folder.lastPathComponent == spec.key,
            spec.model.parts.allSatisfy({ part in
              (RadioAnalysisCache.FileVersion(folder.appendingPathComponent(part + ".wav"),followLinks:false)?.size ?? 0) > 0
            }) else { continue }
      if spec.start == nil { result.whole[spec.name,default:0] += 1 }
      else { result.extracts[spec.name,default:0] += 1 }
    }
    return result
  }
}

struct StemStorageView: View {
  let allowance: StemAllowance
  @AppStorage private var minutes: Int

  init(defaults: UserDefaults, allowance: StemAllowance) {
    self.allowance = allowance
    _minutes = AppStorage(wrappedValue:StemAllowance.defaultMinutes,StemAllowance.key,store:defaults)
  }

  @State private var cacheGB = StemBudget.selectedGB()
  @State private var storageError = false
  @State private var expanded = false
  @State private var request = UUID()
  @State private var summary: StemStorage?
  @State private var loading = false

  var body: some View {
    DisclosureGroup(isExpanded:$expanded) {
      if expanded {
        VStack(alignment:.leading,spacing:7) {
          Picker("Local separation per hour",selection:$minutes) {
            ForEach(StemAllowance.choices,id:\.self) { n in
              Text(n == 0 ? "Off" : "\(n) min").tag(n)
            }
          }.fixedSize()
          TimelineView(.periodic(from:.now,by:5)) { context in
            let left = Int(allowance.remaining(context.date))
            Text("Worker time remaining \(left/60)m \(left%60)s. Cached stems stay available. The model budget and Stem Upgrade are separate.")
              .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
          }
          Divider()
          Picker("Stem cache limit",selection:Binding(get:{ cacheGB },set:{ value in
            do {
              try StemBudget.setGB(value)
              cacheGB = value
              storageError = false
              request = UUID()
            } catch { storageError = true }
          })) {
            ForEach(StemBudget.choices,id:\.self) { n in Text("\(n) GB").tag(n) }
          }.fixedSize()
          if storageError { Text("Could not save the cache limit.").foregroundStyle(.red) }
          if let summary {
            let limit = Int64(cacheGB)*StemBudget.gigabyte
            Text("The player makes room for upcoming tracks by removing the least recently used stems. Playing, queued and saved arrangements stay protected.")
              .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            ProgressView(value:min(1,Double(summary.used)/Double(limit)))
            HStack {
              Text(String(format:"%.1f of %.0f GB",Double(summary.used)/1e9,Double(limit)/1e9))
              Spacer()
              Button { request = UUID() } label: { Label("Refresh",systemImage:"arrow.clockwise") }
                .disabled(loading)
            }
            if !summary.names.isEmpty {
              Grid(alignment:.trailing,horizontalSpacing:22,verticalSpacing:5) {
                GridRow {
                  Text("Separator").gridColumnAlignment(.leading)
                  Text("Full tracks")
                  Text("Excerpts")
                }.foregroundStyle(.secondary)
                ForEach(summary.names,id:\.self) { name in
                  GridRow {
                    Text(name)
                    Text("\(summary.whole[name,default:0])")
                    Text("\(summary.extracts[name,default:0])")
                  }
                }
              }
            }
            Text("Includes optional separators only. Original Demucs files use separate storage.")
              .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
          } else if loading {
            ProgressView("Checking local files…").controlSize(.small)
          } else {
            Button("Retry storage check") { request = UUID() }
          }
        }.font(.callout).monospacedDigit().padding(.vertical,6)
          .task(id:request) {
            cacheGB = StemBudget.selectedGB()
            loading = true
            let check = Task.detached(priority:.utility) { try StemStorage.inspect() }
            let result = try? await withTaskCancellationHandler(operation:{ try await check.value },onCancel:{ check.cancel() })
            guard !Task.isCancelled else { return }
            summary = result
            loading = false
          }
      }
    } label: {
      Label("Stem processing and storage",systemImage:"internaldrive").fontWeight(.medium)
    }
  }
}
