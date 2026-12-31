import Foundation
import Testing

@testable import SedaCore

@Suite("Appearance mode setting")
struct AppearanceModeConfigTests {
    @Test("A config.json written before the setting existed decodes as System")
    func legacyConfigDefaultsToSystem() throws {
        var legacy = SedaConfig()
        legacy.appearanceMode = nil
        let data = try JSONEncoder().encode(legacy)
        #expect(!String(decoding: data, as: UTF8.self).contains("appearanceMode"))
        let decoded = try JSONDecoder().decode(SedaConfig.self, from: data)
        #expect(decoded.appearanceMode == nil)
        #expect(decoded.appearance == .system)
    }

    @Test("Each mode round-trips through config.json")
    func modesRoundTrip() throws {
        for mode in AppearanceMode.allCases {
            var config = SedaConfig()
            config.appearance = mode
            let decoded = try JSONDecoder().decode(SedaConfig.self, from: JSONEncoder().encode(config))
            #expect(decoded.appearance == mode)
            #expect(decoded.appearanceMode == mode)
        }
        #expect(AppearanceMode.allCases.map(\.displayName) == ["System", "Light", "Dark"])
    }
}
