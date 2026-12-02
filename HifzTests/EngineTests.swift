import XCTest
import SwiftData
@testable import Hifz

final class EngineTests: XCTestCase {

    private let cal = Calendar(identifier: .gregorian)
    private lazy var now = cal.startOfDay(for: Date(timeIntervalSince1970: 1_700_000_000))

    // MARK: - SM-2

    func testFirstGoodReviewSchedulesOneDay() {
        let state = SpacedRepetition.initialState(now: now, calendar: cal)
        let next = SpacedRepetition.schedule(state, rating: .good, now: now, calendar: cal)
        XCTAssertEqual(next.intervalDays, 1)
        XCTAssertEqual(next.repetitions, 1)
        XCTAssertEqual(next.dueDate, cal.date(byAdding: .day, value: 1, to: now))
    }

    func testIntervalGrowsOnSuccessiveGoodReviews() {
        var state = SpacedRepetition.initialState(now: now, calendar: cal)
        state = SpacedRepetition.schedule(state, rating: .good, now: now, calendar: cal) // -> 1 day
        state = SpacedRepetition.schedule(state, rating: .good, now: now, calendar: cal) // -> 6 days
        XCTAssertEqual(state.intervalDays, 6)
        let before = state.intervalDays
        state = SpacedRepetition.schedule(state, rating: .good, now: now, calendar: cal) // -> 6 * ease
        XCTAssertGreaterThan(state.intervalDays, before)
    }

    func testAgainResetsInterval() {
        var state = SpacedRepetition.initialState(now: now, calendar: cal)
        state = SpacedRepetition.schedule(state, rating: .easy, now: now, calendar: cal)
        state = SpacedRepetition.schedule(state, rating: .easy, now: now, calendar: cal)
        state = SpacedRepetition.schedule(state, rating: .again, now: now, calendar: cal)
        XCTAssertEqual(state.intervalDays, 1)
        XCTAssertEqual(state.repetitions, 0)
    }

    /// `Hard` used to map to quality 3, which cleared SM-2's pass threshold and
    /// grew the interval exactly like `Good` — 6 days became ~15.
    func testHardGrowsGentlyRatherThanLikeGood() {
        var state = SpacedRepetition.initialState(now: now, calendar: cal)
        state = SpacedRepetition.schedule(state, rating: .good, now: now, calendar: cal) // -> 1 day
        state = SpacedRepetition.schedule(state, rating: .good, now: now, calendar: cal) // -> 6 days
        XCTAssertEqual(state.intervalDays, 6)

        let hard = SpacedRepetition.schedule(state, rating: .hard, now: now, calendar: cal)
        XCTAssertEqual(hard.intervalDays, 8)             // ceil(6 × 1.2)
        XCTAssertEqual(hard.dueDate, cal.date(byAdding: .day, value: 8, to: now))

        // Well short of what a clean pass would have given from the same state.
        let good = SpacedRepetition.schedule(state, rating: .good, now: now, calendar: cal)
        XCTAssertGreaterThan(good.intervalDays, hard.intervalDays)
    }

    func testHardOnFreshItemSchedulesOneDay() {
        let state = SpacedRepetition.initialState(now: now, calendar: cal)
        let next = SpacedRepetition.schedule(state, rating: .hard, now: now, calendar: cal)
        XCTAssertEqual(next.intervalDays, 1)
        XCTAssertEqual(next.repetitions, 1)
    }

    func testHardNeverShrinksIntervalOrResetsRepetitions() {
        var state = SpacedRepetition.initialState(now: now, calendar: cal)
        for _ in 0..<4 {
            state = SpacedRepetition.schedule(state, rating: .good, now: now, calendar: cal)
        }

        for _ in 0..<12 {
            let before = state
            state = SpacedRepetition.schedule(state, rating: .hard, now: now, calendar: cal)
            XCTAssertGreaterThan(state.intervalDays, before.intervalDays)   // always moves forward
            XCTAssertEqual(state.repetitions, before.repetitions + 1)       // and counts as a pass
        }
    }

    /// `Hard` lowers the ease factor even though it passes — that is what makes
    /// repeated difficulty slow every later `Good` interval too.
    func testHardStillLowersEase() {
        var state = SpacedRepetition.initialState(now: now, calendar: cal)
        state = SpacedRepetition.schedule(state, rating: .good, now: now, calendar: cal)
        let before = state.easeFactor
        state = SpacedRepetition.schedule(state, rating: .hard, now: now, calendar: cal)
        XCTAssertLessThan(state.easeFactor, before)
    }

    func testEaseNeverDropsBelowFloor() {
        var state = SpacedRepetition.initialState(now: now, calendar: cal)
        for _ in 0..<10 {
            state = SpacedRepetition.schedule(state, rating: .again, now: now, calendar: cal)
        }
        XCTAssertGreaterThanOrEqual(state.easeFactor, SpacedRepetition.minimumEase)
    }

    // MARK: - Streak

    func testStreakCountsConsecutiveDays() {
        let logs = (0..<3).map { offset -> ReviewLog in
            let day = cal.date(byAdding: .day, value: -offset, to: now)!
            return ReviewLog(date: day, unitKey: "surah-1", rating: .good, intervalAfter: 1)
        }
        XCTAssertEqual(ProgressManager.streak(from: logs, now: now, calendar: cal), 3)
    }

    func testStreakBreaksOnGap() {
        let today = ReviewLog(date: now, unitKey: "surah-1", rating: .good, intervalAfter: 1)
        let threeDaysAgo = ReviewLog(date: cal.date(byAdding: .day, value: -3, to: now)!,
                                     unitKey: "surah-2", rating: .good, intervalAfter: 1)
        XCTAssertEqual(ProgressManager.streak(from: [today, threeDaysAgo], now: now, calendar: cal), 1)
    }

    // MARK: - Sabaq ordering

    private let sabaqAtoms: [(surah: Int, ayah: Int, page: Int, juz: Int)] = [
        (1, 1, 1, 1), (1, 2, 1, 1),          // Al-Fātiḥa
        (2, 1, 2, 1), (2, 2, 2, 1),          // Al-Baqara
        (114, 1, 604, 30), (114, 2, 604, 30) // An-Nās
    ]

    func testSabaqDefaultsToMushafOrder() {
        let picked = HifzProgram.nextSabaqAtoms(
            orderedAtoms: sabaqAtoms, memorizedOrInProgressKeys: [], count: 2
        )
        XCTAssertEqual(picked.map(\.surah), [1, 1])
        XCTAssertEqual(picked.map(\.ayah), [1, 2])
    }

    func testSabaqFromEndStartsAtLastSurah() {
        let picked = HifzProgram.nextSabaqAtoms(
            orderedAtoms: sabaqAtoms, memorizedOrInProgressKeys: [], count: 2, fromEnd: true
        )
        // An-Nās first, and ayahs within the surah stay ascending.
        XCTAssertEqual(picked.map(\.surah), [114, 114])
        XCTAssertEqual(picked.map(\.ayah), [1, 2])
    }

    func testSabaqFromEndSkipsInProgressAndCrossesSurahBoundary() {
        let taken: Set<String> = [
            HifzAyah.makeKey(surah: 114, ayah: 1),
            HifzAyah.makeKey(surah: 114, ayah: 2)
        ]
        let picked = HifzProgram.nextSabaqAtoms(
            orderedAtoms: sabaqAtoms, memorizedOrInProgressKeys: taken, count: 2, fromEnd: true
        )
        // An-Nās is done → next surah from the end is Al-Baqara, ayahs ascending.
        XCTAssertEqual(picked.map(\.surah), [2, 2])
        XCTAssertEqual(picked.map(\.ayah), [1, 2])
    }

    // MARK: - Manual memorization bridges into Sabaq

    /// A surah marked memorized manually expands to all its ayah keys; units that
    /// aren't `.memorized` contribute nothing.
    func testManuallyMemorizedKeysExpandOnlyMemorizedUnits() {
        let done = MemorizationProgress(
            unitKey: MemorizationProgress.surahKey(114),
            granularity: .surah, surahNumber: 114, status: .memorized
        )
        let learning = MemorizationProgress(
            unitKey: MemorizationProgress.surahKey(113),
            granularity: .surah, surahNumber: 113, status: .learning
        )
        let keys = MemorizationCoverage.manuallyMemorizedAyahKeys(from: [done, learning])

        // An-Nās (114) has 6 ayahs; Al-Falaq (113, only "learning") contributes none.
        XCTAssertEqual(keys.count, 6)
        XCTAssertTrue(keys.contains(HifzAyah.makeKey(surah: 114, ayah: 1)))
        XCTAssertTrue(keys.contains(HifzAyah.makeKey(surah: 114, ayah: 6)))
        XCTAssertFalse(keys.contains(HifzAyah.makeKey(surah: 113, ayah: 1)))
    }

    /// Regression: a surah marked memorized from the surah list (a
    /// `MemorizationProgress` row, no `HifzAyah` rows) must not be re-offered as a
    /// new Sabaq lesson.
    func testSabaqSkipsSurahMarkedMemorizedViaProgressRow() throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(
            for: Schema.current, migrationPlan: HifzMigrationPlan.self, configurations: config
        )
        let context = ModelContext(container)

        // Mark An-Nās (114) memorized the "old" way — no HifzAyah rows exist for it.
        context.insert(MemorizationProgress(
            unitKey: MemorizationProgress.surahKey(114),
            granularity: .surah, surahNumber: 114, status: .memorized
        ))
        let state = HifzProgramState()
        context.insert(state)

        let rows = HifzProgramManager.ensureTodaysSabaq(
            state: state, existing: [],
            manuallyMemorizedKeys: MemorizationCoverage.manuallyMemorizedAyahKeys(
                from: try context.fetch(FetchDescriptor<MemorizationProgress>())
            ),
            settings: AppSettings(), recentAccuracy: 1, fromEnd: true,
            in: context, now: now, calendar: cal
        )

        // From-the-end would normally start at An-Nās; it's already memorized, so the
        // lesson must skip it and begin at the next surah (Al-Falaq, 113).
        XCTAssertFalse(rows.isEmpty)
        XCTAssertTrue(rows.allSatisfy { $0.surah != 114 })
        XCTAssertEqual(rows.first?.surah, 113)
    }

    /// Finishing today's lesson must not cap the day: asking for more assigns the
    /// next portion, and the lesson still counts as done while that extra runs.
    func testExtraSabaqAfterFinishingTodaysLessonKeepsItDone() throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(
            for: Schema.current, migrationPlan: HifzMigrationPlan.self, configurations: config
        )
        let context = ModelContext(container)
        let state = HifzProgramState()
        context.insert(state)
        func assign(extra: Bool) -> [HifzAyah] {
            HifzProgramManager.ensureTodaysSabaq(
                state: state, existing: (try? context.fetch(FetchDescriptor<HifzAyah>())) ?? [],
                settings: AppSettings(), recentAccuracy: 1, fromEnd: true, extra: extra,
                in: context, now: now, calendar: cal
            )
        }
        func done() -> Bool {
            HifzProgramManager.sabaqDoneToday(
                state: state, ayahs: (try? context.fetch(FetchDescriptor<HifzAyah>())) ?? [],
                now: now, calendar: cal)
        }

        let first = assign(extra: false)
        XCTAssertFalse(first.isEmpty)
        XCTAssertFalse(done())
        for a in first { HifzProgramManager.confirmFlawless(a, state: state, in: context, now: now) }
        XCTAssertTrue(done())

        // Without `extra`, the finished portion is simply returned again.
        XCTAssertEqual(assign(extra: false).map(\.key), first.map(\.key))

        let second = assign(extra: true)
        XCTAssertFalse(second.isEmpty)
        XCTAssertTrue(Set(second.map(\.key)).isDisjoint(with: first.map(\.key)))
        XCTAssertTrue(done(), "today's lesson stays done while the extra portion is open")
    }

    /// Regression: a lesson left unfinished used to be skipped the next day — its
    /// rows stayed "in progress" forever and the new lesson started after them.
    /// Now the unfinished lesson is carried over as the next day's lesson.
    func testUnfinishedSabaqIsCarriedOverToTheNextDay() throws {
        let context = try sabaqContext()
        let state = HifzProgramState()
        context.insert(state)
        let first = assignSabaq(state, context, now: now)
        XCTAssertGreaterThan(first.count, 1)
        // Learn only the first ayah, then the day ends.
        HifzProgramManager.confirmFlawless(first[0], state: state, in: context, now: now)

        let tomorrow = cal.date(byAdding: .day, value: 1, to: now)!
        let next = assignSabaq(state, context, now: tomorrow)
        XCTAssertEqual(next.map(\.key), first.dropFirst().map(\.key))
        XCTAssertEqual(HifzProgramManager.carriedOverSabaq(state: state, existing: [], now: tomorrow, calendar: cal).count, 0)
    }

    /// Lesson rows that were never confirmed and belong to no lesson are dropped,
    /// so their ayahs are offered again instead of counting as in progress.
    func testOrphanedUnlearnedSabaqRowsAreOfferedAgain() throws {
        let context = try sabaqContext()
        let state = HifzProgramState()
        context.insert(state)
        // An-Nās has a stale in-progress row from an old lesson no longer assigned.
        context.insert(HifzAyah(surah: 114, ayah: 1, page: 604, juz: 30))
        let rows = assignSabaq(state, context, now: now)
        XCTAssertEqual(rows.first?.key, "114:1")
        let all = try context.fetch(FetchDescriptor<HifzAyah>())
        XCTAssertEqual(all.filter { $0.key == "114:1" }.count, 1)
    }

    /// Stopping early keeps only what was learned: those ayahs are memorized, the
    /// rest leave the ḥifẓ, the day counts as done, and the next portion starts
    /// with the ayahs not reached.
    func testFinishingSabaqEarlyKeepsOnlyTheLearnedAyahs() throws {
        let context = try sabaqContext()
        let state = HifzProgramState()
        context.insert(state)
        let lesson = assignSabaq(state, context, now: now)
        XCTAssertGreaterThan(lesson.count, 2)
        let restKeys = lesson.dropFirst(2).map(\.key)

        HifzProgramManager.finishSabaqEarly(learned: Array(lesson.prefix(2)), rest: Array(lesson.dropFirst(2)),
                                            state: state, in: context, now: now)
        try context.save()

        let all = try context.fetch(FetchDescriptor<HifzAyah>())
        XCTAssertEqual(Set(all.filter(\.isMemorized).map(\.key)), Set(lesson.prefix(2).map(\.key)))
        XCTAssertTrue(all.allSatisfy(\.isMemorized), "unlearned ayahs aren't kept as in-progress rows")
        XCTAssertTrue(HifzProgramManager.sabaqDoneToday(state: state, ayahs: all, now: now, calendar: cal))

        let extra = assignSabaq(state, context, now: now, extra: true)
        XCTAssertEqual(extra.first?.key, restKeys.first)
    }

    private func sabaqContext() throws -> ModelContext {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(
            for: Schema.current, migrationPlan: HifzMigrationPlan.self, configurations: config
        )
        return ModelContext(container)
    }

    /// Assigns today's Sabaq (from the end, a half-page lesson so it spans several ayahs).
    private func assignSabaq(_ state: HifzProgramState, _ context: ModelContext,
                             now: Date, extra: Bool = false) -> [HifzAyah] {
        let settings = AppSettings()
        settings.sabaqUnit = .half
        return HifzProgramManager.ensureTodaysSabaq(
            state: state, existing: (try? context.fetch(FetchDescriptor<HifzAyah>())) ?? [],
            settings: settings, recentAccuracy: 0.7, fromEnd: true, extra: extra,
            in: context, now: now, calendar: cal
        )
    }

    func testManzilRevisedTodayOnlyCountsLongTermAyahsReviewedToday() {
        let a = HifzAyah(surah: 1, ayah: 1, page: 1, juz: 1, phase: .manzil)
        XCTAssertFalse(HifzProgramManager.manzilRevisedToday([a], now: now, calendar: cal))
        a.lastReviewedAt = now
        XCTAssertTrue(HifzProgramManager.manzilRevisedToday([a], now: now, calendar: cal))
        a.phase = .sabqi
        XCTAssertFalse(HifzProgramManager.manzilRevisedToday([a], now: now, calendar: cal))
    }

    /// Regression: a day spent only on a new Sabaq lesson — nothing else was due —
    /// used to leave no `ReviewLog` at all, so the streak stayed at 0 on exactly the
    /// days a beginner needs the encouragement. Confirming an ayah now logs the
    /// review it already is.
    func testConfirmedSabaqLogsAReviewSoASabaqOnlyDayCountsTowardTheStreak() throws {
        let now = Date()
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(
            for: Schema.current, migrationPlan: HifzMigrationPlan.self, configurations: config
        )
        let context = ModelContext(container)
        let state = HifzProgramState()
        context.insert(state)

        let a = HifzAyah(surah: 114, ayah: 1, page: 604, juz: 30)
        context.insert(a)
        HifzProgramManager.confirmFlawless(a, state: state, in: context, now: now)

        let logs = try context.fetch(FetchDescriptor<ReviewLog>())
        XCTAssertEqual(logs.map(\.unitKey), [a.key])
        XCTAssertEqual(logs.first?.rating, .good)
        XCTAssertEqual(ProgressManager.streak(from: logs, now: now, calendar: cal), 1)
    }

    /// Marking a surah memorized seeds per-ayah rows dated outside the Sabqi window,
    /// so it enters the Manzil rotation directly rather than this week's daily
    /// recitation — and re-seeding is a no-op.
    func testSeedMemorizedEntersManzilNotSabqi() throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(
            for: Schema.current, migrationPlan: HifzMigrationPlan.self, configurations: config
        )
        let context = ModelContext(container)

        let anNas = TrackUnit(
            key: MemorizationProgress.surahKey(114), granularity: .surah,
            title: "", subtitle: "", arabic: nil,
            surahNumber: 114, pageNumber: 0, juzNumber: 0, ayahFrom: 0, ayahTo: 0
        )

        let created = HifzProgramManager.seedMemorized(
            units: [anNas], existing: [], in: context, now: now, calendar: cal
        )

        // An-Nās has 6 ayahs, all seeded as memorized Manzil rows.
        XCTAssertEqual(created.count, 6)
        XCTAssertTrue(created.allSatisfy { $0.isMemorized && $0.phase == .manzil })

        // Dated before the 7-day cutoff → excluded from the daily Sabqi recitation…
        XCTAssertTrue(HifzProgram.sabqiQueue(created, now: now, calendar: cal).isEmpty)

        // …and, once its page is fully covered, the page derives to the Manzil tier.
        let states = HifzPageScheduler.pageStates(
            from: created,
            lineCountOnPage: { _ in 15 },
            ayahKeysOnPage: { _ in created.map(\.key) },
            now: now, calendar: cal
        )
        XCTAssertEqual(states.map(\.tier), [.manzil])

        // Idempotent: re-seeding with the rows already present adds nothing.
        let again = HifzProgramManager.seedMemorized(
            units: [anNas], existing: created, in: context, now: now, calendar: cal
        )
        XCTAssertTrue(again.isEmpty)
    }

    // MARK: - Data integrity

    func testAllSurahsLoadWithCorrectTotals() {
        XCTAssertEqual(QuranData.surahs.count, 114)
        XCTAssertEqual(QuranData.surahs.map(\.ayahCount).reduce(0, +), 6236)
        XCTAssertEqual(QuranData.surahs.first?.transliteration, "Al-Fatihah")
        XCTAssertEqual(QuranData.surahs.last?.number, 114)
    }
}
