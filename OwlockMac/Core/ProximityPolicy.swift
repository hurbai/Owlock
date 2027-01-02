import Foundation

/// 蓝牙近场解锁与离开锁屏的纯值类型策略计算单元。
/// 封装所有阈值滞回、防循环抬高、离开空闲门槛、一键拉开与距离校准公式，便于独立单元测试。
struct ProximityPolicy: Equatable, Sendable {
    var unlockRssiThreshold: Double
    var lockRssiThreshold: Double
    var autoLockOnLeave: Bool
    var autoLockDelaySeconds: Double

    init(
        unlockRssiThreshold: Double = OwlockDefaults.unlockRssiThreshold,
        lockRssiThreshold: Double = OwlockDefaults.lockRssiThreshold,
        autoLockOnLeave: Bool = OwlockDefaults.autoLockOnLeave,
        autoLockDelaySeconds: Double = OwlockDefaults.autoLockDelaySeconds
    ) {
        self.unlockRssiThreshold = unlockRssiThreshold
        self.lockRssiThreshold = lockRssiThreshold
        self.autoLockOnLeave = autoLockOnLeave
        self.autoLockDelaySeconds = autoLockDelaySeconds
    }

    /// 无人操作自动回锁后，解除临界防循环抑制所需的连续全钥匙静默与抑制持续时长（5 分钟）
    static let unattendedSuppressionResetSilenceSeconds: TimeInterval = 300.0

    /// 判定“已真正远离”的深度离开阈值（比两根滑块中的较远者再低 6 dB）
    var deepDepartureThreshold: Double {
        min(unlockRssiThreshold, lockRssiThreshold) - 6.0
    }

    /// 锁屏后主动释放远距离弱连接（方便跨房间另一台 Mac 接管）的信号阈值
    var farWeakReleaseThreshold: Double {
        min(lockRssiThreshold - 6.0, -82.0)
    }

    /// 仅当所有绑定钥匙均连续静默 >= 5 分钟且抑制本身已生效 >= 5 分钟时，才解除无人操作防循环抑制
    /// （杜绝 30 秒蓝牙短时断连或 5 秒偶发弱包过早清空防循环保护）
    static func shouldResetUnattendedSuppression(
        continuousSilenceSeconds: TimeInterval,
        suppressedElapsedSeconds: TimeInterval
    ) -> Bool {
        continuousSilenceSeconds >= unattendedSuppressionResetSilenceSeconds
            && suppressedElapsedSeconds >= unattendedSuppressionResetSilenceSeconds
    }

    /// 走近自动亮屏瞬时命中判定（避免白等 iOS 锁屏 1.05s BLE 连接间隔，同时消除 reset 后首包边缘毛刺误触发）：
    /// 1) 有效信号明显强于阈值（>= targetRSSI + 4 dB）直接瞬时命中；或
    /// 2) 平滑器已累计至少 2 个样本，且原始信号与平滑滤波值双双达到阈值。
    static func shouldInstantHitApproach(
        rawRSSI: Int,
        filteredRSSI: Int,
        effectiveRSSI: Int,
        targetRSSI: Double,
        sampleCount: Int
    ) -> Bool {
        Double(effectiveRSSI) >= targetRSSI + 4.0
            || (sampleCount >= 2 && Double(rawRSSI) >= targetRSSI && Double(filteredRSSI) >= targetRSSI)
    }

    /// 走近无感解锁动态滞回阈值：
    /// - 若上一轮自动解锁全程无人碰键鼠即被回锁（suppressedBorderline），要求明显贴近桌边（>= max(解锁+6, 锁屏+8)）才再次自动亮屏，杜绝临界点反复亮屏；
    /// - 若锁屏后尚未确认真正深度离开（持续跌破深度离开线 3 秒或断连），临时要求超过锁屏线 +6 dB 才自动亮屏，挡住室内静态波动；
    /// - 真正离开再回来时，严格按用户设定的 unlockRssiThreshold 生效
    func effectiveApproachUnlockThreshold(
        hasConfirmedDeepDeparture: Bool,
        suppressedBorderline: Bool
    ) -> Double {
        if suppressedBorderline {
            let raised = autoLockOnLeave
                ? max(unlockRssiThreshold + 6.0, lockRssiThreshold + 8.0)
                : unlockRssiThreshold + 6.0
            return min(OwlockDefaults.maxRssiThreshold, raised)
        }
        if !hasConfirmedDeepDeparture && autoLockOnLeave && unlockRssiThreshold < lockRssiThreshold + 6.0 {
            return min(OwlockDefaults.maxRssiThreshold, lockRssiThreshold + 6.0)
        }
        return unlockRssiThreshold
    }

    /// 蓝牙不断连情况下判定“已离开桌边”的距离阈值（跌破此值后重新走近即可自动亮屏解锁）
    var effectiveApproachAwayThreshold: Double {
        if autoLockOnLeave {
            return lockRssiThreshold
        }
        return unlockRssiThreshold - 6.0
    }

    /// 自动锁屏前的最小键鼠空闲秒数：跟随离开确认时长自适应（3s/5s 档位不额外垫高，10s 档位封顶 5s），既防操作中误锁又不拖慢离开锁屏
    var requiredIdleSecondsForAutoLock: TimeInterval {
        min(autoLockDelaySeconds, 5.0)
    }

    /// 一键拉开解锁与锁屏阈值至安全间隔（默认 8 dB），优先向下调远锁屏线，撞底时再上调解锁线
    static func applyRecommendedThresholdGap(
        unlockRssi: Double,
        minGap: Double = OwlockDefaults.recommendedThresholdGap
    ) -> (unlock: Double, lock: Double) {
        let clampedUnlock = OwlockDefaults.clampRssi(unlockRssi)
        let targetLock = (clampedUnlock - minGap).rounded()
        if targetLock >= OwlockDefaults.minRssiThreshold {
            return (unlock: clampedUnlock, lock: targetLock)
        } else {
            let lock = OwlockDefaults.minRssiThreshold
            let unlock = OwlockDefaults.clampRssi(OwlockDefaults.minRssiThreshold + minGap)
            return (unlock: unlock, lock: lock)
        }
    }

    /// 就地将当前策略的解锁与锁屏阈值拉开至安全间隔（默认 8 dB）
    mutating func applyRecommendedThresholdGap(
        minGap: Double = OwlockDefaults.recommendedThresholdGap
    ) {
        let adjusted = Self.applyRecommendedThresholdGap(
            unlockRssi: unlockRssiThreshold,
            minGap: minGap
        )
        unlockRssiThreshold = adjusted.unlock
        lockRssiThreshold = adjusted.lock
    }

    /// 根据桌边采样值与远端采样值计算推荐的解锁/锁屏阈值（自动限幅并保底满足安全间隔）
    static func calibratedThresholds(nearRssi: Int, farRssi: Int) -> (unlock: Double, lock: Double) {
        let mid = Double(nearRssi + farRssi) / 2.0
        let suggestedUnlock = OwlockDefaults.clampRssi(mid + 2.0)
        let rawLock = min(
            Double(farRssi) + 2.0,
            suggestedUnlock - OwlockDefaults.recommendedThresholdGap
        )
        let suggestedLock = OwlockDefaults.clampRssi(rawLock)
        if suggestedUnlock - suggestedLock < OwlockDefaults.recommendedThresholdGap {
            return applyRecommendedThresholdGap(
                unlockRssi: suggestedUnlock,
                minGap: OwlockDefaults.recommendedThresholdGap
            )
        }
        return (unlock: suggestedUnlock, lock: suggestedLock)
    }

    /// 距离校准采样中位数计算
    static func medianSample(_ samples: [Int]) -> Int? {
        guard !samples.isEmpty else { return nil }
        let sorted = samples.sorted()
        return sorted[sorted.count / 2]
    }
}
