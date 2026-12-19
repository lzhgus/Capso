import Foundation
import Testing
@testable import EditorKit

@Suite("TimelineSpeedMap")
struct TimelineSpeedMapTests {
    private typealias Piece = TimelineSpeedMap.Piece

    private func speed(
        _ start: Double, _ end: Double, _ rate: Double, mute: Bool = false
    ) -> RecordingEffectSegment {
        RecordingEffectSegment(
            startTime: start, endTime: end, payload: .speed(SpeedEffectPayload(rate: rate, muteAudio: mute))
        )
    }

    private func map(
        _ speeds: [RecordingEffectSegment], cuts: [(Double, Double)] = [], duration: Double = 10
    ) -> TimelineSpeedMap {
        TimelineSpeedMap(
            keptRanges: TrimRegion.keptRanges(
                duration: duration, removing: cuts.map { TrimRegion(startTime: $0.0, endTime: $0.1) }
            ),
            speedSegments: speeds
        )
    }

    @Test("Without speed segments the kept ranges are unchanged")
    func noSpeeds() {
        let map = map([], cuts: [(2, 4)])
        #expect(map.pieces == [Piece(sourceStart: 0, sourceEnd: 2), Piece(sourceStart: 4, sourceEnd: 10)])
        #expect(map.effectiveDuration == 8)
        #expect(map.effectiveTime(forSourceTime: 3) == 2)
        #expect(map.effectiveTime(forSourceTime: 10) == 8)
        #expect(map.speed(atSourceTime: 5) == (1, false))
    }

    @Test("One segment changes only its own part", arguments: [(2.0, 8.0), (0.5, 14.0), (4.0, 7.0)])
    func oneSegment(rate: Double, duration: Double) {
        let map = map([speed(3, 7, rate)])
        #expect(map.pieces == [
            Piece(sourceStart: 0, sourceEnd: 3), Piece(sourceStart: 3, sourceEnd: 7, rate: rate),
            Piece(sourceStart: 7, sourceEnd: 10),
        ])
        #expect(map.effectiveDuration == duration)
        #expect(map.effectiveTime(forSourceTime: 3) == 3)
        #expect(map.effectiveTime(forSourceTime: 5) == 3 + 2 / rate)
        #expect(map.effectiveTime(forSourceTime: 7) == 3 + 4 / rate)
        #expect(map.effectiveTime(forSourceTime: 10) == duration)
    }

    @Test("Segments combine with cuts")
    func speedsAndCuts() {
        // The first segment spans a cut, the second runs into the tail trim.
        let map = map([speed(6, 10, 0.5), speed(1, 5, 2, mute: true)], cuts: [(2, 3), (8, 10)])
        #expect(map.pieces == [
            Piece(sourceStart: 0, sourceEnd: 1),
            Piece(sourceStart: 1, sourceEnd: 2, rate: 2, muteAudio: true),
            Piece(sourceStart: 3, sourceEnd: 5, rate: 2, muteAudio: true),
            Piece(sourceStart: 5, sourceEnd: 6),
            Piece(sourceStart: 6, sourceEnd: 8, rate: 0.5),
        ])
        #expect(map.effectiveDuration == 7.5)
        #expect(map.effectiveTime(forSourceTime: 2.5) == 1.5)
        #expect(map.effectiveTime(forSourceTime: 4) == 2)
        #expect(map.effectiveTime(forSourceTime: 9) == 7.5)
    }

    @Test("The later segment wins an overlap, in any input order")
    func overlaps() {
        let speeds = [speed(1, 5, 2), speed(3, 7, 4), speed(4, 4.5, 0.5)]
        let expected = [
            Piece(sourceStart: 0, sourceEnd: 1), Piece(sourceStart: 1, sourceEnd: 3, rate: 2),
            Piece(sourceStart: 3, sourceEnd: 4, rate: 4), Piece(sourceStart: 4, sourceEnd: 4.5, rate: 0.5),
            Piece(sourceStart: 4.5, sourceEnd: 7, rate: 4), Piece(sourceStart: 7, sourceEnd: 10),
        ]
        #expect(map(speeds).pieces == expected)
        #expect(map(speeds.reversed()).pieces == expected)
    }

    @Test("Odd segments never produce overlapping, empty or endless pieces")
    func invalidSegments() {
        let map = map([
            speed(2, 2, 2), speed(6, 4, 2), speed(-5, 1, 0), speed(9, 50, -3), speed(3, 4, 1.0004), speed(20, 30, 2),
        ])
        #expect(map.pieces == [
            Piece(sourceStart: 0, sourceEnd: 1, rate: 0.25), Piece(sourceStart: 1, sourceEnd: 9),
            Piece(sourceStart: 9, sourceEnd: 10, rate: 0.25),
        ])
        #expect(map.effectiveDuration == 16)
        for (piece, next) in zip(map.pieces, map.pieces.dropFirst()) {
            #expect(piece.sourceStart < piece.sourceEnd && piece.sourceEnd <= next.sourceStart)
        }
    }

    @Test("Speed lookups at and around the edges")
    func speedLookup() {
        let map = map([speed(2, 4, 2, mute: true), speed(4, 6, 0.5)], cuts: [(0, 1), (6, 7)])
        #expect(map.speed(atSourceTime: 0) == (1, false))
        #expect(map.speed(atSourceTime: 1.999) == (1, false))
        #expect(map.speed(atSourceTime: 2) == (2, true))
        #expect(map.speed(atSourceTime: 4) == (0.5, false))
        #expect(map.speed(atSourceTime: 6.5) == (0.5, false))
        #expect(map.speed(atSourceTime: 7) == (1, false))
        #expect(map.speed(atSourceTime: 99) == (1, false))
    }

    @Test("An empty timeline has no duration")
    func empty() {
        let map = TimelineSpeedMap(keptRanges: [], speedSegments: [speed(0, 1, 2)])
        #expect(map.pieces.isEmpty)
        #expect(map.effectiveDuration == 0)
        #expect(map.effectiveTime(forSourceTime: 3) == 0)
        #expect(map.speed(atSourceTime: 3) == (1, false))
    }
}
