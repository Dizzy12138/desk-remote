public enum Discovery {
  public static func servers(local: Bool, lab: Bool) -> [String] {
    guard !local else { return [] }
    let standard = ["stun:stun.l.google.com:19302", "stun:stun.cloudflare.com:3478"]
    guard lab else { return standard }
    // Some TUN resolvers return synthetic 198.18/15 addresses. Keep a numeric
    // STUN endpoint on the same test gateway. HTTPS still uses the DNS name.
    return ["stun:183.195.251.174:44206", "stun:desk2-test.dizzyma.com:44206"] + standard
  }
}
