/// The codes a server answers with, as the package's `ControlError` documents them.
/// One place for them, so the dispatcher and the session cannot come to spell one
/// differently.
package enum ControlErrorCode {
    package static let notFound = "not-found"
    package static let invalid = "invalid"
    package static let failed = "failed"
    package static let unknownMethod = "unknown-method"
}
