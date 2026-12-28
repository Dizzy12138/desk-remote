public enum Discovery {
  public static func servers(local: Bool, lab: Bool, assigned: String? = nil) -> [String] {
    guard !local else { return [] }
    // Chosen by the coordination service. Anything but plain STUN (for example TURN) is ignored.
    let own = (assigned ?? "").split(separator: ",").map(String.init).filter { $0.hasPrefix("stun:") }
    let standard = Array(own.prefix(4)) + ["stun:stun.l.google.com:19302", "stun:stun.cloudflare.com:3478"]
    guard lab else { return standard }
    // Some TUN resolvers return synthetic 198.18/15 addresses. Keep a numeric
    // STUN endpoint on the same test gateway. HTTPS still uses the DNS name.
    return ["stun:183.195.251.174:44206", "stun:desk2-test.dizzyma.com:44206"] + standard
  }
}
