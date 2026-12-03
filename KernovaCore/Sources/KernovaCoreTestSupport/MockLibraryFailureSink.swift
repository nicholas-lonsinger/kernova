import Foundation

@testable import KernovaCore

/// Records what `VMLibrary` hands to its `onFailure` and `onNotice` hooks, as
/// the alerts they become, so tests can assert which alert the library asked
/// for with no presenter in the picture.
///
/// The mirror accessors match `MockVMLibraryPresenting`'s error side, so one
/// assertion reads the same either side of the adapter.
@MainActor
final class MockLibraryFailureSink {
    private(set) var errors: [String] = []
    /// Parallel to `errors`: the alert title each message was raised under.
    private(set) var errorTitles: [String] = []
    /// Parallel to `errors`: what each failure was about.
    private(set) var errorSubjects: [AlertSubject] = []

    /// How many times the library asked for the config check to come up.
    private(set) var checkRequests = 0

    /// Wire this to `VMLibrary.onUnreadableFilesFound`.
    func recordCheckRequest() {
        checkRequests += 1
    }

    /// Records every failure and notice `library` raises.
    func listen(to library: VMLibrary) {
        library.onFailure = { [weak self] error, action, subject in
            self?.record(
                title: action.heading(reporting: error), message: error.localizedDescription, subject: subject)
        }
        library.onNotice = { [weak self] title, message, subject in
            self?.record(title: title, message: message, subject: subject)
        }
    }

    /// Records one alert headed `title`.
    func record(title: String, message: String, subject: AlertSubject) {
        errors.append(message)
        errorTitles.append(title)
        errorSubjects.append(subject)
    }

    // MARK: - Mirror accessors

    var showError: Bool { !errors.isEmpty }
    var errorMessage: String? { errors.last }
    var errorSubject: AlertSubject? { errorSubjects.last }

    func reset() {
        errors.removeAll()
        errorTitles.removeAll()
        errorSubjects.removeAll()
        checkRequests = 0
    }
}
