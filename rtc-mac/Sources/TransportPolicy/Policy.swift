import CoreGraphics
import Foundation

public enum Direct {
  // Accept UDP candidates only. No SDP with embedded candidates bypasses this check.
  public static func accepts(_ line: String) -> Bool {
    let fields = line.lowercased().split(separator: " ")
    return !line.contains("\n") && !line.contains("\r") && fields.count >= 8
      && fields[0].hasPrefix("candidate:") && fields[2] == "udp"
      && fields[6] == "typ" && ["host", "srflx", "prflx"].contains(fields[7])
  }
}

// GCC handles short-term pacing. Adapt only its ceiling, with slow recovery after congestion.
public struct Ceiling {
  public private(set) var bps = 8_000_000
  private var clean = 0
  private var cooldown = 0
  private let maximum: Int
  public init(ultra: Bool = false) {
    maximum = ultra ? 48_000_000 : 16_000_000
    if ultra { bps = 24_000_000 }
  }
  public mutating func sample(loss: Double, rtt: Double, available: Double?) -> Int? {
    guard (0...1).contains(loss), rtt.isFinite, rtt >= 0 else { return nil }
    let old = bps
    cooldown = max(0, cooldown - 1)
    if loss >= 0.03 || rtt > 0.25 {
      clean = 0
      if cooldown == 0 {
        bps = max(1_500_000, Int(Double(bps) * (loss >= 0.10 ? 0.55 : 0.8)))
        cooldown = 3
      }
    } else if loss < 0.01 && rtt < 0.15 {
      clean += 1
      if clean >= 5 {
        let room = min(Double(maximum), max(0, (available ?? Double(maximum)) * 1.1))
        bps = max(old, min(Int(room), old + 500_000))
        clean = 0
      }
    } else {
      clean = 0
    }
    return bps == old ? nil : bps
  }
}

public enum Quality: Int, CaseIterable {
  case auto, hd, fullHD, ultra
  public var height: Int { self == .ultra ? 2160 : self == .hd ? 720 : 1080 }
  public var title: String { ["自动", "720p", "1080p", "4K"][rawValue] }
}

// Wait for sustained headroom before increasing resolution. A missing estimate is neutral.
public struct Resolution {
  public private(set) var current = Quality.fullHD
  private var votes = 0
  public init() {}
  public mutating func choose(_ quality: Quality) {
    votes = 0
    current = quality == .auto ? .fullHD : quality
  }
  public mutating func update(_ bps: Double?) -> Bool {
    guard let bps, bps.isFinite, bps > 0 else {
      votes = 0
      return false
    }
    if current == .fullHD && bps < 3_000_000 {
      votes += 1
    } else if current == .hd && bps > 6_000_000 {
      votes += 1
    } else {
      votes = 0
    }
    guard votes >= (current == .hd ? 8 : 3) else { return false }
    current = current == .hd ? .fullHD : .hd
    votes = 0
    return true
  }
}

// macOS does not count clicks for posted events, so without this a remote double-click opens nothing.
public struct Clicks {
  public private(set) var count = 1
  private var button = -1
  private var point = CGPoint.zero
  private var time = -Double.infinity
  public init() {}
  public mutating func press(_ code: Int, at p: CGPoint, time now: Double, interval: Double) -> Int {
    let repeated =
      code == button && now - time <= interval && hypot(p.x - point.x, p.y - point.y) <= 5
    count = repeated ? count + 1 : 1
    button = code
    point = p
    time = now
    return count
  }
}

public enum Geometry {
  public static func pointer(_ x: Double, _ y: Double, in rect: CGRect, aspect: Double) -> CGPoint?
  {
    guard (0...1).contains(x), (0...1).contains(y), !rect.isEmpty, aspect > 0 else { return nil }
    let height = max(rect.height, rect.width / aspect)
    let point = CGPoint(
      x: rect.midX + (x - 0.5) * aspect * height,
      y: rect.midY + (y - 0.5) * height)
    return rect.contains(point) ? point : nil
  }
}
