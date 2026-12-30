// What a failed direct connection looked like from this side. Counts only: never an address.
public struct PathReport {
  private var maps = [String: Set<String>]()
  public init() {}
  /// Reads one local candidate.
  public mutating func add(_ line: String) {
    let f = line.lowercased().split(separator: " ").map(String.init)
    guard f.count >= 12, f[7] == "srflx", f[8] == "raddr", f[10] == "rport" else { return }
    maps[f[9] + " " + f[11], default: []].insert(f[4] + " " + f[5])
  }
  /// Different public ports for one local socket: the router picks a new one per destination (symmetric NAT).
  public var varies: Bool { maps.values.contains { $0.count > 1 } }
  /// The address servers see is itself private, so another network cannot use it.
  public var inside: Bool {
    !maps.isEmpty
      && maps.values.allSatisfy { $0.allSatisfy { Self.isPrivate(String($0.split(separator: " ")[0])) } }
  }
  public static func isPrivate(_ address: String) -> Bool {
    let n = address.split(separator: ".").compactMap { UInt8($0) }
    guard n.count == 4 else { return address.hasPrefix("fc") || address.hasPrefix("fd") || address.hasPrefix("fe80") }
    return n[0] == 10 || n[0] == 127 || (n[0] == 172 && (16...31).contains(n[1]))
      || (n[0] == 192 && n[1] == 168) || (n[0] == 100 && (64...127).contains(n[1]))
      || (n[0] == 169 && n[1] == 254) || (n[0] == 198 && (18...19).contains(n[1]))
  }
}
