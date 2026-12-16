import Foundation
import GRDB

final class CorrectionStore {
    static let shared = CorrectionStore()

    private let db: DatabaseQueue
    private let cacheLock = NSLock()
    private var cachedOrdered: [CorrectionEntry]?
    /// Увеличивается при любом изменении состава/активности правил — ключ инвалидации
    /// для кэшей `CorrectionApplier` и `HotwordGraph`.
    private var _revision: UInt64 = 1

    var revision: UInt64 {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return _revision
    }

    private init() {
        self.db = Database.shared.queue
    }

    private func invalidateCache(bumpRevision: Bool = true) {
        cacheLock.lock()
        cachedOrdered = nil
        if bumpRevision { _revision &+= 1 }
        cacheLock.unlock()
    }

    func allOrdered() -> [CorrectionEntry] {
        cacheLock.lock()
        if let cached = cachedOrdered {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        let fetched = (try? db.read { db in
            try CorrectionEntry
                .order(CorrectionEntry.Columns.lastUsedAt.desc)
                .fetchAll(db)
        }) ?? []

        cacheLock.lock()
        if cachedOrdered == nil {
            cachedOrdered = fetched
        }
        let result = cachedOrdered ?? fetched
        cacheLock.unlock()
        return result
    }

    struct Stats {
        var totalEntries: Int = 0
        var activeEntries: Int = 0    // entries that are currently auto-applied
        var totalConfirmations: Int = 0
        var totalRejections: Int = 0
    }

    func stats(minConfirmedToApply: Int) -> Stats {
        let all = allOrdered()
        var s = Stats()
        s.totalEntries = all.count
        for e in all {
            s.totalConfirmations += e.confirmedCount
            s.totalRejections += e.rejectedCount
            if e.isActive(minConfirmed: minConfirmedToApply) {
                s.activeEntries += 1
            }
        }
        return s
    }

    func find(wrong: String, contextBefore: String?) -> CorrectionEntry? {
        try? db.read { db in
            try CorrectionEntry
                .filter(CorrectionEntry.Columns.wrong == wrong)
                .filter(CorrectionEntry.Columns.contextBefore == contextBefore)
                .fetchOne(db)
        }
    }

    func recordConfirmation(wrong: String, right: String, contextBefore: String? = nil) {
        let w = wrong.lowercased()
        let ctx = (contextBefore?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true)
            ? nil : contextBefore?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        try? db.write { db in
            if var existing = try CorrectionEntry
                .filter(CorrectionEntry.Columns.wrong == w)
                .filter(CorrectionEntry.Columns.right == right)
                .filter(CorrectionEntry.Columns.contextBefore == ctx)
                .fetchOne(db) {
                existing.confirmedCount += 1
                existing.lastUsedAt = Date()
                try existing.update(db)
            } else if let ctx,
                      var sameCtx = try CorrectionEntry
                        .filter(CorrectionEntry.Columns.wrong == w)
                        .filter(CorrectionEntry.Columns.contextBefore == ctx)
                        .fetchOne(db) {
                // В таблице UNIQUE(wrong, contextBefore): при непустом контексте обновляем запись.
                sameCtx.right = right
                sameCtx.confirmedCount += 1
                sameCtx.lastUsedAt = Date()
                try sameCtx.update(db)
            } else {
                var entry = CorrectionEntry(
                    wrong: w,
                    right: right,
                    contextBefore: ctx,
                    confirmedCount: 1,
                    rejectedCount: 0,
                    createdAt: Date(),
                    lastUsedAt: Date()
                )
                try entry.insert(db)
            }
        }
        invalidateCache()
    }

    /// Add (or reinforce) a correction the user typed in by hand. Seeds
    /// `confirmedCount` high enough (3) that it's immediately auto-applied and
    /// survives a couple of accidental rejections — the user is certain about a
    /// manual entry, unlike an auto-learned one. `wrong` is lowercased to match the
    /// applier's case-insensitive comparison.
    func addManual(wrong: String, right: String, contextBefore: String? = nil) {
        let w = wrong.lowercased()
        let trimmedCtx = contextBefore?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let ctx = (trimmedCtx?.isEmpty == true) ? nil : trimmedCtx
        try? db.write { db in
            if var existing = try CorrectionEntry
                .filter(CorrectionEntry.Columns.wrong == w)
                .filter(CorrectionEntry.Columns.right == right)
                .filter(CorrectionEntry.Columns.contextBefore == ctx)
                .fetchOne(db) {
                existing.confirmedCount = max(existing.confirmedCount + 1, 3)
                existing.lastUsedAt = Date()
                try existing.update(db)
            } else if let ctx,
                      var sameCtx = try CorrectionEntry
                        .filter(CorrectionEntry.Columns.wrong == w)
                        .filter(CorrectionEntry.Columns.contextBefore == ctx)
                        .fetchOne(db) {
                sameCtx.right = right
                sameCtx.confirmedCount = max(sameCtx.confirmedCount + 1, 3)
                sameCtx.rejectedCount = 0
                sameCtx.lastUsedAt = Date()
                try sameCtx.update(db)
            } else {
                var entry = CorrectionEntry(
                    wrong: w,
                    right: right,
                    contextBefore: ctx,
                    confirmedCount: 3,
                    rejectedCount: 0,
                    createdAt: Date(),
                    lastUsedAt: Date()
                )
                try entry.insert(db)
            }
        }
        invalidateCache()
    }

    func recordRejection(wrong: String, right: String, contextBefore: String? = nil) {
        let ctx = (contextBefore?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true)
            ? nil : contextBefore?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        try? db.write { db in
            if var existing = try CorrectionEntry
                .filter(CorrectionEntry.Columns.wrong == wrong)
                .filter(CorrectionEntry.Columns.right == right)
                .filter(CorrectionEntry.Columns.contextBefore == ctx)
                .fetchOne(db) {
                existing.rejectedCount += 1
                existing.lastUsedAt = Date()
                try existing.update(db)
            }
        }
        invalidateCache()
    }

    /// Отметить правила, реально сработавшие во время диктовки, чтобы сортировка по
    /// `lastUsedAt` и флаг `neverUsed` в ревизии отражали реальное применение.
    func markUsed(ids: [Int64]) {
        let unique = Array(Set(ids))
        guard !unique.isEmpty else { return }
        let now = Date()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            _ = try? self.db.write { db in
                try CorrectionEntry
                    .filter(unique.contains(CorrectionEntry.Columns.id))
                    .updateAll(db, CorrectionEntry.Columns.lastUsedAt.set(to: now))
            }
            self.invalidateCache(bumpRevision: false)
        }
    }

    /// Remove an auto-learned pair (used by the "Отменить" button on the learned-toast).
    /// `wrong` is lowercased to match how the watcher stored it. Deletes across any
    /// context. No-op if not present.
    func removeLearned(wrong: String, right: String) {
        let w = wrong.lowercased()
        _ = try? db.write { db in
            try CorrectionEntry
                .filter(CorrectionEntry.Columns.wrong == w)
                .filter(CorrectionEntry.Columns.right == right)
                .deleteAll(db)
        }
        invalidateCache()
    }

    func delete(_ entry: CorrectionEntry) {
        guard let id = entry.id else { return }
        _ = try? db.write { db in
            try CorrectionEntry.deleteOne(db, key: id)
        }
        invalidateCache()
    }

    func upsert(_ entry: CorrectionEntry) {
        var e = entry
        e.lastUsedAt = Date()
        _ = try? db.write { db in
            try e.save(db)
        }
        invalidateCache()
    }

    func export() -> [CorrectionEntry] {
        allOrdered()
    }

    func importEntries(_ entries: [CorrectionEntry], merge: Bool = true) {
        try? db.write { db in
            for entry in entries {
                var e = entry
                e.id = nil
                if merge,
                   var existing = try CorrectionEntry
                    .filter(CorrectionEntry.Columns.wrong == e.wrong)
                    .filter(CorrectionEntry.Columns.right == e.right)
                    .filter(CorrectionEntry.Columns.contextBefore == e.contextBefore)
                    .fetchOne(db) {
                    existing.confirmedCount += e.confirmedCount
                    existing.rejectedCount += e.rejectedCount
                    try existing.update(db)
                } else {
                    try e.insert(db)
                }
            }
        }
        invalidateCache()
    }
}
