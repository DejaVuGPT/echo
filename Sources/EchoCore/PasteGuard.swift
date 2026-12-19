import Foundation

package enum PasteOutcome: Equatable {
    case pasted
    case pasteFailed
    case copiedOnlyNeedsAccessibility
    case copiedDueToAppSwitch
}

/// Synchronous by design: no suspension between each PID check and its side effect.
@MainActor
package enum PasteGuard {
    package static func commit(
        expectedPID: pid_t,
        frontmostPID: () -> pid_t?,
        write: () -> Bool,
        post: () -> Void,
        copy: () -> Bool
    ) -> PasteOutcome {
        guard frontmostPID() == expectedPID else {
            return copy() ? .copiedDueToAppSwitch : .pasteFailed
        }
        guard write() else { return .pasteFailed }
        guard frontmostPID() == expectedPID else {
            return copy() ? .copiedDueToAppSwitch : .pasteFailed
        }
        post()
        return .pasted
    }
}
