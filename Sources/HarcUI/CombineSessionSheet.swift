import SwiftUI
import HarcStore

/// What the "Combine Into Session…" context menu hands the sheet: the day
/// to list and the recording the menu was invoked on (pre-checked).
struct CombineSessionContext: Identifiable, Equatable {
    let day: Date
    let preselectedRecordingID: Int64?

    func initialSelection(eligible: Set<Int64>) -> Set<Int64> {
        guard let id = preselectedRecordingID, eligible.contains(id) else { return [] }
        return [id]
    }

    var id: String { "\(day.timeIntervalSince1970)-\(preselectedRecordingID ?? -1)" }
}

/// Sheet listing a day's recordings with checkboxes — the creation surface
/// for virtual sessions. Recordings already in a session are listed but
/// disabled, with the reason inline. Avoids converting the sidebar List to
/// multi-selection, which would be a far more invasive change.
struct CombineSessionSheet: View {
    let context: CombineSessionContext
    let store: RecordingStore
    let onCancel: () -> Void
    let onCreated: (Int64) -> Void

    @State private var titleDraft = ""
    @State private var dayRecordings: [Recording] = []
    @State private var alreadyGrouped: Set<Int64> = []
    @State private var checked: Set<Int64> = []
    @State private var loading = true
    @State private var creationError: String?

    @State private var creating = false

    private var eligible: Set<Int64> {
        Set(dayRecordings.compactMap(\.id)).subtracting(alreadyGrouped)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: HarcSpacing.lg) {
            Text("Combine Into Session")
                .font(.harcTitle)

            TextField("Session title (optional)", text: $titleDraft)
                .textFieldStyle(.roundedBorder)

            if loading {
                ProgressView()
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, HarcSpacing.xl)
            } else if eligible.count < 2 {
                Text("A session needs at least two recordings from the same day that aren't already grouped.")
                    .font(.harcBody)
                    .foregroundStyle(.secondary)
            } else {
                HStack {
                    Text(context.day, style: .date)
                    Spacer()
                    Button("Select all") { checked = eligible }
                        .disabled(checked == eligible)
                    Button("Clear") { checked.removeAll() }
                        .disabled(checked.isEmpty)
                }
                .controlSize(.small)
                List {
                    ForEach(dayRecordings) { rec in
                        recordingRow(rec)
                    }
                }
                .listStyle(.inset)
                .frame(minHeight: 180, maxHeight: 280)
            }

            if let creationError {
                Label(creationError, systemImage: "exclamationmark.triangle.fill")
                    .font(.harcCaption)
                    .foregroundStyle(Color.harc(.failure))
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { onCancel() }
                Button("Create session with \(Pluralize.count(checked.count, "recording"))") { create() }
                    .buttonStyle(.borderedProminent)
                    .disabled(checked.count < 2)
            }
        }
        .disabled(creating)
        .interactiveDismissDisabled(creating)
        .padding(HarcSpacing.xl)
        .frame(width: 440)
        .task { await load() }
    }

    @ViewBuilder
    private func recordingRow(_ rec: Recording) -> some View {
        let id = rec.id ?? -1
        let grouped = alreadyGrouped.contains(id)
        Toggle(isOn: Binding(
            get: { checked.contains(id) },
            set: { isOn in
                if isOn { checked.insert(id) } else { checked.remove(id) }
            }
        )) {
            VStack(alignment: .leading, spacing: 1) {
                Text(rec.displayTitle)
                    .font(.harcBody)
                    .lineLimit(1)
                Text(grouped
                    ? "Already in a session"
                    : HarcWindowRootView.rowSecondaryLine(for: rec))
                    .font(.harcCaption)
                    .foregroundStyle(.secondary)
            }
        }
        .toggleStyle(.checkbox)
        .disabled(grouped)
    }

    private func load() async {
        defer { loading = false }
        do {
            let recs = try await store.recordings(onDay: context.day)
            let grouped = try await store.sessionMemberRecordingIDs()
            dayRecordings = recs.sorted { $0.startedAt < $1.startedAt }
            alreadyGrouped = grouped
            checked = context.initialSelection(eligible: eligible)
        } catch {
            creationError = "Couldn’t load the day’s recordings. Please reopen this sheet."
        }
    }

    private func create() {
        let ids = dayRecordings.compactMap(\.id).filter { checked.contains($0) }
        let title = titleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ids.count >= 2, !creating else { return }
        creating = true
        Task {
            defer { creating = false }
            do {
                let sessionID = try await store.createSession(
                    recordingIDs: ids,
                    title: title.isEmpty ? nil : title
                )
                onCreated(sessionID)
            } catch {
                creationError = error.localizedDescription
            }
        }
    }
}
