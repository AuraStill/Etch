import AppKit
import XCTest

/// SwiftPM runs XCTest without NSApplication.run(). Process AppKit's startup
/// event before performClick enters its tracking loop. Otherwise HIToolbox
/// leaves its initial application event allocated at process exit.
@MainActor
class AppKitTestCase: XCTestCase {
    private static let prepareApplication: Void = {
        let app = NSApplication.shared
        if let event = app.nextEvent(matching: .any, until: .distantPast, inMode: .default, dequeue: true) {
            app.sendEvent(event)
        }
    }()

    override func setUp() async throws {
        _ = Self.prepareApplication
    }
}
