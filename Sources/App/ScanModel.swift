import Foundation
import Observation

@MainActor
@Observable
final class ScanModel {

    enum State {
        case idle
        case scanning(ScanProgress)
        case finished(ScanResult)
        case failed(String)
        case cancelled
    }

    private(set) var state: State = .idle
    var options = ScanOptions()

    private var task: Task<Void, Never>?

    var isScanning: Bool {
        if case .scanning = state { return true }
        return false
    }

    func start(root: URL) {
        task?.cancel()
        state = .scanning(ScanProgress())

        let options = options
        task = Task { [weak self] in
            do {
                for try await event in DirectoryScanner.events(root: root, options: options) {
                    switch event {
                    case .progress(let progress):
                        self?.state = .scanning(progress)
                    case .finished(let result):
                        self?.state = .finished(result)
                    }
                }
            } catch is CancellationError {
                self?.state = .cancelled
            } catch {
                self?.state = .failed(String(describing: error))
            }
        }
    }

    func reset() {
        task?.cancel()
        task = nil
        state = .idle
    }

    func cancel() {
        task?.cancel()
        task = nil
        state = .cancelled
    }
}
