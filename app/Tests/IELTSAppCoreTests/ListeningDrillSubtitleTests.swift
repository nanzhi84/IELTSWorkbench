import Foundation
import XCTest
import IELTSData
import IELTSViews

final class ListeningDrillSubtitleTests: XCTestCase {
    func testExtractListeningTranscriptCuesMatchesBufferedAudioWindowAndSkipsSectionHeadings() {
        let blocks: [ContentBlock] = [
            ContentBlock(id: "s0", label: "[00:00]", text: "PART 1", speaker: nil, startSec: 0.0, endSec: 253.55),
            ContentBlock(id: "s1", label: "[04:13] PETER", text: "Yes, do bring one, as it's a full-day walk.", speaker: "PETER", startSec: 253.55, endSec: 257.44),
            ContentBlock(id: "s2", label: "[04:17]", text: "And of course it'll be wet walking across and back, so make sure your boots are waterproof.", speaker: nil, startSec: 257.44, endSec: 263.20),
            ContentBlock(id: "s3", label: "[04:23] JAN", text: "I must buy a new pair – there's a hole in one of my current ones!", speaker: "JAN", startSec: 263.20, endSec: 268.05),
            ContentBlock(id: "s4", label: "[04:28]", text: "Well, I'd definitely like to come on the walk.", speaker: nil, startSec: 268.05, endSec: 271.64),
            ContentBlock(id: "s5", label: "[04:31] PETER", text: "Great, I'll put your name down.", speaker: "PETER", startSec: 271.64, endSec: 275.00),
        ]
        let stimulus = ClozeStimulus(
            kind: .audioClip,
            part: 1,
            audioStartSec: 257.44,
            audioEndSec: 268.05
        )

        let cues = ReviewVerificationSessionModel.extractListeningTranscriptCues(from: blocks, stimulus: stimulus)
        XCTAssertEqual(cues.map(\.id), ["s1", "s2", "s3", "s4"])
        XCTAssertEqual(cues[0].speaker, "PETER")
        XCTAssertEqual(cues[1].speaker, "")
        XCTAssertEqual(cues[2].speaker, "JAN")
        XCTAssertEqual(cues[3].text, "Well, I'd definitely like to come on the walk.")
    }

    func testExtractListeningTranscriptCuesInfersMissingEndSecAndHandlesBoundaryFallback() {
        let blocks: [ContentBlock] = [
            ContentBlock(id: "a", text: "Earlier line", speaker: "A", startSec: 10.0, endSec: nil),
            ContentBlock(id: "b", text: "Target line", speaker: "B", startSec: 20.0, endSec: nil),
            ContentBlock(id: "c", text: "Following line", speaker: "A", startSec: 26.0, endSec: nil),
            ContentBlock(id: "d", text: "Far later line", speaker: "B", startSec: 60.0, endSec: nil),
        ]
        let stimulus = ClozeStimulus(kind: .audioClip, part: 2, audioStartSec: 20.0, audioEndSec: 25.0)
        let cues = ReviewVerificationSessionModel.extractListeningTranscriptCues(from: blocks, stimulus: stimulus)
        XCTAssertEqual(cues.map(\.id), ["a", "b", "c"])
        XCTAssertEqual(cues[0].endSec, 20.0)
        XCTAssertEqual(cues[1].endSec, 26.0)

        // Non-audio stimulus returns empty.
        let readingStimulus = ClozeStimulus(kind: .passageBlock, part: 1, blockIds: ["p1"])
        XCTAssertTrue(
            ReviewVerificationSessionModel.extractListeningTranscriptCues(from: blocks, stimulus: readingStimulus).isEmpty
        )
    }

    func testActiveTranscriptCueIdTracksAbsolutePlaybackWithLookahead() {
        let cues = [
            ReviewVerificationTranscriptCue(id: "s1", speaker: "PETER", text: "Line 1", startSec: 253.55, endSec: 257.44),
            ReviewVerificationTranscriptCue(id: "s2", speaker: "", text: "Line 2", startSec: 257.44, endSec: 263.20),
            ReviewVerificationTranscriptCue(id: "s3", speaker: "JAN", text: "Line 3", startSec: 263.20, endSec: 268.05),
        ]

        XCTAssertNil(ReviewVerificationSessionModel.activeTranscriptCueId(in: cues, atAbsoluteSeconds: 250.0))
        XCTAssertEqual(ReviewVerificationSessionModel.activeTranscriptCueId(in: cues, atAbsoluteSeconds: 253.94), "s1")
        XCTAssertEqual(ReviewVerificationSessionModel.activeTranscriptCueId(in: cues, atAbsoluteSeconds: 257.30), "s2")
        XCTAssertEqual(ReviewVerificationSessionModel.activeTranscriptCueId(in: cues, atAbsoluteSeconds: 263.50), "s3")
        XCTAssertEqual(ReviewVerificationSessionModel.activeTranscriptCueId(in: cues, atAbsoluteSeconds: 270.00), "s3")
    }

    func testActiveTranscriptCueIdHandlesDuplicateStartsUnsortedFallbackAndInvalidInputs() {
        // Duplicate startSec picks the last matching cue at or before seconds + 0.15.
        let duplicateCues = [
            ReviewVerificationTranscriptCue(id: "d1", text: "First", startSec: 10.0),
            ReviewVerificationTranscriptCue(id: "d2", text: "Second", startSec: 10.0),
            ReviewVerificationTranscriptCue(id: "d3", text: "Third", startSec: 15.0),
        ]
        XCTAssertNil(ReviewVerificationSessionModel.activeTranscriptCueId(in: duplicateCues, atAbsoluteSeconds: 9.80))
        XCTAssertEqual(ReviewVerificationSessionModel.activeTranscriptCueId(in: duplicateCues, atAbsoluteSeconds: 9.85), "d2")
        XCTAssertEqual(ReviewVerificationSessionModel.activeTranscriptCueId(in: duplicateCues, atAbsoluteSeconds: 14.85), "d3")

        // Unsorted cues fall back to linear cues.last scan.
        let unsortedCues = [
            ReviewVerificationTranscriptCue(id: "u1", text: "Late", startSec: 20.0),
            ReviewVerificationTranscriptCue(id: "u2", text: "Early", startSec: 10.0),
            ReviewVerificationTranscriptCue(id: "u3", text: "Mid", startSec: 15.0),
        ]
        XCTAssertEqual(ReviewVerificationSessionModel.activeTranscriptCueId(in: unsortedCues, atAbsoluteSeconds: 12.0), "u2")
        XCTAssertEqual(ReviewVerificationSessionModel.activeTranscriptCueId(in: unsortedCues, atAbsoluteSeconds: 16.0), "u3")
        XCTAssertEqual(ReviewVerificationSessionModel.activeTranscriptCueId(in: unsortedCues, atAbsoluteSeconds: 21.0), "u3")

        // Empty or non-finite seconds return nil.
        XCTAssertNil(ReviewVerificationSessionModel.activeTranscriptCueId(in: [], atAbsoluteSeconds: 10.0))
        XCTAssertNil(ReviewVerificationSessionModel.activeTranscriptCueId(in: duplicateCues, atAbsoluteSeconds: .nan))
        XCTAssertNil(ReviewVerificationSessionModel.activeTranscriptCueId(in: duplicateCues, atAbsoluteSeconds: .infinity))
    }
}
