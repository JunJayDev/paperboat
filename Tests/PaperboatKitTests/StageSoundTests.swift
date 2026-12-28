import PaperboatKit
import XCTest

/// Which of the apps with windows on a stage the client hears.
final class StageSoundTests: XCTestCase {
    private let editor: Int32 = 100, panel: Int32 = 101, helper: Int32 = 102, dictation: Int32 = 200

    /// The panel and the helper are the editor's; everyone else is their own.
    private func responsible(_ pid: Int32) -> Int32 {
        pid == panel || pid == helper ? editor : pid
    }

    func testAFetchedAppIsHeard() {
        XCTAssertEqual(StageSound.apps(onStage: [editor], shown: [editor], responsible: responsible), [editor])
    }

    func testAnAppWithOnlyAFloatingBarIsNotHeard() {
        XCTAssertEqual(StageSound.apps(onStage: [editor, dictation], shown: [editor], responsible: responsible), [editor])
        XCTAssertEqual(StageSound.apps(onStage: [dictation], shown: [], responsible: responsible), [])
    }

    func testTheSameAppIsHeardOnceAWindowOfItIsFetched() {
        XCTAssertEqual(StageSound.apps(onStage: [editor, dictation], shown: [editor, dictation], responsible: responsible),
                       [editor, dictation])
    }

    func testAnotherProcessOfAFetchedAppIsHeard() {
        XCTAssertEqual(StageSound.apps(onStage: [editor, panel], shown: [editor], responsible: responsible), [editor, panel])
        // The fetched window is minimized, the panel still there.
        XCTAssertEqual(StageSound.apps(onStage: [panel], shown: [editor], responsible: responsible), [panel])
    }

    func testTheAppOfAFetchedHelperIsHeard() {
        XCTAssertEqual(StageSound.apps(onStage: [helper, editor, panel, dictation], shown: [helper], responsible: responsible),
                       [helper, editor, panel])
    }

    /// What the system starts has process 1 to answer for it: no family.
    func testProcessesTheSystemStartedAreNotOneApp() {
        XCTAssertEqual(StageSound.apps(onStage: [editor, dictation], shown: [editor], responsible: { _ in 1 }), [editor])
    }
}
