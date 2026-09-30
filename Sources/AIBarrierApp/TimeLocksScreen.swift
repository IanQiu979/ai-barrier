import SwiftUI

/// Mockup 07: what the clock holds. Rings drain toward the date; a lock that fired unattended is
/// announced in a banner and its ring fills with a tick. "Opens regardless" is the headline.
struct TimeLocksScreen<Store: VaultPresentable>: View {
    @ObservedObject var model: AppModel
    @ObservedObject var store: Store
    var showInspector: Bool
    @Environment(\.referenceDate) private var now

    /// Armed locks soonest first, then the ones that already fired, most recent first.
    private var locks: [VaultEntry] {
        store.timeLockedItems.sorted { a, b in
            switch (a.policy.timeLock?.openedAt, b.policy.timeLock?.openedAt) {
            case (nil, nil): return (a.policy.timeLock?.opensAt ?? .distantFuture) < (b.policy.timeLock?.opensAt ?? .distantFuture)
            case (nil, _): return true
            case (_, nil): return false
            case (let x?, let y?): return x > y
            }
        }
    }
    private var selected: VaultEntry? { store.item(model.selectedTimeLockID) ?? locks.first }
    private var armed: [VaultEntry] { locks.filter { $0.policy.timeLock?.isArmed == true } }
    private var openedThisWeek: [VaultEntry] {
        locks.filter { lock in
            guard let openedAt = lock.policy.timeLock?.openedAt else { return false }
            return now.timeIntervalSince(openedAt) < 7 * 86_400
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            ContentColumn(title: "Time-locks") {
                (Text("\(armed.count) sealed by the clock · ")
                 + Text("\(openedThisWeek.count) opened this week").fontWeight(.medium).foregroundColor(Theme.Ink.ink1))
            } actions: {
                Button { newTimeLock() } label: { Label("New time-lock…", systemImage: "clock") }
                    .buttonStyle(.primary).disabled(candidates.isEmpty)
            } content: {
                VStack(alignment: .leading, spacing: 0) {
                    if let opened = openedThisWeek.first, let openedAt = opened.policy.timeLock?.openedAt {
                        OpenedBanner(item: opened, openedAt: openedAt, now: now) { model.sheet = .unlock(itemID: opened.id) }
                            .padding(.bottom, Theme.Space.x16)
                    }
                    list
                    Spacer(minLength: Theme.Space.x16)
                    howItOpens
                }
            }
            if showInspector, let item = selected {
                TimeLockInspector(model: model, store: store, item: item)
            }
        }
    }

    /// Sealed items that could take a time-lock: no lock, or one that has already ended.
    private var candidates: [VaultEntry] {
        store.items.filter { !$0.isOwnerKey && $0.policy.timeLock?.isArmed != true && $0.state == .sealed }
    }

    private func newTimeLock() {
        guard let item = store.item(model.selectedItemID).flatMap({ candidates.contains($0) ? $0 : nil }) ?? candidates.first else { return }
        model.sheet = .timeLock(itemID: item.id)
    }

    private var list: some View {
        Card {
            VStack(spacing: 0) {
                ListHeader(columns: [("Time-lock", nil, false), ("Opens", 168, false), ("State", 156, false)])
                Hairline()
                ForEach(Array(locks.enumerated()), id: \.element.id) { index, item in
                    TimeLockRow(item: item, selected: item.id == selected?.id, now: now) {
                        model.selectedTimeLockID = item.id
                    }
                    if index < locks.count - 1 { Hairline() }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Time-locks")
    }

    private var howItOpens: some View {
        VStack(spacing: 0) {
            Hairline()
            HStack(alignment: .top, spacing: Theme.Space.x12) {
                step(.timed, "Sealed now", "Encrypted at rest. The app refuses every open, including yours, until the date.")
                step(.timed, "The agent holds the timer", "A launchd agent that starts at login and outlives this window. If the Mac is asleep at the time, it opens on wake.")
                step(.sealed, "Opens on the clock", "No prompt, no key, nobody asked. Then the next policy applies: owner-only, or plain in a watched folder.")
            }
            .padding(.top, Theme.Space.x16)
        }
    }

    private func step(_ state: StateLight, _ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: Theme.Space.x8) {
                StatusLight(state: state)
                Text(title).font(Theme.Typography.label).foregroundStyle(Theme.Ink.ink1)
            }
            Text(text).font(Theme.Typography.meta).foregroundStyle(Theme.Ink.ink3).lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// "Q3 goals review.md opened this morning at 09:00." — the unattended opening made visible.
struct OpenedBanner: View {
    var item: VaultEntry
    var openedAt: Date
    var now: Date
    var open: () -> Void

    var body: some View {
        Card {
            HStack(spacing: Theme.Space.x12) {
                StatusLight(state: .sealed)
                Text("\(item.name) opened \(when) at \(Formatters.time(openedAt)).")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Ink.ink1)
                Text("Its time-lock ended. Nobody was asked; it \(item.policy.access.map { "is now owner-only · \($0.label.lowercased())" } ?? "now opens without a key").")
                    .font(Theme.Typography.labelRegular).foregroundStyle(Theme.Ink.ink2)
                Spacer(minLength: Theme.Space.x8)
                Button("Open it", action: open).buttonStyle(.secondary)
            }
            .padding(.vertical, 10).padding(.horizontal, 14)
        }
    }

    private var when: String {
        if Formatters.calendar.isDate(openedAt, inSameDayAs: now) {
            return Formatters.calendar.component(.hour, from: openedAt) < 12 ? "this morning" : "today"
        }
        return "on \(Formatters.shortDay(openedAt))"
    }
}

struct TimeLockRow: View {
    var item: VaultEntry
    var selected: Bool
    var now: Date
    var select: () -> Void

    private var lock: VaultEntryTimeLock? { item.policy.timeLock }

    var body: some View {
        Button(action: select) {
            HStack(spacing: 0) {
                HStack(spacing: Theme.Space.x12) {
                    if let lock {
                        CountdownRing(progress: Formatters.ringProgress(sealedAt: lock.sealedAt, opensAt: lock.opensAt, now: now),
                                      big: Formatters.remaining(lock.opensAt, now: now), size: 56, done: !lock.isArmed)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.name).font(Theme.Typography.rowTitle).foregroundStyle(Theme.Ink.ink1).lineLimit(1)
                        Text(meta).font(Theme.Typography.monoMeta).foregroundStyle(Theme.Ink.ink3).lineLimit(1)
                    }
                }
                .padding(.trailing, Theme.Space.x8)
                .frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: .leading, spacing: 0) {
                    if let lock {
                        if lock.isArmed {
                            Text(Formatters.rowDate(lock.opensAt)).font(Theme.Typography.metaMedium).foregroundStyle(Theme.Ink.ink1)
                            Text("whether or not you are here").font(Theme.Typography.meta).foregroundStyle(Theme.Ink.ink2)
                        } else {
                            Text("Opened \(Formatters.shortDay(lock.openedAt ?? lock.opensAt)), \(Formatters.time(lock.openedAt ?? lock.opensAt))")
                                .font(Theme.Typography.metaMedium).foregroundStyle(Theme.Ink.ink1)
                            Text("automatically · nobody was asked").font(Theme.Typography.meta).foregroundStyle(Theme.Ink.ink2)
                        }
                    }
                }
                .lineLimit(2)
                .frame(width: 168, alignment: .leading)
                stateLabel.fixedSize().frame(width: 156, alignment: .leading)
            }
            .padding(.horizontal, Theme.Space.x16).padding(.vertical, Theme.Space.x8)
            .frame(minHeight: 72)
            .background(selected ? Theme.Surface.s3 : Theme.Surface.clear)
            .overlay(alignment: .leading) {
                if selected { Rectangle().fill(Theme.Light.ice).frame(width: 3) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var meta: String {
        var parts: [String] = []
        if let count = item.itemCount { parts.append("\(count) items") }
        parts.append(Formatters.bytes(item.sizeBytes))
        if let lock {
            if !lock.isArmed { parts.append("time-lock ended") }
            else if item.policy.access != nil { parts.append("owner-only + time-lock") }
            else { parts.append("sealed \(Formatters.dayTime(lock.sealedAt))") }
        }
        return parts.joined(separator: " · ")
    }

    private var stateLabel: StateLabel {
        guard let lock else { return StateLabel(state: .sealed, text: "Sealed") }
        if !lock.isArmed { return StateLabel(state: .sealed, text: "Sealed again", note: lock.requireOwnerKeyAfter ? "owner-only" : "no key needed") }
        return StateLabel(state: .timed, text: "Sealed", note: Formatters.remaining(lock.opensAt, now: now, hours: true))
    }
}

/// The inspector for a time-lock: the big ring, "Opens regardless", the policy, and the two
/// buttons — one of which is deliberately unavailable.
struct TimeLockInspector<Store: VaultPresentable>: View {
    @ObservedObject var model: AppModel
    @ObservedObject var store: Store
    var item: VaultEntry
    @Environment(\.referenceDate) private var now

    private var lock: VaultEntryTimeLock? { item.policy.timeLock }

    var body: some View {
        InspectorColumn {
            InspectorHeader(title: item.name, path: lock?.isArmed == true ? "sealed · no plain copy exists" : (item.policy.access == nil ? "sealed again · opens without a key" : "sealed again · owner-only"))
            if let lock {
                HStack {
                    Spacer()
                    CountdownRing(progress: Formatters.ringProgress(sealedAt: lock.sealedAt, opensAt: lock.opensAt, now: now),
                                  big: Formatters.remaining(lock.opensAt, now: now, hours: true),
                                  small: "opens \(Formatters.dayTime(lock.opensAt))", done: !lock.isArmed)
                    Spacer()
                }
                .padding(.vertical, 6)
                if lock.isArmed {
                    HeroLight(state: .timed, title: "Opens regardless",
                              subtitle: "\(Formatters.fullDate(lock.opensAt)), \(Formatters.time(lock.opensAt)) · in \(Formatters.daysUntil(lock.opensAt, now: now)) days")
                } else {
                    HeroLight(state: .sealed, title: "Opened on the clock",
                              subtitle: "\(Formatters.fullDate(lock.openedAt ?? lock.opensAt)), \(Formatters.time(lock.openedAt ?? lock.opensAt)) · nobody was asked")
                }
                InspectorSection(title: "Policy") {
                    VStack(alignment: .leading, spacing: 10) {
                        KeyValueRow(key: "Now", value: item.policy.access == nil ? "Time-lock only" : "Owner-only + time-lock")
                        KeyValueRow(key: "Opens", value: "On the clock, unattended")
                        KeyValueRow(key: "Then", value: lock.requireOwnerKeyAfter ? "Owner-only · \((item.policy.access ?? .view).label.lowercased())" : "Plain, in a watched folder")
                        KeyValueRow(key: "Sealed", value: Formatters.longDate(lock.sealedAt), mono: true)
                        KeyValueRow(key: "Timer", value: lock.isArmed ? "launchd agent · armed" : "launchd agent · fired", mono: true)
                    }
                }
                if lock.isArmed {
                    Statement(state: .timed, text: Text("Nothing opens it sooner."),
                              detail: "Not the owner key, not reinstalling \(Brand.name). The background agent holds the timer and opens it at \(Formatters.time(lock.opensAt)) even if this app is closed.",
                              font: Theme.Typography.label)
                    Button("Open now — unavailable") {}.buttonStyle(.secondaryFill).disabled(true)
                        .accessibilityHint("A time-lock cannot be opened early, not even with the owner key")
                } else {
                    VStack(spacing: 10) {
                        Button(item.policy.access == nil ? "Open…" : "Open with the owner key…") { model.sheet = .unlock(itemID: item.id) }.buttonStyle(.primaryFill)
                        Button("Move out…") { model.sheet = .moveOut(itemID: item.id) }.buttonStyle(.secondaryFill)
                    }
                }
            }
        }
    }
}

#Preview("07 · Time-lock view") {
    PreviewHost(section: .timeLocks, selectedTimeLock: "letter")
}
