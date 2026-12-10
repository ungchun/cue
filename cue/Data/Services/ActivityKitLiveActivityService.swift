//
//  ActivityKitLiveActivityService.swift
//  cue / Data
//

// `@preconcurrency`로 import — Apple이 아직 `Activity<…>`에 Sendable 어노테이션을 붙이지
// 않아서, actor 안에서 `await activity.update(...)` / `await existing.end(...)`을 호출하면
// Swift 6 strict mode가 "Non-Sendable instance가 await 경계로 send됨"으로 잡는다.
// ActivityKit은 시스템 측에서 thread-safe라는 게 WWDC 가이드의 묵시적 전제 — `@preconcurrency`
// 로 그 신뢰를 명시적으로 표현. Apple이 향후 Sendable을 붙이면 이 어트리뷰트 제거.
@preconcurrency import ActivityKit
import Foundation
import OSLog

/// 메인 앱 측 라이브 액티비티 라이프사이클 구현.
///
/// **actor 격리** — ActivityKit `Activity<Attrs>`가 Non-Sendable 타입이라 `@MainActor class`
/// stored property로 보관 시 Swift 6 strict mode가 protocol Sendable conformance와의 격리
/// wrapper에서 비-격리 컨텍스트 위반을 잡는다. `actor`로 두면 모든 멤버가 자체 isolation을
/// 갖고 Non-Sendable property를 안전하게 보관할 수 있으며, protocol `Sendable` 요구도 actor가
/// 자동 만족한다.
///
/// **각 kind당 동시 1개** — 같은 kind로 start가 들어오면 시스템 컬렉션의 같은 kind를
/// **전부** `.immediate`로 종료하고 새로 시작한다(제자리 update로 이어받는 하나는
/// 예외). 보관 핸들 1개만 끝내면 어떤 이유로든 2개가 된 순간부터 자가 복구가 안 된다 —
/// 실제 증상: 앱을 열었다 닫을 때마다 일정 카드가 쌓여 최대 4개, 단축어 「라이브 새로고침」
/// 을 돌려도 옛 카드가 남음(2026-09-20 보고). 종료(`end*`)도 같은 이유로 전부 끝낸다.
/// 단축어 러너가 별도 서비스 인스턴스를 쓰더라도 이 규칙이 시스템 컬렉션 기준이라 무해하다.
///
/// **게시·종료는 직렬** — "전부 종료 → request"는 종료의 await에서 actor가 재진입돼,
/// 겹쳐 들어온 게시가 서로의 새 인스턴스를 못 본 채 각자 request한다. 위 규칙만으로는
/// 한 실행 안의 동시 게시를 못 막았다(1.1.9 이후에도 일정 카드 최대 4개, 2026-09-30
/// 재보고 — 콜드런치엔 항상 표시 게시가 서너 갈래로 동시에 들어온다). 그래서 `start*`·
/// `end*` 전체를 `publishGate`로 한 번에 하나씩만 돌린다.
///
/// **타이머 매초 update 금지** — Focus는 `phaseEndDate`·`pauseTime`만 ContentState에 두고
/// 위젯에서 `Text(timerInterval:pauseTime:)` / `ProgressView(timerInterval:)`이 시스템
/// 위임으로 자동 갱신한다. 앱은 transition(pause/resume/skip/phase 전환)에서만 update.
///
/// **dismissalPolicy 정책**:
/// - Focus 종료: 결과를 60초간 보여주고 dismiss (사용자 만족감)
/// - Reminder/Schedule 종료: `.immediate` (정보성, 즉시 정리)
///
/// **권한** — `isEnabled` false면 `start*`는 silently skip한다(throw 대신 no-op). 호출처가
/// `service.isEnabled`를 먼저 확인해 alert·설정 딥링크로 분기하는 게 정석.
///
/// **sync** — `Activity<Attrs>.activities` 정적 컬렉션에서 살아있는 인스턴스를 재포착.
/// 앱 강제 종료 후 복귀 시 시스템은 Activity를 보존하나 핸들은 잃었으므로 동기화 필요.
actor ActivityKitLiveActivityService: LiveActivityService {

    private var reminderActivity: Activity<ReminderLiveActivityAttributes>?
    private var scheduleActivity: Activity<ScheduleLiveActivityAttributes>?
    private var memoActivity: Activity<MemoLiveActivityAttributes>?
    /// 마지막 일정 게시의 **전체(미-cap) days** — 캘린더 함께 보기를 껐다 켤 때 refreshLayout이
    /// 게시된 (cap된) 상태가 아니라 이 원본에서 다시 계산해 이벤트 손실을 막는다.
    private var lastScheduleDays: [LiveScheduleDay] = []
    /// 마지막 할일 게시의 **전체(미-cap) items** — 일정과 같은 이유(캘린더 토글 복원).
    private var lastReminderItems: [LiveReminderItem] = []
    /// `prepareRenewal`로 교체가 예약된 인스턴스 id(종류별). 다음 게시는 이들을 이어받지
    /// 않고 새로 요청하며, 요청이 성공한 **뒤에** 끝낸다 — 실패하면 그중 살아있는 카드에
    /// 내용만 싣는다(`requestReplacing`).
    private var renewing: [LiveActivityKind: Set<String>] = [:]

    /// 게시·종료 직렬화 게이트 — **프로세스 공용(static)**. 단축어 러너가 서비스를 새로
    /// 조립하므로 인스턴스마다 두면 앱 쪽 게시와 단축어 게시가 서로를 못 막는다.
    private static let publishGate = SerialGate()

    init() {}

    /// 시스템 설정 + OS budget으로 라이브 액티비티가 활성화돼 있는지.
    /// `request` 직전마다 호출 — false면 시도 자체를 하지 않는다.
    var isEnabled: Bool {
        get async {
            ActivityAuthorizationInfo().areActivitiesEnabled
        }
    }

    var isScheduleShowing: Bool {
        get async {
            Activity<ScheduleLiveActivityAttributes>.liveActivity != nil
        }
    }

    // 집중(Focus) LA는 AlarmKit으로 이관됨 — 여기선 Reminder/Schedule만 다룬다.

    // MARK: - Reminder

    func startReminder(
        listTitle: String,
        items: [LiveReminderItem],
        remaining: Int,
        todayCount: Int,
        weekEventDots: [LiveDayEventDots],
        showsCalendarOverride: Bool?,
        isSample: Bool
    ) async throws {
        try await Self.publishGate.run {
            try await self.publishReminder(
                listTitle: listTitle, items: items, remaining: remaining,
                todayCount: todayCount, weekEventDots: weekEventDots,
                showsCalendarOverride: showsCalendarOverride, isSample: isSample
            )
        }
    }

    private func publishReminder(
        listTitle: String,
        items: [LiveReminderItem],
        remaining: Int,
        todayCount: Int,
        weekEventDots: [LiveDayEventDots],
        showsCalendarOverride: Bool?,
        isSample: Bool
    ) async throws {
        let retiring = renewing.removeValue(forKey: .reminder) ?? []
        guard await isEnabled else { return }

        // 캘린더 껐다 켤 때 원본에서 복원하도록 전체 items 보관(cap 이전).
        lastReminderItems = items
        // 표시 여부는 **여기서 확정해 상태에 싣는다** — 위젯이 렌더 시점에 미러를 읽으면
        // 미러가 어긋난 순간 "설정 ON인데 캘린더 없음"이 되고 위젯 쪽에선 복구가 불가능하다.
        // 오버라이드(온보딩 목업)면 미러 대신 그 값을 따르고, 예시는 **점을 싣지 않는다** —
        // 목업 캘린더는 사용자 실데이터 없이 이번 달만 정적으로 보여준다.
        let showsCalendar = showsCalendarOverride
            ?? SharedAppGroup.defaults.bool(forKey: SharedAppGroup.Keys.reminderShowsCalendar)
        let month = showsCalendar && !isSample
            ? LiveMonthCalendarProvider.month(monthOffset: 0) : .empty
        var state = Self.fittedReminderState(
            items: items, remaining: remaining, todayCount: todayCount,
            weekEventDots: weekEventDots, month: month
        )
        state.showsCalendar = showsCalendar
        state.isSample = isSample
        // 시간 흐름과 무관 — staleDate 미지정. 사용자 동작 시점에만 update.
        let content = ActivityContent(state: state, staleDate: nil, relevanceScore: relevanceScore(for: .reminder))

        // 같은 리스트로 이미 떠 있으면 **부드럽게 update** — 재시작은 깜빡임 + 새 인스턴스 발생.
        // listTitle은 attributes(불변)라, 리스트가 바뀐 경우엔 end 후 새로 request해야 한다.
        // 어느 쪽이든 그 하나를 뺀 같은 종류는 전부 끝낸다(종류당 1개). 교체 예약분은
        // 이어받지도, 지금 끝내지도 않는다 — 새 카드가 뜬 뒤에 끝낸다(요청이 막혔을 때만
        // `requestReplacing`이 그 카드를 이어받는다).
        let existing = Activity<ReminderLiveActivityAttributes>.activities
        let survivor = Activity<ReminderLiveActivityAttributes>.liveActivities
            .first { $0.attributes.listTitle == listTitle && !retiring.contains($0.id) }
        await endAll(existing.filter { !retiring.contains($0.id) }, except: survivor)
        if let survivor {
            reminderActivity = survivor
            await survivor.update(content)
            return
        }
        reminderActivity = nil

        let attributes = ReminderLiveActivityAttributes(listTitle: listTitle)
        let outcome = try await requestReplacing(
            .reminder, attributes: attributes, content: content, existing: existing, retiring: retiring
        )
        reminderActivity = outcome.handle
        if let blocked = outcome.blocked { throw blocked }
    }

    func endReminder() async {
        await Self.publishGate.run { await self.retireReminder() }
    }

    private func retireReminder() async {
        await endAll(Activity<ReminderLiveActivityAttributes>.activities)
        reminderActivity = nil
        lastReminderItems = []
    }

    // MARK: - Schedule

    func startSchedule(
        days: [LiveScheduleDay],
        todayCount: Int,
        weekEventDots: [LiveDayEventDots],
        showsCalendarOverride: Bool?,
        isSample: Bool
    ) async throws {
        try await Self.publishGate.run {
            try await self.publishSchedule(
                days: days, todayCount: todayCount, weekEventDots: weekEventDots,
                showsCalendarOverride: showsCalendarOverride, isSample: isSample
            )
        }
    }

    private func publishSchedule(
        days: [LiveScheduleDay],
        todayCount: Int,
        weekEventDots: [LiveDayEventDots],
        showsCalendarOverride: Bool?,
        isSample: Bool
    ) async throws {
        let retiring = renewing.removeValue(forKey: .schedule) ?? []
        guard await isEnabled else { return }

        // 종류당 1개 — 보관 핸들이 아니라 시스템 컬렉션의 일정 LA를 전부 끝낸다.
        // 교체 예약분만 남겨 두었다가 새 카드가 뜬 뒤에 끝낸다(할일 쪽 주석 참고).
        let existing = Activity<ScheduleLiveActivityAttributes>.activities
        await endAll(existing.filter { !retiring.contains($0.id) })
        scheduleActivity = nil

        let attributes = ScheduleLiveActivityAttributes(startedAt: .now)

        // 캘린더 껐다 켤 때 원본에서 다시 계산하도록 전체 days를 보관한다(cap 이전 값).
        lastScheduleDays = days
        // 표시 여부를 여기서 확정해 상태에 싣는다(할일 쪽 주석 참고). 이벤트는 예산에 맞는
        // 만큼 최대로. 예시(목업)는 점을 싣지 않는다 — 이번 달만 정적으로 보여준다.
        let showsCalendar = showsCalendarOverride
            ?? SharedAppGroup.defaults.bool(forKey: SharedAppGroup.Keys.scheduleShowsCalendar)
        let month = showsCalendar && !isSample
            ? LiveMonthCalendarProvider.month(monthOffset: 0) : .empty
        var state = Self.fittedScheduleState(days: days, todayCount: todayCount, weekEventDots: weekEventDots, month: month)
        state.showsCalendar = showsCalendar
        state.isSample = isSample
        // staleDate = "이 시점 이후 정보는 오래됨"을 시스템에 알리는 미래 시각.
        // **과거 시각을 넣으면 request 직후 시스템이 즉시 stale로 처리해 화면에 표시 자체가
        // 안 뜬다** — 오늘 첫 이벤트가 이미 시작된 시각인 경우(오후에 토글)가 흔한 함정.
        // 따라서 `> now`인 미래 시작 시각 중 가장 가까운 것만 staleDate로 채택, 없으면 nil.
        let now = Date.now
        let upcomingStart = state.days
            .flatMap(\.events)
            .map(\.startDate)
            .filter { $0 > now }
            .min()
        // 일정은 할일과 동일 우선순위(2) — Dynamic Island 표시가 같아 함께 둔다.
        let content = ActivityContent(state: state, staleDate: upcomingStart, relevanceScore: relevanceScore(for: .schedule))

        let outcome = try await requestReplacing(
            .schedule, attributes: attributes, content: content, existing: existing, retiring: retiring
        )
        scheduleActivity = outcome.handle
        if let blocked = outcome.blocked { throw blocked }
    }

    func endSchedule() async {
        await Self.publishGate.run { await self.retireSchedule() }
    }

    private func retireSchedule() async {
        await endAll(Activity<ScheduleLiveActivityAttributes>.activities)
        scheduleActivity = nil
        lastScheduleDays = []
    }

    // MARK: - 온보딩 예시 정리

    /// 예시 마커(`isSample`)가 박힌 일정·할일 활동만 종료한다.
    /// 보관 중인 핸들이 아니라 시스템 컬렉션을 스캔 — 앱 재시작으로 핸들이 유실된
    /// 지난 실행의 예시도 정리된다. 실사용 게시는 마커가 항상 nil이라 안 걸린다.
    func endSamples() async {
        await Self.publishGate.run { await self.retireSamples() }
    }

    private func retireSamples() async {
        for activity in Activity<ScheduleLiveActivityAttributes>.activities
        where activity.content.state.isSample {
            await activity.end(nil, dismissalPolicy: .immediate)
            if scheduleActivity?.id == activity.id {
                scheduleActivity = nil
                lastScheduleDays = []
            }
        }
        for activity in Activity<ReminderLiveActivityAttributes>.activities
        where activity.content.state.isSample {
            await activity.end(nil, dismissalPolicy: .immediate)
            if reminderActivity?.id == activity.id {
                reminderActivity = nil
                lastReminderItems = []
            }
        }
    }

    // MARK: - Memo

    func startMemo(text: String, colorHex: String, textColorHex: String) async throws {
        try await Self.publishGate.run {
            try await self.publishMemo(text: text, colorHex: colorHex, textColorHex: textColorHex)
        }
    }

    private func publishMemo(text: String, colorHex: String, textColorHex: String) async throws {
        let retiring = renewing.removeValue(forKey: .memo) ?? []
        guard await isEnabled else { return }

        // 메모도 표시 여부를 게시 시점에 확정해 싣는다(할일·일정과 동일).
        let showsCalendar = SharedAppGroup.defaults.bool(forKey: SharedAppGroup.Keys.memoShowsCalendar)
        var state = MemoLiveActivityAttributes.ContentState(text: text, colorHex: colorHex, textColorHex: textColorHex)
        state.showsCalendar = showsCalendar
        state.applyMonthCalendar(showsCalendar ? LiveMonthCalendarProvider.month(monthOffset: 0) : .empty)
        // 시간 흐름과 무관 — staleDate 미지정. 사용자가 텍스트·색을 바꿀 때만 update.
        // 메모는 일정·할일보다 높은 우선순위(3) — 집중(AlarmKit) 다음으로 앞에 뜬다.
        let content = ActivityContent(state: state, staleDate: nil, relevanceScore: relevanceScore(for: .memo))

        // 이미 떠 있으면 부드럽게 update — 텍스트·색 모두 ContentState라 재시작이 필요 없다.
        // 이어받는 하나를 뺀 나머지 메모 LA는 전부 끝낸다(종류당 1개). 교체 예약분은
        // 새 카드가 뜬 뒤에 끝낸다(할일 쪽 주석 참고).
        let existing = Activity<MemoLiveActivityAttributes>.activities
        let survivor = Activity<MemoLiveActivityAttributes>.liveActivities
            .first { !retiring.contains($0.id) }
        await endAll(existing.filter { !retiring.contains($0.id) }, except: survivor)
        if let survivor {
            memoActivity = survivor
            await survivor.update(content)
            return
        }

        let attributes = MemoLiveActivityAttributes(startedAt: .now)
        let outcome = try await requestReplacing(
            .memo, attributes: attributes, content: content, existing: existing, retiring: retiring
        )
        memoActivity = outcome.handle
        if let blocked = outcome.blocked { throw blocked }
    }

    func endMemo() async {
        await Self.publishGate.run { await self.retireMemo() }
    }

    private func retireMemo() async {
        await endAll(Activity<MemoLiveActivityAttributes>.activities)
        memoActivity = nil
    }

    // MARK: - 교체 (단축어 「라이브 새로고침」)

    /// 지금 시스템에 있는 `kind` 인스턴스 전부를 다음 게시의 교체 대상으로 잡는다.
    /// 끝난(`.ended`) 잔상도 포함한다 — 새 카드가 뜰 때 같이 정리된다.
    func prepareRenewal(_ kind: LiveActivityKind) async {
        switch kind {
        case .memo: renewing[kind] = Set(Activity<MemoLiveActivityAttributes>.activities.map(\.id))
        case .reminder: renewing[kind] = Set(Activity<ReminderLiveActivityAttributes>.activities.map(\.id))
        case .schedule: renewing[kind] = Set(Activity<ScheduleLiveActivityAttributes>.activities.map(\.id))
        case .focus: break
        }
    }

    /// 새 카드를 요청하고, 뜨면 교체 대상(`retiring`)을 끝낸다.
    ///
    /// **요청이 막히면 교체하려던 카드에 내용만 싣는다.** 백그라운드 인텐트는 실행 한 번에 새
    /// 요청이 하나만 통과한다 — 둘째부터 `ActivityAuthorizationError.visibility`로 실패한다
    /// (2026-12-10 시뮬레이터 재현: 「라이브」로 메모·일정을 함께 새로고침하면 일정이 매번 실패,
    /// 종류별 동작으로 나누면 전부 성공). 예전엔 그때 옛 카드를 그대로 둬서, 새로고침을 돌려도
    /// 내용이 예전 그대로였다. 제자리 update는 8시간 한도를 리셋하지 못하지만 백그라운드에서도
    /// 허용되므로 내용만큼은 최신이 된다.
    ///
    /// 그 경우 원래 오류를 `blocked`로 돌려준다 — 호출부가 핸들을 잡은 뒤 다시 던져, 한도가
    /// 리셋되지 않았다는 사실이 호출처 로그에 남는다. 이어받을 카드가 없으면(앱 쪽 게시,
    /// 교체 대상이 전부 끝난 카드) 그대로 던진다.
    private func requestReplacing<Attrs: ActivityAttributes>(
        _ kind: LiveActivityKind,
        attributes: Attrs,
        content: ActivityContent<Attrs.ContentState>,
        existing: [Activity<Attrs>],
        retiring: Set<String>
    ) async throws -> (handle: Activity<Attrs>, blocked: (any Error)?)
    where Attrs.ContentState: Sendable {
        let replaced = existing.filter { retiring.contains($0.id) }
        // 기준점은 요청 **전에** 옮긴다 — 위젯은 다른 프로세스에서 새 카드를 그리며 이 값을 읽어,
        // 요청 뒤에 쓰면 첫 렌더가 옛 기준점을 읽을 수 있다. 요청이 막히면 되돌린다 — 뜨지 않은
        // 카드가 8시간 링을 되감으면 안 된다.
        let previousAnchor = SharedAppGroup.defaults.object(forKey: SharedAppGroup.Keys.ringAnchor) as? Double
        stampRingAnchor()
        do {
            let activity = try Activity.request(attributes: attributes, content: content, pushType: nil)
            await endAll(replaced)
            return (activity, nil)
        } catch {
            restoreRingAnchor(previousAnchor)
            guard let survivor = LiveActivityHandlePicker.liveOne(
                from: replaced, state: { $0.activityState.handleState }
            ) else { throw error }
            await survivor.update(content)
            // 이어받은 하나만 남긴다(종류당 1개) — 중복 카드·끝난 잔상이 옛 내용으로 남지 않게.
            await endAll(replaced, except: survivor)
            let label = kind.rawValue
            AppLogger.liveRefresh.notice(
                "\(label, privacy: .public): request blocked, updated the live card in place"
            )
            return (survivor, error)
        }
    }

    // MARK: - 종류당 1개

    /// 같은 종류 인스턴스를 전부 `.immediate`로 끝낸다. `except`는 제자리 update로
    /// 이어받을 하나 — 그것만 남긴다.
    ///
    /// **끝낼 대상은 거르지 않는다** — 호출부는 `liveActivities`가 아니라 `activities`
    /// 전체를 넘긴다. 시스템이 8시간 한도로 끝낸(`.ended`) 카드는 잠금화면에 최대 4시간
    /// 더 남는데, 살아있는 것만 고르면 그 잔상 위에 새 카드가 하나 더 얹힌다.
    /// 갱신할 하나(`except`)를 고를 때만 살아있는지 본다 — 죽은 핸들의 update는 무시된다.
    /// actor 인스턴스 메서드로 둔다 — static(비격리)이면 Non-Sendable `Activity` 배열이
    /// 격리 경계를 넘어 Swift 6 strict가 잡는다.
    private func endAll<Attrs: ActivityAttributes>(
        _ activities: [Activity<Attrs>],
        except survivor: Activity<Attrs>? = nil
    ) async {
        for activity in activities where activity.id != survivor?.id {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }

    // MARK: - Ring anchor

    /// LA 게시 시각을 App Group에 기록 — 위젯의 `activity8h` 진행 링이 8시간 기준점으로 읽는다.
    /// 갱신(update)이 아닌 새 게시(`Activity.request`) 직전에만 호출해 기준점을 재설정한다.
    private func stampRingAnchor() {
        SharedAppGroup.defaults.set(Date.now.timeIntervalSince1970, forKey: SharedAppGroup.Keys.ringAnchor)
    }

    /// 요청이 막혔을 때 기준점을 요청 전 값으로 되돌린다 — 값이 없었으면 지운다.
    private func restoreRingAnchor(_ previous: Double?) {
        if let previous {
            SharedAppGroup.defaults.set(previous, forKey: SharedAppGroup.Keys.ringAnchor)
        } else {
            SharedAppGroup.defaults.removeObject(forKey: SharedAppGroup.Keys.ringAnchor)
        }
    }

    // MARK: - 잠금화면 정렬(relevanceScore)

    /// 잠금화면에 여러 LA가 쌓일 때 시스템은 **relevanceScore 내림차순**으로 정렬한다 —
    /// 게시 순서는 동점끼리의 보조 기준일 뿐이다(실기기 확인: 메모=3 고정이던 시절 메모가
    /// 게시 순서와 무관하게 항상 맨 위였다). 그래서 사용자 표시 순서는 점수로 옮겨야 한다.
    ///
    /// 순서는 설정 미러(App Group)에서 읽는다 — 이 서비스는 인텐트(단축어) 경로에서도
    /// 새로 조립되므로 화면 상태를 주입받을 수 없다. 첫 번째=3 … 마지막=1.
    /// 집중 LA(AlarmKit)는 이 축 밖 — 시스템이 알람을 항상 우선한다.
    private func relevanceScore(for kind: LiveActivityKind) -> Double {
        let stored = SharedAppGroup.defaults.stringArray(forKey: SharedAppGroup.Keys.liveOrder) ?? []
        let order = AppSettings.resolveLiveOrder(stored.compactMap(LiveActivityKind.init(rawValue:)))
        let index = order.firstIndex(of: kind) ?? order.count
        return Double(order.count - index)
    }

    /// ContentState 인코딩 크기 예산 — ActivityKit ~4KB 한도에 여유(그 자체 인코딩 오버헤드 대비).
    /// 이 값 이하가 되도록 아이템/이벤트를 적응적으로 줄인다.
    private static let contentStateByteBudget = 3500

    /// 후보 개수를 큰 것부터 시도한다 — 들어가면 그대로, 안 들어가면 한 단계 줄인다(네 아이디어: 20→15→10→6).
    private static let itemCapLadder = [20, 15, 10, 6, 3]

    /// 인코딩 크기가 예산 안인지 — 실제 게시(request/update) 전에 미리 재서 실패를 예방한다.
    private static func fits<T: Encodable>(_ state: T) -> Bool {
        ((try? JSONEncoder().encode(state))?.count ?? .max) <= contentStateByteBudget
    }

    /// 예산에 맞는 가장 큰 할일 ContentState — 전체부터 시도해 안 들어가면 사다리대로 줄인다.
    private static func fittedReminderState(
        items: [LiveReminderItem], remaining: Int, todayCount: Int,
        weekEventDots: [LiveDayEventDots], month: LiveMonthCalendar
    ) -> ReminderLiveActivityAttributes.ContentState {
        func make(_ n: Int) -> ReminderLiveActivityAttributes.ContentState {
            var s = ReminderLiveActivityAttributes.ContentState(
                items: Array(items.prefix(n)), remaining: remaining, todayCount: todayCount, weekEventDots: weekEventDots
            )
            s.applyMonthCalendar(month)
            return s
        }
        let candidates = [items.count] + itemCapLadder.filter { $0 < items.count }
        for n in candidates where n > 0 {
            let s = make(n)
            if fits(s) { return s }
        }
        return make(Swift.min(3, items.count))   // 최소치라도 게시(예산을 못 맞춰도 최선).
    }

    /// 예산에 맞는 가장 큰 일정 ContentState — 이벤트 총량을 전체부터 사다리대로 줄인다.
    private static func fittedScheduleState(
        days: [LiveScheduleDay], todayCount: Int,
        weekEventDots: [LiveDayEventDots], month: LiveMonthCalendar
    ) -> ScheduleLiveActivityAttributes.ContentState {
        func make(_ n: Int) -> ScheduleLiveActivityAttributes.ContentState {
            var s = ScheduleLiveActivityAttributes.ContentState(
                days: cappingEvents(days, max: n), todayCount: todayCount, weekEventDots: weekEventDots
            )
            s.applyMonthCalendar(month)
            return s
        }
        let total = days.reduce(0) { $0 + $1.events.count }
        let candidates = [total] + itemCapLadder.filter { $0 < total }
        for n in candidates where n > 0 {
            let s = make(n)
            if fits(s) { return s }
        }
        return make(Swift.min(3, total))
    }

    /// 날짜 묶음의 이벤트 총량을 앞에서부터 `max`개로 자른다(초과 날짜/이벤트 제거).
    private static func cappingEvents(_ days: [LiveScheduleDay], max: Int) -> [LiveScheduleDay] {
        var remaining = max
        var result: [LiveScheduleDay] = []
        for day in days {
            if remaining <= 0 { break }
            let kept = Array(day.events.prefix(remaining))
            guard !kept.isEmpty else { continue }
            remaining -= kept.count
            result.append(LiveScheduleDay(id: day.id, label: day.label, events: kept))
        }
        return result
    }

    // MARK: - Sync

    func sync() async {
        // 시스템에 살아있는 첫 번째 인스턴스를 재포착. kind당 1개 정책이라 first로 충분.
        reminderActivity = Activity<ReminderLiveActivityAttributes>.liveActivity
        scheduleActivity = Activity<ScheduleLiveActivityAttributes>.liveActivity
        memoActivity = Activity<MemoLiveActivityAttributes>.liveActivity
    }

    // MARK: - Refresh

    func refreshLayout() async {
        // 캘린더 함께 표시 설정의 대상인 메모·일정·할일을 재게시한다. 핸들이 유실됐을 수 있어
        // (설정 화면이 sync보다 먼저 쓰이는 경우) 재포착 후 갱신. 캘린더 점도 표시 월 기준 재계산.
        reminderActivity = Activity<ReminderLiveActivityAttributes>.liveActivity
        memoActivity = Activity<MemoLiveActivityAttributes>.liveActivity
        scheduleActivity = Activity<ScheduleLiveActivityAttributes>.liveActivity

        if let reminder = reminderActivity {
            let prev = reminder.content.state
            // 예시(목업)는 게시 시점 결정을 유지하고 점은 계속 비워둔다(정적 목업).
            // 실사용은 최신 설정으로 다시 결정한다 — 설정 토글 직후 재게시가 이 경로다.
            let showsCalendar = prev.isSample
                ? (prev.showsCalendar ?? false)
                : SharedAppGroup.defaults.bool(forKey: SharedAppGroup.Keys.reminderShowsCalendar)
            // 보관본을 그대로 쓰면 LA에서 체크해 지운 항목이 되살아난다 — 체크는 서비스를
            // 거치지 않고 Activity를 직접 갱신하므로 보관본이 그 삭제를 모른다.
            // 화면과 대조해 지운 것은 빼고 cap으로 잘린 것만 되살린다.
            let source = LiveActivityRefreshSource.reminderItems(
                backup: lastReminderItems, onScreen: prev.items
            )
            let month = showsCalendar && !prev.isSample
                ? LiveMonthCalendarProvider.month(monthOffset: prev.calendarMonthOffset) : .empty
            var state = Self.fittedReminderState(
                items: source, remaining: prev.remaining, todayCount: prev.todayCount,
                weekEventDots: prev.weekEventDots, month: month
            )
            state.calendarMonthOffset = prev.calendarMonthOffset
            state.showsCalendar = showsCalendar
            state.isSample = prev.isSample
            await reminder.update(ActivityContent(state: state, staleDate: reminder.content.staleDate, relevanceScore: relevanceScore(for: .reminder)))
        }
        if let memo = memoActivity {
            var state = memo.content.state
            let showsCalendar = SharedAppGroup.defaults.bool(forKey: SharedAppGroup.Keys.memoShowsCalendar)
            state.showsCalendar = showsCalendar
            state.applyMonthCalendar(
                showsCalendar
                    ? LiveMonthCalendarProvider.month(monthOffset: state.calendarMonthOffset) : .empty
            )
            await memo.update(ActivityContent(state: state, staleDate: memo.content.staleDate, relevanceScore: relevanceScore(for: .memo)))
        }
        if let schedule = scheduleActivity {
            let prev = schedule.content.state
            // 예시(목업)는 게시 시점 결정을 유지 — 재게시로 목업 캘린더가 꺼지지 않게.
            let showsCalendar = prev.isSample
                ? (prev.showsCalendar ?? false)
                : SharedAppGroup.defaults.bool(forKey: SharedAppGroup.Keys.scheduleShowsCalendar)
            // 게시된(cap됐을 수 있는) days가 아니라 보관해 둔 원본에서 다시 계산 — 껐다 켤 때 복원.
            let source = lastScheduleDays.isEmpty ? prev.days : lastScheduleDays
            let month = showsCalendar && !prev.isSample
                ? LiveMonthCalendarProvider.month(monthOffset: prev.calendarMonthOffset) : .empty
            var state = Self.fittedScheduleState(days: source, todayCount: prev.todayCount, weekEventDots: prev.weekEventDots, month: month)
            state.calendarMonthOffset = prev.calendarMonthOffset
            state.showsCalendar = showsCalendar
            state.isSample = prev.isSample
            await schedule.update(ActivityContent(state: state, staleDate: schedule.content.staleDate, relevanceScore: relevanceScore(for: .schedule)))
        }
    }
}
