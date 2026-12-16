import Foundation

public struct FinalAssessmentResult: Sendable {
    public let sessionID: UUID
    public let languageID: String
    public let assessment: Assessment
    public let inputTokens: Int
    public let outputTokens: Int
    public let searchCalls: Int

    public init(sessionID: UUID, languageID: String, assessment: Assessment, inputTokens: Int = 0, outputTokens: Int = 0, searchCalls: Int = 0) {
        self.sessionID = sessionID; self.languageID = languageID; self.assessment = assessment
        self.inputTokens = inputTokens; self.outputTokens = outputTokens; self.searchCalls = searchCalls
    }

    /// Apply only to the original saved transcript, which may have changed or been deleted.
    public func applying(to current: SessionRecord?) -> SessionRecord? {
        guard var current, current.id == sessionID, current.languageID == languageID, current.endedAt != nil,
              let validated = LearningEngine.validate(assessment, session: current),
              !current.assessments.contains(where: { $0.passageID == assessment.passageID && $0.revisionKey == assessment.revisionKey }) else { return nil }
        current.assessments.removeAll { $0.passageID == validated.passageID }
        current.assessments.append(validated)
        current.inputTokens += inputTokens; current.outputTokens += outputTokens; current.searchCalls += searchCalls
        return current
    }
}

/// Finishes up to three substantive unassessed user passages without owning the visible conversation.
@MainActor public final class FinalAssessmentQueue {
    public var onResult: ((FinalAssessmentResult) -> Void)?
    private let assess: (SessionRecord, Passage) async throws -> FinalAssessmentResult
    private let timeout: TimeInterval
    private struct Job: Sendable {
        let token: UUID
        let deadline: Date
        let request: Task<Void, Never>
        let timer: Task<Void, Never>
    }
    private var jobs: [UUID: Job] = [:]

    public init(timeout: TimeInterval = 15, assess: @escaping (SessionRecord, Passage) async throws -> FinalAssessmentResult) {
        self.timeout = min(30, max(0.001, timeout)); self.assess = assess
    }
    deinit { for job in jobs.values { job.request.cancel(); job.timer.cancel() } }

    /// Selects up to `maxPassages` unassessed user passages in chronological order.
    /// Prefers substantive utterances (`>= 3` alphabetic words) so closing pleasantries like "OK" or "Bye!"
    /// never crowd out earlier vocabulary evidence, while falling back to the latest `>= 3`-character
    /// user passage when no 3-word utterance exists.
    public static func selectPassages(for session: SessionRecord, maxPassages: Int = 3) -> [Passage] {
        let limit = max(1, maxPassages)
        let unassessed = session.passages.filter { passage in
            passage.speaker == .user
                && passage.text.trimmingCharacters(in: .whitespacesAndNewlines).count >= 3
                && !session.assessments.contains(where: { $0.passageID == passage.id && $0.revisionKey == passage.revisionKey })
        }
        guard !unassessed.isEmpty else { return [] }

        let substantive = unassessed.filter { alphabeticWordCount(in: $0.text) >= 3 }
        guard !substantive.isEmpty else {
            return [unassessed[unassessed.count - 1]]
        }

        if substantive.count <= limit {
            return substantive
        }

        var selected: [Passage] = []
        selected.reserveCapacity(limit)
        for bucket in 0..<limit {
            let start = bucket * substantive.count / limit
            let end = (bucket + 1) * substantive.count / limit
            let indexedSlice = Array(substantive[start..<end].enumerated())
            if let best = indexedSlice.max(by: { lhs, rhs in
                let lw = alphabeticWordCount(in: lhs.element.text)
                let rw = alphabeticWordCount(in: rhs.element.text)
                if lw != rw { return lw < rw }
                if lhs.element.text.count != rhs.element.text.count {
                    return lhs.element.text.count < rhs.element.text.count
                }
                return lhs.offset < rhs.offset
            }) {
                selected.append(best.element)
            }
        }
        return selected
    }

    private static func alphabeticWordCount(in text: String) -> Int {
        let apostrophes: Set<Character> = ["'", "\u{2019}", "\u{2018}"]
        return text
            .split(whereSeparator: { !$0.isLetter && !apostrophes.contains($0) })
            .filter { $0.contains(where: \.isLetter) }
            .count
    }

    @discardableResult public func submit(_ session: SessionRecord) -> Bool {
        guard session.endedAt != nil, jobs[session.id] == nil else { return false }
        let targets = Self.selectPassages(for: session)
        guard !targets.isEmpty else { return false }
        let token = UUID(), deadline = Date().addingTimeInterval(timeout), assess = self.assess
        let request = Task { [weak self] in
            var currentSession = session
            for (index, passage) in targets.enumerated() {
                guard !Task.isCancelled else { break }
                let isLast = index == targets.count - 1
                do {
                    let result = try await assess(currentSession, passage)
                    guard !Task.isCancelled, let self, let job = self.jobs[session.id], job.token == token else { return }
                    if isLast {
                        self.jobs.removeValue(forKey: session.id)?.timer.cancel()
                    }
                    guard Date() <= job.deadline, result.sessionID == session.id, result.languageID == session.languageID else {
                        self.jobs.removeValue(forKey: session.id)?.timer.cancel()
                        return
                    }
                    if let updated = result.applying(to: currentSession) {
                        currentSession = updated
                    }
                    self.onResult?(result)
                } catch {
                    guard let self, let job = self.jobs[session.id], job.token == token else { return }
                    if isLast || Task.isCancelled || Date() > job.deadline {
                        self.jobs.removeValue(forKey: session.id)?.timer.cancel()
                        return
                    }
                }
            }
            guard let self, self.jobs[session.id]?.token == token else { return }
            self.jobs.removeValue(forKey: session.id)?.timer.cancel()
        }
        let timer = Task { [weak self, timeout] in
            do { try await Task.sleep(for: .seconds(timeout)) } catch { return }
            guard self?.jobs[session.id]?.token == token else { return }
            self?.cancel(session.id)
        }
        jobs[session.id] = Job(token: token, deadline: deadline, request: request, timer: timer)
        return true
    }
    public func isPending(_ id: UUID) -> Bool { jobs[id] != nil }
    public func cancelAll() {
        let pending = jobs.values
        jobs.removeAll()
        for job in pending { job.request.cancel(); job.timer.cancel() }
    }
    public func cancel(_ id: UUID) {
        guard let job = jobs.removeValue(forKey: id) else { return }
        job.request.cancel(); job.timer.cancel()
    }
}
