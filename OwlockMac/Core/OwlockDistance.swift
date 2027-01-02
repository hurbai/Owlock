import Foundation

/// 蓝牙距离换算工具（基于 Mac mini + iPhone 15 Pro 实测拟合：TxPower@1m = -63.2 dBm, n = 3.18）
public enum OwlockDistance {
    public static func estimatedMeters(for rssi: Double) -> Double {
        let meters = pow(10.0, (-63.2 - rssi) / 31.8)
        return min(max(meters, 0.2), 15.0)
    }
}

/// 3 点中值滤波 + 自适应指数平滑，消除 2.4GHz 蓝牙单包多径跳动
public struct RSSISmoother {
    private var window: [Int] = []
    private var smoothed: Double?
    public private(set) var sampleCount: Int = 0

    public init() {}

    /// 快攻慢放滤波：靠近时快速跟进（减少走近解锁延迟），远离或静止时平稳抗抖（防止误锁屏）
    public mutating func filter(_ raw: Int) -> Int {
        sampleCount += 1
        window.append(raw)
        if window.count > 3 {
            window.removeFirst(window.count - 3)
        }
        let sorted = window.sorted()
        let median = Double(sorted[sorted.count / 2])

        if let prev = smoothed {
            // 信号明显增强（人正在走近）时直接用最新值快攻，避免被历史远距离缓存拖慢解锁
            if Double(raw) - prev >= 6.0 {
                let next = prev * 0.20 + Double(raw) * 0.80
                smoothed = next
                return Int(next.rounded())
            }
            let alpha = abs(median - prev) >= 10.0 ? 0.55 : 0.30
            let next = prev * (1.0 - alpha) + median * alpha
            smoothed = next
            return Int(next.rounded())
        } else {
            smoothed = median
            return Int(median.rounded())
        }
    }

    public mutating func reset() {
        window.removeAll()
        smoothed = nil
        sampleCount = 0
    }
}
