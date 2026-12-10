//
//  RefreshLiveActivityRunner.swift
//  cue / Shared
//

@preconcurrency import ActivityKit
import Foundation
import OSLog

/// 「라이브 새로고침」 인텐트의 실제 동작 — 고른 종류를, 또는 **지금 살아있는 라이브 전부**를 새로 게시한다.
///
/// 인텐트에서 분리한 이유는 `AppIntent` 타입 안에 로직을 두면 테스트에서 인텐트를 직접
/// 실행해야 하는데 그게 시스템에 묶여 있기 때문이다.
///
/// **`@MainActor`인 이유** — 저장소·서비스 조립이 메인 액터를 전제한다.
/// `LiveActivityIntent`의 `perform()`은 앱 프로세스에서 실행되므로 그대로 쓸 수 있다.
@MainActor
enum RefreshLiveActivityRunner {

    /// 살아있는 라이브를 끝내고 새로 게시해 8시간 한도를 다시 시작한다.
    ///
    /// **전부(「라이브」)일 때 기준은 "지금 화면에 살아있는가"** 다. 예전엔 "켠 적 있고 앱에서 끄지 않았다"는
    /// 기록을 썼는데, 잠금화면에서 밀어 치운 라이브는 앱을 거치지 않아 기록에 남았다 —
    /// 실제 증상: 밤에 할일만 켜뒀는데 08:00 자동화 뒤 일정이 떠 있었다(2026-10-01 보고).
    /// 시스템이 이미 끝낸(`.ended`) 카드도 되살리지 않는다 — 꺼지기 전에 자동화가 돌아야 한다.
    ///
    /// **제자리 update가 아니라 새 요청** — update는 8시간 타이머를 리셋하지 않는다. 옛 카드는
    /// 새 카드가 뜬 **뒤에** 서비스가 끝낸다(`prepareRenewal`). 먼저 끝냈더니 백그라운드 게시가
    /// 막혀 메모·할일이 사라지고 마지막 일정만 남았다(2026-10-01 재보고). 살아있지 않은 종류는
    /// 잠금화면에 남은 잔상까지 끝낸다.
    ///
    /// **실을 내용이 없을 때** — "읽었는데 비었다"와 "읽지 못했다"를 가른다. 읽었으면 그 결과가
    /// 진실이라 앱의 평소 경로와 같은 화면을 만든다(할일은 빈 목록으로 게시, 일정·메모는 카드를
    /// 내림). 예전엔 둘 다 건너뛰어, 밖에서 다 끝낸 할일이 새로고침 뒤에도 카드에 남았다
    /// (2026-12-10 재현). 읽지 못했을 때만 카드를 그대로 둔다 — 모르는 채로 지우지 않는다.
    ///
    /// **`kind`** — 지정하면 그 종류만, **꺼져 있어도** 켠다. 백그라운드 인텐트는 실행 한 번에
    /// 라이브 하나만 새로 켜지는 것으로 보여(Apple 미문서화, 포럼 보고), 자동화가 종류마다 따로
    /// 실행한다. nil이면 살아있는 종류 전부(단축어의 「라이브」, 종류 선택이 없던 옛 자동화).
    static func run(
        kind: LiveActivityKind? = nil,
        settingsRepository: any AppSettingsRepository = UserDefaultsAppSettingsRepository(),
        memoRepository: any MemoRepository = UserDefaultsMemoRepository(),
        remindersRepository: any RemindersRepository = EventKitRemindersRepository(),
        eventsRepository: any EventsRepository = EventKitEventsRepository(),
        service: any LiveActivityService = ActivityKitLiveActivityService(),
        isPremium: Bool = SharedAppGroup.isPremium,
        alive: Set<LiveActivityKind> = RefreshLiveActivityRunner.aliveKinds(),
        now: Date = .now
    ) async {
        // 프리미엄 전용 — 무료 사용자는 하루 한 번 한도(`ConsumeLiveActivationUseCase`)를
        // 쓰는데, 자동화를 허용하면 그 한도를 우회하는 뒷문이 된다. 끝내는 것도 하지 않는다 —
        // 무료 사용자가 수동으로 켠 라이브를 단축어가 지우면 안 된다.
        guard isPremium else {
            AppLogger.liveRefresh.notice("skip: not premium")
            return
        }
        // 라이브 액티비티가 꺼져 있으면(시스템 설정) 서비스가 게시를 통째로 무시한다. 그 상태로
        // 돌면 교체 예약·잔상 정리만 실행되고 로그에는 `requested`가 찍혀 원인을 가린다.
        guard await service.isEnabled else {
            AppLogger.liveRefresh.notice("skip: live activities disabled")
            return
        }
        // 실행 단위 기록 — pid로 종류별 실행이 같은 프로세스인지, alive로 앞 실행의 카드가
        // 살아남았는지 콘솔에서 확인한다(백그라운드 게시 제약이 문서화돼 있지 않아서).
        // 로그 인자는 미리 문자열로 만든다 — OSLog 보간은 탈출 클로저라 메인 액터 함수를 못 부른다.
        let label = kind?.rawValue ?? "all"
        let aliveBefore = describe(alive)
        let pid = ProcessInfo.processInfo.processIdentifier
        AppLogger.liveRefresh.notice(
            "run kind=\(label, privacy: .public) alive=\(aliveBefore, privacy: .public) pid=\(pid, privacy: .public)"
        )
        defer {
            let aliveAfter = describe(aliveKinds())
            AppLogger.liveRefresh.notice("done kind=\(label, privacy: .public) alive=\(aliveAfter, privacy: .public)")
        }

        let settings = await settingsRepository.fetch()

        // 설정의 표시 순서대로 재게시 — 정렬 자체는 각 게시에 실리는 relevanceScore가
        // 정하고, 순회는 게시 시점(동점의 보조 기준)까지 화면과 맞추기 위해 같은 순서로
        // 돈다(항상 표시 경로 `startAlwaysOnActivities`와 동일).
        let targets = kind.map { [$0] } ?? settings.resolvedLiveOrder
        for target in targets {
            // 종류를 직접 고른 실행은 꺼져 있어도 켠다 — 고른 것 자체가 "띄워라"는 뜻이다.
            // 전부(nil)일 때만 살아있는 것으로 제한한다 — 치운 카드를 되살리지 않게.
            guard kind != nil || alive.contains(target) else {
                await clear(target, service: service)
                continue
            }
            switch target {
            case .memo:
                await republishMemo(memoRepository: memoRepository, service: service)
            case .reminder:
                await republishReminder(
                    settings: settings, repository: remindersRepository,
                    eventsRepository: eventsRepository, service: service, now: now
                )
            case .schedule:
                await republishSchedule(
                    settings: settings, eventsRepository: eventsRepository,
                    service: service, now: now
                )
            case .focus:
                break
            }
        }
    }

    /// 시스템에 살아있는(`.active`·`.stale`) 라이브 종류 — 테스트 불가능한 ActivityKit 글루.
    /// 생존 판단 규칙 자체는 `LiveActivityHandlePicker`에 있고 거기서 검증된다.
    nonisolated static func aliveKinds() -> Set<LiveActivityKind> {
        var kinds = Set<LiveActivityKind>()
        if Activity<MemoLiveActivityAttributes>.liveActivity != nil { kinds.insert(.memo) }
        if Activity<ReminderLiveActivityAttributes>.liveActivity != nil { kinds.insert(.reminder) }
        if Activity<ScheduleLiveActivityAttributes>.liveActivity != nil { kinds.insert(.schedule) }
        return kinds
    }

    nonisolated private static func describe(_ kinds: Set<LiveActivityKind>) -> String {
        kinds.map(\.rawValue).sorted().joined(separator: ",")
    }

    /// 게시하고 결과를 기록한다 — 자동화 경로라 화면이 없어, 실패 원인은 콘솔 로그로만 보인다.
    /// 성공 기록은 요청이 받아들여졌다는 뜻일 뿐이다 — 시스템이 몇 초 뒤 끄는 사례가 보고돼
    /// 있어, 실제 생존은 `done alive=`와 다음 실행의 `alive=`로 확인한다.
    /// 실패 기록 바로 앞에 서비스의 `request blocked, updated the live card in place`가 있으면
    /// 내용은 실렸고 8시간 한도만 리셋되지 않은 것이다(한 실행의 둘째 요청부터 막힌다).
    private static func publish(_ kind: LiveActivityKind, _ operation: () async throws -> Void) async {
        do {
            try await operation()
            AppLogger.liveRefresh.notice("\(kind.rawValue, privacy: .public): requested")
        } catch {
            let ns = error as NSError
            let domain = ns.domain
            let code = ns.code
            let detail = String(describing: error)
            AppLogger.liveRefresh.error(
                "\(kind.rawValue, privacy: .public): failed \(domain, privacy: .public)#\(code, privacy: .public) \(detail, privacy: .public)"
            )
        }
    }

    /// 살아있지 않은 종류의 잔상(시스템이 끝냈지만 잠금화면에 남은 카드)을 끝낸다.
    private static func clear(_ kind: LiveActivityKind, service: any LiveActivityService) async {
        switch kind {
        case .memo: await service.endMemo()
        case .reminder: await service.endReminder()
        case .schedule: await service.endSchedule()
        case .focus: break
        }
    }

    // MARK: - 메모

    private static func republishMemo(
        memoRepository: any MemoRepository,
        service: any LiveActivityService
    ) async {
        let memo = await memoRepository.fetch()
        // 메모를 비웠으면 카드를 내린다 — 앱도 이때 내린다(`MemoViewModel`). 그대로 두면 지운
        // 메모가 잠금화면에 남는다. 빈 메모로 게시를 시도하면 use case가 throw할 뿐이다.
        guard RefreshLiveActivityDecision.canPublishMemo(memo) else {
            AppLogger.liveRefresh.notice("memo: empty, ending card")
            await service.endMemo()
            return
        }
        // 내용을 확인한 뒤에야 교체를 건다.
        await service.prepareRenewal(.memo)
        await publish(.memo) { try await StartMemoLiveActivityUseCase(service: service)(memo) }
    }

    // MARK: - 할일

    /// 설정에 저장된 **할일 범위**로 스냅샷을 만들어 게시한다.
    ///
    /// 화면의 현재 선택이 아니라 「항상 표시」 범위를 쓴다 — 자동화는 화면과 무관하게 돌고,
    /// 사용자가 그 설정에서 "라이브에 뭘 띄울지"를 이미 골랐기 때문이다.
    private static func republishReminder(
        settings: AppSettings,
        repository: any RemindersRepository,
        eventsRepository: any EventsRepository,
        service: any LiveActivityService,
        now: Date
    ) async {
        // 읽지 못하면 카드를 그대로 둔다 — 이유는 로그에 남긴다(자동화 경로엔 화면이 없다).
        guard await repository.currentAccess() == .granted else {
            AppLogger.liveRefresh.notice("reminder: skip, no access")
            return
        }
        guard let lists = try? await repository.fetchLists(),
              let all = try? await repository.fetchReminders() else {
            AppLogger.liveRefresh.notice("reminder: skip, fetch failed")
            return
        }
        // 리스트가 하나도 없으면 저장소를 못 읽은 것으로 본다. EventKit 저장소는 조회 실패를
        // 빈 배열로 돌려줘(`EventKitRemindersRepository`), 그대로 믿으면 멀쩡한 카드를 비운다.
        // 리스트가 정말 0개인 사용자는 실을 할일도 없으니 이 판단으로 잃는 게 없다.
        guard RefreshLiveActivityDecision.canTrustReminders(lists: lists) else {
            AppLogger.liveRefresh.notice("reminder: skip, no lists readable")
            return
        }

        let scope = RefreshLiveActivitySelection.reminderScope(
            scopeID: settings.liveAlwaysOnReminderScopeID, lists: lists
        )
        let visible = RefreshLiveActivitySelection.visibleReminders(
            all, hiddenListIDs: settings.hiddenReminderListIDs
        )
        let items = RefreshLiveActivitySelection.matching(visible, scope: scope, now: now)
        // 범위가 비어도 게시한다 — 앱의 항상 표시 경로와 같은 결과(빈 카드). 건너뛰면 밖에서
        // 다 끝낸 할일이 카드에 남고, 8시간 한도도 다시 시작되지 않는다.
        if items.isEmpty {
            AppLogger.liveRefresh.notice("reminder: no items in scope, publishing empty")
        }

        let colors = Dictionary(uniqueKeysWithValues: lists.compactMap { list in
            list.colorHex.map { (list.id, $0) }
        })
        let week = await weekEvents(eventsRepository, settings: settings, now: now)
        await service.prepareRenewal(.reminder)
        await publish(.reminder) {
            try await StartReminderLiveActivityUseCase(service: service)(
                listTitle: RefreshLiveActivitySelection.title(for: scope, lists: lists),
                reminders: items,
                listColors: colors,
                weekEvents: week,
                now: now
            )
        }
    }

    // MARK: - 일정

    private static func republishSchedule(
        settings: AppSettings,
        eventsRepository: any EventsRepository,
        service: any LiveActivityService,
        now: Date
    ) async {
        guard await eventsRepository.currentAccess() == .granted else {
            AppLogger.liveRefresh.notice("schedule: skip, no access")
            return
        }
        // 화면의 첫 페이지와 같은 폭(30일)을 읽는다 — use case가 총량을 다시 자르므로
        // 여기서는 "다가오는 일정이 충분히 들어오는" 범위면 된다.
        let from = Calendar.current.startOfDay(for: now)
        guard let to = Calendar.current.date(byAdding: .day, value: 30, to: from),
              let fetched = try? await eventsRepository.fetchEvents(from: from, to: to)
        else {
            AppLogger.liveRefresh.notice("schedule: skip, fetch failed")
            return
        }

        let visible = RefreshLiveActivitySelection.visibleEvents(
            fetched, hiddenCalendarIDs: settings.hiddenCalendarIDs
        )
        // 다가오는 일정이 없으면 use case가 게시하지 않는다 — 앱도 쓰기 뒤 갱신에서 이때 카드를
        // 내린다(`ScheduleViewModel`). 그대로 두면 이미 끝난 일정이 "오늘" 라벨로 남는다.
        guard !StartScheduleLiveActivityUseCase.groupIntoDays(visible, now: now).isEmpty else {
            // 캘린더가 하나도 안 읽히면 저장소를 못 읽은 것 — 일정 조회는 실패도 빈 배열이라
            // (`EventKitEventsRepository`), 그걸 "일정 없음"으로 믿고 카드를 내리면 안 된다.
            let calendars = (try? await eventsRepository.fetchCalendars()) ?? []
            guard RefreshLiveActivityDecision.canTrustEvents(calendars: calendars) else {
                AppLogger.liveRefresh.notice("schedule: skip, no calendars readable")
                return
            }
            AppLogger.liveRefresh.notice("schedule: no upcoming events, ending card")
            await service.endSchedule()
            return
        }
        let week = await weekEvents(eventsRepository, settings: settings, now: now)
        await service.prepareRenewal(.schedule)
        await publish(.schedule) {
            _ = try await StartScheduleLiveActivityUseCase(service: service)(
                events: visible,
                weekEvents: week,
                now: now
            )
        }
    }

    // MARK: - 공용

    /// Dynamic Island 주간 스트립의 날짜별 점 — 할일·일정 라이브가 같이 쓴다.
    /// 실패하면 빈 배열(점 없음)로 진행한다 — 점이 없다고 라이브를 포기할 이유는 없다.
    private static func weekEvents(
        _ repository: any EventsRepository,
        settings: AppSettings,
        now: Date
    ) async -> [CalendarEvent] {
        guard let week = WeekEventDotsBuilder.weekRange(for: now),
              let fetched = try? await repository.fetchEvents(from: week.start, to: week.end)
        else { return [] }
        return RefreshLiveActivitySelection.visibleEvents(
            fetched, hiddenCalendarIDs: settings.hiddenCalendarIDs
        )
    }
}
