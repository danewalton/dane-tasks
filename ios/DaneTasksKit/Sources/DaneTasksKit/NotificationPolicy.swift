/// Launch never prompts; saving credentials or an explicit user request may.
public enum NotificationRegistrationPolicy {
    public enum Authorization {
        case notDetermined, allowed, denied
    }

    public enum Action: Equatable {
        case none, requestPermission, register
    }

    public static func action(authorization: Authorization, allowPrompt: Bool) -> Action {
        switch authorization {
        case .allowed: .register
        case .notDetermined: allowPrompt ? .requestPermission : .none
        case .denied: .none
        }
    }
}
