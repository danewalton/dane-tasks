import Foundation

enum OrganizationError: LocalizedError {
    case missingDestination

    var errorDescription: String? {
        "That task or destination is no longer available. Refresh and try again."
    }
}

/// Uses the same negative ranks as the web app, leaving new (rank zero) tasks last.
enum Organization {
    static func inserting(_ id: String, into ids: [String], before: String?) throws -> [String] {
        if before == id { return ids }
        var result = ids.filter { $0 != id }
        let index: Int
        if let before {
            guard let target = result.firstIndex(of: before) else {
                throw OrganizationError.missingDestination
            }
            index = target
        } else {
            index = result.count
        }
        result.insert(id, at: index)
        return result
    }
}
