import SwiftUI
import UIKit

struct CalendarRootView: View {
    @State private var viewModel = CalendarViewModel()
    @State private var selectedDay: CalendarDay?
    @State private var isDrawerPresented = false
    @State private var eventEditorContext: EventEditView.EventContext?
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                if !viewModel.isInitialLoadComplete && !viewModel.shouldShowCalendarUI {
                    CalendarLaunchLoadingView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if viewModel.shouldShowCalendarUI {
                    MonthScrollView(
                        viewModel: viewModel,
                        selectedDay: $selectedDay,
                        isDrawerPresented: $isDrawerPresented,
                        onCreateEvent: { date in
                            eventEditorContext = .create(seedDate: date)
                        },
                        onSelectEvent: openEventFromCalendar
                    )

                    BottomFloatingBar(
                        onToday: { viewModel.scrollToTodayTrigger += 1 },
                        onAdd: {
                            eventEditorContext = .create(seedDate: Calendar.current.startOfDay(for: Date()))
                        },
                        isAddEnabled: viewModel.hasWritableCalendars
                    )
                    .padding(.horizontal, 24)
                    .padding(.bottom, 16)
                    .zIndex(2)
                } else {
                    CalendarConnectionView(
                        isAppleLoading: viewModel.isICloudSyncInProgress,
                        isGoogleLoading: viewModel.isGoogleSyncInProgress,
                        onChooseICloud: {
                            Task {
                                await viewModel.requestCalendarAccess()
                            }
                        },
                        onChooseGoogle: {
                            connectGoogle()
                        }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .background(CalendarTheme.background.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .task {
                await viewModel.loadInitialData()
            }
            .onChange(of: scenePhase) { _, phase in
                guard phase == .active else { return }
                if presentGoogleReauthIfNeeded() { return }
                Task {
                    await viewModel.refreshAfterReturningToForeground()
                }
            }
            .onChange(of: viewModel.isGoogleReauthRequired) { _, _ in
                presentGoogleReauthIfNeeded()
            }
            .onReceive(NotificationCenter.default.publisher(for: .googleSignInCallbackHandled)) { _ in
                // Google Sign-In normally resumes the awaiting signIn call itself.
                // Also refresh here so the SwiftUI state is updated when iOS
                // delivers the callback after the scene has already become active.
                Task {
                    try? await Task.sleep(for: .seconds(1))
                    await viewModel.completeGoogleSignInFromCallback()
                }
            }
            .sheet(item: $selectedDay) { day in
                DayScheduleView(
                    date: day.date,
                    events: viewModel.events(on: day.date),
                    isMosaicModeEnabled: viewModel.settings.isMosaicModeEnabled,
                    colorForEvent: { viewModel.color(for: $0) },
                    onPreviousDay: { selectedDay = viewModel.day(for: Calendar.current.date(byAdding: .day, value: -1, to: day.date) ?? day.date) },
                    onNextDay: { selectedDay = viewModel.day(for: Calendar.current.date(byAdding: .day, value: 1, to: day.date) ?? day.date) },
                    onCreateEvent: { startDate in
                        presentEditorAfterDismissingDay(.create(seedDate: startDate))
                    },
                    onSelectEvent: { event in
                        presentEditorAfterDismissingDay(.edit(event))
                    }
                )
                .presentationDetents([.large])
                .presentationBackground(.thinMaterial)
            }
            .sheet(item: $eventEditorContext) { context in
                eventEditorView(for: context)
                .presentationDetents([.large])
            }
            .sheet(isPresented: $isDrawerPresented) {
                CalendarDrawerView(
                    viewModel: viewModel,
                    onConnectGoogle: connectGoogle
                )
                .presentationDetents([.large])
            }
        }
        .tint(.accentColor)
        .environment(\.locale, viewModel.settings.language.locale)
        .environment(\.appLanguage, viewModel.settings.language)
    }

    private func connectGoogle() {
        guard let controller = topViewController() else { return }
        Task {
            await viewModel.connectGoogle(presentingViewController: controller)
        }
    }

    /// Opens Google sign-in right away when the saved session expired, instead of
    /// leaving the user with a "No signed-in Google user" error.
    @discardableResult
    private func presentGoogleReauthIfNeeded() -> Bool {
        // The event editor offers a Sign In button in its error alert instead;
        // presenting over that alert would fail.
        guard viewModel.isGoogleReauthRequired,
              !viewModel.googleAuthState.isSignedIn,
              eventEditorContext == nil,
              scenePhase == .active,
              topViewController() != nil else { return false }
        viewModel.isGoogleReauthRequired = false
        connectGoogle()
        return true
    }

    private func signInAfterAlertDismisses() {
        // Let the alert finish dismissing so the sign-in sheet has a stable presenter.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            connectGoogle()
        }
    }

    private func openEventFromCalendar(_ event: CalendarEvent) {
        guard event.kind == .event else {
            eventEditorContext = .edit(event)
            return
        }

        selectedDay = nil
        eventEditorContext = .edit(event)
    }

    private func presentEditorAfterDismissingDay(_ context: EventEditView.EventContext) {
        selectedDay = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
            eventEditorContext = context
        }
    }

    private func openSystemSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    private func topViewController() -> UIViewController? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)?
            .rootViewController
            .map(findTopViewController)
    }

    private func findTopViewController(_ controller: UIViewController) -> UIViewController {
        if let presented = controller.presentedViewController {
            return findTopViewController(presented)
        }

        if let navigation = controller as? UINavigationController, let visible = navigation.visibleViewController {
            return findTopViewController(visible)
        }

        if let tab = controller as? UITabBarController, let selected = tab.selectedViewController {
            return findTopViewController(selected)
        }

        return controller
    }

    @ViewBuilder
    private func eventEditorView(for context: EventEditView.EventContext) -> some View {
        switch context.mode {
        case .create(let seedDate):
            EventEditView(
                mode: .create,
                calendars: viewModel.visibleWritableCalendars + viewModel.visibleWritableTaskCalendars,
                seedDate: seedDate,
                onSave: { draft, _ in
                    if draft.kind == .reminder {
                        await viewModel.createTask(
                            title: draft.title,
                            dueDate: draft.startDate,
                            isAllDay: draft.isAllDay,
                            calendarID: draft.calendarID,
                            notes: draft.notesForStorage.isEmpty ? nil : draft.notesForStorage
                        )
                    } else {
                        await viewModel.createEvent(
                            title: draft.title,
                            startDate: draft.startDate,
                            endDate: draft.endDate,
                            isAllDay: draft.isAllDay,
                            calendarID: draft.calendarID,
                            location: draft.location.isEmpty ? nil : draft.location,
                            notes: draft.notesForStorage.isEmpty ? nil : draft.notesForStorage,
                            repeatOption: draft.repeatOption,
                            invitees: draft.invitees,
                            attachmentURL: draft.attachmentURL.isEmpty ? nil : draft.attachmentURL,
                            alertOption: draft.alertOption,
                            visibility: draft.visibility,
                            availability: draft.availability
                        )
                    }
                },
                onClose: { eventEditorContext = nil },
                errorMessage: { viewModel.lastErrorMessage },
                errorRequiresGoogleSignIn: { viewModel.lastErrorRequiresGoogleSignIn },
                onSignInToGoogle: signInAfterAlertDismisses
            )
        case .edit(let event):
            EventEditView(
                mode: .edit(eventID: event.id),
                calendars: viewModel.editableCalendars(for: event),
                existingEvent: event,
                onSave: { draft, editScope in
                    if event.kind == .reminder {
                        await viewModel.updateTask(
                            eventID: event.id,
                            title: draft.title,
                            dueDate: draft.startDate,
                            isAllDay: draft.isAllDay,
                            calendarID: event.calendarID,
                            notes: draft.notesForStorage.isEmpty ? nil : draft.notesForStorage
                        )
                    } else {
                        await viewModel.updateEvent(
                            eventID: event.id,
                            title: draft.title,
                            startDate: draft.startDate,
                            endDate: draft.endDate,
                            isAllDay: draft.isAllDay,
                            calendarID: draft.calendarID,
                            location: draft.location.isEmpty ? nil : draft.location,
                            notes: draft.notesForStorage.isEmpty ? nil : draft.notesForStorage,
                            repeatOption: draft.repeatOption,
                            invitees: draft.invitees,
                            attachmentURL: draft.attachmentURL.isEmpty ? nil : draft.attachmentURL,
                            alertOption: draft.alertOption,
                            visibility: draft.visibility,
                            availability: draft.availability,
                            recurringEventID: event.recurringEventID,
                            editScope: editScope,
                            originalCalendarID: event.calendarID
                        )
                    }
                },
                onDelete: viewModel.isCalendarWritable(event.calendarID) ? { deleteScope in
                    await viewModel.deleteEvent(
                        eventID: event.id,
                        calendarID: event.calendarID,
                        recurringEventID: event.recurringEventID,
                        deleteScope: deleteScope,
                        cachedEvent: event
                    )
                } : nil,
                onToggleTaskCompletion: event.kind == .reminder ? {
                    await viewModel.setTaskCompletion(eventID: event.id, calendarID: event.calendarID, isCompleted: !event.isCompleted)
                } : nil,
                onClose: { eventEditorContext = nil },
                errorMessage: { viewModel.lastErrorMessage },
                errorRequiresGoogleSignIn: { viewModel.lastErrorRequiresGoogleSignIn },
                onSignInToGoogle: signInAfterAlertDismisses
            )
        }
    }
}

private struct CalendarLaunchLoadingView: View {
    var body: some View {
        ProgressView()
            .controlSize(.large)
    }
}

private struct CalendarConnectionView: View {
    let isAppleLoading: Bool
    let isGoogleLoading: Bool
    let onChooseICloud: () -> Void
    let onChooseGoogle: () -> Void
    @Environment(\.appLanguage) private var language

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer()

            Text(L.tr("Choose a calendar to connect.", language: language))
                .font(.system(size: 28, weight: .bold))
                .padding(.bottom, 24)

            VStack(spacing: 12) {
                calendarCard(
                    title: L.tr("Apple Calendar", language: language),
                    description: L.tr("Connect iCloud calendars and reminders used on this device.", language: language),
                    showSpinner: isAppleLoading,
                    action: onChooseICloud
                )

                calendarCard(
                    title: L.tr("Google Calendar", language: language),
                    description: L.tr("Sign in to your Google account to connect.", language: language),
                    showSpinner: isGoogleLoading,
                    action: onChooseGoogle
                )
            }

            Spacer()
            Spacer()
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func calendarCard(
        title: String,
        description: String,
        showSpinner: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 15) {
                HStack {
                    Text(title)
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(.primary)
                    Spacer()
                    if showSpinner {
                        ProgressView()
                            .progressViewStyle(.circular)
                    }
                }

                Text(description)
                    .font(.system(size: 16))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(CalendarTheme.secondaryBackground, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(isAppleLoading || isGoogleLoading)
    }
}
