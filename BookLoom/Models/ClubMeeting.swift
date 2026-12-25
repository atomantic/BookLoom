import Foundation
import SwiftData

enum MeetingRSVPStatus: String, CaseIterable, Identifiable {
    case attending
    case maybe
    case declined

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .attending: "Going"
        case .maybe: "Maybe"
        case .declined: "Can't Go"
        }
    }
}

enum MeetingReminderOffset: Int, CaseIterable, Identifiable {
    case atTime = 0
    case fifteenMinutes = 15
    case oneHour = 60
    case oneDay = 1440

    var id: Int { rawValue }

    var displayName: String {
        switch self {
        case .atTime: "At time"
        case .fifteenMinutes: "15 min"
        case .oneHour: "1 hour"
        case .oneDay: "1 day"
        }
    }
}

@Model
final class ClubMeeting {
    /// Stable cross-account identifier. Generated at insert; preserved across
    /// CKShare snapshot merges so two devices reconcile to one row.
    var meetingID: String = UUID().uuidString
    var title: String = ""
    var scheduledAt: Date = Date.now
    var hostName: String = ""
    var hostMemberID: String = ""
    var location: String = ""
    var meetingURL: String = ""
    var reminderOffsetsRaw: String = "1440,60"
    var agenda: String = ""
    var createdAt: Date = Date.now
    var completedAt: Date? = nil

    var bookClub: BookClub? = nil
    var bookSubmission: BookSubmission? = nil

    @Relationship(deleteRule: .cascade, inverse: \MeetingRSVP.meeting)
    var rsvps: [MeetingRSVP]? = nil

    init(
        title: String = "",
        scheduledAt: Date = .now,
        hostName: String = "",
        hostMemberID: String = "",
        location: String = "",
        meetingURL: String = "",
        reminderOffsets: [Int] = [MeetingReminderOffset.oneDay.rawValue, MeetingReminderOffset.oneHour.rawValue],
        agenda: String = "",
        createdAt: Date = .now
    ) {
        self.title = title
        self.scheduledAt = scheduledAt
        self.hostName = hostName
        self.hostMemberID = hostMemberID
        self.location = location
        self.meetingURL = meetingURL
        self.reminderOffsetsRaw = Self.encodeReminderOffsets(reminderOffsets)
        self.agenda = agenda
        self.createdAt = createdAt
    }

    var reminderOffsets: [Int] {
        get { Self.decodeReminderOffsets(reminderOffsetsRaw) }
        set { reminderOffsetsRaw = Self.encodeReminderOffsets(newValue) }
    }

    var isCompleted: Bool { completedAt != nil }

    /// Returns a URL only for a plain `https://` link with a host and no userinfo.
    /// Meeting links arrive from other club members' snapshots, so anything else
    /// (smb:, file:, custom app schemes, tel:, embedded credentials) must not be opened.
    static func validatedMeetingURL(from raw: String) -> URL? {
        guard let trimmed = raw.trimmedOrNil,
              let components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              hasValidExplicitPort(in: trimmed)
        else { return nil }
        return components.url
    }

    /// A missing port is fine. An explicit one must parse as an integer in 1...65535,
    /// which `URLComponents.port` alone does not guarantee (it returns nil on overflow).
    private static func hasValidExplicitPort(in urlString: String) -> Bool {
        guard let schemeEnd = urlString.range(of: "://") else { return false }
        let authority = urlString[schemeEnd.upperBound...].prefix { $0 != "/" && $0 != "?" && $0 != "#" }
        guard let hostPort = authority.split(separator: "@", omittingEmptySubsequences: false).last else { return true }
        let portText: Substring
        if hostPort.hasPrefix("[") {
            // Bracketed IPv6 literal: colons inside the brackets are address separators.
            guard let close = hostPort.lastIndex(of: "]") else { return false }
            let tail = hostPort[hostPort.index(after: close)...]
            if tail.isEmpty { return true }
            guard tail.first == ":" else { return false }
            portText = tail.dropFirst()
        } else {
            guard let colon = hostPort.lastIndex(of: ":") else { return true }
            portText = hostPort[hostPort.index(after: colon)...]
        }
        guard let port = Int(portText) else { return false }
        return (1...65535).contains(port)
    }

    /// The trimmed link when it passes `validatedMeetingURL`, otherwise an empty string.
    static func sanitizedMeetingURLString(_ raw: String) -> String {
        validatedMeetingURL(from: raw) == nil ? "" : raw.trimmed
    }

    var displayTitle: String {
        title.trimmedOrNil ?? bookSubmission?.displayTitle ?? "Book Club Meeting"
    }

    @discardableResult
    func upsertRSVP(memberID: String, memberName: String, status: MeetingRSVPStatus, bringingNote: String = "") -> MeetingRSVP {
        let normalizedID = memberID.trimmedOrNil ?? memberName.trimmed
        if let existing = (rsvps ?? []).first(where: { $0.matches(memberID: normalizedID, memberName: memberName) }) {
            existing.memberID = normalizedID
            existing.memberName = memberName
            existing.status = status
            existing.bringingNote = bringingNote.trimmed
            existing.updatedAt = .now
            return existing
        }

        let rsvp = MeetingRSVP(
            memberID: normalizedID,
            memberName: memberName,
            status: status,
            bringingNote: bringingNote.trimmed
        )
        var updated = rsvps ?? []
        updated.append(rsvp)
        rsvps = updated
        rsvp.meeting = self
        return rsvp
    }

    func rsvp(for memberID: String, memberName: String) -> MeetingRSVP? {
        let normalizedID = memberID.trimmedOrNil ?? memberName.trimmed
        return (rsvps ?? []).first { $0.matches(memberID: normalizedID, memberName: memberName) }
    }

    private static func encodeReminderOffsets(_ offsets: [Int]) -> String {
        offsets
            .filter { $0 >= 0 }
            .sorted(by: >)
            .map(String.init)
            .joined(separator: ",")
    }

    private static func decodeReminderOffsets(_ rawValue: String) -> [Int] {
        rawValue
            .split(separator: ",")
            .compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            .filter { $0 >= 0 }
            .sorted(by: >)
    }
}

@Model
final class MeetingRSVP {
    var memberID: String = ""
    var memberName: String = ""
    var statusRaw: String = MeetingRSVPStatus.attending.rawValue
    var bringingNote: String = ""
    var updatedAt: Date = Date.now

    var meeting: ClubMeeting? = nil

    init(
        memberID: String = "",
        memberName: String = "",
        status: MeetingRSVPStatus = .attending,
        bringingNote: String = "",
        updatedAt: Date = .now
    ) {
        self.memberID = memberID
        self.memberName = memberName
        self.statusRaw = status.rawValue
        self.bringingNote = bringingNote
        self.updatedAt = updatedAt
    }

    var status: MeetingRSVPStatus {
        get { MeetingRSVPStatus(rawValue: statusRaw) ?? .attending }
        set { statusRaw = newValue.rawValue }
    }

    func matches(memberID: String, memberName: String) -> Bool {
        MemberIdentityMatch.matches(
            storedMemberID: self.memberID,
            storedMemberName: self.memberName,
            memberID: memberID,
            memberName: memberName
        )
    }
}
