import Testing
@testable import PrecisionButton

private func reports(awaiting: Bool, at times: [Double]) -> [Bool] {
    var gate = TrackballActivityGate()
    gate.awaitingDevice = awaiting
    return times.map { gate.shouldReport(at: $0) }
}

@Test func awaitingTrackballReportsAtOnceThenOncePerSecond() {
    #expect(reports(awaiting: true, at: [100, 100.5, 101, 101.2]) == [true, false, true, false])
}

@Test func knownTrackballReportsOnlyAfterAPause() {
    #expect(reports(awaiting: false, at: [100, 101, 125, 154, 190, 191]) == [true, false, false, false, true, false])
}
