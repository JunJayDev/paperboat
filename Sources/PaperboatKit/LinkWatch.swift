import Foundation

/// Watches how pictures get through to one client, and says a few times a
/// second whether the link keeps up and how much it delivers. `RateControl`
/// makes a bit rate of that.
///
/// A client that sends receipts (`ClientMessage.videoReceived`) is judged by
/// them alone: they say what is really on its way and at what pace it
/// arrives, and both ends of every delay are times on this Mac's clock.
/// An older one is judged by the bytes the network stack has not taken yet,
/// which leaves out what waits in the socket, and by the delay the client
/// reports, which rests on its estimate of this Mac's clock.
///
/// Either way the link counts as congested only while it is really being
/// filled. A still window sends next to nothing, so a picture of it that
/// comes late says nothing about what the link carries, and neither does the
/// little that was delivered then.
public struct LinkWatch {
    public struct Verdict: Equatable {
        public var congested: Bool
        /// Bits per second. When congested: what the link delivered while it
        /// had more than enough to do. Else what it delivered lately, or 0
        /// while pictures are late, which is no moment to ask for more.
        public var delivered: Int
    }

    /// Seconds from one check to the next.
    public static let interval = 0.25
    /// Pictures arriving this much later than they can is the link backing up.
    private static let lateness = 0.15
    /// The client sends one receipt per this many seconds at most.
    private static let receiptInterval = 0.03

    /// Bytes of pictures handed over on this connection, by this pipeline
    /// and any before it.
    private var sentBytes: Int

    // Receipts.
    private var receivedBytes = 0
    /// When the count last grew, and when a receipt last advanced it.
    private var grewAt: Double
    private var receiptAt: Double?
    /// Pictures no receipt covers yet: the count after each, and when it was
    /// handed over.
    private var underway: [(total: Int, time: Double)] = []
    /// The shortest time a picture took since the last check, and the same
    /// for the checks before. The shortest of those is what the link takes
    /// when nothing waits. Only recent ones count: the way there can change.
    private var spanDelay: Double?
    private var delays: [Double] = []
    /// What arrives a second while pictures are late: less than the rate.
    private var latePace: Double?

    // The client's reports of its delay, for one that sends no receipts.
    private var reports: [Double] = []
    private var reportAt: Double
    private var sentAtReport: Int
    private var lateReports = 0
    /// How late pictures were when the rate was last cut for it, or less
    /// if that has come down since. Lateness that stays the same after that
    /// is no news: the client's clock estimate has jumped.
    private var lateAtCut = 0.0
    /// Lateness not yet acted on, and the bits per second sent meanwhile.
    private var news: (late: Double, sent: Int)?

    private struct Sample {
        var time: Double
        var byReceipts: Bool
        var sent: Int
        var arrived: Int
        var grewAt: Double
        var waiting: Int
        /// Pictures were waiting, or late, through all of the time before.
        var strained: Bool
    }
    /// The last three checks: two spans, half a second.
    private var samples: [Sample]

    /// `sentBefore`: `PaperboatConnection.videoBytesSent` so far.
    public init(sentBefore: Int = 0, now: Double) {
        sentBytes = sentBefore
        sentAtReport = sentBefore
        grewAt = now
        reportAt = now
        samples = [Sample(time: now, byReceipts: false, sent: sentBefore, arrived: sentBefore, grewAt: now,
                          waiting: 0, strained: false)]
    }

    /// A picture was handed over; `total` is the connection's count after it.
    public mutating func sent(total: Int, now: Double) {
        guard total > sentBytes else { return }
        sentBytes = total
        // Without receipts nothing else takes them out.
        if underway.count >= 1024 { underway.removeFirst(512) }
        underway.append((total, now))
    }

    /// The client has received this many bytes of pictures on the connection.
    public mutating func received(_ total: Int, now: Double) {
        let total = min(total, sentBytes)
        guard total > receivedBytes else { return }
        receiptAt = now
        receivedBytes = total
        grewAt = now
        var count = 0
        while count < underway.count, underway[count].total <= total { count += 1 }
        guard count > 0 else { return }
        let delay = max(0, now - underway[count - 1].time)
        underway.removeFirst(count)
        spanDelay = min(spanDelay ?? delay, delay)
    }

    /// An older client's report: how long pictures took from the encoder to
    /// its screen lately.
    public mutating func clientDelay(_ seconds: Double, rate: RateControl, now: Double) {
        // The last reports rather than the last seconds: nothing is reported
        // while the window is still, and what was known then still holds.
        reports.append(seconds)
        if reports.count > 20 { reports.removeFirst() }
        let late = seconds - (reports.min() ?? seconds)
        let span = now - reportAt
        let traffic = span > 0 ? Int(Double(sentBytes - sentAtReport) * 8 / span) : 0
        reportAt = now
        sentAtReport = sentBytes
        lateAtCut = min(lateAtCut, late)
        guard late > Self.lateness, traffic >= rate.floor else {
            lateReports = 0
            return
        }
        lateReports += 1
        // One late report can be a hiccup, unless the link was given about
        // all the rate allows.
        if lateReports >= 2 || traffic >= rate.target / 2, late > lateAtCut + 0.05 {
            news = (late, traffic)
        }
    }

    /// Whether the client's receipts can be relied on. None for seconds with
    /// pictures on their way: the link is dead, or the client no longer sends
    /// them, and then waiting for one would hold pictures back forever.
    public func byReceipts(now: Double) -> Bool {
        guard let receiptAt else { return false }
        guard let oldest = underway.first else { return true }
        return now - max(receiptAt, oldest.time) < 5
    }

    /// Bytes that wait for the link, for `RateControl.canSubmit`. `pending`:
    /// what the network stack has not taken. With receipts, all that is on
    /// its way beyond what always is at this rate.
    public func waiting(pending: Int, target: Int, now: Double) -> Int {
        guard byReceipts(now: now) else { return pending }
        let pace = min(Double(target), latePace ?? .infinity) / 8
        let usual = pace * (Self.receiptInterval + min(delays.min() ?? 0, 0.1))
        return max(pending, sentBytes - receivedBytes - Int(usual))
    }

    /// Call often; nil until the next check is due. `pending` counts only
    /// the picture bytes included in `sent`.
    public mutating func check(pending: Int, rate: RateControl, now: Double) -> Verdict? {
        guard let last = samples.last, now - last.time >= Self.interval else { return nil }
        let receipts = byReceipts(now: now)
        /// How long the oldest picture on its way has been so.
        let age = underway.first.map { now - $0.time } ?? 0
        var sample = Sample(time: now, byReceipts: receipts, sent: sentBytes, arrived: 0, grewAt: grewAt,
                            waiting: 0, strained: false)
        if receipts {
            // The quickest picture of the span: if even that one was late,
            // something was waiting all the time. No receipt at all: the one
            // that has been on its way the longest says how late it is.
            let delay = spanDelay ?? age
            if let spanDelay {
                delays.append(spanDelay)
                if delays.count > 40 { delays.removeFirst() }
            }
            sample.arrived = receivedBytes
            sample.waiting = sentBytes - receivedBytes
            sample.strained = delays.min().map { delay - $0 > Self.lateness } ?? false
        } else {
            sample.arrived = sentBytes - pending
            sample.waiting = pending
            sample.strained = pending > rate.backlogLimit / 2
        }
        spanDelay = nil
        let news = receipts ? nil : self.news
        self.news = nil
        // The two ways of counting do not compare.
        guard last.byReceipts == receipts else {
            samples = [sample]
            latePace = nil
            return Verdict(congested: false, delivered: 0)
        }
        samples.append(sample)
        if samples.count > 3 { samples.removeFirst() }
        let from = samples[0]
        let span = now - from.time
        let arrived = Double(max(0, sample.arrived - from.arrived)) * 8 / span
        let sent = Double(sample.sent - from.sent) * 8 / span
        latePace = receipts && sample.strained && last.strained ? arrived : nil

        if let news { lateAtCut = news.late }
        // Pictures waiting mean the link is not keeping up only while it is
        // not getting better. Right after a cut they are still there, on
        // their way out; cutting again for them would end at the lowest rate
        // every time.
        guard samples.count == 3, last.strained, sample.strained,
              Double(sample.waiting) >= Double(from.waiting) * 0.9 else {
            // The socket hides what waits in it; the client's delay does not.
            if let news { return Verdict(congested: true, delivered: news.sent) }
            return Verdict(congested: false, delivered: sample.strained ? 0 : Int(arrived))
        }
        guard receipts else { return Verdict(congested: true, delivered: Int(arrived)) }
        // Late, but is it our doing? Only if what is sent piles up. Else the
        // little there was met a stall, or stands in line behind others.
        let usual = arrived / 8 * (Self.receiptInterval + (delays.min() ?? 0))
        let piling = Double(sample.waiting) - usual > Double(rate.backlogLimit) / 2
            || (sent >= Double(rate.floor) && arrived < sent * 0.9)
        // Nothing arriving at all is a stall, which is usually over at once.
        let stalled = sample.arrived == from.arrived && age < 1
        guard piling, !stalled else { return Verdict(congested: false, delivered: 0) }
        // From receipt to receipt, which come in steps. If the last one before
        // was long ago the link had nothing to do then.
        let start = max(from.grewAt, from.time - Self.interval)
        let capacity = sample.grewAt > start
            ? Double(sample.arrived - from.arrived) * 8 / (sample.grewAt - start) : 0
        return Verdict(congested: true, delivered: Int(capacity))
    }
}
