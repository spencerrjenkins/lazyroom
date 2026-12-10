import Foundation
import os

/// Spreads work over every core. Built on `concurrentPerform` (GCD's own worker pool), because it
/// already knows how many performance and efficiency cores this Mac has and what they're doing.
///
/// Two rules keep it from being slower than a plain loop:
///  - Jobs are chunks, not items: waking a core costs a few microseconds, so `grain` says how many
///    items make a worthwhile job. Too few items for two jobs run right here, on this thread.
///  - There are about three chunks per core, so fast cores that finish early take more of them
///    instead of waiting for the slow ones.
enum Par {
    static let cores = max(1, ProcessInfo.processInfo.activeProcessorCount)
    /// Benchmarks and tests compare against this.
    static var forceSerial = false

    /// `body` gets each chunk once, possibly from several threads at the same time.
    static func chunks(_ n: Int, grain: Int, _ body: (_ chunk: Int, _ range: Range<Int>) -> Void) {
        guard n > 0 else { return }
        let count = chunkCount(n, grain: grain)
        if count == 1 { body(0, 0..<n); return }
        DispatchQueue.concurrentPerform(iterations: count) { k in
            body(k, (n * k / count)..<(n * (k + 1) / count))
        }
    }

    static func chunkCount(_ n: Int, grain: Int) -> Int {
        forceSerial ? 1 : max(1, min(cores * 3, n / max(grain, 1)))
    }

    /// Results come back in order, whichever core made them.
    static func map<T>(_ n: Int, grain: Int = 1, _ body: (Int) -> T) -> [T] {
        guard n > 0 else { return [] }
        return [T](unsafeUninitializedCapacity: n) { buf, filled in
            let base = UnsafeSendableBox(buf.baseAddress!)
            chunks(n, grain: grain) { _, r in
                for i in r { (base.value + i).initialize(to: body(i)) }
            }
            filled = n
        }
    }
}

struct UnsafeSendableBox<T>: @unchecked Sendable {
    let value: T
    init(_ v: T) { value = v }
}

/// A value several threads touch.
final class Locked<T>: @unchecked Sendable {
    private var value: T
    private let lock = OSAllocatedUnfairLock()
    init(_ v: T) { value = v }
    func with<R>(_ body: (inout T) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}

/// While you're in a house, macOS must not put the game on a diet: App Nap would slow the host's
/// timers to a crawl the moment its window is covered, for everyone connected to it.
enum PowerClaim {
    private static var token: NSObjectProtocol?

    static func hold() {
        guard token == nil else { return }
        token = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical], reason: "Playing LazyRoom")
    }

    static func release() {
        if let t = token { ProcessInfo.processInfo.endActivity(t) }
        token = nil
    }
}

/// Two ways to do the same job: keeps timing both and uses whichever is faster on this Mac,
/// for this much work, right now.
struct FasterPath {
    private var costA: Double?
    private var costB: Double?
    private var sinceProbe = 0

    /// true = use B this time.
    mutating func pickB() -> Bool {
        guard let a = costA else { return false }
        guard let b = costB else { return true }
        sinceProbe += 1
        if sinceProbe >= 150 { sinceProbe = 0; return b >= a }   // look again: the load may have changed
        return b < a
    }

    mutating func record(usedB: Bool, secondsPerItem t: Double) {
        if usedB { costB = costB.map { $0 * 0.8 + t * 0.2 } ?? t } else { costA = costA.map { $0 * 0.8 + t * 0.2 } ?? t }
    }
}
