import SwiftUI
import SwiftData

/// Top-level Schedule tab. Lists upcoming and past meetings for the active
/// club and lets members schedule the next discussion.
struct ScheduleTabView: View {
    var body: some View {
        ClubScopedScaffold(title: "Schedule") { club in
            ScheduleTabContent(club: club)
        }
    }
}

private struct ScheduleTabContent: View {
    let club: BookClub
    @Query private var meetings: [ClubMeeting]
    @State private var showingScheduleMeeting = false

    init(club: BookClub) {
        self.club = club
        let clubID = club.persistentModelID
        _meetings = Query(
            filter: #Predicate<ClubMeeting> { $0.bookClub?.persistentModelID == clubID },
            sort: \.scheduledAt
        )
    }

    var body: some View {
        // A meeting stays upcoming at its exact start. Refresh just after
        // each start so an open Schedule moves it to Past without polling.
        let now = Date.now
        let transitions = meetings.compactMap { meeting in
            meeting.isPast(asOf: now) ? nil : meeting.scheduledAt.addingTimeInterval(1)
        }
        TimelineView(.explicit([now] + transitions)) { timeline in
            schedule(ClubMeetingSections(meetings: meetings, asOf: timeline.date))
        }
    }

    private func schedule(_ sections: ClubMeetingSections) -> some View {
        let upcoming = sections.upcoming
        let past = sections.past
        let currentRead = club.sections.current

        return List {
            Section {
                if upcoming.isEmpty && past.isEmpty {
                    InlineEmptyState(
                        systemImage: "calendar",
                        title: "No Meetings Yet",
                        message: currentRead == nil
                            ? "Pick a current book before scheduling the next discussion."
                            : "Schedule the next discussion for the current read."
                    )
                    .bookLoomListRow()
                } else if upcoming.isEmpty {
                    InlineEmptyState(
                        systemImage: "calendar.badge.plus",
                        title: "No Upcoming Meetings",
                        message: currentRead == nil
                            ? "Pick a current book before scheduling the next discussion."
                            : "Schedule the next discussion for the current read."
                    )
                    .bookLoomListRow()
                } else {
                    ForEach(upcoming) { meeting in
                        NavigationLink(value: meeting) {
                            MeetingRow(meeting: meeting)
                        }
                        .bookLoomListRow()
                    }
                }
            } header: {
                if !upcoming.isEmpty {
                    SectionTitle(title: "Upcoming", detail: "\(upcoming.count)")
                }
            }

            if !past.isEmpty {
                Section {
                    ForEach(past) { meeting in
                        NavigationLink(value: meeting) {
                            MeetingRow(meeting: meeting)
                        }
                        .bookLoomListRow()
                    }
                } header: {
                    SectionTitle(title: "Past", detail: "\(past.count)")
                }
            }
        }
        .bookLoomListStyle()
        .scrollContentBackground(.hidden)
        .bookLoomScreenBackground()
        .navigationDestination(for: ClubMeeting.self) { meeting in
            MeetingDetailView(meeting: meeting)
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showingScheduleMeeting = true
                } label: {
                    Label("Schedule Meeting", systemImage: "calendar.badge.plus")
                }
                .disabled(currentRead == nil)
            }
        }
        .sheet(isPresented: $showingScheduleMeeting) {
            ScheduleMeetingView(club: club, currentSubmission: currentRead)
        }
    }
}
