import Foundation
import Logging

/// A shell check that gates a calendar event's fire (v48 checkCommand).
///
/// Most dated conditional commitments ("if X hasn't landed by <date>, do Y")
/// are one shell command: a `git show origin/main:… | grep`, a D1 COUNT. Before
/// this, every such trigger spawned a full worker session just to run that
/// command and stand down when it passed (12/18: the vite-CVE trigger,
/// event 499e0f86). With `checkCommand` set, the scheduler runs the command
/// first, under the same environment as scheduler shell jobs:
///   - exit 0 (and stdout matches `checkExpect`, when set) → PASS: the fire is
///     recorded as executed with result "PASS (check): <tail>" and nothing is
///     spawned or DMed;
///   - any other outcome → the event fires as it always has, with the prompt
///     prefixed by what the check printed, so the worker starts from the failure.
///
/// `checkExpect` exists because an empty result is ambiguous: a broken lookup
/// and an empty set both exit 0 with no output. A check that must prove
/// something should print it and have `checkExpect` require it.
enum CalendarCheck {

    struct Spec: Sendable, Equatable {
        let command: String
        /// Seconds before the check's process group is terminated. nil = default.
        let timeoutSec: Int?
        /// Regex the check's output must match (anywhere) for a PASS. nil = exit code alone.
        let expect: String?

        /// Build from stored columns. An empty or whitespace-only command means
        /// "no check", the same way an empty notifyTarget means "no notify".
        init?(command: String?, timeoutSec: Int?, expect: String?) {
            guard let command, !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            self.command = command
            self.timeoutSec = timeoutSec
            self.expect = (expect?.isEmpty ?? true) ? nil : expect
        }

        var effectiveTimeout: TimeInterval {
            TimeInterval(timeoutSec.map { min(max($0, 1), CalendarCheck.maxTimeoutSec) } ?? CalendarCheck.defaultTimeoutSec)
        }
    }

    /// Same as a scheduler shell job's timeout.
    static let defaultTimeoutSec = Int(SchedulerActor.shellTimeout)
    /// A check is a gate in front of a fire, not a job; an hour is already generous.
    static let maxTimeoutSec = 3600
    /// How much of a passing check's output is kept in lastResult.
    static let passOutputTail = 500
    /// How much of a failing check's output is put in front of the worker's prompt.
    static let failOutputTail = 2000

    enum Verdict: Sendable, Equatable {
        /// Check passed: record `result`, spawn nothing.
        case pass(result: String)
        /// Check failed: fire as usual, with `promptPrefix` in front of the prompt.
        /// `summary` is the short form for lastResult.
        case fail(promptPrefix: String, summary: String)
    }

    /// Validation shared by calendar_create and calendar_update. Returns a
    /// reason when `pattern` is not a usable regex.
    static func invalidExpectReason(_ pattern: String) -> String? {
        do {
            _ = try NSRegularExpression(pattern: pattern)
            return nil
        } catch {
            return "not a valid regular expression (\(error.localizedDescription))"
        }
    }

    /// Decide PASS or FAIL from a finished check. Pure, so the tests pin it
    /// without running a process.
    static func evaluate(_ outcome: SchedulerActor.ShellOutcome, spec: Spec) -> Verdict {
        let failTail = String(outcome.output.suffix(failOutputTail))
        if outcome.timedOut {
            return .fail(
                promptPrefix: "Check command timed out after \(Int(spec.effectiveTimeout))s (exit \(outcome.exitCode)). Output:\n\(failTail)\n\n",
                summary: "check timed out after \(Int(spec.effectiveTimeout))s")
        }
        if outcome.exitCode != 0 {
            return .fail(
                promptPrefix: "Check command exited \(outcome.exitCode). Output:\n\(failTail)\n\n",
                summary: "check exited \(outcome.exitCode)")
        }
        if let expect = spec.expect {
            let matched: Bool
            if let re = try? NSRegularExpression(pattern: expect) {
                let range = NSRange(outcome.output.startIndex..., in: outcome.output)
                matched = re.firstMatch(in: outcome.output, range: range) != nil
            } else {
                matched = false  // rejected at create/update; a hand-edited row still fails safe
            }
            if !matched {
                return .fail(
                    promptPrefix: "Check command exited 0, but its output did not match checkExpect /\(expect)/. Output:\n\(failTail)\n\n",
                    summary: "check exited 0 but output did not match checkExpect")
            }
        }
        let passTail = String(outcome.output.suffix(passOutputTail))
        return .pass(result: "PASS (check): \(passTail)")
    }

    /// Run the check and decide. A check that cannot even start is a FAIL:
    /// the worker is spawned and told why, never silently skipped.
    static func run(
        _ spec: Spec,
        logger: Logger,
        baseEnvironment: [String: String] = ProcessInfo.processInfo.environment
    ) async -> Verdict {
        do {
            let outcome = try await SchedulerActor.runShellOutcome(
                spec.command,
                baseEnvironment: baseEnvironment,
                timeout: spec.effectiveTimeout
            )
            return evaluate(outcome, spec: spec)
        } catch {
            logger.error("Calendar check could not start: \(error)")
            return .fail(
                promptPrefix: "Check command could not start: \(error)\n\n",
                summary: "check could not start")
        }
    }
}

extension ScheduledEntry {
    /// The same entry with `prefix` in front of its prompt. Only a claude
    /// payload has a prompt; shell and internal payloads are returned unchanged.
    func withPromptPrefix(_ prefix: String) -> ScheduledEntry {
        guard case .claude(let prompt, let workingDir, let model, let maxTurns) = payload else { return self }
        return ScheduledEntry(
            id: id,
            name: name,
            jobType: jobType,
            nextFireTime: nextFireTime,
            payload: .claude(prompt: prefix + prompt, workingDir: workingDir, model: model, maxTurns: maxTurns),
            notifyTarget: notifyTarget,
            check: check
        )
    }
}
