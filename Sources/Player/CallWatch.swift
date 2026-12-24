import CallKit
import Foundation

/// Tells Ice when a phone call (or FaceTime / WhatsApp… call) starts and when the last one ends. Works while casting
/// too, when Ice isn't the app making the sound and iOS doesn't tell it about interruptions.
final class CallWatch: NSObject, CXCallObserverDelegate {
    private let observer = CXCallObserver()
    /// Called on the main queue: true = a call is ringing or going on, false = none left.
    var changed: ((Bool) -> Void)?

    var onCall: Bool { observer.calls.contains { !$0.hasEnded } }

    func start() { observer.setDelegate(self, queue: .main) }

    func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) { changed?(onCall) }
}
