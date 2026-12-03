import Foundation
import GoogleSignIn
import OSLog
import UIKit

private let authLogger = Logger(subsystem: "GoogleCalendarService", category: "auth")

@MainActor
final class GoogleCalendarService {
    enum AuthState: Equatable {
        case signedOut
        case signedIn(email: String)
        case unavailable(String)
    }

    private let calendarListScope = "https://www.googleapis.com/auth/calendar.calendarlist.readonly"
    private let calendarEventsScope = "https://www.googleapis.com/auth/calendar.events"
    private let tasksScope = "https://www.googleapis.com/auth/tasks"
    private let googleTaskListIDPrefix = "google-tasks:"

    /// Called after a previously working Google session was rejected and cleared,
    /// so the UI can ask the user to sign in again.
    var onSessionExpired: (() -> Void)?

    var authState: AuthState {
        configureSignInIfPossible()

        if let user = GIDSignIn.sharedInstance.currentUser {
            return .signedIn(email: user.profile?.email ?? L.tr("Google Account", language: .system))
        }

        if clientID == nil {
            return .unavailable(L.tr("Google OAuth client ID is not configured.", language: .system))
        }

        if !hasCallbackURLScheme {
            return .unavailable(L.tr("Google callback URL scheme is not configured.", language: .system))
        }

        return .signedOut
    }

    func restorePreviousSignInIfPossible() async {
        configureSignInIfPossible()
        guard clientID != nil, hasCallbackURLScheme else { return }
        // An in-memory user is already restored; token refresh happens lazily per request.
        guard GIDSignIn.sharedInstance.currentUser == nil else { return }
        do {
            _ = try await GIDSignIn.sharedInstance.restorePreviousSignIn()
        } catch {
            handleAuthFailure(error, context: "restorePreviousSignIn")
        }
    }

    func signIn(presentingViewController: UIViewController) async throws -> AuthState {
        guard clientID != nil else {
            throw NSError(
                domain: "GoogleCalendarService",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: L.tr("Missing GIDClientID in Info.plist.", language: .system)]
            )
        }

        guard hasCallbackURLScheme else {
            throw NSError(
                domain: "GoogleCalendarService",
                code: 4,
                userInfo: [NSLocalizedDescriptionKey: L.tr("Missing reversed Google client ID URL scheme in Info.plist.", language: .system)]
            )
        }

        configureSignInIfPossible()
        await discardStaleSessionIfNeeded()
        let result = try await GIDSignIn.sharedInstance.signIn(
            withPresenting: presentingViewController,
            hint: nil,
            additionalScopes: [calendarListScope, calendarEventsScope, tasksScope]
        )
        return authState(for: result.user)
    }

    private func configureSignInIfPossible() {
        guard let clientID else { return }
        GIDSignIn.sharedInstance.configuration = GIDConfiguration(clientID: clientID, serverClientID: serverClientID)
    }

    func signOut() {
        GIDSignIn.sharedInstance.signOut()
    }

    private func authState(for user: GIDGoogleUser) -> AuthState {
        .signedIn(email: user.profile?.email ?? L.tr("Google Account", language: .system))
    }

    private func signedInUser() async throws -> GIDGoogleUser {
        configureSignInIfPossible()

        if let currentUser = GIDSignIn.sharedInstance.currentUser {
            do {
                return try await currentUser.refreshTokensIfNeeded()
            } catch {
                throw handleAuthFailure(error, context: "refreshTokensIfNeeded", requestExpectsSession: true)
            }
        }

        guard clientID != nil, hasCallbackURLScheme else {
            throw noSignedInUserError(underlying: nil)
        }

        do {
            let restoredUser = try await GIDSignIn.sharedInstance.restorePreviousSignIn()
            return try await restoredUser.refreshTokensIfNeeded()
        } catch {
            throw handleAuthFailure(error, context: "restoreForRequest", requestExpectsSession: true)
        }
    }

    private func discardStaleSessionIfNeeded() async {
        guard let currentUser = GIDSignIn.sharedInstance.currentUser else { return }

        do {
            _ = try await currentUser.refreshTokensIfNeeded()
        } catch {
            // An interactive sign-in follows immediately, so don't prompt again.
            handleAuthFailure(error, context: "discardStaleSession", notifiesExpiry: false)
        }
    }

    /// Signs out only when Google says the saved credentials are no longer usable
    /// (refresh token revoked/expired, or nothing in the keychain). Transient
    /// failures such as being offline keep the session so the next attempt can succeed.
    @discardableResult
    private func handleAuthFailure(
        _ error: Error,
        context: String,
        notifiesExpiry: Bool = true,
        requestExpectsSession: Bool = false
    ) -> Error {
        let nsError = error as NSError
        let terminal = Self.isTerminalAuthError(nsError)
        // "Nothing in the keychain" at launch on a fresh install is not an expiry.
        // It is when an API call needed the session, the in-memory user was lost,
        // or Google rejected the refresh token.
        let hadSession = requestExpectsSession
            || GIDSignIn.sharedInstance.currentUser != nil
            || Self.isTokenEndpointRejection(nsError)
        authLogger.error("\(context, privacy: .public) failed: \(nsError.domain, privacy: .public) code=\(nsError.code, privacy: .public) terminal=\(terminal, privacy: .public) \(nsError.localizedDescription, privacy: .public)")

        guard terminal else { return error }
        GIDSignIn.sharedInstance.signOut()
        if hadSession && notifiesExpiry {
            onSessionExpired?()
        }
        return noSignedInUserError(underlying: nsError)
    }

    private static func isTokenEndpointRejection(_ error: NSError) -> Bool {
        if error.domain == "org.openid.appauth.oauth_token" { return true }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
            return isTokenEndpointRejection(underlying)
        }
        return false
    }

    private static func isTerminalAuthError(_ error: NSError) -> Bool {
        switch (error.domain, error.code) {
        case (GIDSignInError.errorDomain, GIDSignInError.Code.hasNoAuthInKeychain.rawValue):
            return true
        case ("org.openid.appauth.oauth_token", _):
            // OIDOAuthTokenErrorDomain: the token endpoint rejected the refresh token
            // (e.g. invalid_grant after revocation or expiry).
            return true
        default:
            if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
                return isTerminalAuthError(underlying)
            }
            return false
        }
    }

    /// True when the error means the user has to sign in to Google again.
    static func isSignInRequired(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == "GoogleCalendarService" && nsError.code == 2
    }

    private func noSignedInUserError(underlying: NSError?) -> NSError {
        var userInfo: [String: Any] = [
            NSLocalizedDescriptionKey: L.tr("No signed-in Google user.", language: .system)
        ]
        if let underlying {
            userInfo[NSUnderlyingErrorKey] = underlying
        }
        return NSError(domain: "GoogleCalendarService", code: 2, userInfo: userInfo)
    }

    func fetchCalendars() async throws -> [CalendarSource] {
        var pageToken: String?
        var items: [GoogleCalendarListItem] = []

        repeat {
            var queryItems = [
                URLQueryItem(name: "maxResults", value: "250")
            ]

            if let pageToken {
                queryItems.append(URLQueryItem(name: "pageToken", value: pageToken))
            }

            let data = try await authorizedRequest(
                path: "/users/me/calendarList",
                queryItems: queryItems
            )

            let response = try JSONDecoder().decode(CalendarListResponse.self, from: data)
            items.append(contentsOf: response.items)
            pageToken = response.nextPageToken
        } while pageToken != nil

        if let primary = try? await fetchPrimaryCalendar(),
           !items.contains(where: { $0.id == primary.id }) {
            items.insert(primary, at: 0)
        }

        let calendarSources = items.map { item in
            CalendarSource(
                id: item.id,
                provider: .google,
                kind: .event,
                title: item.summary,
                titleOverride: nil,
                colorHex: (item.backgroundColor ?? "#4285F4").trimmingPrefix("#"),
                colorOverrideHex: nil,
                isVisible: item.selected ?? true,
                isWritable: item.accessRole != "reader" && item.accessRole != "freeBusyReader"
            )
        }

        let taskSources: [CalendarSource]
        do {
            taskSources = try await fetchTaskLists()
        } catch {
            print("Google Tasks lists fetch failed: \(error.localizedDescription)")
            taskSources = []
        }
        return calendarSources + taskSources
    }

    private func fetchPrimaryCalendar() async throws -> GoogleCalendarListItem {
        let data = try await authorizedRequest(
            path: "/users/me/calendarList/primary",
            queryItems: []
        )
        return try JSONDecoder().decode(GoogleCalendarListItem.self, from: data)
    }

    func fetchEvents(
        in interval: DateInterval,
        calendars: [CalendarSource],
        showsCompletedTasks: Bool = true
    ) async throws -> [CalendarEvent] {
        var result: [CalendarEvent] = []
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        for calendar in calendars where calendar.isVisible && calendar.kind == .event {
            var pageToken: String?

            repeat {
                var queryItems = [
                    URLQueryItem(name: "singleEvents", value: "true"),
                    URLQueryItem(name: "orderBy", value: "startTime"),
                    URLQueryItem(name: "maxResults", value: "2500"),
                    URLQueryItem(name: "timeMin", value: formatter.string(from: interval.start)),
                    URLQueryItem(name: "timeMax", value: formatter.string(from: interval.end))
                ]

                if let pageToken {
                    queryItems.append(URLQueryItem(name: "pageToken", value: pageToken))
                }

                let data = try await authorizedRequest(
                    path: "/calendars/\(calendar.id.urlPathEncoded)/events",
                    queryItems: queryItems
                )

                let response = try JSONDecoder().decode(EventListResponse.self, from: data)
                result.append(contentsOf: response.items.compactMap { item in
                    guard let start = item.start.resolvedDate,
                          let end = item.end.resolvedDate else {
                        return nil
                    }

                    return CalendarEvent(
                        id: item.id,
                        calendarID: calendar.id,
                        recurringEventID: item.recurringEventId,
                        kind: .event,
                        title: item.summary?.isEmpty == false ? item.summary! : L.tr("Untitled", language: .system),
                        location: item.location,
                        notes: item.description,
                        startDate: start,
                        endDate: end,
                        isAllDay: item.start.date != nil,
                        repeatOption: item.recurrence?.first.flatMap(Self.repeatOption) ?? .never,
                        invitees: item.attendees?.compactMap(\.email) ?? [],
                        attachmentURL: item.attachments?.first?.fileUrl,
                        alertOption: EventAlertOption.option(for: item.reminders?.firstOverrideMinutes.map { TimeInterval(-$0 * 60) }),
                        visibility: item.visibility.flatMap(EventVisibilityOption.googleValue) ?? .default,
                        availability: item.transparency == "transparent" ? .free : .busy
                    )
                })
                pageToken = response.nextPageToken
            } while pageToken != nil
        }

        do {
            let taskEvents = try await fetchTasks(
                in: interval,
                taskLists: calendars.filter { $0.isVisible && $0.kind == .reminder },
                showsCompletedTasks: showsCompletedTasks
            )
            result.append(contentsOf: taskEvents)
        } catch {
            print("Google Tasks fetch failed: \(error.localizedDescription)")
        }

        return result.sorted { $0.startDate < $1.startDate }
    }

    private func fetchTaskLists() async throws -> [CalendarSource] {
        var pageToken: String?
        var items: [GoogleTaskListItem] = []

        repeat {
            var queryItems = [
                URLQueryItem(name: "maxResults", value: "100")
            ]

            if let pageToken {
                queryItems.append(URLQueryItem(name: "pageToken", value: pageToken))
            }

            let data = try await authorizedRequest(
                baseURLString: "https://tasks.googleapis.com/tasks/v1",
                path: "/users/@me/lists",
                queryItems: queryItems
            )

            let response = try JSONDecoder().decode(GoogleTaskListsResponse.self, from: data)
            items.append(contentsOf: response.items ?? [])
            pageToken = response.nextPageToken
        } while pageToken != nil

        return items.map { item in
            CalendarSource(
                id: taskSourceID(for: item.id),
                provider: .google,
                kind: .reminder,
                title: item.title.isEmpty ? L.tr("Google Tasks", language: .system) : item.title,
                titleOverride: nil,
                colorHex: "FF9500",
                colorOverrideHex: nil,
                isVisible: true,
                isWritable: true
            )
        }
    }

    private func fetchTasks(
        in interval: DateInterval,
        taskLists: [CalendarSource],
        showsCompletedTasks: Bool
    ) async throws -> [CalendarEvent] {
        var result: [CalendarEvent] = []
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        for taskList in taskLists {
            guard let taskListID = taskListID(from: taskList.id) else { continue }
            var pageToken: String?

            repeat {
                var queryItems = [
                    URLQueryItem(name: "maxResults", value: "100"),
                    URLQueryItem(name: "showCompleted", value: showsCompletedTasks ? "true" : "false"),
                    URLQueryItem(name: "showDeleted", value: "false"),
                    URLQueryItem(name: "showHidden", value: "true"),
                    URLQueryItem(name: "showAssigned", value: "true"),
                    URLQueryItem(name: "dueMin", value: formatter.string(from: interval.start)),
                    URLQueryItem(name: "dueMax", value: formatter.string(from: interval.end))
                ]

                if let pageToken {
                    queryItems.append(URLQueryItem(name: "pageToken", value: pageToken))
                }

                let data = try await authorizedRequest(
                    baseURLString: "https://tasks.googleapis.com/tasks/v1",
                    path: "/lists/\(taskListID.urlPathEncoded)/tasks",
                    queryItems: queryItems
                )

                let response = try JSONDecoder().decode(GoogleTasksResponse.self, from: data)
                result.append(contentsOf: (response.items ?? []).compactMap { item in
                    guard item.deleted != true,
                          showsCompletedTasks || item.status != "completed",
                          let dueDate = item.dueDate else {
                        return nil
                    }

                    let isAllDay = !item.dueIncludesTime
                    let startDate = isAllDay ? Calendar.current.startOfDay(for: dueDate) : dueDate
                    let endDate = isAllDay
                        ? Calendar.current.date(byAdding: .day, value: 1, to: startDate) ?? startDate.addingTimeInterval(86400)
                        : dueDate.addingTimeInterval(60 * 30)

                    return CalendarEvent(
                        id: "google-task:\(taskListID):\(item.id)",
                        calendarID: taskList.id,
                        recurringEventID: nil,
                        kind: .reminder,
                        title: item.title?.isEmpty == false ? item.title! : L.tr("Untitled Reminder", language: .system),
                        location: nil,
                        notes: item.notes,
                        startDate: startDate,
                        endDate: endDate,
                        isAllDay: isAllDay,
                        isCompleted: item.status == "completed"
                    )
                })
                pageToken = response.nextPageToken
            } while pageToken != nil
        }

        return result
    }

    func createEvent(
        title: String,
        startDate: Date,
        endDate: Date,
        isAllDay: Bool,
        calendarID: String,
        location: String? = nil,
        notes: String? = nil,
        repeatOption: EventRepeatOption = .never,
        invitees: [String] = [],
        attachmentURL: String? = nil,
        alertOption: EventAlertOption = .none,
        visibility: EventVisibilityOption = .default,
        availability: EventAvailabilityOption = .busy
    ) async throws -> CalendarEvent {
        let payload = GoogleCreateEventRequest(
            summary: title.isEmpty ? L.tr("Untitled", language: .system) : title,
            location: location,
            description: notes,
            start: .init(date: isAllDay ? DateFormatter.googleCalendarDay.string(from: startDate) : nil,
                         dateTime: isAllDay ? nil : makeGoogleDateTimeFormatter().string(from: startDate)),
            end: .init(
                date: isAllDay ? DateFormatter.googleCalendarDay.string(from: max(endDate, startDate.addingTimeInterval(86400))) : nil,
                dateTime: isAllDay ? nil : makeGoogleDateTimeFormatter().string(from: max(endDate, startDate.addingTimeInterval(60)))
            ),
            recurrence: recurrence(for: repeatOption),
            attendees: invitees.map { GoogleEventAttendee(email: $0) },
            attachments: attachmentURL.flatMap { URL(string: $0) == nil ? nil : [GoogleEventAttachment(fileUrl: $0, title: URL(string: $0)?.lastPathComponent)] },
            reminders: GoogleEventReminders(useDefault: alertOption == .none, overrides: alertOption.googleOverrides),
            visibility: visibility.googleValue,
            transparency: availability == .free ? "transparent" : "opaque"
        )

        let body = try JSONEncoder().encode(payload)
        let data = try await authorizedRequest(
            path: "/calendars/\(calendarID.urlPathEncoded)/events",
            queryItems: attachmentURL == nil ? [] : [URLQueryItem(name: "supportsAttachments", value: "true")],
            method: "POST",
            body: body
        )
        let item = try JSONDecoder().decode(GoogleCalendarEventItem.self, from: data)
        return try calendarEvent(from: item, calendarID: calendarID)
    }

    func updateEvent(
        eventID: String,
        title: String,
        startDate: Date,
        endDate: Date,
        isAllDay: Bool,
        calendarID: String,
        location: String? = nil,
        notes: String? = nil,
        repeatOption: EventRepeatOption = .never,
        invitees: [String] = [],
        attachmentURL: String? = nil,
        alertOption: EventAlertOption = .none,
        visibility: EventVisibilityOption = .default,
        availability: EventAvailabilityOption = .busy,
        recurringEventID: String? = nil,
        editScope: RecurringEventEditScope = .thisEvent
    ) async throws {
        let targetEventID = editScope == .futureEvents ? (recurringEventID ?? eventID) : eventID
        let payload = GoogleCreateEventRequest(
            summary: title.isEmpty ? L.tr("Untitled", language: .system) : title,
            location: location,
            description: notes,
            start: .init(date: isAllDay ? DateFormatter.googleCalendarDay.string(from: startDate) : nil,
                         dateTime: isAllDay ? nil : makeGoogleDateTimeFormatter().string(from: startDate)),
            end: .init(
                date: isAllDay ? DateFormatter.googleCalendarDay.string(from: max(endDate, startDate.addingTimeInterval(86400))) : nil,
                dateTime: isAllDay ? nil : makeGoogleDateTimeFormatter().string(from: max(endDate, startDate.addingTimeInterval(60)))
            ),
            recurrence: recurrence(for: repeatOption),
            attendees: invitees.map { GoogleEventAttendee(email: $0) },
            attachments: attachmentURL.flatMap { URL(string: $0) == nil ? nil : [GoogleEventAttachment(fileUrl: $0, title: URL(string: $0)?.lastPathComponent)] },
            reminders: GoogleEventReminders(useDefault: alertOption == .none, overrides: alertOption.googleOverrides),
            visibility: visibility.googleValue,
            transparency: availability == .free ? "transparent" : "opaque"
        )

        let body = try JSONEncoder().encode(payload)
        _ = try await authorizedRequest(
            path: "/calendars/\(calendarID.urlPathEncoded)/events/\(targetEventID.urlPathEncoded)",
            queryItems: attachmentURL == nil ? [] : [URLQueryItem(name: "supportsAttachments", value: "true")],
            method: "PUT",
            body: body
        )
    }

    func moveEvent(eventID: String, fromCalendarID: String, toCalendarID: String) async throws {
        _ = try await authorizedRequest(
            path: "/calendars/\(fromCalendarID.urlPathEncoded)/events/\(eventID.urlPathEncoded)/move",
            queryItems: [URLQueryItem(name: "destination", value: toCalendarID)],
            method: "POST"
        )
    }

    func deleteEvent(
        eventID: String,
        calendarID: String,
        recurringEventID: String? = nil,
        deleteScope: RecurringEventDeleteScope = .thisEvent
    ) async throws {
        let targetEventID = deleteScope == .allEvents ? (recurringEventID ?? eventID) : eventID
        _ = try await authorizedRequest(
            path: "/calendars/\(calendarID.urlPathEncoded)/events/\(targetEventID.urlPathEncoded)",
            queryItems: [],
            method: "DELETE"
        )
    }

    func createTask(
        title: String,
        dueDate: Date,
        isAllDay: Bool,
        calendarID: String,
        notes: String? = nil
    ) async throws -> CalendarEvent {
        guard let taskListID = taskListID(from: calendarID) else {
            throw NSError(domain: "GoogleCalendarService", code: 5, userInfo: [NSLocalizedDescriptionKey: L.tr("Google task could not be found.", language: .system)])
        }

        let payload = GoogleUpdateTaskRequest(
            title: title.isEmpty ? L.tr("Untitled Reminder", language: .system) : title,
            notes: notes,
            due: googleTaskDueString(from: dueDate, isAllDay: isAllDay),
            status: nil
        )
        let body = try JSONEncoder().encode(payload)

        let data = try await authorizedRequest(
            baseURLString: "https://tasks.googleapis.com/tasks/v1",
            path: "/lists/\(taskListID.urlPathEncoded)/tasks",
            queryItems: [],
            method: "POST",
            body: body
        )
        let item = try JSONDecoder().decode(GoogleTaskItem.self, from: data)
        return try taskEvent(from: item, taskListID: taskListID, calendarID: calendarID)
    }

    func updateTask(
        eventID: String,
        title: String,
        dueDate: Date,
        isAllDay: Bool,
        notes: String? = nil
    ) async throws {
        let identity = try taskIdentity(fromEventID: eventID)
        let payload = GoogleUpdateTaskRequest(
            title: title.isEmpty ? L.tr("Untitled Reminder", language: .system) : title,
            notes: notes,
            due: googleTaskDueString(from: dueDate, isAllDay: isAllDay),
            status: nil
        )
        let body = try JSONEncoder().encode(payload)

        _ = try await authorizedRequest(
            baseURLString: "https://tasks.googleapis.com/tasks/v1",
            path: "/lists/\(identity.taskListID.urlPathEncoded)/tasks/\(identity.taskID.urlPathEncoded)",
            queryItems: [],
            method: "PATCH",
            body: body
        )
    }

    func setTaskCompletion(eventID: String, isCompleted: Bool) async throws {
        let identity = try taskIdentity(fromEventID: eventID)
        let payload = GoogleUpdateTaskRequest(
            title: nil,
            notes: nil,
            due: nil,
            status: isCompleted ? "completed" : "needsAction"
        )
        let body = try JSONEncoder().encode(payload)

        _ = try await authorizedRequest(
            baseURLString: "https://tasks.googleapis.com/tasks/v1",
            path: "/lists/\(identity.taskListID.urlPathEncoded)/tasks/\(identity.taskID.urlPathEncoded)",
            queryItems: [],
            method: "PATCH",
            body: body
        )
    }

    func deleteTask(eventID: String) async throws {
        let identity = try taskIdentity(fromEventID: eventID)

        _ = try await authorizedRequest(
            baseURLString: "https://tasks.googleapis.com/tasks/v1",
            path: "/lists/\(identity.taskListID.urlPathEncoded)/tasks/\(identity.taskID.urlPathEncoded)",
            queryItems: [],
            method: "DELETE"
        )
    }

    private func authorizedRequest(
        baseURLString: String = "https://www.googleapis.com/calendar/v3",
        path: String,
        queryItems: [URLQueryItem],
        method: String = "GET",
        body: Data? = nil
    ) async throws -> Data {
        let user = try await signedInUser()

        var components = URLComponents(string: "\(baseURLString)\(path)")!
        components.queryItems = queryItems

        var request = URLRequest(url: components.url!)
        request.httpMethod = method
        request.timeoutInterval = 20
        request.setValue("Bearer \(user.accessToken.tokenString)", forHTTPHeaderField: "Authorization")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw NSError(
                domain: "GoogleCalendarService",
                code: 3,
                userInfo: [
                    NSLocalizedDescriptionKey: String(data: data, encoding: .utf8) ?? L.tr("Google Calendar API request failed.", language: .system),
                    "httpStatusCode": (response as? HTTPURLResponse)?.statusCode ?? -1
                ]
            )
        }

        return data
    }

    private func taskSourceID(for taskListID: String) -> String {
        googleTaskListIDPrefix + taskListID
    }

    private func taskListID(from sourceID: String) -> String? {
        guard sourceID.hasPrefix(googleTaskListIDPrefix) else { return nil }
        return String(sourceID.dropFirst(googleTaskListIDPrefix.count))
    }

    private func taskIdentity(fromEventID eventID: String) throws -> (taskListID: String, taskID: String) {
        let prefix = "google-task:"
        guard eventID.hasPrefix(prefix) else {
            throw NSError(domain: "GoogleCalendarService", code: 5, userInfo: [NSLocalizedDescriptionKey: L.tr("Google task could not be found.", language: .system)])
        }

        let value = eventID.dropFirst(prefix.count)
        let parts = value.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else {
            throw NSError(domain: "GoogleCalendarService", code: 5, userInfo: [NSLocalizedDescriptionKey: L.tr("Google task could not be found.", language: .system)])
        }

        return (parts[0], parts[1])
    }

    private func googleTaskDueString(from date: Date, isAllDay: Bool) -> String {
        let dueDate = isAllDay ? Calendar.current.startOfDay(for: date) : date
        return makeGoogleDateTimeFormatter().string(from: dueDate)
    }

    private func calendarEvent(from item: GoogleCalendarEventItem, calendarID: String) throws -> CalendarEvent {
        guard let start = item.start.resolvedDate,
              let end = item.end.resolvedDate else {
            throw NSError(
                domain: "GoogleCalendarService",
                code: 6,
                userInfo: [NSLocalizedDescriptionKey: L.tr("Google Calendar event response was missing dates.", language: .system)]
            )
        }

        return CalendarEvent(
            id: item.id,
            calendarID: calendarID,
            recurringEventID: item.recurringEventId,
            kind: .event,
            title: item.summary?.isEmpty == false ? item.summary! : L.tr("Untitled", language: .system),
            location: item.location,
            notes: item.description,
            startDate: start,
            endDate: end,
            isAllDay: item.start.date != nil,
            repeatOption: item.recurrence?.first.flatMap(Self.repeatOption) ?? .never,
            invitees: item.attendees?.compactMap(\.email) ?? [],
            attachmentURL: item.attachments?.first?.fileUrl,
            alertOption: EventAlertOption.option(for: item.reminders?.firstOverrideMinutes.map { TimeInterval(-$0 * 60) }),
            visibility: item.visibility.flatMap(EventVisibilityOption.googleValue) ?? .default,
            availability: item.transparency == "transparent" ? .free : .busy
        )
    }

    private func taskEvent(from item: GoogleTaskItem, taskListID: String, calendarID: String) throws -> CalendarEvent {
        guard item.deleted != true,
              let dueDate = item.dueDate else {
            throw NSError(
                domain: "GoogleCalendarService",
                code: 7,
                userInfo: [NSLocalizedDescriptionKey: L.tr("Google Tasks response was missing a due date.", language: .system)]
            )
        }

        let isAllDay = !item.dueIncludesTime
        let startDate = isAllDay ? Calendar.current.startOfDay(for: dueDate) : dueDate
        let endDate = isAllDay
            ? Calendar.current.date(byAdding: .day, value: 1, to: startDate) ?? startDate.addingTimeInterval(86400)
            : dueDate.addingTimeInterval(60 * 30)

        return CalendarEvent(
            id: "google-task:\(taskListID):\(item.id)",
            calendarID: calendarID,
            recurringEventID: nil,
            kind: .reminder,
            title: item.title?.isEmpty == false ? item.title! : L.tr("Untitled Reminder", language: .system),
            location: nil,
            notes: item.notes,
            startDate: startDate,
            endDate: endDate,
            isAllDay: isAllDay,
            isCompleted: item.status == "completed"
        )
    }

    private var clientID: String? {
        if let value = Bundle.main.object(forInfoDictionaryKey: "GIDClientID") as? String,
           !value.isEmpty {
            return value
        }

        return bundledOAuthClientValue(for: "CLIENT_ID")
    }

    private var serverClientID: String? {
        if let value = Bundle.main.object(forInfoDictionaryKey: "GIDServerClientID") as? String,
           !value.isEmpty {
            return value
        }

        return bundledOAuthClientValue(for: "SERVER_CLIENT_ID")
    }

    private var hasCallbackURLScheme: Bool {
        guard let reversedClientID else { return false }
        let urlTypes = Bundle.main.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]] ?? []

        return urlTypes.contains { item in
            let schemes = item["CFBundleURLSchemes"] as? [String] ?? []
            return schemes.contains(reversedClientID)
        }
    }

    private var reversedClientID: String? {
        if let value = Bundle.main.object(forInfoDictionaryKey: "GIDReversedClientID") as? String,
           !value.isEmpty {
            return value
        }

        if let value = bundledOAuthClientValue(for: "REVERSED_CLIENT_ID") {
            return value
        }

        guard let clientID else { return nil }
        return clientID
            .split(separator: ".")
            .reversed()
            .joined(separator: ".")
    }

    private func bundledOAuthClientValue(for key: String) -> String? {
        guard let url = Bundle.main.url(forResource: "GoogleOAuthClient", withExtension: "plist"),
              let data = try? Data(contentsOf: url),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let value = plist[key] as? String,
              !value.isEmpty else {
            return nil
        }

        return value
    }

    private func makeGoogleDateTimeFormatter() -> ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = .current
        return formatter
    }

    private func recurrence(for option: EventRepeatOption) -> [String]? {
        switch option {
        case .never:
            return nil
        case .daily:
            return ["RRULE:FREQ=DAILY"]
        case .weekly:
            return ["RRULE:FREQ=WEEKLY"]
        case .monthly:
            return ["RRULE:FREQ=MONTHLY"]
        case .yearly:
            return ["RRULE:FREQ=YEARLY"]
        case .custom(let rule):
            let frequency: String
            switch rule.frequency {
            case .daily: frequency = "DAILY"
            case .weekly: frequency = "WEEKLY"
            case .monthly: frequency = "MONTHLY"
            case .yearly: frequency = "YEARLY"
            }
            var parts = ["FREQ=\(frequency)", "INTERVAL=\(max(1, rule.interval))"]
            if rule.frequency == .weekly, !rule.weekdays.isEmpty {
                parts.append("BYDAY=\(rule.weekdays.compactMap(googleWeekday).joined(separator: ","))")
            }
            if rule.frequency == .monthly, rule.monthlyPattern == .eachDate, !rule.monthDays.isEmpty {
                parts.append("BYMONTHDAY=\(rule.monthDays.map(String.init).joined(separator: ","))")
            }
            if rule.frequency == .monthly, rule.monthlyPattern == .nthWeekday,
               let weekday = rule.nthDaySelector.weekdayNumber,
               let weekdayText = googleWeekday(weekday) {
                parts.append("BYDAY=\(rule.weekdayOrdinal.recurrenceValue)\(weekdayText)")
            }
            if rule.frequency == .yearly, !rule.months.isEmpty {
                parts.append("BYMONTH=\(rule.months.map(String.init).joined(separator: ","))")
            }
            if rule.frequency == .yearly, rule.yearlyUsesWeekdays,
               let weekday = rule.nthDaySelector.weekdayNumber,
               let weekdayText = googleWeekday(weekday) {
                parts.append("BYDAY=\(rule.weekdayOrdinal.recurrenceValue)\(weekdayText)")
            }
            return ["RRULE:\(parts.joined(separator: ";"))"]
        }
    }

    private func googleWeekday(_ weekday: Int) -> String? {
        switch weekday {
        case 1: return "SU"
        case 2: return "MO"
        case 3: return "TU"
        case 4: return "WE"
        case 5: return "TH"
        case 6: return "FR"
        case 7: return "SA"
        default: return nil
        }
    }

    private static func repeatOption(for rule: String) -> EventRepeatOption? {
        let interval = intervalValue(in: rule)
        if rule.contains("FREQ=DAILY") {
            return interval > 1 ? .custom(CustomRepeatRule(frequency: .daily, interval: interval)) : .daily
        }
        if rule.contains("FREQ=WEEKLY") {
            return interval > 1 ? .custom(CustomRepeatRule(frequency: .weekly, interval: interval)) : .weekly
        }
        if rule.contains("FREQ=MONTHLY") {
            return interval > 1 ? .custom(CustomRepeatRule(frequency: .monthly, interval: interval)) : .monthly
        }
        if rule.contains("FREQ=YEARLY") {
            return interval > 1 ? .custom(CustomRepeatRule(frequency: .yearly, interval: interval)) : .yearly
        }
        return nil
    }

    private static func intervalValue(in rule: String) -> Int {
        let parts = rule.split(separator: ";")
        guard let intervalPart = parts.first(where: { $0.hasPrefix("INTERVAL=") }),
              let value = Int(String(intervalPart).replacingOccurrences(of: "INTERVAL=", with: "")) else {
            return 1
        }
        return max(1, value)
    }
}
