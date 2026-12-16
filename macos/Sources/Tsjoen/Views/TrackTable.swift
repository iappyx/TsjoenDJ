import AppKit
import UniformTypeIdentifiers
import SwiftUI
import TsjoenCore
import TsjoenDesign

/// The track list. `NSTableView`, because it stays smooth with 100,000 rows.
struct TrackTable: NSViewRepresentable {
    let model: AppModel
    let browser: Browser
    /// Passed in so SwiftUI calls `updateNSView` when the list changes.
    let revision: Int
    let loaded: [Int64]
    let played: Set<Int64>

    func makeCoordinator() -> Coordinator { Coordinator(model: model, browser: browser) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = Table()
        table.style = .plain
        table.cornerView = nil
        table.backgroundColor = .clear
        table.rowHeight = 40
        table.headerView = HeaderView(frame: NSRect(x: 0, y: 0, width: 100, height: 26))
        table.intercellSpacing = NSSize(width: 10, height: 0)
        table.selectionHighlightStyle = .regular
        table.usesAlternatingRowBackgroundColors = false
        table.allowsColumnReordering = false
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        for c in Column.allCases {
            let column = NSTableColumn(identifier: .init(c.rawValue))
            column.headerCell = HeaderCell(textCell: c.title)
            column.headerToolTip = c.headerHint
            column.width = c.width
            column.minWidth = c == .title ? 220 : c.width
            column.resizingMask = c == .title ? [.autoresizingMask, .userResizingMask] : .userResizingMask
            column.sortDescriptorPrototype = NSSortDescriptor(key: c.rawValue, ascending: true)
            table.addTableColumn(column)
        }
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.target = context.coordinator
        table.doubleAction = #selector(Coordinator.doubleClicked)
        table.onReturn = { [weak coordinator = context.coordinator] in coordinator?.openSelected() }
        let menu = NSMenu()
        menu.delegate = context.coordinator
        table.menu = menu
        table.setDraggingSourceOperationMask(.copy, forLocal: true)
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        table.setAccessibilityLabel("Tracks")
        context.coordinator.table = table
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        _ = browser.selection
        // The deck markers in the rows take the decks' colours.
        let colours = DeckColors.shared.chosen.map { Int64($0.accent) }
        // So does the stop button of the track being previewed.
        let previewing = model.preview.track?.id ?? 0
        context.coordinator.refresh(revision: revision, decoration: loaded + played.sorted() + colours + [previewing])
    }

    final class Table: NSTableView {
        var onReturn: (() -> Void)?
        override func keyDown(with event: NSEvent) {
            if event.keyCode == 36 { onReturn?() } else { super.keyDown(with: event) }
        }
    }

    enum Column: String, CaseIterable {
        case title, bpm, key, energy, rating, genre, duration
        var title: String {
            switch self {
            case .title: "Title"
            case .bpm: "BPM"
            case .key: "Key"
            case .energy: "Energy"
            case .rating: "Rating"
            case .genre: "Genre"
            case .duration: "Time"
            }
        }
        /// What the column means and how its header sorts.
        var headerHint: String {
            let about: String =
                switch self {
                case .title: "Title and artist, with your tags."
                case .bpm: "BPM: beats per minute, the tempo of the track."
                case .key: "Key in Camelot notation: 1–12, A for minor, B for major. Neighbours on the wheel mix well."
                case .energy: "Energy from 1 to 10: loud, busy and bright tracks score high."
                case .rating: "Your rating, from no stars to five."
                case .genre: "The genre from the file’s tags."
                case .duration: "How long the track is."
                }
            return about + " Click to sort; click again to reverse."
        }
        var width: CGFloat {
            switch self {
            case .title: 420
            case .bpm: 62
            case .key: 56
            case .energy: 58
            case .rating: 78
            case .genre: 130
            case .duration: 56
            }
        }
        var sort: SortKey {
            switch self {
            case .title: .title
            case .bpm: .bpm
            case .key: .key
            case .energy: .energy
            case .rating: .rating
            case .genre: .genre
            case .duration: .duration
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        let model: AppModel
        let browser: Browser
        weak var table: NSTableView?
        private var shown = -1
        private var decoration: [Int64] = []
        private var isUpdating = false
        /// The last click on the stars, to undo it when it turns out to be half of a double click.
        /// Kept here, not in the cell: rating reloads the row, which may get another cell.
        private var lastRated: (id: Int64, before: UInt8, at: Date)?

        init(model: AppModel, browser: Browser) {
            self.model = model
            self.browser = browser
        }

        func refresh(revision: Int, decoration now: [Int64]) {
            guard let table else { return }
            isUpdating = true
            defer { isUpdating = false }
            if shown != revision {
                shown = revision
                table.reloadData()
            } else if now != decoration {
                // Also rows that are ready just outside the visible part: they scroll in as they are.
                var rows = IndexSet()
                table.enumerateAvailableRowViews { _, row in rows.insert(row) }
                table.reloadData(forRowIndexes: rows, columnIndexes: IndexSet(integersIn: 0..<table.numberOfColumns))
            }
            decoration = now
            // The arrow in the header shows the order the list really has; crates start in their own.
            let wanted = Column.allCases.first { $0.sort == browser.sort }.map { [NSSortDescriptor(key: $0.rawValue, ascending: !browser.descending)] } ?? []
            if table.sortDescriptors.first?.key != wanted.first?.key || table.sortDescriptors.first?.ascending != wanted.first?.ascending {
                table.sortDescriptors = wanted
            }
            if let row = browser.tracks.firstIndex(where: { $0.id == browser.selection }) {
                if table.selectedRow != row {
                    table.selectRowIndexes([row], byExtendingSelection: false)
                    table.scrollRowToVisible(row)
                }
            } else {
                table.deselectAll(nil)
            }
        }

        private func track(_ row: Int) -> Track? { browser.tracks.indices.contains(row) ? browser.tracks[row] : nil }

        /// Only a double click on a row loads: one on a header or below the rows has no row.
        @objc func doubleClicked() {
            guard let table, let track = track(table.clickedRow) else { return }
            model.load(track, on: model.freeDeck)
        }

        func openSelected() {
            guard let table, let track = track(table.selectedRow) else { return }
            model.load(track, on: model.freeDeck)
        }

        func numberOfRows(in table: NSTableView) -> Int { browser.tracks.count }

        func tableView(_ table: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { RowView() }

        func tableView(_ table: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
            // Saying that it is a file saves a look at the drive, which may not answer.
            track(row).map { NSURL(fileURLWithPath: $0.path, isDirectory: false) }
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isUpdating, let table else { return }
            browser.selection = track(table.selectedRow)?.id
        }

        func tableView(_ table: NSTableView, sortDescriptorsDidChange old: [NSSortDescriptor]) {
            guard !isUpdating, let d = table.sortDescriptors.first, let column = d.key.flatMap(Column.init) else { return }
            // A third click on the same header gives a crate or set its own order back.
            if browser.hasOwnOrder, let o = old.first, o.key == d.key, !o.ascending, d.ascending {
                (browser.sort, browser.descending) = (.manual, false)
                return
            }
            browser.sort = column.sort
            browser.descending = !d.ascending
        }

        func tableView(_ table: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            guard let column, let kind = Column(rawValue: column.identifier.rawValue), let track = track(row) else { return nil }
            func reuse<V: NSView>(_ make: () -> V) -> V {
                if let v = table.makeView(withIdentifier: column.identifier, owner: nil) as? V { return v }
                let v = make()
                v.identifier = column.identifier
                return v
            }
            let faded = track.missing || track.failed || model.playedTonight.contains(track.id)
            switch kind {
            case .title:
                let cell = reuse { TitleCell() }
                let deck = model.decks.first { $0.track?.id == track.id }
                cell.show(track, deck: deck?.ink, faded: faded)
                cell.previewing = model.preview.track?.id == track.id
                cell.onPreview = { [model] in model.preview.toggle(track) }
                return cell
            case .key:
                let cell = reuse { KeyCell() }
                cell.keyCode = track.keyCode
                cell.toolTip = track.keyCode.map { "Key \($0). Mixes well with the same number, or one step up or down with the same letter." }
                return cell
            case .energy:
                let cell = reuse { EnergyCell() }
                cell.value = track.energy.map(Int.init)
                cell.toolTip = track.energy.map { "Energy \($0) of 10: how loud, busy and bright the track is" }
                return cell
            case .rating:
                let cell = reuse { RatingCell() }
                cell.show(track.rating, faded: faded)
                cell.onRate = { [weak self, browser] stars, clicked in
                    self?.lastRated = clicked ? (track.id, track.rating, .now) : nil
                    browser.rate([track.id], stars)
                }
                cell.onDoubleClick = { [weak self, browser] in
                    // A double click loads the track; its first click must not leave a rating behind.
                    if let last = self?.lastRated, last.id == track.id, Date.now.timeIntervalSince(last.at) <= NSEvent.doubleClickInterval + 0.25 {
                        browser.undoRating(of: last.id, back: last.before)
                    }
                    self?.lastRated = nil
                }
                return cell
            case .bpm, .genre, .duration:
                let cell = reuse { TextCell() }
                let text: String =
                    switch kind {
                    case .bpm: track.bpm.map { $0.formatted(.number.precision(.fractionLength(0...2)).grouping(.never)) } ?? (track.failed ? "–" : "···")
                    case .genre: track.genre
                    default: clockText(Int(track.duration.rounded()))
                    }
                cell.show(text, numeric: kind != .genre, faded: faded)
                cell.toolTip =
                    switch kind {
                    case .bpm: track.bpm.map { "\($0.formatted(.number.precision(.fractionLength(0...2)).grouping(.never))) beats per minute" }
                        ?? (track.failed ? "This track could not be analysed" : "Still listening to this track to find its tempo")
                    default: nil
                    }
                return cell
            }
        }

        // MARK: Context menu

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let table, let track = track(table.clickedRow) else { return }
            func add(_ title: String, to menu: NSMenu, _ body: @escaping () -> Void) { menu.addItem(ActionItem(title, body)) }
            for deck in model.decks { add("Load on Deck \(deck.ink.letter)", to: menu) { [model] in model.load(track, on: deck) } }
            add("Find a Way There", to: menu) { [model] in model.assistant.planRoute(to: track) }
            add(model.preview.track?.id == track.id ? "Stop the Preview" : "Preview in Headphones", to: menu) { [model] in model.preview.toggle(track) }
            menu.addItem(.separator())
            if !browser.crates.isEmpty {
                let crates = NSMenu()
                for c in browser.crates { add(c.name, to: crates) { [browser] in browser.add(track.id, to: c.id) } }
                let item = NSMenuItem(title: "Add to Crate", action: nil, keyEquivalent: "")
                item.submenu = crates
                menu.addItem(item)
            }
            if browser.crate != nil { add("Remove from Crate", to: menu) { [browser] in browser.remove(track.id) } }
            menu.addItem(.separator())
            let stars = NSMenu()
            for n in 0...5 {
                let item = ActionItem(n == 0 ? "No Rating" : String(repeating: "★", count: n)) { [browser] in browser.rate([track.id], UInt8(n)) }
                item.state = track.rating == n ? .on : .off
                stars.addItem(item)
            }
            let ratingItem = NSMenuItem(title: "Rating", action: nil, keyEquivalent: "")
            ratingItem.submenu = stars
            menu.addItem(ratingItem)
            let colors = NSMenu()
            for (i, name) in (["No Colour"] + TrackColor.names).enumerated() {
                let item = ActionItem(name) { [browser] in browser.color([track.id], UInt8(i)) }
                item.state = track.color == i ? .on : .off
                if i > 0 { item.image = TrackColor.swatch(i) }
                colors.addItem(item)
            }
            let colorItem = NSMenuItem(title: "Colour", action: nil, keyEquivalent: "")
            colorItem.submenu = colors
            menu.addItem(colorItem)
            add("Tags…", to: menu) { [browser] in browser.editing = Browser.Editing(track: track, field: .tags) }
            add(track.comment.isEmpty ? "Add a Comment…" : "Edit the Comment…", to: menu) { [browser] in browser.editing = Browser.Editing(track: track, field: .comment) }
            if track.checkCues { add("Cues Are Fine", to: menu) { [browser] in browser.cuesChecked([track.id]) } }
            menu.addItem(.separator())
            if !track.missing { add("Analyse Again", to: menu) { [model] in model.analyzeAgain([track.id]) } }
            if track.missing {
                add("Locate…", to: menu) { [weak self] in self?.locate(track) }
            } else {
                add("Show in Finder", to: menu) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: track.path)]) }
            }
        }

        /// Asks where a missing file is now. Everything the DJ knows about the track stays.
        private func locate(_ track: Track) {
            let panel = NSOpenPanel()
            panel.message = "Where is “\(track.title)” now?"
            panel.prompt = "Use This File"
            panel.canChooseDirectories = false
            panel.allowsMultipleSelection = false
            panel.allowedContentTypes = [.audio]
            let folder = URL(fileURLWithPath: track.path).deletingLastPathComponent()
            if FileManager.default.fileExists(atPath: folder.path) { panel.directoryURL = folder }
            guard panel.runModal() == .OK, let url = panel.url else { return }
            if let problem = browser.relocate(track.id, to: url) {
                model.tell("“\(track.title)” can’t use that file: \(problem)", "exclamationmark.triangle.fill", problem: true)
            }
        }
    }
}

private final class ActionItem: NSMenuItem {
    private let body: () -> Void
    init(_ title: String, _ body: @escaping () -> Void) {
        self.body = body
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }
    @available(*, unavailable) required init(coder: NSCoder) { fatalError("not used") }
    @objc private func run() { body() }
}

private final class HeaderView: NSTableHeaderView {
    override func draw(_ dirty: NSRect) {
        guard let table = tableView else { return }
        for i in table.tableColumns.indices { table.tableColumns[i].headerCell.draw(withFrame: headerRect(ofColumn: i), in: self) }
    }
}

/// Small grey text without the slab that AppKit puts behind it.
private final class HeaderCell: NSTableHeaderCell {
    override func draw(withFrame frame: NSRect, in view: NSView) {
        let column = (view as? NSTableHeaderView)?.tableView.flatMap { t in t.tableColumns.first { $0.headerCell === self } }
        let sorted = (view as? NSTableHeaderView)?.tableView?.sortDescriptors.first
        let active = sorted?.key != nil && sorted?.key == column?.identifier.rawValue
        let arrow = active ? (sorted?.ascending == true ? "  ↑" : "  ↓") : ""
        let text = NSAttributedString(
            string: stringValue + arrow,
            attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .semibold), .foregroundColor: active ? brightColor : fadedColor])
        let inset: CGFloat = column?.identifier.rawValue == "title" ? 13 : 5
        text.draw(at: NSPoint(x: frame.minX + inset, y: frame.midY - text.size().height / 2))
    }
}

private final class RowView: NSTableRowView {
    private var hovering = false { didSet { needsDisplay = true } }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override var isEmphasized: Bool { get { false } set {} }
    override func drawBackground(in dirty: NSRect) {
        if hovering, !isSelected { fill(0.04) }
    }
    override func drawSelection(in dirty: NSRect) { fill(0.12) }
    private func fill(_ alpha: CGFloat) {
        NSColor.white.withAlphaComponent(alpha).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 6, dy: 1), xRadius: 9, yRadius: 9).fill()
    }
}

@MainActor private func makeLabel(_ font: NSFont) -> NSTextField {
    let f = NSTextField(labelWithString: "")
    f.font = font
    f.lineBreakMode = .byTruncatingTail
    f.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    f.translatesAutoresizingMaskIntoConstraints = false
    return f
}

private let brightColor = NSColor.white.withAlphaComponent(0.95)
private let dimColor = NSColor.white.withAlphaComponent(0.62)
private let fadedColor = NSColor.white.withAlphaComponent(0.46)

private final class TextCell: NSView {
    private let field = makeLabel(.systemFont(ofSize: 13))
    init() {
        super.init(frame: .zero)
        addSubview(field)
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: leadingAnchor), field.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            field.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }
    func show(_ text: String, numeric: Bool, faded: Bool) {
        field.stringValue = text
        field.font = numeric ? .monospacedDigitSystemFont(ofSize: 13, weight: .medium) : .systemFont(ofSize: 13)
        field.textColor = faded ? fadedColor : numeric ? brightColor : dimColor
    }
}

private final class TitleCell: NSView {
    private let title = makeLabel(.systemFont(ofSize: 13, weight: .medium))
    private let artist = makeLabel(.systemFont(ofSize: 11.5))
    private let art = NSImageView()
    private let badge = makeLabel(.systemFont(ofSize: 11, weight: .heavy))
    /// The colour the DJ gave the track.
    private let stripe = NSView()
    private var path = ""
    /// Hear the track without loading it: shows over the cover while the pointer is on the row.
    private let listen = NSButton()
    var onPreview: (() -> Void)?
    var previewing = false { didSet { showListen() } }
    private var pointed = false { didSet { showListen() } }

    init() {
        super.init(frame: .zero)
        art.translatesAutoresizingMaskIntoConstraints = false
        art.wantsLayer = true
        art.layer?.cornerRadius = 6
        art.layer?.cornerCurve = .continuous
        art.layer?.masksToBounds = true
        art.imageScaling = .scaleProportionallyUpOrDown
        badge.alignment = .center
        badge.wantsLayer = true
        badge.layer?.cornerRadius = 6
        badge.textColor = .black
        stripe.translatesAutoresizingMaskIntoConstraints = false
        stripe.wantsLayer = true
        stripe.layer?.cornerRadius = 1.5
        listen.translatesAutoresizingMaskIntoConstraints = false
        listen.isBordered = false
        listen.bezelStyle = .regularSquare
        listen.wantsLayer = true
        listen.layer?.cornerRadius = 6
        listen.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
        listen.contentTintColor = .white
        listen.target = self
        listen.action = #selector(listenPressed)
        listen.isHidden = true
        [stripe, art, title, artist, badge, listen].forEach(addSubview)
        NSLayoutConstraint.activate([
            art.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8), art.centerYAnchor.constraint(equalTo: centerYAnchor),
            stripe.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 1), stripe.centerYAnchor.constraint(equalTo: centerYAnchor),
            stripe.widthAnchor.constraint(equalToConstant: 3), stripe.heightAnchor.constraint(equalToConstant: 26),
            art.widthAnchor.constraint(equalToConstant: 32), art.heightAnchor.constraint(equalToConstant: 32),
            listen.leadingAnchor.constraint(equalTo: art.leadingAnchor), listen.topAnchor.constraint(equalTo: art.topAnchor),
            listen.widthAnchor.constraint(equalTo: art.widthAnchor), listen.heightAnchor.constraint(equalTo: art.heightAnchor),
            title.leadingAnchor.constraint(equalTo: art.trailingAnchor, constant: 10), title.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            artist.leadingAnchor.constraint(equalTo: title.leadingAnchor), artist.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 0),
            badge.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4), badge.centerYAnchor.constraint(equalTo: centerYAnchor),
            badge.widthAnchor.constraint(equalToConstant: 20),
            title.trailingAnchor.constraint(lessThanOrEqualTo: badge.leadingAnchor, constant: -8),
            artist.trailingAnchor.constraint(lessThanOrEqualTo: badge.leadingAnchor, constant: -8),
        ])
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    func show(_ track: Track, deck: DeckInk?, faded: Bool) {
        title.stringValue = track.title
        title.textColor = faded ? fadedColor : brightColor
        let by = track.artist.isEmpty ? track.album : track.artist
        let tags = track.tags.map { "#\($0)" }.joined(separator: " ")
        let about = tags.isEmpty ? by : "\(by)  ·  \(tags)"
        artist.stringValue =
            track.missing ? "File not found" : track.failed ? "Can’t be played" : track.checkCues ? "File changed: check the cues  ·  \(about)" : about
        stripe.isHidden = track.color == 0
        stripe.layer?.backgroundColor = TrackColor.color(Int(track.color))?.cgColor
        let changed = track.checkCues ? "The file changed after cues or a beatgrid were set. Play it to check them; changing a cue marks them as fine." : nil
        let how = track.missing
            ? "The file is not where it was. Right-click and choose Locate… to point to it."
            : "Double-click to load on a free deck. Drag onto a deck or a crate; right-click for more."
        toolTip = [changed, track.comment.isEmpty ? nil : track.comment, how].compactMap { $0 }.joined(separator: "\n\n")
        artist.textColor = track.missing || track.failed || track.checkCues ? NSColor(Ink.warning) : faded ? fadedColor : dimColor
        badge.isHidden = deck == nil
        badge.stringValue = deck?.letter ?? ""
        badge.layer?.backgroundColor = deck.map { NSColor($0.accent).cgColor }
        path = track.path
        let ready = Artwork.shared.cached(path)
        show(ready)
        if ready == nil {
            let wanted = path
            Task { [weak self] in
                // Rows that fly past while scrolling do not read their file.
                try? await Task.sleep(for: .milliseconds(80))
                guard self?.path == wanted else { return }
                let image = await Artwork.shared.image(for: wanted)
                guard self?.path == wanted else { return }
                self?.show(image)
            }
        }
    }

    private func show(_ image: NSImage?) {
        art.image = image
    }

    @objc private func listenPressed() { onPreview?() }

    private func showListen() {
        listen.isHidden = !(pointed || previewing)
        let name = previewing ? "stop.fill" : "headphones"
        listen.image = NSImage(systemSymbolName: name, accessibilityDescription: previewing ? "Stop the preview" : "Preview in headphones")?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .semibold))
        listen.toolTip = previewing ? "Stop the preview" : "Preview: hear this track in your headphones without loading it on a deck"
        listen.setAccessibilityLabel(previewing ? "Stop the preview" : "Preview in headphones")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { pointed = true }
    override func mouseExited(with event: NSEvent) { pointed = false }

    override func prepareForReuse() {
        super.prepareForReuse()
        pointed = false
    }
}

/// Five stars; click one to rate, click the same one again to clear. Other clicks select,
/// drag and load the row as anywhere else; VoiceOver adjusts it like a slider.
private final class RatingCell: NSView {
    private var stars: UInt8 = 0
    private var faded = false
    /// A new rating, and whether a click (rather than VoiceOver) gave it.
    var onRate: ((UInt8, Bool) -> Void)?
    var onDoubleClick: (() -> Void)?
    private static let starWidth: CGFloat = 14

    func show(_ stars: UInt8, faded: Bool) {
        (self.stars, self.faded) = (stars, faded)
        needsDisplay = true
        setAccessibilityElement(true)
        setAccessibilityRole(.slider)
        setAccessibilityLabel("Rating")
        setAccessibilityValue(stars == 0 ? "Not rated" : "\(stars) of 5 stars")
        toolTip = stars == 0 ? "Click a star to rate the track" : "\(stars) of 5 stars. Click a star to change it; click the same star again to clear it."
    }

    override func accessibilityPerformIncrement() -> Bool {
        rate(min(stars + 1, 5), clicked: false)
        return true
    }

    override func accessibilityPerformDecrement() -> Bool {
        rate(stars > 0 ? stars - 1 : 0, clicked: false)
        return true
    }

    private func rate(_ n: UInt8, clicked: Bool) {
        stars = n
        needsDisplay = true
        setAccessibilityValue(n == 0 ? "Not rated" : "\(n) of 5 stars")
        onRate?(n, clicked)
    }

    override func draw(_ dirty: NSRect) {
        for i in 0..<5 {
            let on = i < Int(stars)
            let text = NSAttributedString(string: on ? "★" : "·", attributes: [
                .font: NSFont.systemFont(ofSize: on ? 12 : 14, weight: .bold),
                .foregroundColor: on ? NSColor(Ink.warning).withAlphaComponent(faded ? 0.5 : 1) : fadedColor,
            ])
            let size = text.size()
            text.draw(at: NSPoint(x: CGFloat(i) * Self.starWidth + 7 - size.width / 2, y: bounds.midY - size.height / 2))
        }
    }

    override func mouseDown(with event: NSEvent) {
        let start = convert(event.locationInWindow, from: nil)
        let slot = Int((start.x / Self.starWidth).rounded(.down))
        if event.clickCount >= 2 {
            onDoubleClick?()
            super.mouseDown(with: event)
            return
        }
        // Selection and dragging work over the stars as anywhere in the row.
        super.mouseDown(with: event)
        guard (0..<5).contains(slot), abs(start.y - bounds.midY) <= bounds.height / 2 else { return }
        if let window, start.distance(to: convert(window.mouseLocationOutsideOfEventStream, from: nil)) > 4 { return }
        let n = UInt8(slot + 1)
        rate(n == stars ? 0 : n, clicked: true)
    }
}

private extension NSPoint {
    func distance(to other: NSPoint) -> CGFloat { hypot(x - other.x, y - other.y) }
}

private final class KeyCell: NSView {
    var keyCode: String? {
        didSet {
            needsDisplay = true
            setAccessibilityElement(true)
            setAccessibilityRole(.staticText)
            setAccessibilityValue(keyCode ?? "No key")
        }
    }
    override func draw(_ dirty: NSRect) {
        guard let keyCode else { return }
        let text = NSAttributedString(string: keyCode, attributes: [.font: NSFont.systemFont(ofSize: 11.5, weight: .bold), .foregroundColor: NSColor.black.withAlphaComponent(0.82)])
        let size = text.size()
        let pill = NSRect(x: 0, y: bounds.midY - 10, width: max(size.width + 14, 34), height: 20)
        NSColor(KeyChip.color(keyCode)).setFill()
        NSBezierPath(roundedRect: pill, xRadius: 10, yRadius: 10).fill()
        text.draw(at: NSPoint(x: pill.midX - size.width / 2, y: pill.midY - size.height / 2))
    }
}

private final class EnergyCell: NSView {
    var value: Int? {
        didSet {
            needsDisplay = true
            setAccessibilityElement(true)
            setAccessibilityRole(.staticText)
            setAccessibilityValue(value.map { "Energy \($0) of 10" } ?? "Not analysed")
        }
    }
    override func draw(_ dirty: NSRect) {
        guard let value else { return }
        for i in 0..<5 {
            let height = CGFloat(5 + i * 2)
            let alpha: CGFloat = value > i * 2 + 1 ? 0.85 : value > i * 2 ? 0.5 : 0.12
            NSColor.white.withAlphaComponent(alpha).setFill()
            NSBezierPath(roundedRect: NSRect(x: CGFloat(i) * 6, y: bounds.midY - 7, width: 3.5, height: height), xRadius: 1.75, yRadius: 1.75).fill()
        }
    }
}
