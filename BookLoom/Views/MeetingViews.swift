import OSLog
import SwiftData
import SwiftUI

private let meetingLogger = Logger(subsystem: "net.shadowpuppet.BookLoom", category: "MeetingViews")

struct MeetingRow: View {
    @Environment(\.openURL) private var openURL
    @Bindable var meeting: ClubMeeting

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: meeting.isCompleted ? "calendar.badge.checkmark" : "calendar")
                .font(.title3.weight(.semibold))
                .foregroundStyle(meeting.isCompleted ? BookLoomStyle.sage : BookLoomStyle.indigo)
                .frame(minWidth: 28, minHeight: 28)

            VStack(alignment: .leading, spacing: 4) {
                Text(meeting.displayTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(BookLoomStyle.ink)
                    .lineLimit(2)
                Text(meeting.scheduledAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                if !meeting.location.trimmed.isEmpty {
                    Label(meeting.location.trimmed, systemImage: "mappin.and.ellipse")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }

            Spacer(minLength: 8)

            let acceptedCount = (meeting.rsvps ?? []).filter { $0.status == .attending }.count
            TintedCapsuleLabel(text: "\(acceptedCount) going", tint: BookLoomStyle.sage, horizontalPadding: 7, verticalPadding: 3)
        }
        .bookLoomCard(padding: 10)
        .contextMenu {
            if let directionsURL = MeetingDirections.directionsURL(for: meeting.location) {
                Button {
                    openURL(directionsURL)
                } label: {
                    Label("Directions in Maps", systemImage: "map.fill")
                }
            }
        }
    }
}

struct ScheduleMeetingView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Environment(MemberIdentity.self) private var memberIdentity

    @Bindable var club: BookClub
    let currentSubmission: BookSubmission?
    let meeting: ClubMeeting?

    @State private var title = SyncedDraft("")
    @State private var scheduledAt = SyncedDraft(Self.defaultMeetingDate)

    /// Meetings default to one week out. Built with `Calendar` so the time-of-day
    /// is preserved across a DST boundary (a raw 7×86 400s interval would drift an hour).
    private static var defaultMeetingDate: Date {
        Calendar.current.date(byAdding: .weekOfYear, value: 1, to: .now) ?? .now
    }
    @State private var hostName = SyncedDraft("")
    @State private var location = SyncedDraft("")
    @State private var meetingURL = SyncedDraft("")
    @State private var agenda = SyncedDraft("")
    @State private var selectedReminderOffsets = SyncedDraft<Set<Int>>([
        MeetingReminderOffset.oneDay.rawValue,
        MeetingReminderOffset.oneHour.rawValue
    ])
    @State private var didLoadDraft = false
    @State private var saveErrorMessage: String?

    init(club: BookClub, currentSubmission: BookSubmission?, meeting: ClubMeeting? = nil) {
        self.club = club
        self.currentSubmission = currentSubmission
        self.meeting = meeting
    }

    var body: some View {
        ClubModelDetail(club) {
            if let meeting {
                ClubModelDetail(meeting) { editor }
            } else {
                editor
            }
        }
    }

    private var editor: some View {
        NavigationStack {
            Form {
                Section("Meeting") {
                    TextField("Title", text: $title.value)
                    DatePicker("Date", selection: $scheduledAt.value)
                    TextField("Host", text: $hostName.value)
                    TextField("Location", text: $location.value)
                    TextField("Video link", text: $meetingURL.value)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        #endif
                    if meetingURLIsInvalid {
                        Text("Video links must start with https:// and include a host, with no username or password.")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }

                Section("Reminders") {
                    ForEach(MeetingReminderOffset.allCases) { offset in
                        Toggle(offset.displayName, isOn: reminderBinding(for: offset.rawValue))
                    }
                }

                Section("Agenda") {
                    TextField("Topics, format, or host notes", text: $agenda.value, axis: .vertical)
                        .lineLimit(3...8)
                }

                if let currentSubmission, currentSubmission.isAttachedToContext {
                    Section("Book") {
                        LabeledContent("Current read", value: currentSubmission.displayTitle)
                        if meeting == nil {
                            Text("Starter discussion prompts will be added to this book if it does not have any yet.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle(meeting == nil ? "Schedule Meeting" : "Edit Meeting")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .disabled(saveDisabled)
                }
            }
            .onChange(of: meeting?.title, initial: true) { _, stored in
                if let stored { title.load(stored) }
            }
            .onChange(of: meeting?.scheduledAt, initial: true) { _, stored in
                if let stored { scheduledAt.load(stored) }
            }
            .onChange(of: meeting?.hostName, initial: true) { _, stored in
                if let stored { hostName.load(stored) }
            }
            .onChange(of: meeting?.location, initial: true) { _, stored in
                if let stored { location.load(stored) }
            }
            .onChange(of: meeting?.meetingURL, initial: true) { _, stored in
                if let stored { meetingURL.load(stored) }
            }
            .onChange(of: meeting?.agenda, initial: true) { _, stored in
                if let stored { agenda.load(stored) }
            }
            .onChange(of: meeting?.reminderOffsets, initial: true) { _, stored in
                if let stored { selectedReminderOffsets.load(Set(stored)) }
            }
            .onAppear {
                loadDraftIfNeeded()
            }
            .alert(
                "Couldn't Save Meeting",
                isPresented: .presence(of: $saveErrorMessage),
                presenting: saveErrorMessage
            ) { _ in
                Button("OK", role: .cancel) {}
            } message: { message in
                Text(message)
            }
        }
    }

    private var meetingURLIsInvalid: Bool {
        guard let trimmedURL = meetingURL.value.trimmedOrNil else { return false }
        return ClubMeeting.validatedMeetingURL(from: trimmedURL) == nil
    }

    private var saveDisabled: Bool {
        (meeting == nil && scheduledAt.value <= .now) || meetingURLIsInvalid
    }

    private func loadDraftIfNeeded() {
        guard !didLoadDraft, club.requireAttachment(onRemoval: dismiss.callAsFunction) else { return }
        didLoadDraft = true

        if let meeting {
            // Editing loads its values through the onChange handlers above.
            _ = meeting.requireAttachment(onRemoval: dismiss.callAsFunction)
            return
        }

        if hostName.value.isEmpty {
            hostName.value = memberIdentity.name
        }
        if title.value.isEmpty, let currentSubmission, currentSubmission.isAttachedToContext {
            title.value = "\(currentSubmission.displayTitle) Discussion"
        }
    }

    private func reminderBinding(for offset: Int) -> Binding<Bool> {
        Binding(
            get: { selectedReminderOffsets.value.contains(offset) },
            set: { isSelected in
                if isSelected {
                    selectedReminderOffsets.value.insert(offset)
                } else {
                    selectedReminderOffsets.value.remove(offset)
                }
            }
        )
    }

    private func save() {
        if let meeting {
            update(meeting)
        } else {
            createMeeting()
        }
    }

    private func createMeeting() {
        guard club.requireAttachment(onRemoval: dismiss.callAsFunction) else { return }
        let meeting = ClubMeeting(
            title: title.value.trimmed,
            scheduledAt: scheduledAt.value,
            hostName: hostName.value.trimmedOrNil ?? memberIdentity.name,
            hostMemberID: memberIdentity.memberID,
            location: location.value.trimmed,
            meetingURL: meetingURL.value.trimmed,
            reminderOffsets: Array(selectedReminderOffsets.value),
            agenda: agenda.value.trimmed
        )
        context.insert(meeting)
        club.addMeeting(meeting)
        meeting.upsertRSVP(
            memberID: memberIdentity.memberID,
            memberName: memberIdentity.name,
            status: .attending
        )
        if let currentSubmission, currentSubmission.isAttachedToContext {
            meeting.bookSubmission = currentSubmission
            DiscussionPromptLibrary.ensureStarterPrompts(for: currentSubmission, context: context)
        }
        do {
            try SharedClubSync.saveAndPublish(
                context: context,
                club: club,
                localMemberID: memberIdentity.memberID,
                localMemberName: memberIdentity.name
            )
            MeetingReminderScheduler.scheduleReminders(for: meeting, zoneName: club.cloudZoneName)
        } catch {
            meetingLogger.error("Failed to save meeting: \(error.localizedDescription)")
            context.rollbackFailedSave()
            saveErrorMessage = "Your meeting wasn't saved. Please try again."
            return
        }
        dismiss()
    }

    private func update(_ meeting: ClubMeeting) {
        guard meeting.requireAttachment(onRemoval: dismiss.callAsFunction),
              club.requireAttachment(onRemoval: dismiss.callAsFunction) else { return }
        meeting.title = title.value.trimmed
        meeting.scheduledAt = scheduledAt.value
        meeting.hostName = hostName.value.trimmedOrNil ?? memberIdentity.name
        if meeting.hostMemberID.trimmed.isEmpty {
            meeting.hostMemberID = memberIdentity.memberID
        }
        meeting.location = location.value.trimmed
        meeting.meetingURL = meetingURL.value.trimmed
        meeting.reminderOffsets = Array(selectedReminderOffsets.value)
        meeting.agenda = agenda.value.trimmed

        do {
            try ClubMeetingEditor.saveDetailsEdit(
                meeting,
                in: club,
                context: context,
                actorMemberID: memberIdentity.memberID,
                actorMemberName: memberIdentity.name
            )
            MeetingReminderScheduler.scheduleReminders(for: meeting, zoneName: club.cloudZoneName)
        } catch {
            meetingLogger.error("Failed to update meeting: \(error.localizedDescription)")
            context.rollbackFailedSave()
            saveErrorMessage = "Your meeting changes weren't saved. Please try again."
            return
        }
        dismiss()
    }
}

struct MeetingDetailView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Environment(\.openURL) private var openURL
    @Environment(MemberIdentity.self) private var memberIdentity
    @Bindable var meeting: ClubMeeting

    @State private var status = SyncedDraft(MeetingRSVPStatus.attending)
    @State private var bringingNote = SyncedDraft("")
    @State private var showingEditMeeting = false
    @State private var confirmingDelete = false
    @State private var saveErrorMessage: String?

    var body: some View {
        ClubModelDetail(meeting) {
            detail
        }
    }

    private var detail: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    Text(meeting.displayTitle)
                        .font(.headline.bold())
                        .foregroundStyle(BookLoomStyle.ink)
                    Label(meeting.scheduledAt.formatted(date: .abbreviated, time: .shortened), systemImage: "calendar")
                    if let directionsURL = MeetingDirections.directionsURL(for: meeting.location) {
                        Button {
                            openURL(directionsURL)
                        } label: {
                            Label(meeting.location.trimmed, systemImage: "mappin.and.ellipse")
                        }
                        .buttonStyle(.plain)
                        Link(destination: directionsURL) {
                            Label("Directions in Maps", systemImage: "map.fill")
                        }
                    }
                    if let url = ClubMeeting.validatedMeetingURL(from: meeting.meetingURL) {
                        Link(destination: url) {
                            Label("Open meeting link", systemImage: "video.fill")
                        }
                        Text("Opens \(url.host ?? "")")
                            .font(.caption)
                    }
                    if let book = meeting.bookSubmission, book.isAttachedToContext {
                        Label(book.displayTitle, systemImage: "book.closed.fill")
                    }
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .bookLoomCard(padding: 12)
            }
            .bookLoomListRow(top: 6, bottom: 8)

            Section {
                VStack(alignment: .leading, spacing: 12) {
                    Picker("RSVP", selection: $status.value) {
                        ForEach(MeetingRSVPStatus.allCases) { status in
                            Text(status.displayName).tag(status)
                        }
                    }
                    .pickerStyle(.segmented)

                    TextField("Bringing, hosting note, or dietary note", text: $bringingNote.value, axis: .vertical)
                        .lineLimit(1...4)
                        .textFieldStyle(.roundedBorder)

                    Button {
                        saveRSVP()
                    } label: {
                        Label("Save RSVP", systemImage: "checkmark.circle")
                    }
                    .buttonStyle(BookLoomProminentButtonStyle())
                    .bookLoomActionWidth()
                }
                .bookLoomCard(padding: 12)
            } header: {
                SectionTitle(title: "Your RSVP")
            }
            .bookLoomListRow()

            if !meeting.agenda.trimmed.isEmpty {
                Section {
                    Text(meeting.agenda.trimmed)
                        .font(.callout)
                        .foregroundStyle(BookLoomStyle.ink)
                        .fixedSize(horizontal: false, vertical: true)
                        .bookLoomCard(padding: 12)
                } header: {
                    SectionTitle(title: "Agenda")
                }
                .bookLoomListRow()
            }

            Section {
                let sortedRSVPs = (meeting.rsvps ?? []).sorted { $0.updatedAt > $1.updatedAt }
                if sortedRSVPs.isEmpty {
                    InlineEmptyState(systemImage: "person.2", title: "No RSVPs", message: "Responses appear here as members weigh in.")
                } else {
                    ForEach(sortedRSVPs) { rsvp in
                        HStack(alignment: .firstTextBaseline) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(rsvp.memberName.trimmedOrNil ?? "Unknown member")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(BookLoomStyle.ink)
                                if !rsvp.bringingNote.trimmed.isEmpty {
                                    Text(rsvp.bringingNote.trimmed)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Text(rsvp.status.displayName)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .bookLoomCard(padding: 10)
                    }
                }
            } header: {
                SectionTitle(title: "Responses", detail: "\((meeting.rsvps ?? []).count)")
            }
            .bookLoomListRow()
        }
        .bookLoomListStyle()
        .scrollContentBackground(.hidden)
        .bookLoomScreenBackground()
        .navigationTitle("Meeting")
        .bookLoomNavigationBar()
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    showingEditMeeting = true
                } label: {
                    Label("Edit", systemImage: "pencil")
                }
                .disabled(meeting.bookClub == nil)

                Button(action: saveCompletionToggle) {
                    Label(meeting.isCompleted ? "Reopen" : "Mark Complete", systemImage: meeting.isCompleted ? "arrow.uturn.backward" : "checkmark.seal")
                }

                if ClubItemDeletion.isCreator(meeting.hostMemberID, in: meeting.bookClub, memberID: memberIdentity.memberID) {
                    Button(role: .destructive) {
                        confirmingDelete = true
                    } label: {
                        Label("Delete Meeting", systemImage: "trash")
                    }
                }
            }
        }
        .sheet(isPresented: $showingEditMeeting) {
            if meeting.isAttachedToContext, let club = meeting.bookClub {
                ScheduleMeetingView(club: club, currentSubmission: meeting.bookSubmission, meeting: meeting)
            }
        }
        .confirmationDialog("Delete this meeting?", isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("Delete Meeting", role: .destructive, action: deleteMeeting)
        } message: {
            Text("It will be removed for everyone in the club, along with its RSVPs and reminders.")
        }
        .onChange(of: ownRSVP?.status ?? .attending, initial: true) { _, stored in
            status.load(stored)
        }
        .onChange(of: ownRSVP?.bringingNote ?? "", initial: true) { _, stored in
            bringingNote.load(stored)
        }
        .alert(
            "Couldn't Save Changes",
            isPresented: .presence(of: $saveErrorMessage),
            presenting: saveErrorMessage
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { message in
            Text(message)
        }
    }

    private var ownRSVP: MeetingRSVP? {
        meeting.rsvp(for: memberIdentity.memberID, memberName: memberIdentity.name)
    }

    private func saveRSVP() {
        guard meeting.requireAttachment(onRemoval: dismiss.callAsFunction) else { return }
        let saved = meeting.upsertRSVP(
            memberID: memberIdentity.memberID,
            memberName: memberIdentity.name,
            status: status.value,
            bringingNote: bringingNote.value
        )
        if saveMeetingChanges() {
            status.reset(saved.status)
            bringingNote.reset(saved.bringingNote)
        }
    }

    private func deleteMeeting() {
        guard meeting.requireAttachment(onRemoval: dismiss.callAsFunction), let club = meeting.bookClub else { return }
        do {
            // ClubModelDetail closes the screen once the delete is saved.
            try ClubItemDeletion.delete(
                meeting, in: club, context: context,
                actorMemberID: memberIdentity.memberID, actorMemberName: memberIdentity.name
            )
        } catch {
            meetingLogger.error("Failed to delete meeting: \(error.localizedDescription)")
            saveErrorMessage = "Your meeting wasn't deleted. Please try again."
        }
    }

    private func saveCompletionToggle() {
        guard meeting.requireAttachment(onRemoval: dismiss.callAsFunction) else { return }
        meeting.completedAt = meeting.isCompleted ? nil : .now
        guard let club = meeting.bookClub else {
            saveMeetingChanges()
            return
        }
        do {
            try ClubMeetingEditor.saveCompletionToggle(
                meeting,
                in: club,
                context: context,
                actorMemberID: memberIdentity.memberID,
                actorMemberName: memberIdentity.name
            )
            // Completing cancels pending reminders; reopening restores future ones.
            MeetingReminderScheduler.scheduleReminders(for: meeting, zoneName: club.cloudZoneName)
        } catch {
            meetingLogger.error("Failed to save meeting completion: \(error.localizedDescription)")
            saveErrorMessage = "Your meeting changes weren't saved. Please try again."
        }
    }

    @discardableResult
    private func saveMeetingChanges() -> Bool {
        do {
            try context.saveAndPublishIfNeeded(club: meeting.bookClub, memberIdentity: memberIdentity)
            return true
        } catch {
            meetingLogger.error("Failed to save meeting changes: \(error.localizedDescription)")
            context.rollbackFailedSave()
            saveErrorMessage = "Your meeting changes weren't saved. Please try again."
            return false
        }
    }
}
