import SwiftUI

/// A page pushed on the Recordings stack.
enum RecRoute: Hashable {
    case show(ShowGroup)
    case item(String)
}

/// Recordings: what's on the Tablo merged with what's archived on the proxy
/// host, viewable flat by date, rolled up by show, or alphabetically.
struct RecordingsView: View {
    @EnvironmentObject var store: AppStore
    @AppStorage("recView") private var mode = "date"
    @State private var refreshing = false
    @State private var path: [RecRoute] = []
    private enum HeaderFocus: Hashable { case catcher, picker, refresh }
    @FocusState private var headerFocus: HeaderFocus?

    var body: some View {
        NavigationStack(path: $path) {
            VStack(spacing: 16) {
                HStack(spacing: 30) {
                    Text("Recordings").font(.title2).bold()
                        .headerFocusCatcher($headerFocus, id: .catcher) { [.picker, .refresh] }
                    Picker("View", selection: $mode) {
                        Text("By date").tag("date")
                        Text("Shows").tag("shows")
                        Text("A–Z").tag("az")
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 560)
                    .focused($headerFocus, equals: .picker)
                    // Not disabled while refreshing: disabling the focused
                    // button threw focus somewhere else on the screen.
                    Button {
                        guard !refreshing else { return }
                        refreshing = true
                        Task {
                            await store.refreshRecordings()
                            refreshing = false
                        }
                    } label: {
                        Label(refreshing ? "Refreshing…" : "Refresh", systemImage: "arrow.clockwise")
                    }
                    .focused($headerFocus, equals: .refresh)
                }
                .padding(.horizontal, 40)
                .focusSection()

                let items = store.mergedRecordings()
                if items.isEmpty {
                    Spacer()
                    Text(store.loaded ? "No recordings" : "Loading…").foregroundStyle(.secondary)
                    Spacer()
                } else {
                    List {
                        switch mode {
                        case "shows": showsSection
                        case "az": azSections(items)
                        default: dateRows(items)
                        }
                    }
                    .listStyle(.plain)
                    // Menu in the list goes up to the header first; Menu
                    // there goes on up to the tab bar.
                    .onExitCommand { moveFocus($headerFocus, to: [.picker, .refresh]) }
                }
            }
            .padding(.top, 20)
            .navigationDestination(for: RecRoute.self) { route in
                switch route {
                case .item(let id):
                    RecordingDetailView(itemId: id) { close(.item(id)) }
                case .show(let group):
                    ShowEpisodesView(group: group)
                }
            }
            .onAppear {
                // Like the web UI, opening the tab rescans the Tablo — but not
                // on every pop back from a detail page (see refreshRecordingsOnAppear).
                Task { await store.refreshRecordingsOnAppear() }
            }
        }
        // A page whose recording (or whose show's last episode) is gone —
        // deleted here or elsewhere — is popped along with everything above
        // it. Those pages had nothing left to focus, which left Menu stuck.
        .onChange(of: store.mergedRecordings().map(\.id)) { _, _ in pruneGone() }
    }

    /// Pop `route` and anything above it, if it's still on the stack (so a
    /// second call, or one after pruneGone, pops nothing more).
    private func close(_ route: RecRoute) {
        guard let i = path.lastIndex(of: route) else { return }
        path.removeSubrange(i...)
    }

    private func pruneGone() {
        let items = store.mergedRecordings()
        let ids = Set(items.map(\.id))
        let keys = Set(items.map(\.sortKey))
        guard let i = path.firstIndex(where: { route in
            switch route {
            case .item(let id): return !ids.contains(id)
            case .show(let g): return !keys.contains(g.key)
            }
        }) else { return }
        path.removeSubrange(i...)
    }

    // In-progress captures first, then newest first.
    private func dateRows(_ items: [RecItem]) -> some View {
        let sorted = items.sorted { a, b in
            if a.inProgress != b.inProgress { return a.inProgress }
            return AppStore.byDateDesc(a, b)
        }
        return ForEach(sorted) { item in
            NavigationLink(value: RecRoute.item(item.id)) { RecRow(item: item) }.focusContrast()
        }
    }

    private var showsSection: some View {
        ForEach(store.showGroups()) { group in
            NavigationLink(value: RecRoute.show(group)) {
                HStack(spacing: 14) {
                    if group.anyLive { RecBadge() }
                    Text(group.title).font(.headline)
                    Spacer()
                    Text(groupCount(group)).font(.subheadline).foregroundStyle(.secondary)
                }
                .padding(.vertical, 8)
            }
            .focusContrast()
        }
    }

    private func groupCount(_ g: ShowGroup) -> String {
        var s = "\(g.count) episode\(g.count == 1 ? "" : "s")"
        if g.savedCount > 0 { s += "  ·  \(g.savedCount) saved" }
        return s
    }

    private func azSections(_ items: [RecItem]) -> some View {
        let sorted = items.sorted { a, b in
            let ka = a.sortKey, kb = b.sortKey
            if ka != kb { return ka < kb }
            return AppStore.byDateDesc(a, b)
        }
        var letters: [String] = []
        var byLetter: [String: [RecItem]] = [:]
        for it in sorted {
            let l = Fmt.letter(it.title)
            if byLetter[l] == nil { letters.append(l); byLetter[l] = [] }
            byLetter[l]?.append(it)
        }
        return ForEach(letters, id: \.self) { letter in
            Section(letter) {
                ForEach(byLetter[letter] ?? []) { item in
                    NavigationLink(value: RecRoute.item(item.id)) { RecRow(item: item) }.focusContrast()
                }
            }
        }
    }
}

/// Episodes of one show, newest first.
struct ShowEpisodesView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    let group: ShowGroup

    var body: some View {
        let items = store.mergedRecordings()
            .filter { $0.sortKey == group.key }
            .sorted(by: AppStore.byDateDesc)
        Group {
            if items.isEmpty {
                // RecordingsView pops an emptied show; this is only seen for
                // a moment, but never without something to focus.
                VStack(spacing: 24) {
                    Text("No episodes left").foregroundStyle(.secondary)
                    Button("Back") { dismiss() }
                }
            } else {
                List {
                    ForEach(items) { item in
                        NavigationLink(value: RecRoute.item(item.id)) { RecRow(item: item) }.focusContrast()
                    }
                }
                .listStyle(.plain)
            }
        }
        .navigationTitle(group.title)
    }
}

struct RecRow: View {
    @EnvironmentObject var store: AppStore
    let item: RecItem

    private var metaLine: String {
        var parts: [String] = []
        if !item.channel.isEmpty { parts.append(item.channel) }
        if let d = item.date { parts.append(Fmt.dateTime(d)) }
        let dur = item.effectiveDuration
        if dur > 0 { parts.append(Fmt.duration(dur)) }
        if let r = item.rec {
            if r.isPartial { parts.append("partial") }
            if r.state == "failed" { parts.append("failed") }
        }
        if let l = item.lib, l.size > 0 { parts.append(Fmt.size(l.size)) }
        return parts.joined(separator: "  ·  ")
    }

    var body: some View {
        let job = store.job(for: item.id)
        let dur = item.effectiveDuration
        let resume = store.resumePosition(for: item.id, duration: dur)

        HStack(spacing: 24) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 10) {
                    if item.inProgress { RecBadge() }
                    Text(item.title).font(.headline).lineLimit(1)
                    if item.isSaved {
                        Badge("SAVED", .green)
                    } else if let j = job, j.isActive {
                        Badge(j.label, .blue)
                    } else if let j = job, j.status == "failed" {
                        Badge("SAVE FAILED", .orange)
                    }
                }
                if !item.episodeLine.isEmpty {
                    Text(item.episodeLine).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
                Text(metaLine).font(.caption).foregroundStyle(.tertiary)
            }
            Spacer()
            if resume > 0 && dur > 0 {
                VStack(alignment: .trailing, spacing: 6) {
                    Text("Resume at \(Fmt.clock(resume))").font(.caption).foregroundStyle(.secondary)
                    ProgressView(value: min(1, resume / dur)).frame(width: 180).tint(.gray)
                }
            }
        }
        .padding(.vertical, 6)
    }
}

/// Full-screen detail with play / resume / stop / save / delete.
struct RecordingDetailView: View {
    @EnvironmentObject var store: AppStore
    let itemId: String
    /// Pops this page (and only this page) off the Recordings stack.
    let close: () -> Void

    private enum DeleteKind: Identifiable {
        case tablo, local, both
        var id: Int { hashValue }
    }
    @State private var showDeleteChoice = false
    @State private var pendingDelete: DeleteKind?
    @State private var confirmStop = false
    /// The buttons that can disappear under focus get it handed back to Play.
    private enum DetailFocus: Hashable { case play }
    @FocusState private var focused: DetailFocus?

    var body: some View {
        if let item = store.mergedItem(itemId) {
            content(item)
        } else {
            // RecordingsView pops a page whose recording is gone; this is
            // only seen for a moment, but never without a way out.
            VStack(spacing: 24) {
                Image(systemName: "film").font(.largeTitle)
                Text("This recording is gone.").foregroundStyle(.secondary)
                Button("Back", action: close)
            }
        }
    }

    private func play(_ item: RecItem, startAt: Double?) {
        store.playRequest = PlayRequest(kind: .recording(id: item.id, startAt: startAt))
    }

    private func metaLines(_ item: RecItem) -> [String] {
        var lines: [String] = []
        var first: [String] = []
        if !item.channel.isEmpty { first.append(item.channel) }
        if let d = item.date { first.append(Fmt.dateTime(d)) }
        let dur = item.effectiveDuration
        if dur > 0 { first.append(Fmt.duration(dur)) }
        if !first.isEmpty { lines.append(first.joined(separator: "  ·  ")) }
        if let r = item.rec {
            if r.isInProgress { lines.append("Recording now") }
            else if r.isPartial { lines.append("Partial recording (\(Fmt.duration(r.recordedDuration)) of \(Fmt.duration(r.duration)) scheduled)") }
            else if r.state == "failed" { lines.append("The Tablo reported this recording as failed") }
        }
        if let l = item.lib {
            var s = "Saved on the proxy host"
            if l.size > 0 { s += " (\(Fmt.size(l.size)))" }
            if item.rec == nil { s += " — the Tablo copy has been deleted" }
            lines.append(s)
        }
        return lines
    }

    @ViewBuilder
    private func content(_ item: RecItem) -> some View {
        let job = store.job(for: item.id)
        let dur = item.effectiveDuration
        let resume = store.resumePosition(for: item.id, duration: dur)

        HStack(alignment: .top, spacing: 60) {
            thumbnail(item)
                .frame(width: 640, height: 360)
                .clipShape(RoundedRectangle(cornerRadius: 16))

            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 14) {
                    if item.inProgress { RecBadge() }
                    if item.isSaved { Badge("SAVED", .green) }
                    else if let j = job, j.isActive { Badge(j.label, .blue) }
                    else if let j = job, j.status == "failed" { Badge("SAVE FAILED", .orange) }
                }
                Text(item.title).font(.largeTitle).bold().lineLimit(2)
                if !item.episodeLine.isEmpty {
                    Text(item.episodeLine).font(.title3).foregroundStyle(.secondary)
                }
                ForEach(metaLines(item), id: \.self) { line in
                    Text(line).font(.callout).foregroundStyle(.secondary)
                }
                if let j = job, j.status == "failed", let e = j.error, !e.isEmpty {
                    Text("Save failed: \(e)").font(.callout).foregroundStyle(.orange)
                }
                if !item.synopsis.isEmpty {
                    Text(item.synopsis).font(.body).foregroundStyle(.secondary).lineLimit(6)
                }

                VStack(alignment: .leading, spacing: 12) {
                    if item.inProgress, item.rec != nil {
                        Button {
                            store.playRequest = PlayRequest(kind: .recordingLive(id: item.id))
                        } label: { Label("Watch live", systemImage: "dot.radiowaves.left.and.right") }
                    }
                    if resume > 0 {
                        Button {
                            play(item, startAt: resume)
                        } label: { Label("Resume at \(Fmt.clock(resume))", systemImage: "play.fill") }
                        .focused($focused, equals: .play)
                        Button {
                            play(item, startAt: 0)
                        } label: { Label("Play from beginning", systemImage: "backward.end.fill") }
                    } else {
                        Button {
                            // An explicit 0 for a capture in progress: nil would
                            // count as "already playing" if it's on screen.
                            play(item, startAt: item.inProgress ? 0 : nil)
                        } label: { Label(item.inProgress ? "Play from beginning" : "Play", systemImage: "play.fill") }
                        .focused($focused, equals: .play)
                    }
                    if store.playback != nil {
                        Button {
                            // A capture in progress goes in at its live edge (the
                            // second game); anything else picks up where it was left.
                            let kind: PlayRequest.Kind = item.inProgress && item.rec != nil
                                ? .recordingLive(id: item.id) : .recording(id: item.id, startAt: nil)
                            store.playInPip(PlayRequest(kind: kind))
                        } label: { Label("Play in Picture in Picture", systemImage: "pip") }
                    }
                    if item.inProgress {
                        Button(role: .destructive) {
                            confirmStop = true
                        } label: { Label("Stop recording (keep partial)", systemImage: "stop.fill") }
                    }
                    if item.rec != nil && !item.inProgress && !item.isSaved && !(job?.isActive ?? false) {
                        Button {
                            Task {
                                await store.archive(item.id)
                                // The button goes once the save starts; don't
                                // let focus drop to wherever tvOS puts it.
                                if store.job(for: item.id)?.isActive == true {
                                    moveFocus($focused, to: [.play])
                                }
                            }
                        } label: { Label("Save a copy on the proxy host", systemImage: "arrow.down.to.line") }
                    }
                    Button(role: .destructive) {
                        if item.rec != nil && item.lib != nil { showDeleteChoice = true }
                        else if item.lib != nil { pendingDelete = .local }
                        else { pendingDelete = .tablo }
                    } label: { Label("Delete…", systemImage: "trash") }
                }
                .padding(.top, 10)
            }
            Spacer()
        }
        .padding(60)
        .confirmationDialog("Delete which copy?", isPresented: $showDeleteChoice, titleVisibility: .visible) {
            Button("Delete from Tablo (keep saved copy)") { pendingDelete = .tablo }
            Button("Delete saved copy (keep on Tablo)", role: .destructive) { pendingDelete = .local }
            Button("Delete both", role: .destructive) { pendingDelete = .both }
            Button("Cancel", role: .cancel) {}
        }
        .alert(
            "Delete \(item.title)?",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            presenting: pendingDelete
        ) { kind in
            Button("Delete", role: .destructive) {
                Task {
                    let ok: Bool
                    switch kind {
                    case .tablo: ok = await store.deleteRecording(item.id)
                    case .local: ok = await store.deleteLibraryEntry(item.id)
                    case .both: ok = await store.deleteBoth(item.id)
                    }
                    // On failure stay on the page: the toast says what went
                    // wrong and the item is still there. On success close
                    // it even if one copy is left; if nothing is left
                    // RecordingsView pops it (and an emptied show page).
                    if ok { close() }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { kind in
            switch kind {
            case .tablo:
                Text(item.lib != nil ? "The Tablo copy will be deleted. Your saved copy stays." : "This recording will be deleted from the Tablo.")
            case .local:
                Text(item.rec != nil ? "The saved copy will be deleted. The Tablo copy stays." : "This is the only copy.")
            case .both:
                Text("The recording will be deleted from the Tablo and from the proxy host.")
            }
        }
        .alert("Stop recording?", isPresented: $confirmStop) {
            Button("Stop", role: .destructive) {
                Task {
                    // Stop (and Watch live) go once the capture has ended.
                    if await store.stopRecording(item.id) {
                        moveFocus($focused, to: [.play])
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Keeps what has been recorded so far and frees the tuner.")
        }
    }

    @ViewBuilder
    private func thumbnail(_ item: RecItem) -> some View {
        if let lib = item.lib, lib.thumb != nil, let url = store.client.libraryThumbURL(lib.id) {
            AsyncImage(url: url) { phase in
                if let image = phase.image {
                    image.resizable().aspectRatio(contentMode: .fill)
                } else {
                    placeholder
                }
            }
        } else {
            placeholder
        }
    }

    private var placeholder: some View {
        ZStack {
            Color.white.opacity(0.08)
            Image(systemName: "tv").font(.system(size: 80)).foregroundStyle(.secondary)
        }
    }
}
