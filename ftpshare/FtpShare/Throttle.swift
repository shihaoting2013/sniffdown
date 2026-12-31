import Foundation

/// 简易令牌式限速：按字节数预约发送时间，0 表示不限速
final class Throttle {
    private let rate: Int64   // 字节/秒
    private let lock = NSLock()
    private var next: UInt64 = 0

    init(rateKBps: Int) {
        rate = Int64(max(0, rateKBps)) * 1024
    }

    var enabled: Bool { rate > 0 }

    /// 返回需要等待的纳秒数
    private func reserve(_ bytes: Int) -> UInt64 {
        guard rate > 0, bytes > 0 else { return 0 }
        lock.lock()
        defer { lock.unlock() }
        let now = DispatchTime.now().uptimeNanoseconds
        let base = max(now, next)
        let cost = UInt64(Double(bytes) / Double(rate) * 1_000_000_000)
        next = base + cost
        let wait = next > now ? next - now : 0
        // 别让等待无限堆积（上限 2 秒）
        return min(wait, 2_000_000_000)
    }

    func sleepSync(_ bytes: Int) {
        let wait = reserve(bytes)
        if wait > 0 { Thread.sleep(forTimeInterval: Double(wait) / 1_000_000_000) }
    }

    func sleepAsync(_ bytes: Int) async {
        let wait = reserve(bytes)
        if wait > 0 { try? await Task.sleep(nanoseconds: wait) }
    }
}
