import Foundation
import SedaCore
import Testing

@testable import SedaUI

@Suite("SedaUI smoke")
struct SedaUISmokeTests {
    @MainActor
    @Test("AppState initializes demo mode with 3 bilingual meetings")
    func demoStateInitializes() {
        let state = AppState(isDemoMode: true)
        #expect(state.meetings.count == 3)
        #expect(state.selectedMeeting?.title == "Engineering Sprint Review")
    }
}
