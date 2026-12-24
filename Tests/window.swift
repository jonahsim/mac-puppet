// Simulates ScreenStream's sending against FrameWindow, in 1 ms steps: only
// the newest captured frame waits, frames are sent while fewer than `limit`
// are unacknowledged, pass through a serial link taking `service` ms each, and
// are acknowledged in order a round trip later.

import Foundation

var failures = 0

func check(_ condition: Bool, _ message: String) {
    print((condition ? "ok    " : "FAIL  ") + message)
    if !condition { failures += 1 }
}

final class Link {
    var window: FrameWindow
    var roundTrip = 0.0
    var service = 0.0
    /// Added to acknowledgements arriving before `spikeUntil`.
    var spike = 0.0, spikeUntil = -1.0
    var rate = 30.0 { didSet { window.rate = rate } }

    private(set) var now = 0.0
    private var nextCapture = 0.0
    private var latest: Double?
    private var inFlight: [(captured: Double, ack: Double, alone: Bool)] = []
    private var lastDeparture = 0.0, lastAck = 0.0
    private var first = true
    /// Capture time and ack time of each acknowledged frame.
    private(set) var delivered: [(captured: Double, ack: Double)] = []
    private(set) var limits: [Int] = []

    init(_ window: FrameWindow) { self.window = window }

    func run(_ milliseconds: Double) {
        let end = now + milliseconds
        while now < end {
            while let frame = inFlight.first, frame.ack <= now {
                inFlight.removeFirst()
                delivered.append((frame.captured, now))
                window.acked(latency: now - frame.captured, alone: frame.alone, now: now / 1000)
                pump()
            }
            if now >= nextCapture {
                nextCapture += 1000 / rate
                latest = now
                pump()
            }
            limits.append(window.limit)
            now += 1
        }
    }

    private func pump() {
        guard let captured = latest else { return }
        guard inFlight.count < window.limit else { return window.waited() }
        latest = nil
        let departure = max(lastDeparture, now) + service
        lastDeparture = departure
        var ack = departure + roundTrip
        if ack < spikeUntil { ack += spike }
        ack = max(ack, lastAck)
        lastAck = ack
        inFlight.append((captured, ack, inFlight.isEmpty && !first))
        first = false
    }

    /// Frames acknowledged per second over the last `milliseconds`.
    func deliveredRate(last milliseconds: Double) -> Double {
        Double(delivered.filter { $0.ack >= now - milliseconds }.count) * 1000 / milliseconds
    }

    func latencies(since time: Double) -> [Double] {
        delivered.filter { $0.ack >= time }.map { $0.ack - $0.captured }
    }
}

// Fast link: behaves as the fixed window of 3 did.
do {
    let link = Link(FrameWindow())
    link.roundTrip = 10; link.service = 1
    link.run(30_000)
    check(link.limits.allSatisfy { $0 == 3 }, "fast link: limit stays 3 (max \(link.limits.max()!))")
}

// Slow uncongested link.
func settledSlowLink() -> Link {
    let link = Link(FrameWindow())
    link.roundTrip = 500; link.service = 1
    link.run(6000)
    return link
}
do {
    let link = settledSlowLink()
    check(link.limits.first == 3, "slow link: starts at 3")
    let rate = link.deliveredRate(last: 1000)
    check(rate >= 25, "slow link: \(rate) fps delivered after 6 s")
    check((15...19).contains(link.window.limit), "slow link: limit \(link.window.limit) after 6 s")
    link.run(10_000)
    let floor = link.window.floor!
    let worst = link.latencies(since: 8000).max()!
    check(worst <= floor * 1.25 + 20, "slow link: worst settled latency \(worst) ms, floor \(floor)")
    link.rate = 60
    link.run(10_000)
    let fast = link.deliveredRate(last: 2000)
    check(link.window.limit <= 32 && fast >= 50,
          "slow link at 60 fps: limit \(link.window.limit), \(fast) fps delivered")
}

// Starved link: 10 frames/s get through, 30 are captured.
do {
    let link = Link(FrameWindow())
    link.roundTrip = 50; link.service = 100
    link.run(1000)
    let early = link.window.floor!
    link.run(179_000)
    check(link.limits.max()! <= 4, "starved link: limit at most \(link.limits.max()!)")
    check(link.window.limit == 3, "starved link: ends at \(link.window.limit)")
    check(link.window.floor! <= early, "starved link: floor \(early) → \(link.window.floor!)")
}

// A 2 s stall adding 1500 ms.
do {
    let link = settledSlowLink()
    link.run(4000)
    let before = link.window.limit
    let start = link.now
    link.spike = 1500; link.spikeUntil = start + 2000
    let ended = start + 2000
    link.run(11_500)
    let after = link.limits[Int(start)...]
    let lowest = after.min()!
    check(lowest < before, "spike: limit \(before) → \(lowest)")
    let bottom = after.lastIndex(of: lowest)!
    let recovered = link.limits[bottom...].firstIndex { $0 >= 15 }.map { Double($0) - ended }
    check(recovered.map { $0 <= 6000 } ?? false,
          "spike: back to 15 within \(recovered.map { "\(Int($0)) ms" } ?? "never") after it ended")
}

// The route gets slower mid-connection; the screen is busy 3 s, idle 3 s.
do {
    let link = Link(FrameWindow())
    link.roundTrip = 20; link.service = 1
    func screen(_ seconds: Int) {
        for second in stride(from: 0, to: seconds, by: 3) {
            link.rate = (second / 3) % 2 == 0 ? 30 : 2
            link.run(3000)
        }
    }
    screen(30)
    let fastFloor = link.window.floor!
    link.roundTrip = 400
    let switched = Int(link.now)
    screen(60)
    let floor = link.window.floor!
    check(abs(floor - 400) <= 40, "slower route: floor \(fastFloor) → \(floor)")
    check(link.limits[switched...].max()! > 8, "slower route: limit reaches \(link.limits[switched...].max()!)")
}

// restart() and a fixed window.
do {
    let link = settledSlowLink()
    let floor = link.window.floor
    link.window.restart()
    check(link.window.limit == 3 && link.window.floor == floor, "restart: limit 3, floor kept")

    var fixed = [Link(FrameWindow(fixed: 16)), Link(FrameWindow(fixed: 16)), Link(FrameWindow(fixed: 16))]
    fixed[0].roundTrip = 10; fixed[0].service = 1
    fixed[1].roundTrip = 500; fixed[1].service = 1
    fixed[2].roundTrip = 50; fixed[2].service = 100
    for link in fixed { link.run(20_000) }
    fixed[1].spike = 1500; fixed[1].spikeUntil = fixed[1].now + 2000
    fixed[1].rate = 60
    fixed[1].run(10_000)
    fixed[1].window.restart()
    check(fixed.allSatisfy { $0.limits.allSatisfy { $0 == 16 } && $0.window.limit == 16 }, "fixed 16 stays 16")
    fixed = []
}

if failures > 0 {
    print("\(failures) failed")
    exit(1)
}
print("All passed")
