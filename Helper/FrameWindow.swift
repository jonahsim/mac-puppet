import Foundation

/// How many encoded frames may wait for the phone's acknowledgement.
///
/// The frame rate is capped at `limit` per round trip, so a slow route (500 ms
/// over a cellular relay) needs more than 3 in flight. More than that only
/// queues pictures, and the first keyframe of a connection is slow, so it
/// starts at the minimum, grows only while latency stays at its floor and
/// only once a frame has waited for room, and shrinks when latency rises.
struct FrameWindow {
    static let minimum = 3
    static let maximum = 32

    /// Frames allowed in flight now.
    private(set) var limit: Int
    /// Milliseconds: the best estimate of capture-to-ack with nothing queued.
    private(set) var floor: Double?
    /// Capture frames per second.
    var rate: Double = 30
    let isFixed: Bool

    private var floorSeen = 0.0
    /// The least latency of frames sent alone since the floor last held.
    private var quietLeast: Double?
    private var quietCount = 0
    private var samples = 0
    private var lastCut = -Double.infinity
    private var credit = 0
    /// Since the last cut or restart. Clearing it on each growth too would
    /// slow growth to one frame per round trip: a new slot takes the next
    /// capture at once, so nothing waits again until that round trip's acks
    /// are all in.
    private var hasWaited = false

    /// `fixed`: the limit never changes.
    init(fixed: Int? = nil) {
        limit = fixed ?? Self.minimum
        isFixed = fixed != nil
    }

    /// A captured frame had to wait because the window was full.
    mutating func waited() {
        hasWaited = true
    }

    /// `latency` in ms; `alone`: sent with nothing else unacknowledged and not
    /// a keyframe; `now` in monotonic seconds.
    mutating func acked(latency: Double, alone: Bool, now: Double) {
        trackFloor(latency, alone: alone, now: now)
        guard !isFixed, let floor else { return }
        samples += 1
        let target = min(max(Int((rate * floor / 1000).rounded(.up)) + 2, Self.minimum), Self.maximum)
        if latency > floor * 1.5 + 40 {
            if now - lastCut >= latency / 1000 {
                limit = max(Self.minimum, limit * 2 / 3)
                lastCut = now
                credit = 0
                hasWaited = false
            }
        } else if latency <= floor * 1.25 + 20, hasWaited, samples >= 8, limit < target {
            credit += 1
            if credit >= 2 {
                limit += 1
                credit = 0
            }
        }
        if limit > target { limit = target }
    }

    /// A new encoder, which starts with a keyframe. The route is unchanged.
    mutating func restart() {
        guard !isFixed else { return }
        limit = Self.minimum
        credit = 0
        hasWaited = false
    }

    /// Frames sent alone let the floor follow a route that got slower, without
    /// creeping up on a congested link, where frames are never alone.
    private mutating func trackFloor(_ latency: Double, alone: Bool, now: Double) {
        if floor == nil || latency < floor! {
            floor = latency
            holds(now)
        } else if latency <= floor! * 1.1 + 5 {
            holds(now)
        } else if alone {
            quietLeast = min(quietLeast ?? latency, latency)
            quietCount += 1
            if now - floorSeen >= 20, quietCount >= 5, let quietLeast {
                floor = quietLeast
                holds(now)
            }
        }
    }

    private mutating func holds(_ now: Double) {
        floorSeen = now
        quietLeast = nil
        quietCount = 0
    }
}
