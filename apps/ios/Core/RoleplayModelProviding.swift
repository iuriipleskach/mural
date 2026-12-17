import Foundation

public protocol RoleplayModelProviding: Sendable {
    func generateReply(for prompt: RoleplayPrompt) async throws -> String
    /// Reply plus the history actually retained by the model session (may be trimmed after context overflow).
    func generateReplyOutcome(for prompt: RoleplayPrompt) async throws -> RoleplayReplyOutcome
    func extractCorrection(previousPartnerTurn: String?, learnerUtterance: String) async throws -> CorrectionSuggestion?
    func generateTurn(for prompt: RoleplayPrompt) async throws -> RoleplayTurn
}

extension RoleplayModelProviding {
    public func generateReplyOutcome(for prompt: RoleplayPrompt) async throws -> RoleplayReplyOutcome {
        RoleplayReplyOutcome(reply: try await generateReply(for: prompt), effectiveHistory: prompt.history)
    }

    public func generateTurn(for prompt: RoleplayPrompt) async throws -> RoleplayTurn {
        let reply = try await generateReply(for: prompt)
        let correction = try await extractCorrection(
            previousPartnerTurn: prompt.history.exchanges.last?.partner,
            learnerUtterance: prompt.learnerUtterance
        )
        return RoleplayTurn(reply: reply, correction: correction)
    }
}
