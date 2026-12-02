import Foundation
import SwiftData

/// Applies `HifzProgram` decisions to the SwiftData store. Centralizes every
/// mutation so views stay declarative (mirrors `ProgressManager`).
enum HifzProgramManager {

    // MARK: - Sabaq assignment

    /// Ensures a Sabaq portion is assigned for today, creating the `HifzAyah`
    /// rows for it, and returns them. Re-assigning on the same day is a no-op —
    /// unless today's portion is already fully confirmed and `extra` is set, in
    /// which case the next portion is assigned so a day with more time isn't capped.
    @discardableResult
    static func ensureTodaysSabaq(
        state: HifzProgramState,
        existing: [HifzAyah],
        manuallyMemorizedKeys: Set<String> = [],
        settings: AppSettings,
        recentAccuracy: Double,
        fromEnd: Bool = false,
        extra: Bool = false,
        in context: ModelContext,
        now: Date = .now,
        calendar: Calendar = .current
    ) -> [HifzAyah] {
        let today = calendar.startOfDay(for: now)

        // Already assigned today → return the current portion (unless it's done
        // and the user asked for more).
        if let assigned = state.sabaqAssignedOn, calendar.isDate(assigned, inSameDayAs: today),
           !state.sabaqKeys.isEmpty,
           !(extra && Set(state.sabaqKeys).isSubset(of: Set(state.sabaqConfirmedKeys))) {
            let rows = state.sabaqKeys.compactMap { key in existing.first { $0.key == key } }
            if rows.count == state.sabaqKeys.count { return rows }
            // A row vanished under the assignment. Returning the survivors would hand
            // back an empty or partial lesson, so drop it and pick afresh.
            resetSabaqAssignment(state, rows: existing, in: context)
            return ensureTodaysSabaq(
                state: state, existing: existing.filter { !$0.isDeleted },
                manuallyMemorizedKeys: manuallyMemorizedKeys, settings: settings,
                recentAccuracy: recentAccuracy, fromEnd: fromEnd, extra: extra,
                in: context, now: now, calendar: calendar)
        }

        // An earlier day's lesson that wasn't finished is carried over: it becomes
        // today's lesson again instead of being skipped. (Before, its rows stayed
        // "in progress" forever — never memorized, never offered again.)
        let carried = carriedOverSabaq(state: state, existing: existing, now: now, calendar: calendar)
        if !carried.isEmpty {
            state.sabaqAssignedOn = today
            state.sabaqKeys = carried.map(\.key)
            state.sabaqConfirmedKeys = []
            return carried
        }

        // Only what was really learned stays in the ḥifẓ: lesson rows that were never
        // confirmed and belong to no current lesson are dropped, so their ayahs are
        // offered again rather than counted as in progress.
        let current = Set(state.sabaqKeys)
        var existing = existing
        for row in existing where row.phase == .sabaq && !row.isMemorized && !current.contains(row.key) {
            context.delete(row)
        }
        existing.removeAll { $0.isDeleted || ($0.phase == .sabaq && !$0.isMemorized && !current.contains($0.key)) }

        let picked = sabaqPortionAtoms(
            existing: existing, manuallyMemorizedKeys: manuallyMemorizedKeys,
            settings: settings, recentAccuracy: recentAccuracy, fromEnd: fromEnd
        )
        // Nothing left to learn: keep the finished portion rather than wiping it.
        if picked.isEmpty, extra { return [] }

        var rows: [HifzAyah] = []
        for atom in picked {
            let key = HifzAyah.makeKey(surah: atom.surah, ayah: atom.ayah)
            if let found = existing.first(where: { $0.key == key }) {
                rows.append(found)
            } else {
                let row = HifzAyah(surah: atom.surah, ayah: atom.ayah, page: atom.page, juz: atom.juz)
                context.insert(row)
                rows.append(row)
            }
        }

        state.sabaqAssignedOn = today
        state.sabaqKeys = rows.map(\.key)
        state.sabaqConfirmedKeys = []
        return rows
    }

    /// The unfinished part of a lesson assigned on an *earlier* day — the ayahs of it
    /// not yet memorized, in lesson order. Empty when that lesson was finished, or
    /// when the current lesson is today's.
    static func carriedOverSabaq(
        state: HifzProgramState,
        existing: [HifzAyah],
        now: Date = .now,
        calendar: Calendar = .current
    ) -> [HifzAyah] {
        guard let assigned = state.sabaqAssignedOn,
              !calendar.isDate(assigned, inSameDayAs: now) else { return [] }
        return state.sabaqKeys.compactMap { key in
            existing.first { $0.key == key && !$0.isDeleted && !$0.isMemorized }
        }
    }

    /// Ends today's lesson early, keeping only what was really learned: `learned`
    /// is confirmed memorized, and the ayahs not reached (`rest`) leave the ḥifẓ
    /// again — their rows carry no history — so the next lesson starts with them.
    /// Today's Sabaq then counts as done.
    static func finishSabaqEarly(
        learned: [HifzAyah],
        rest: [HifzAyah],
        state: HifzProgramState,
        in context: ModelContext,
        now: Date = .now
    ) {
        for a in learned { confirmFlawless(a, state: state, in: context, now: now) }
        let dropped = Set(rest.filter { !$0.isMemorized }.map(\.key))
        for row in rest where dropped.contains(row.key) && !row.isDeleted { context.delete(row) }
        state.sabaqKeys.removeAll { dropped.contains($0) }
        UserDefaults.standard.removeObject(forKey: HifzProgram.sabaqDrillLessonKey)
    }

    /// Clears today's Sabaq assignment, deleting its not-yet-memorized rows: they
    /// carry no history, and left behind they would count as "in progress" and be
    /// skipped by the next lesson.
    static func resetSabaqAssignment(_ state: HifzProgramState, rows: [HifzAyah], in context: ModelContext) {
        let assigned = Set(state.sabaqKeys)
        for row in rows where assigned.contains(row.key) && !row.isMemorized && !row.isDeleted {
            context.delete(row)
        }
        state.sabaqKeys = []
        state.sabaqConfirmedKeys = []
        state.sabaqAssignedOn = nil
        // The remembered drill position belongs to the lesson just dropped.
        UserDefaults.standard.removeObject(forKey: HifzProgram.sabaqDrillLessonKey)
    }

    /// Today's Sabaq portion as plain atoms — creates no rows and writes no state.
    /// Shared by `ensureTodaysSabaq` and the home screen's preview, so the size
    /// shown before you tap matches the lesson you actually get.
    static func sabaqPortionAtoms(
        existing: [HifzAyah],
        manuallyMemorizedKeys: Set<String> = [],
        settings: AppSettings,
        recentAccuracy: Double,
        fromEnd: Bool = false
    ) -> [(surah: Int, ayah: Int, page: Int, juz: Int)] {
        // Size the portion around the user's chosen daily-lesson unit, then take
        // that many *printed lines* of the next unlearned material.
        let lines = HifzProgram.portionLines(
            baseLines: settings.sabaqUnit.baseLines, recentAccuracy: recentAccuracy
        )
        // "Already done" for Sabaq = memorized/in-progress program rows *plus* any
        // ayahs the user marked memorized elsewhere (surah-list bulk mark, page
        // tracking). Without the manual keys, list-marked surahs have no HifzAyah
        // rows and get re-offered as brand-new lessons.
        var taken = Set(existing.filter { $0.isMemorized || $0.phase == .sabaq }.map(\.key))
        taken.formUnion(manuallyMemorizedKeys)
        return HifzProgram.nextSabaqAtoms(
            orderedAtoms: HifzText.orderedAtomTuples,
            memorizedOrInProgressKeys: taken, lines: lines, fromEnd: fromEnd
        )
    }

    // MARK: - Seeding pre-existing ḥifẓ

    /// How many days back a bulk-marked ayah's `memorizedAt` is dated: one day past
    /// the Sabqi window, so established ḥifẓ lands straight in the Manzil long-term
    /// rotation instead of this week's daily-recitation (Sabqi) set.
    static let seedBackdateDays = HifzPageScheduler.sabqiDays + 1

    /// Creates memorized `HifzAyah` rows for every ayah in `units` — the bridge for
    /// marking pre-existing ḥifẓ memorized outside the guided Sabaq flow (e.g. the
    /// surah-list bulk mark). Without these rows the scheduler can't see the surah, so
    /// it neither revises it (Manzil) nor counts it drilled.
    ///
    /// Rows are dated just outside the Sabqi window so they enter Manzil directly, and
    /// are due immediately — the 30-day line budget spreads them across the cycle.
    /// Idempotent and non-destructive: any ayah that already has a `HifzAyah` row
    /// (in Sabaq, or genuinely memorized with real review history) is left untouched.
    @discardableResult
    static func seedMemorized(
        units: [TrackUnit],
        existing: [HifzAyah],
        in context: ModelContext,
        now: Date = .now,
        calendar: Calendar = .current
    ) -> [HifzAyah] {
        let wanted = Set(units.flatMap { MemorizationCoverage.ayahKeys(in: $0) })
        guard !wanted.isEmpty else { return [] }
        let established = calendar.date(
            byAdding: .day, value: -seedBackdateDays, to: calendar.startOfDay(for: now)
        ) ?? now

        var have = Set(existing.map(\.key))
        var created: [HifzAyah] = []
        for atom in HifzText.orderedAtomTuples {
            let key = HifzAyah.makeKey(surah: atom.surah, ayah: atom.ayah)
            guard wanted.contains(key), !have.contains(key) else { continue }
            have.insert(key)
            let row = HifzAyah(surah: atom.surah, ayah: atom.ayah, page: atom.page,
                               juz: atom.juz, phase: .manzil)
            row.memorizedAt = established
            context.insert(row)
            created.append(row)
        }
        return created
    }

    /// Undoes a "memorized" mark — e.g. after accidentally bulk-marking too many
    /// surahs. Every ayah in `units` is removed from the ḥifẓ (its `HifzAyah` row
    /// is deleted, so it leaves Sabqi/Manzil and is offered again as a new Sabaq),
    /// and the units' own progress rows get `status`.
    ///
    /// A manual mark on an *overlapping* unit (say Juzʼ 30, when un-marking only
    /// An-Nās) would otherwise keep those ayahs memorized. Such a unit is downgraded
    /// to `.learning`, and the ayahs of it that are still memorized are seeded as
    /// `HifzAyah` rows first — so un-marking one surah never un-marks its neighbours.
    static func unmark(
        units: [TrackUnit],
        status: MemorizationStatus = .notStarted,
        existing: [HifzAyah],
        progress: [MemorizationProgress],
        in context: ModelContext,
        now: Date = .now,
        calendar: Calendar = .current
    ) {
        let removed = Set(units.flatMap { MemorizationCoverage.ayahKeys(in: $0) })
        guard !removed.isEmpty else { return }
        let unitKeys = Set(units.map(\.key))

        var rows = existing
        for p in progress where p.status == .memorized && !unitKeys.contains(p.unitKey) {
            let unit = MemorizationCoverage.trackUnit(from: p)
            let keys = MemorizationCoverage.ayahKeys(in: unit)
            guard keys.contains(where: removed.contains) else { continue }
            rows += seedMemorized(units: [unit], existing: rows, in: context, now: now, calendar: calendar)
            ProgressManager.setStatus(.learning, for: p, now: now)
        }

        for row in rows where removed.contains(row.key) {
            context.delete(row)
        }
        // Today's Sabaq may point at the rows just deleted. Reset that lesson so the
        // next tap assigns a fresh one (starting again at the un-marked ayahs);
        // otherwise the card counts ghosts and opens nothing.
        if let state = try? context.fetch(FetchDescriptor<HifzProgramState>()).first,
           state.sabaqKeys.contains(where: removed.contains) {
            resetSabaqAssignment(state, rows: rows, in: context)
        }
        for unit in units {
            // No row and nothing to record → don't create an empty one.
            if status == .notStarted, !progress.contains(where: { $0.unitKey == unit.key }) { continue }
            let p = ProgressManager.progress(for: unit, existing: progress, in: context)
            ProgressManager.setStatus(status, for: p, now: now)
        }
    }

    /// The "quality over speed" gate: mark an ayah memorized only on a flawless
    /// recall. Sets `memorizedAt` once, graduates it to Sabqi, and — because a
    /// flawless recall *is* the first successful review — advances SM-2 one step
    /// so the ayah is stamped reviewed-today and its next Sabqi review is
    /// scheduled in the future (tomorrow), not re-listed as due the same day.
    static func confirmFlawless(
        _ ayah: HifzAyah,
        state: HifzProgramState,
        in context: ModelContext,
        now: Date = .now
    ) {
        guard !ayah.isMemorized else { return }
        ayah.memorizedAt = now
        ayah.phase = .sabqi
        let first = SpacedRepetition.schedule(SpacedRepetition.initialState(now: now),
                                              rating: .good, now: now)
        ayah.easeFactor = first.easeFactor
        ayah.intervalDays = first.intervalDays      // 1
        ayah.repetitions = first.repetitions        // 1
        ayah.dueDate = first.dueDate                // tomorrow
        ayah.lastReviewedAt = first.lastReviewedAt  // now — completed today
        // A flawless first recall *is* a completed review, so log it like one.
        // Without this a day spent only on a new lesson leaves no `ReviewLog` and
        // therefore doesn't count toward the streak, statistics or heatmap.
        context.insert(ReviewLog(date: now, unitKey: ayah.key, rating: .good,
                                 intervalAfter: first.intervalDays))
        if !state.sabaqConfirmedKeys.contains(ayah.key) {
            state.sabaqConfirmedKeys.append(ayah.key)
        }
    }

    // MARK: - Done today

    /// Today's daily lesson is finished: the current portion is fully confirmed,
    /// or an earlier portion was (an ayah confirmed today sits outside the current
    /// portion, which only happens once an extra portion replaced a finished one).
    /// Stays true while an optional extra portion is in progress.
    static func sabaqDoneToday(
        state: HifzProgramState,
        ayahs: [HifzAyah],
        now: Date = .now,
        calendar: Calendar = .current
    ) -> Bool {
        guard let assigned = state.sabaqAssignedOn,
              calendar.isDate(assigned, inSameDayAs: now),
              !state.sabaqKeys.isEmpty else { return false }
        let current = Set(state.sabaqKeys)
        if current.isSubset(of: Set(state.sabaqConfirmedKeys)) { return true }
        return ayahs.contains { ayah in
            guard let m = ayah.memorizedAt else { return false }
            return calendar.isDate(m, inSameDayAs: now) && !current.contains(ayah.key)
        }
    }

    /// Whether any long-term (Manzil) ayah was recited today.
    static func manzilRevisedToday(
        _ ayahs: [HifzAyah],
        now: Date = .now,
        calendar: Calendar = .current
    ) -> Bool {
        ayahs.contains { ayah in
            guard ayah.phase == .manzil, let r = ayah.lastReviewedAt else { return false }
            return calendar.isDate(r, inSameDayAs: now)
        }
    }

    // MARK: - Sabqi

    /// Records that today's Sabqi was fully recited, unlocking new Sabaq.
    static func clearSabqi(state: HifzProgramState, now: Date = .now, calendar: Calendar = .current) {
        state.sabqiClearedOn = calendar.startOfDay(for: now)
    }

    // MARK: - Reviews & mistakes

    /// A correct recall in Sabqi/Manzil: advance SM-2, promote Sabqi→Manzil once
    /// it ages past the 7-day window, and log it.
    ///
    /// `healsWeakLink` (the weak-link drill) also takes one mistake off the ayah's
    /// counter. Without that the counter only ever grows, so an ayah that once
    /// became a weak link stayed one forever — and the day could never be complete.
    static func recordCorrect(
        _ ayah: HifzAyah,
        rating: ReviewRating = .good,
        healsWeakLink: Bool = false,
        in context: ModelContext,
        now: Date = .now,
        calendar: Calendar = .current
    ) {
        let state = SRState(
            easeFactor: ayah.easeFactor,
            intervalDays: ayah.intervalDays,
            repetitions: ayah.repetitions,
            dueDate: ayah.dueDate,
            lastReviewedAt: ayah.lastReviewedAt
        )
        let next = SpacedRepetition.schedule(state, rating: rating, now: now)
        ayah.easeFactor = next.easeFactor
        ayah.intervalDays = next.intervalDays
        ayah.repetitions = next.repetitions
        ayah.dueDate = next.dueDate
        ayah.lastReviewedAt = next.lastReviewedAt
        if healsWeakLink { ayah.mistakeCount = max(0, ayah.mistakeCount - 1) }

        // Age out of the recent-revision window into the long-term cycle.
        if ayah.phase == .sabqi, let m = ayah.memorizedAt,
           let cutoff = calendar.date(byAdding: .day, value: -HifzPageScheduler.sabqiDays,
                                     to: calendar.startOfDay(for: now)),
           m < cutoff {
            ayah.phase = .manzil
        }

        context.insert(ReviewLog(date: now, unitKey: ayah.key, rating: rating, intervalAfter: next.intervalDays))
    }

    /// A mistake at this ayah: log it, bump the weak-link counter, halve the SM-2
    /// interval so it resurfaces sooner, and (in Sabqi) it stays due.
    static func recordMistake(
        _ ayah: HifzAyah,
        kind: String = "slip",
        in context: ModelContext,
        now: Date = .now,
        calendar: Calendar = .current
    ) {
        context.insert(MistakeLog(date: now, ayahKey: ayah.key, kind: kind))
        ayah.mistakeCount += 1
        ayah.intervalDays = max(1, ayah.intervalDays / 2)
        ayah.repetitions = 0
        ayah.lastReviewedAt = now
        ayah.dueDate = calendar.startOfDay(for: now)   // due again today
    }

    /// Recent recall accuracy from the last `window` days of mistakes vs reviews.
    static func recentAccuracy(
        reviews: [ReviewLog],
        mistakes: [MistakeLog],
        now: Date = .now,
        window: Int = 7,
        calendar: Calendar = .current
    ) -> Double {
        guard let cutoff = calendar.date(byAdding: .day, value: -window, to: now) else { return 1 }
        let r = reviews.filter { $0.date >= cutoff }.count
        let m = mistakes.filter { $0.date >= cutoff }.count
        return HifzProgram.recentAccuracy(reviews: r + m, mistakes: m)
    }
}

/// Bridges the bundled Quran asset into the plain tuples `HifzProgram` expects.
enum HifzText {
    /// Built once — all 6236 atoms, now read on every Sabaq preview as well as on
    /// assignment, so remapping them per call would be wasteful.
    static let orderedAtomTuples: [(surah: Int, ayah: Int, page: Int, juz: Int)] =
        QuranText.orderedAtoms.map { (surah: $0.surah, ayah: $0.ayah.n, page: $0.ayah.page, juz: $0.ayah.juz) }
}
