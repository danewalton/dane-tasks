/// Serializes absolute badge writes so an older asynchronous write cannot win.
@MainActor
public final class BadgeUpdater {
    private let write: @MainActor (Int) async throws -> Void
    public var onError: (@MainActor (Error) -> Void)?
    private var pending: Int?
    private var worker: Task<Void, Never>?

    public init(write: @escaping @MainActor (Int) async throws -> Void) {
        self.write = write
    }

    public func setCount(_ count: Int) {
        pending = count
        guard worker == nil else { return }
        worker = Task {
            while let next = pending {
                pending = nil
                do {
                    try await write(next)
                } catch {
                    onError?(error)
                }
            }
            worker = nil
        }
    }

    public func waitForUpdates() async {
        await worker?.value
    }
}
