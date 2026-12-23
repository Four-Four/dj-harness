import Foundation
@testable import FourFourRadio

extension RadioLineup {
  static func fixture(_ host: String = "Sam Divine", guests: [String] = ["Above & Beyond", "Annie Mac", "Guest D"]) -> Self {
    Self(presenter: .init(name: host, specialty: "Night radio"),
         guests: guests.map { .init(name: $0, specialty: "Local scenes") })
  }
}
