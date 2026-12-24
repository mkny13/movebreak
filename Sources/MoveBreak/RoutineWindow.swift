import AppKit
import SwiftUI

final class RoutineWindowController: NSObject, NSWindowDelegate {
    private var panel: FloatingPanel?
    private var tracker: RoutineSessionTracker?
    private var pendingCompletion: RoutineCompletion?
    var onFinish: ((RoutineCompletion, @escaping (Result<Void, Error>) -> Void) -> Void)?
    /// Runs once when the checklist is finished or closed, not when another replaces it.
    var onClose: (() -> Void)?
    /// Injectable so tests never put a window on screen.
    var presentPanel: (FloatingPanel) -> Void = { $0.present() }

    func show(_ routine: Routine) {
        panel?.delegate = nil
        panel?.close()
        let tracker = RoutineSessionTracker(routine: routine)
        self.tracker = tracker
        pendingCompletion = nil
        let panel = FloatingPanel(size: NSSize(width: 430, height: 640), title: routine.title)
        panel.delegate = self
        panel.setContent(RoutineView(routine: routine) { [weak self] checked, doses, reasons, saved in
            guard let self else { return }
            if self.pendingCompletion == nil {
                self.pendingCompletion = tracker.finish(
                    checkedIDs: checked,
                    actualDoses: doses,
                    warningReasons: reasons
                )
            }
            guard let completion = self.pendingCompletion, let onFinish = self.onFinish else {
                saved(.failure(RoutineWindowError.persistenceUnavailable))
                return
            }
            onFinish(completion) { [weak self] result in
                onMain {
                    // A slow save must not close a checklist opened since.
                    if case .success = result, self?.tracker === tracker { self?.close() }
                    saved(result)
                }
            }
        })
        self.panel = panel
        presentPanel(panel)
    }

    func close() {
        panel?.close()
    }

    /// Also covers the title-bar close button, which never calls `close()`.
    func windowWillClose(_ notification: Notification) {
        panel = nil
        tracker = nil
        pendingCompletion = nil
        onClose?()
    }

    func bringForward() {
        panel?.orderFrontRegardless()
    }

    var isVisible: Bool { panel != nil }
}

/// Holds a routine prompt while a checklist is open, because choosing from it would replace
/// the checklist and lose its ticks. Main thread only.
final class RoutineOfferGate {
    private let checklist: RoutineWindowController
    private let currentState: () -> SessionState
    private let present: (SessionState) -> Void
    private var isHolding = false

    init(
        checklist: RoutineWindowController,
        currentState: @escaping () -> SessionState,
        present: @escaping (SessionState) -> Void
    ) {
        self.checklist = checklist
        self.currentState = currentState
        self.present = present
        checklist.onClose = { [weak self] in self?.release() }
    }

    /// Any number of requests made while the checklist is open become one prompt.
    func request(for state: SessionState) {
        guard !checklist.isVisible else {
            isHolding = true
            return
        }
        present(state)
    }

    func discard() {
        isHolding = false
    }

    private func release() {
        guard isHolding else { return }
        isHolding = false
        present(currentState())
    }
}

private enum RoutineWindowError: Error, LocalizedError {
    case persistenceUnavailable
    var errorDescription: String? { "Completion could not be saved. Try again." }
}

private struct RoutineView: View {
    let routine: Routine
    let onDone: (
        Set<String>, [String: GroundworkActualDose], [String: String],
        @escaping (Result<Void, Error>) -> Void
    ) -> Void

    @State private var checked: Set<String> = []
    @State private var doseValues: [String: String] = [:]
    @State private var warningReasons: [String: String] = [:]
    @State private var isSaving = false
    @State private var saveError: String?

    private var grouped: [(area: String, exercises: [Exercise])] {
        if routine.isGenerated { return [("", routine.exercises)] }
        var result: [(area: String, exercises: [Exercise])] = []

        // Group by treadmill safety tier first (walk-safe before pause-treadmill),
        // then by area within each tier, to preserve the partition established by shuffledForSession()
        for tier in [TreadmillTag.walkSafe, .pauseTreadmill] {
            var areas: [String] = []
            var buckets: [String: [Exercise]] = [:]
            for exercise in routine.exercises where exercise.treadmill == tier {
                if buckets[exercise.area] == nil {
                    areas.append(exercise.area)
                    buckets[exercise.area] = []
                }
                buckets[exercise.area]?.append(exercise)
            }
            for area in areas {
                result.append((area, buckets[area] ?? []))
            }
        }
        return result
    }

    private var requiredWarnings: [GroundworkWarning] {
        guard !checked.isEmpty else { return [] }
        let routineWarnings = routine.generatedRoutine?.warnings ?? []
        let itemWarnings = routine.exercises
            .filter { checked.contains($0.id) }
            .flatMap { $0.generated?.warnings ?? [] }
        var seen: Set<String> = []
        return (routineWarnings + itemWarnings).filter { seen.insert($0.ruleID).inserted }
    }

    private var warningReasonsComplete: Bool {
        requiredWarnings.allSatisfy {
            warningReasons[$0.ruleID]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let warnings = routine.generatedRoutine?.warnings, !warnings.isEmpty {
                        warningSection(warnings)
                    }
                    ForEach(Array(grouped.enumerated()), id: \.offset) { _, group in
                        VStack(alignment: .leading, spacing: 5) {
                            if !group.area.isEmpty {
                                Text(group.area.uppercased())
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 14)
                            }
                            ForEach(group.exercises) { exercise in
                                ExerciseRow(
                                    exercise: exercise,
                                    isChecked: checked.contains(exercise.id),
                                    doseBinding: doseBinding,
                                    warningReasonBinding: warningReasonBinding
                                ) { toggle(exercise) }
                            }
                        }
                    }
                    Text(Routines.disclaimer)
                        .font(.caption2).foregroundStyle(.tertiary)
                        .padding(.horizontal, 14).padding(.top, 4)
                }
                .padding(.vertical, 12)
            }
            Divider()
            footer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                Text(routine.title).font(.headline)
                Spacer()
                Text("\(checked.count)/\(routine.exercises.count)")
                    .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
            }
            Text("\(routine.subtitle) · ~\(routine.estimatedMinutes) min")
                .font(.caption).foregroundStyle(.secondary)
            if let label = routine.sourceLabel {
                Text(label).font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !warningReasonsComplete {
                Text("Enter a reason for each warning before finishing.")
                    .font(.caption2).foregroundStyle(.orange)
            }
            if !doseEvaluation.isValid {
                Text("Fix the highlighted dose entries (whole numbers, 0 or more) or clear them before finishing.")
                    .font(.caption2).foregroundStyle(.red)
            }
            if let saveError {
                Text(saveError).font(.caption2).foregroundStyle(.red)
            }
            HStack(spacing: 10) {
                Text("\(TreadmillTag.walkSafe.badge) keep walking")
                Text("\(TreadmillTag.pauseTreadmill.badge) pause belt")
                Spacer(minLength: 0)
                Button("Done") {
                    isSaving = true
                    saveError = nil
                    onDone(checked, actualDoses(), warningReasons) { result in
                        isSaving = false
                        if case .failure(let error) = result {
                            saveError = error.localizedDescription
                        }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!warningReasonsComplete || !doseEvaluation.isValid || isSaving)
            }
            .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    @ViewBuilder
    private func warningSection(_ warnings: [GroundworkWarning]) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(warnings, id: \.ruleID) { warning in
                WarningCard(warning: warning, reason: warningReasonBinding(warning.ruleID))
            }
        }
        .padding(.horizontal, 14)
    }

    private func toggle(_ exercise: Exercise) {
        if checked.contains(exercise.id) { checked.remove(exercise.id) }
        else { checked.insert(exercise.id) }
    }

    private func doseBinding(_ itemID: String, _ field: String) -> Binding<String> {
        let key = "\(itemID).\(field)"
        return Binding(get: { doseValues[key] ?? "" }, set: { doseValues[key] = $0 })
    }

    private func warningReasonBinding(_ ruleID: String) -> Binding<String> {
        Binding(get: { warningReasons[ruleID] ?? "" }, set: { warningReasons[ruleID] = $0 })
    }

    private var doseEvaluation: ActualDoseInput.Evaluation {
        ActualDoseInput.evaluate(
            exerciseIDs: routine.exercises.filter { checked.contains($0.id) && $0.generated != nil }.map(\.id),
            values: doseValues
        )
    }

    private func actualDoses() -> [String: GroundworkActualDose] {
        doseEvaluation.doses
    }
}

/// Parses user-entered dose deviations. Blank numeric fields are unobserved (`nil`); a non-blank
/// field must be a non-negative integer, otherwise it is reported as an error instead of being dropped.
enum ActualDoseInput {
    struct Evaluation: Equatable {
        var doses: [String: GroundworkActualDose] = [:]
        var errors: [String: String] = [:]
        var isValid: Bool { errors.isEmpty }
    }

    static func evaluate(exerciseIDs: [String], values: [String: String]) -> Evaluation {
        var result = Evaluation()
        func text(_ id: String, _ field: String) -> String {
            values["\(id).\(field)"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        for id in exerciseIDs {
            var bad: [String] = []
            func number(_ field: String) -> Int? {
                let raw = text(id, field)
                if raw.isEmpty { return nil }
                guard raw.allSatisfy({ $0.isASCII && $0.isNumber }), let value = Int(raw) else {
                    bad.append(field)
                    return nil
                }
                return value
            }
            let sets = number("sets"), reps = number("reps"), hold = number("hold")
            let side = text(id, "side")
            if !bad.isEmpty {
                result.errors[id] = "Enter whole numbers (0 or more) for \(bad.joined(separator: ", "))."
                continue
            }
            if sets != nil || reps != nil || hold != nil || !side.isEmpty {
                result.doses[id] = GroundworkActualDose(
                    sets: sets, reps: reps, holdSeconds: hold, side: side.isEmpty ? nil : side
                )
            }
        }
        return result
    }
}

private struct ExerciseRow: View {
    let exercise: Exercise
    let isChecked: Bool
    let doseBinding: (String, String) -> Binding<String>
    let warningReasonBinding: (String) -> Binding<String>
    let toggle: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Button(action: toggle) {
                HStack(alignment: .top, spacing: 9) {
                    Image(systemName: isChecked ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(isChecked ? Color.accentColor : Color.secondary)
                        .font(.system(size: 14))
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text(exercise.name).font(.system(size: 12, weight: .medium))
                            Text(exercise.treadmill.badge).font(.system(size: 10)).help(exercise.treadmill.help)
                        }
                        Text(exercise.dose).font(.caption2).foregroundStyle(.secondary)
                        if exercise.generated != nil {
                            Text(isChecked
                                ? "Confirmed: completed the displayed dose"
                                : "Check to confirm completion of the displayed dose")
                                .font(.caption2)
                                .foregroundStyle(isChecked ? Color.accentColor : Color.secondary)
                        }
                        Text(exercise.cue).font(.caption2).foregroundStyle(.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                        if let reasons = exercise.generated?.inclusionReasons, !reasons.isEmpty {
                            Text("Why: \(reasons.joined(separator: " • "))")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .opacity(isChecked ? 0.72 : 1)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if let context = exercise.generated {
                if !context.warnings.isEmpty {
                    ForEach(context.warnings, id: \.ruleID) { warning in
                        WarningCard(warning: warning, reason: warningReasonBinding(warning.ruleID))
                    }
                }
                if isChecked {
                    DoseEditor(itemID: exercise.id, planned: context.plannedDose, binding: doseBinding)
                }
            }
        }
        .padding(.vertical, 7).padding(.horizontal, 14)
        .background(isChecked ? Color.accentColor.opacity(0.05) : Color.clear)
    }
}

private struct WarningCard: View {
    let warning: GroundworkWarning
    @Binding var reason: String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Label(warning.message, systemImage: "exclamationmark.triangle.fill")
                .font(.caption).foregroundStyle(.orange)
            Text(warning.rationale).font(.caption2)
            Text("Source: \(warning.source)").font(.caption2).foregroundStyle(.secondary)
            TextField("Reason for proceeding (required if completed)", text: $reason)
                .textFieldStyle(.roundedBorder).font(.caption)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 7).fill(Color.orange.opacity(0.08)))
    }
}

private struct DoseEditor: View {
    let itemID: String
    let planned: GroundworkDose
    let binding: (String, String) -> Binding<String>

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Completed displayed dose. Enter only measured deviations; blank uses the displayed value.")
                .font(.caption2).foregroundStyle(.secondary)
            HStack(spacing: 6) {
                doseField("sets", field: "sets")
                doseField("reps", field: "reps")
                doseField("hold sec", field: "hold")
                doseField("side", field: "side", width: 90)
            }
        }
        .padding(.leading, 23)
    }

    private func doseField(_ label: String, field: String, width: CGFloat = 58) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.system(size: 9)).foregroundStyle(.secondary)
            TextField(plannedValue(field), text: binding(itemID, field))
                .textFieldStyle(.roundedBorder).frame(width: width)
        }
    }

    private func plannedValue(_ field: String) -> String {
        switch field {
        case "sets": return planned.sets.map(String.init) ?? "—"
        case "reps": return planned.reps.map(String.init) ?? "—"
        case "hold": return planned.holdSeconds.map(String.init) ?? "—"
        case "side": return planned.side ?? "—"
        default: return "—"
        }
    }
}
