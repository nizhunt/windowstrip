// Decides which windows the bar shows and keeps it current.
//
// The window server's list (CGWindowList) says which windows are on screen on
// the current Space; AX facts from the worker say which of those are real
// windows. Updates are driven by AX notifications and workspace events, with
// a 2 s poll as a safety net. Closing and minimising remove the icon at the
// AX event, before the window server's list catches up after the animation.

import AppKit

final class Controller: NSObject, StripViewDelegate {
    private let ownPid = ProcessInfo.processInfo.processIdentifier
    private let tooltip = Tooltip()
    private let stalls = RunLoopStallMonitor()
    private var panels: [CGDirectDisplayID: StripPanel] = [:]
    private var views: [CGDirectDisplayID: StripView] = [:]

    // What AX knows.
    private var trusted = false
    private var facts: [CGWindowID: WindowFacts] = [:]
    private var appFacts: [pid_t: AppFacts] = [:]
    /// Windows AX reported closed or minimised, kept off the bar while the
    /// window server still shows them animating away.
    private var tombstones: [CGWindowID: UInt64] = [:]
    private var hiddenApps: [pid_t: UInt64] = [:]
    /// On-screen windows with no AX facts yet, and since when.
    private var unknownSince: [CGWindowID: UInt64] = [:]
    private var observeAsked: [pid_t: UInt64] = [:]
    private var reportedRejects = Set<CGWindowID>()

    // Order: apps by when they were first seen (kept across restarts), windows
    // inside an app by when they were first seen, so icons move as little as
    // possible.
    private var appOrder: [String] = UserDefaults.standard.stringArray(forKey: "appOrder") ?? []
    private var appRank: [String: Int] = [:]
    private var firstSeen: [CGWindowID: Int] = [:]
    private var seenCounter = 0

    private struct AppInfo { let name: String; let key: String; let regular: Bool; let bundleID: String?; let checkedAt: UInt64 }
    private var appInfo: [pid_t: AppInfo] = [:]
    private var icons: [String: NSImage] = [:]

    // The notch.
    private var caps: [CGDirectDisplayID: CGFloat] = [:]
    private var displayUUID: [CGDirectDisplayID: String] = [:]
    /// Black covers right of the notch, over app menus that spill past it
    /// (a long menu list, such as a browser's), up to where they end.
    private var covers: [CGDirectDisplayID: StripPanel] = [:]
    private var coverArea: [CGDirectDisplayID: NSRect] = [:]
    private var menuEnd: [CGDirectDisplayID: CGFloat] = [:]
    /// The app whose menus `menuEnd` describes; until the front app's menus
    /// are read, the poll asks again (for 10 s after a switch).
    private var menuOwner: pid_t?
    private var menuRetryUntil: UInt64 = 0
    /// Displays whose strip is off screen because a full-screen app shows there.
    private var hiddenForFullScreen = Set<CGDirectDisplayID>()
    private var neighbours: [Neighbour] = []
    private var lastRepair: UInt64 = 0
    private var repairs = 0
    /// Times the panels were rebuilt to put them back on every desktop (state
    /// file), and when a window list without one last made us check (at most
    /// every 2 s).
    private var desktopRepairs = 0
    private var lastDesktopCheck: UInt64 = 0
    private var lastDesktopRepair: UInt64 = 0
    private var desktopRepairGap: UInt64 = 3_000_000_000
    private var desktopRepairPending = false

    // Refreshing.
    private var scheduled = Set<UInt64>()
    private var lastSignature = ""
    private var pollTimer: Timer?
    private var polls = 0

    // The window server's list comes from a helper process (WindowLister): the
    // call blocks for 300-400 ms while a window minimises and, in this
    // process, holds the lock every redraw needs. Events are shown at once on
    // the last list; a new list follows.
    private let lister = WindowLister()
    private var lastList: [CGWin] = []
    /// When the fetch that produced `lastList` started.
    private var lastListAt: UInt64 = 0
    private var listInFlight = false
    private var listPending: String?
    private var listTimes = Ring(capacity: 200)
    /// The window AX last reported focused, used for the front highlight
    /// until a window list taken after that event confirms the order.
    private var focusHint: (pid: pid_t, id: CGWindowID, at: UInt64)?

    // Minimised windows and windows of hidden apps: off screen, still on this
    // desktop. The helper lists them (`parkedWindows`) on events and every 8 s.
    private var parkedList: [CGWin] = []
    private var parkedInFlight = false
    private var parkedPending = false
    /// Apps hidden right now, kept current by the workspace notifications.
    private var appHidden = Set<pid_t>()
    /// Parked windows AX hasn't described: their app is asked at most every 10 s.
    private var parkedAsked: [pid_t: UInt64] = [:]
    /// Windows the bar had no room for, per display: the "+3" list.
    private var overflowed: [CGDirectDisplayID: [WinInfo]] = [:]

    // The bar steps aside to show the menu bar while ⌥⌘ is held, and while a
    // menu-bar menu is open (opened with Control-F2, say).
    private var revealByKeys = false
    private var revealByMenu = false
    private var menuPid: pid_t = 0
    private var revealWork: DispatchWorkItem?
    private var menuCloseWork: DispatchWorkItem?
    private var flagMonitors: [Any] = []
    /// Key presses are watched only while ⌥⌘ are held: one makes the hold a
    /// shortcut (⌥⌘→ and the like), not a request to see the menus.
    private var keyMonitors: [Any] = []
    private var keyDuringHold = false
    /// A click on the bar's empty part shows the menus until one opens and
    /// closes, or the pointer leaves the menu bar.
    private var revealByClick = false
    private var clickRevealTimer: Timer?
    private var revealed: Bool { revealByKeys || revealByMenu || revealByClick }

    // Window pictures in the tooltip (Preview.swift).
    private let previewer = Previewer()
    private var previewsAllowed = false

    // Interaction.
    private var hoveredID: CGWindowID?
    private var hoveredTarget: Target?
    /// The tab a press on a site icon asked for, switched to on release.
    private var pendingTab: (id: CGWindowID, pid: pid_t, window: NSAppleEventDescriptor, tab: Int)?
    /// The first tooltip waits for the pointer to rest on an icon.
    private var showWork: DispatchWorkItem?
    private var hideWork: DispatchWorkItem?
    private var optimistic: (id: CGWindowID, until: UInt64)?
    private var lastRaise: [String: Any] = [:]
    /// Counts clicks, so a raise can tell a newer click came after it.
    private var clickSeq = 0
    private var latestClick: (w: WinInfo, start: UInt64, seq: Int)?
    /// Raises that may still put their window in front after a newer click,
    /// one per app, until the time given (see `watchIfLate`).
    private var lateRaises: [pid_t: (w: WinInfo, seq: Int, until: UInt64)] = [:]
    /// The last click counted as a failed raise (one click can be checked twice).
    private var failedSeq = 0
    private var spaceChangedAt: UInt64 = 0
    /// Each display's desktop in Mission Control's order (by display UUID, or
    /// "Main"), and which way the last list moved it: the strip slides along.
    private var spacePositions: [String: Int] = [:]
    private var slides: [CGDirectDisplayID: Int] = [:]

    // Browser windows' site icons (Tabs.swift).
    private let tabReader = TabReader()
    private var tabIcons: [CGWindowID: TabIcons] = [:]
    /// Browser windows that got a read of their tabs since they appeared.
    private var tabTried = Set<CGWindowID>()
    /// Reads asked for a browser window that no read has matched yet (one
    /// during a desktop switch sees frames on the move): three at most.
    private var tabAttempts: [CGWindowID: Int] = [:]
    /// `unchanged`: reads in a row that changed nothing (a page whose title
    /// ticks every second).
    private struct TabReads { var planned = false; var running = false; var again = false; var last: UInt64 = 0; var unchanged = 0 }
    private var tabReads: [pid_t: TabReads] = [:]
    /// Browser windows whose tabs may have changed while no showing strip had
    /// them: read when they show up.
    private var tabStale = Set<CGWindowID>()
    /// Width each display's icons need, from the last render: an island that
    /// changes width only matters when the icons don't fit under it.
    private var neededWidth: [CGDirectDisplayID: CGFloat] = [:]
    /// Displays whose bar shows an older layout because the pointer is on
    /// it (`hold`); the newer one shows once it leaves.
    private var holding = Set<CGDirectDisplayID>()
    /// Changes made on the bar itself (a drag, a setting) show at once,
    /// pointer or not.
    private var noHoldUntil: UInt64 = 0
    /// Document icons with their app's badge, by app and path.
    private var documentIcons: [String: NSImage] = [:]

    // Numbers for the log and the state file.
    private var refreshTimes = Ring(capacity: 200)
    private var minute = (refreshes: 0, renders: 0, clicks: 0, raiseFails: 0, hovers: 0)
    private var stateSeq = 0

    // MARK: - Start

    func start() {
        for (i, key) in appOrder.enumerated() { appRank[key] = i }
        stalls.start()
        axWorker.onUpdate = { [weak self] in self?.apply($0) }
        axWorker.onTitleChange = { [weak self] in self?.titleChanged($0, window: $1, title: $2) }
        axWorker.start()
        trusted = AXIsProcessTrusted()
        Log.info("start", "WindowStrip 2 pid=\(ownPid) trusted=\(trusted) windowServerRaise=\(Raiser.hasWindowServerCalls) verbose=\(Log.verbose) screens: \(screenSummary())")

        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(self, selector: #selector(spaceChanged), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        ws.addObserver(self, selector: #selector(appActivated), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        ws.addObserver(self, selector: #selector(appLaunched(_:)), name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        ws.addObserver(self, selector: #selector(appTerminated(_:)), name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        ws.addObserver(self, selector: #selector(appHiddenOrShown(_:)), name: NSWorkspace.didHideApplicationNotification, object: nil)
        ws.addObserver(self, selector: #selector(appHiddenOrShown(_:)), name: NSWorkspace.didUnhideApplicationNotification, object: nil)
        ws.addObserver(self, selector: #selector(woke), name: NSWorkspace.didWakeNotification, object: nil)
        ws.addObserver(self, selector: #selector(woke), name: NSWorkspace.screensDidWakeNotification, object: nil)
        ws.addObserver(self, selector: #selector(woke), name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        ws.addObserver(self, selector: #selector(asleep), name: NSWorkspace.screensDidSleepNotification, object: nil)
        ws.addObserver(self, selector: #selector(asleep), name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(self, selector: #selector(refreshRequested), name: Notification.Name("dev.windowstrip.refresh"), object: nil)
        dnc.addObserver(self, selector: #selector(testDropEveryDesktop), name: Notification.Name("dev.windowstrip.test.dropEveryDesktop"), object: nil)
        if UserDefaults.standard.bool(forKey: "snapshots") {
            // Off by default: the tooltip picture can show a window title.
            dnc.addObserver(self, selector: #selector(snapshotRequested), name: Notification.Name("dev.windowstrip.snapshot"), object: nil)
        }
        dnc.addObserver(self, selector: #selector(asleep), name: Notification.Name("com.apple.screenIsLocked"), object: nil)
        dnc.addObserver(self, selector: #selector(woke), name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
        startPolling()
        appHidden = Set(NSWorkspace.shared.runningApplications.filter(\.isHidden).map(\.processIdentifier))
        startRevealWatch()
        previewsAllowed = Previewer.allowed
        if Setting.previews.isOn, !previewsAllowed, !UserDefaults.standard.bool(forKey: "askedScreenRecording") {
            // Once: macOS shows its own prompt. Later, the bar's menu offers it.
            UserDefaults.standard.set(true, forKey: "askedScreenRecording")
            _ = CGRequestScreenCaptureAccess()
        }

        // One list up front, on this thread, so the first panels know where
        // the island is.
        lastListAt = uptimeNs()
        lastList = onScreenWindows()
        if trusted { observeRegularApps() } else { promptForAccessibility() }
        buildPanels()
        refresh("start")
        requestParked("start")
        checkMenuBar()
    }

    private func observeRegularApps() {
        let pids = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.map(\.processIdentifier)
        axWorker.observe(pids)
    }

    private func promptForAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    // MARK: - Events

    @objc private func spaceChanged() {
        Log.debug("event", "space changed")
        spaceChangedAt = uptimeNs()
        // A window that comes forward from now on may be on this Space for
        // reasons that have nothing to do with an earlier click.
        lateRaises = [:]
        // The last list is the old Space's, so don't show it again: fetch.
        requestList("space")
        schedule("space", [0.1, 0.25, 0.6])
        parkedList = []
        requestParked("space")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.requestParked("space") }
    }

    /// Refreshes after something that will change the window server's list
    /// within a few hundred ms (an unhide, a restore): dense at first, so the
    /// icon follows the window as soon as it is listed.
    private static let settleDelays: [Double] = [0, 0.04, 0.08, 0.12, 0.16, 0.2, 0.3, 0.45, 0.7]

    @objc private func appActivated() {
        schedule("activate", [0, 0.25])
        menuRetryUntil = uptimeNs() + 10_000_000_000
        // An app that is still launching may add its menus a moment later.
        checkMenuBar()
        for delay in [0.3, 1.0] { DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.checkMenuBar() } }
    }

    @objc private func appLaunched(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        appInfo[app.processIdentifier] = nil
        Log.debug("event", "launched \(app.localizedName ?? "?") pid \(app.processIdentifier)")
        if trusted && app.activationPolicy == .regular { axWorker.observe([app.processIdentifier]) }
        // A new app's first window shows up before the app answers AX, so
        // look often for the first second and a half.
        schedule("launch", [0.05, 0.1, 0.15, 0.2, 0.3, 0.45, 0.6, 1.0, 1.5])
    }

    @objc private func appTerminated(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        let pid = app.processIdentifier
        Log.debug("event", "quit \(app.localizedName ?? "?") pid \(pid)")
        appInfo[pid] = nil
        hiddenApps[pid] = nil
        appHidden.remove(pid)
        parkedAsked[pid] = nil
        parkedList.removeAll { $0.pid == pid }
        observeAsked[pid] = nil
        tabReads[pid] = nil
        axWorker.forget(pid)
        schedule("quit", [0, 0.3])
    }

    @objc private func appHiddenOrShown(_ note: Notification) {
        let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
        if note.name == NSWorkspace.didHideApplicationNotification {
            if let pid {
                hiddenApps[pid] = uptimeNs() + 1_500_000_000
                appHidden.insert(pid)
            }
            schedule("hide", [0, 0.3, 1.0])
        } else {
            if let pid {
                hiddenApps[pid] = nil
                appHidden.remove(pid)
            }
            schedule("unhide", Controller.settleDelays)
        }
        requestParked("hide")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.requestParked("hide") }
    }

    @objc private func woke() {
        Log.info("event", "wake")
        startPolling()
        schedule("wake", [0.5, 2])
    }

    /// Screens off, locked, or another user's session: nothing to show, so
    /// the 2 s poll stops until the wake (events still update the bar).
    @objc private func asleep() {
        guard let timer = pollTimer else { return }
        timer.invalidate()
        pollTimer = nil
        Log.info("event", "screens asleep or locked: polling paused")
    }

    private func startPolling() {
        guard pollTimer == nil else { return }
        let timer = Timer(timeInterval: 2.0, target: self, selector: #selector(poll), userInfo: nil, repeats: true)
        timer.tolerance = 0.2
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    @objc private func screensChanged() {
        Log.info("screens", screenSummary())
        buildPanels()
        refresh("screens")
    }

    @objc private func refreshRequested() {
        lastSignature = ""
        refresh("requested")
    }

    @objc private func poll() {
        polls += 1
        if polls % 5 == 0 { checkTrust() }
        if polls % 15 == 0 { prune() }
        if polls % 4 == 0 { requestParked("poll") }
        if revealByMenu {
            // A menu's close can go unannounced (its app quit, say).
            let pid = menuPid
            axWorker.menuIsOpen(pid) { [weak self] open in
                guard let self, !open, self.revealByMenu, self.menuPid == pid else { return }
                self.revealByMenu = false
                self.revealByClick = false
                self.applyReveal()
            }
        }
        if !holding.isEmpty { releaseHeldLayout() }
        if polls % 30 == 0 { logMinute() }
        if polls % 8 == 0 {
            readShownBrowsers()
            checkMenuBar()
        } else if menuOwner != NSWorkspace.shared.frontmostApplication?.processIdentifier, uptimeNs() < menuRetryUntil {
            checkMenuBar()
        }
        // The state file is written when the bar changes, not on every poll.
        requestList("poll")
    }

    private func checkTrust() {
        let allowed = Previewer.allowed
        if allowed != previewsAllowed {
            previewsAllowed = allowed
            Log.info("preview", "Screen Recording is now \(allowed ? "allowed" : "not allowed")")
        }
        let now = AXIsProcessTrusted()
        guard now != trusted else { return }
        trusted = now
        Log.info("ax", "Accessibility is now \(now ? "granted" : "revoked")")
        if now {
            axWorker.reset()
            observeAsked = [:]
            observeRegularApps()
        }
        lastSignature = ""
    }

    /// Forgets windows that no longer exist anywhere (on any Space).
    private func prune() {
        let asked = uptimeNs()
        let lastSeenNumber = seenCounter
        lister.request(.all) { [weak self] reply in
            guard let self, !reply.ids.isEmpty else { return }
            let existing = reply.ids
            // A window first seen after the request may be missing from the
            // list only because it is newer: keep it.
            axWorker.prune(keeping: existing, listedAt: asked)
            self.firstSeen = self.firstSeen.filter { existing.contains($0.key) || $0.value > lastSeenNumber }
            self.tombstones = self.tombstones.filter { existing.contains($0.key) }
            self.tabIcons = self.tabIcons.filter { existing.contains($0.key) }
            self.tabTried = self.tabTried.filter { existing.contains($0) }
            self.tabAttempts = self.tabAttempts.filter { existing.contains($0.key) }
            self.tabStale = self.tabStale.filter { existing.contains($0) }
            self.reportedRejects = self.reportedRejects.filter { existing.contains($0) }
            self.previewer.prune(keeping: existing)
        }
    }

    private func logMinute() {
        axWorker.logStats()
        let m = minute
        if m.refreshes > 0 {
            Log.info("stats", "last minute: \(m.refreshes) refreshes (p50 \(ms(refreshTimes.percentile(0.5))), p95 \(ms(refreshTimes.percentile(0.95))), max \(ms(refreshTimes.max))), window lists p95 \(ms(listTimes.percentile(0.95))) max \(ms(listTimes.max)), \(m.renders) changes, \(m.hovers) hovers, \(m.clicks) clicks, \(m.raiseFails) failed raises, \(repairs) notch repairs, \(stalls.recent.count) stalls so far")
        }
        minute = (0, 0, 0, 0, 0)
        repairs = 0
    }

    // MARK: - AX updates

    private func apply(_ update: AXUpdate) {
        facts = update.facts
        appFacts = update.apps
        let now = uptimeNs()
        switch update.event {
        case .menuOpened(let pid)?:
            menuCloseWork?.cancel()
            menuPid = pid
            if !revealByMenu {
                revealByMenu = true
                Log.debug("reveal", "a menu-bar menu opened: the bar steps aside")
                applyReveal()
            }
        case .menuClosed(let pid)?:
            // Moving from one menu to the next closes one and opens the next,
            // in either order: look again once that has settled.
            guard revealByMenu else { return }
            menuCloseWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                axWorker.menuIsOpen(pid) { [weak self] open in
                    guard let self, !open, self.revealByMenu, self.menuPid == pid else { return }
                    self.revealByMenu = false
                    self.revealByClick = false
                    Log.debug("reveal", "menus closed: the bar is back")
                    self.applyReveal()
                }
            }
            menuCloseWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
        case .closed(let id)?:
            tombstones[id] = now + 1_500_000_000
            schedule(update.reason, [0, 0.3, 1.0])
        case .minimized(let id)?:
            tombstones[id] = now + 1_500_000_000
            schedule(update.reason, [0, 1.0])
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in self?.requestParked("minimized") }
        case .restored(let id)?:
            tombstones[id] = nil
            schedule(update.reason, Controller.settleDelays + [1.0])
            requestParked("restored")
        case .hidden(let pid)?:
            hiddenApps[pid] = now + 1_500_000_000
            appHidden.insert(pid)
            schedule(update.reason, [0, 1.0])
        case .shown(let pid)?:
            hiddenApps[pid] = nil
            appHidden.remove(pid)
            schedule(update.reason, Controller.settleDelays)
        case .created(let id, _)?:
            unknownSince[id] = nil
            schedule(update.reason, [0, 0.03, 0.08, 0.15, 0.3, 1.0])
        case .focused(let id, let pid)?:
            if let id { focusHint = (pid, id, now) }
            schedule(update.reason, [0, 0.05, 0.25])
        case nil:
            // New facts only: the last list is enough.
            Activity.run("apply(\(update.reason))") { applyList(update.reason) }
        }
    }

    // MARK: - Refresh

    /// A delay of 0 refreshes now; each later one asks for a new window list
    /// then. Requests due within 15 ms of one already planned are merged.
    private func schedule(_ reason: String, _ delays: [Double]) {
        let now = uptimeNs()
        for delay in delays {
            if delay <= 0 { refresh(reason); continue }
            guard delay.isFinite, delay <= 60 else {
                Log.info("bug", "ignored a refresh \(delay) s away (\(reason))")
                continue
            }
            let due = now + UInt64(delay * 1e9)
            if scheduled.contains(where: { $0 > due ? $0 - due < 15_000_000 : due - $0 < 15_000_000 }) { continue }
            scheduled.insert(due)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.scheduled.remove(due)
                self?.requestList(reason)
            }
        }
    }

    /// Shows at once what is already known (closed, minimised, hidden, focus)
    /// on the last window list, then asks the window server for a new one.
    private func refresh(_ reason: String) {
        Activity.run("apply(\(reason))") { applyList(reason) }
        requestList(reason)
    }

    /// Fetches the window list through `lister` and applies it on main. One fetch
    /// at a time; requests made meanwhile get one more fetch after it, since
    /// the running one may have started before their event.
    private func requestList(_ reason: String) {
        if listInFlight {
            if listPending == nil { listPending = reason }
            return
        }
        listInFlight = true
        let asked = uptimeNs()
        lister.request(.onscreen) { [weak self] reply in
            guard let self else { return }
            self.listInFlight = false
            let took = msSince(asked)
            self.listTimes.add(took)
            if took >= 50 {
                Log.info("slow", "window list took \(ms(took)) (window server \(ms(reply.serverMs))\(reply.viaHelper ? "" : ", in-process")) (\(reason))")
            }
            self.lastList = reply.windows
            self.lastListAt = asked
            if reply.leftOut > 0 {
                Log.debug("list", "left out \(reply.leftOut) windows of a desktop no display shows (a switch in progress)")
            }
            self.noteSpaces(reply.positions)
            self.applyFullScreen(reply.fullScreen)
            Activity.run("refresh(\(reason))") { self.applyList(reason) }
            self.checkShown(reply.windows)
            self.slides = [:]
            self.checkLateRaises(reply.windows)
            if let next = self.listPending {
                self.listPending = nil
                self.requestList(next)
            }
        }
    }

    /// Asks the helper for the off-screen windows of the desktops on show
    /// (minimised, or their app hidden), one request at a time.
    private func requestParked(_ reason: String) {
        guard Setting.showParked.isOn else {
            if !parkedList.isEmpty {
                parkedList = []
                lastSignature = ""
                Activity.run("apply(parked)") { applyList("parked") }
            }
            return
        }
        if parkedInFlight { parkedPending = true; return }
        parkedInFlight = true
        lister.request(.parked) { [weak self] reply in
            guard let self else { return }
            self.parkedInFlight = false
            let changed = reply.windows.map(\.id) != self.parkedList.map(\.id)
            self.parkedList = reply.windows
            if changed { Activity.run("apply(parked)") { self.applyList("parked:\(reason)") } }
            if self.parkedPending {
                self.parkedPending = false
                self.requestParked(reason)
            }
        }
    }

    /// Minimised windows and windows of hidden apps on this desktop: the
    /// ones still animating away (on screen) and the ones the helper lists.
    /// Only windows AX knows as document windows, so an app's helper windows
    /// that sit off screen never show.
    private func parkedWindows(_ all: [CGWin], shown: Set<CGWindowID>, display: (CGRect) -> CGDirectDisplayID) -> [WinInfo] {
        guard Setting.showParked.isOn, trusted else { return [] }
        var out: [WinInfo] = []
        var seen = shown
        var ask = Set<pid_t>()
        let now = uptimeNs()
        for w in all + parkedList where w.layer == 0 && w.frame.width >= 80 && w.frame.height >= 60 && w.pid != ownPid {
            guard seen.insert(w.id).inserted, let app = info(for: w.pid), app.regular else { continue }
            guard let f = facts[w.id] else {
                if parkedList.contains(where: { $0.id == w.id }) { ask.insert(w.pid) }
                continue
            }
            guard f.isDocument else { continue }
            let kind: Parked
            if f.minimized { kind = .minimized } else if appHidden.contains(w.pid) { kind = .hidden } else { continue }
            out.append(WinInfo(id: w.id, pid: w.pid, appName: app.name, appKey: app.key, display: display(w.frame), parked: kind))
        }
        for pid in ask where now &- (parkedAsked[pid] ?? 0) > 10_000_000_000 {
            parkedAsked[pid] = now
            axWorker.resolve(pid, unknown: [], reason: "parked")
        }
        return out
    }

    /// Works out the bar from `lastList` and what AX and the workspace say,
    /// and redraws if anything changed. Main thread; no window server calls.
    private func applyList(_ reason: String) {
        let start = uptimeNs()
        var laps = Laps()
        minute.refreshes += 1
        let all = lastList
        let now = uptimeNs()
        tombstones = tombstones.filter { $0.value > now }
        hiddenApps = hiddenApps.filter { $0.value > now }

        var displays: [(CGDirectDisplayID, CGRect)] = []
        for screen in NSScreen.screens {
            if let id = displayID(of: screen) { displays.append((id, CGDisplayBounds(id))) }
        }
        func display(of frame: CGRect) -> CGDirectDisplayID {
            let center = CGPoint(x: frame.midX, y: frame.midY)
            return displays.first(where: { $0.1.contains(center) })?.0 ?? CGMainDisplayID()
        }

        var shown: [WinInfo] = []
        var unknown: [pid_t: Set<CGWindowID>] = [:]
        var nextCheck: UInt64?
        var onScreen = Set<CGWindowID>()
        for w in all where w.layer == 0 && w.alpha > 0 && w.frame.width >= 80 && w.frame.height >= 60 && w.pid != ownPid {
            guard let app = info(for: w.pid), app.regular else { continue }
            onScreen.insert(w.id)
            if let t = tombstones[w.id], t > now { continue }
            if let h = hiddenApps[w.pid], h > now { continue }
            guard decide(w, now: now, unknown: &unknown, nextCheck: &nextCheck) else { continue }
            shown.append(WinInfo(id: w.id, pid: w.pid, appName: app.name, appKey: app.key, display: display(of: w.frame)))
        }
        let parked = parkedWindows(all, shown: Set(shown.map(\.id)), display: display(of:))
        laps.lap("filter")
        for w in shown where Setting.siteIcons.isOn && showing(w.display) && (!tabTried.contains(w.id) || tabStale.contains(w.id)) {
            guard let bundleID = appInfo[w.pid]?.bundleID, Browsers.chromium[bundleID] != nil else { continue }
            if let r = tabReads[w.pid], r.planned || r.running { continue }   // its result decides
            let tries = tabAttempts[w.id, default: 0]
            guard tries < 3 else {
                // Never matched (not a browser window, DevTools say): the
                // timed read still covers it.
                tabTried.insert(w.id)
                tabStale.remove(w.id)
                continue
            }
            tabAttempts[w.id] = tries + 1
            readTabs(w.pid, bundleID, after: 0.3)   // a new window settles its frame first
        }
        unknownSince = unknownSince.filter { onScreen.contains($0.key) && facts[$0.key] == nil }
        for (pid, ids) in unknown { axWorker.resolve(pid, unknown: ids, reason: "unknown") }
        if let nextCheck {
            // The due time can pass while this runs; an unsigned difference
            // would wrap to ~2^64 and trap in `schedule`.
            let late = uptimeNs()
            schedule("recheck", [nextCheck > late ? Double(nextCheck - late) / 1e9 : 0.001])
        }
        laps.lap("ask")

        updateNeighbours(all)
        laps.lap("notch")

        let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
        var frontID = shown.first(where: { $0.pid == frontPid })?.id
        // AX told us about a focus change the list may not show yet.
        if let h = focusHint, h.pid == frontPid, h.at > lastListAt, shown.contains(where: { $0.id == h.id }) {
            frontID = h.id
        }
        if let o = optimistic {
            if o.until > now { frontID = o.id } else { optimistic = nil }
        }
        laps.lap("front")

        let ordered = order(shown + parked)
        laps.lap("order")
        let head = ordered.map { "\($0.id)@\($0.display)\($0.parked.map { ":" + $0.rawValue } ?? "")" }.joined(separator: ",") + "|\(frontID ?? 0)|"
        let signature = head + limitsSignature()
        if signature != lastSignature {
            let previous = lastSignature
            render(ordered, front: frontID)
            // Stored with the widths render just measured: a layout squeezed
            // under a narrow limit is stored with that limit, so the limit
            // widening again lays it out again.
            lastSignature = head + limitsSignature()
            laps.lap("render")
            minute.renders += 1
            let took = msSince(start)
            if previous.split(separator: "|").first != signature.split(separator: "|").first {
                Log.debug("render", "\(reason) in \(ms(took)): front #\(frontID ?? 0) [\(ordered.map { "#\($0.id) \($0.appName)" }.joined(separator: ", "))]")
            } else {
                Log.debug("render", "\(reason) in \(ms(took)): front #\(frontID ?? 0)")
            }
            writeState()
            laps.lap("state")
        }
        refreshTimes.add(msSince(start))
        if laps.totalMs >= 20 { Log.info("slow", "applying (\(reason)) took \(ms(laps.totalMs)): \(laps.summary)") }
    }

    /// An island that changes width (Vorssaint showing a timer, say) only
    /// changes the bar when the icons don't fit under its new edge.
    private func limitsSignature() -> String {
        caps.sorted(by: { $0.key < $1.key }).map { cap in
            "\(cap.key):" + ((neededWidth[cap.key] ?? .infinity) <= cap.value ? "fits" : "\(Int(cap.value))")
        }.joined(separator: ",")
    }

    /// Which way each display's desktop moved since the last list, for the
    /// slide in `render`: +1 for a desktop further right in Mission Control.
    private func noteSpaces(_ positions: [String: Int]) {
        guard !positions.isEmpty else { return }
        for display in views.keys {
            guard let key = positions["Main"] != nil ? "Main" : displayUUID[display], let now = positions[key],
                  let before = spacePositions[key], before != now else { continue }
            slides[display] = now > before ? 1 : -1
        }
        spacePositions = positions
    }

    /// Should this on-screen window get an icon?
    private func decide(_ w: CGWin, now: UInt64, unknown: inout [pid_t: Set<CGWindowID>], nextCheck: inout UInt64?) -> Bool {
        guard trusted else { return true }
        if let f = facts[w.id] {
            if f.listed {
                if !f.isDocument && w.frame.width >= 400 && w.frame.height >= 300 && !reportedRejects.contains(w.id) {
                    reportedRejects.insert(w.id)
                    Log.info("filter", "left out a large window #\(w.id) of \(w.owner) (\(Int(w.frame.width))×\(Int(w.frame.height))): subrole \(f.subrole ?? "none")")
                }
                return f.isDocument
            }
            // AX answered without this window: check again at 100, 300 and
            // 800 ms, then whenever the app sends an AX event. AX lists lag a
            // Space switch, so a window last checked before one, or just
            // after, is checked again until a check lands 0.6 s past it.
            let retryAfter: [Double] = [0.1, 0.3, 0.8]
            var due: UInt64?
            if f.checks <= retryAfter.count { due = f.checkedAt + UInt64(retryAfter[f.checks - 1] * 1e9) }
            if spaceChangedAt > 0, f.checkedAt < spaceChangedAt + 600_000_000 {
                let afterSwitch = max(f.checkedAt, spaceChangedAt) + 300_000_000
                due = min(due ?? afterSwitch, afterSwitch)
            }
            if let due {
                if due <= now { unknown[w.pid, default: []].insert(w.id) }
                else { nextCheck = min(nextCheck ?? due, due) }
            }
            // The app answers but lists no windows at all, so AX can't tell
            // them apart: show them (still checking, as the list may have
            // been taken mid Space switch).
            return appFacts[w.pid]?.listsNoWindows == true
        }
        if let a = appFacts[w.pid], a.slowUntil > now { return true }
        if appFacts[w.pid]?.listsNoWindows == true {
            // Shown at once, and asked about once so it gets facts (and the
            // checks above) like any window missing from the list.
            unknown[w.pid, default: []].insert(w.id)
            return true
        }
        if appFacts[w.pid]?.observing != true { observeIfNeeded(w.pid, now: now) }
        // Not classified yet: hold it back for at most 150 ms, then show it.
        let since = unknownSince[w.id] ?? now
        unknownSince[w.id] = since
        unknown[w.pid, default: []].insert(w.id)
        let due = since + 150_000_000
        if due <= now { return true }
        nextCheck = min(nextCheck ?? due, due)
        return false
    }

    private func observeIfNeeded(_ pid: pid_t, now: UInt64) {
        if let asked = observeAsked[pid], now &- asked < 10_000_000_000 { return }
        observeAsked[pid] = now
        axWorker.observe([pid])
    }

    private func info(for pid: pid_t) -> AppInfo? {
        if let i = appInfo[pid], i.regular || msSince(i.checkedAt) < 10_000 { return i }
        guard let app = NSRunningApplication(processIdentifier: pid) else { return nil }
        let key = app.bundleIdentifier ?? app.executableURL?.path ?? "pid-\(pid)"
        let i = AppInfo(name: app.localizedName ?? key, key: key, regular: app.activationPolicy == .regular,
                        bundleID: app.bundleIdentifier, checkedAt: uptimeNs())
        appInfo[pid] = i
        return i
    }

    private func order(_ windows: [WinInfo]) -> [WinInfo] {
        // Windows first seen together get numbers in creation order.
        for w in windows.sorted(by: { $0.id < $1.id }) where firstSeen[w.id] == nil {
            seenCounter += 1
            firstSeen[w.id] = seenCounter
        }
        var changed = false
        for w in windows where appRank[w.appKey] == nil {
            appRank[w.appKey] = appOrder.count
            appOrder.append(w.appKey)
            changed = true
        }
        if changed {
            if appOrder.count > 300 { appOrder.removeFirst(appOrder.count - 300); appRank = [:]; for (i, k) in appOrder.enumerated() { appRank[k] = i } }
            UserDefaults.standard.set(appOrder, forKey: "appOrder")
        }
        return windows.sorted { a, b in
            let ra = appRank[a.appKey] ?? .max, rb = appRank[b.appKey] ?? .max
            if ra != rb { return ra < rb }
            if a.pid != b.pid { return a.pid < b.pid }
            // Minimised and hidden windows keep their place, faded.
            return (firstSeen[a.id] ?? 0) < (firstSeen[b.id] ?? 0)
        }
    }

    // MARK: - The notch

    private func updateNeighbours(_ all: [CGWin]) {
        var found: [Neighbour] = []
        let now = uptimeNs()
        for (display, panel) in panels {
            let strip = cgRect(fromAppKit: panel.frame)
            let near = Notch.neighbours(in: all, strip: strip, level: panel.level.rawValue, ownPid: ownPid)
            found += near
            // Keep the last closed-island cap while the island is expanded.
            if near.contains(where: \.closed) || near.isEmpty {
                caps[display] = Notch.iconLimit(strip: strip, neighbours: near)
            }
            // Stay under same-level neighbours; at most one repair every 2 s,
            // and none on a full-screen Space or while a Space change settles
            // (ordering these panels then can leave them on one desktop).
            for (what, p) in [("strip", panel), ("cover", covers[display])] {
                guard let p, now &- lastRepair > 2_000_000_000, p.isVisible, !hiddenForFullScreen.contains(display),
                      now &- spaceChangedAt > 1_000_000_000 else { continue }
                let ours = CGWindowID(p.windowNumber)
                if let ourIndex = all.firstIndex(where: { $0.id == ours }),
                   let island = near.first(where: { n in n.win.layer == p.level.rawValue
                       && (all.firstIndex(where: { $0.id == n.win.id }) ?? 0) > ourIndex }) {
                    p.order(.below, relativeTo: Int(island.win.id))
                    lastRepair = now
                    repairs += 1
                    Log.info("notch", "moved the \(what) below \(island.win.owner) #\(island.win.id)")
                }
            }
        }
        let before = Notch.describe(neighbours), after = Notch.describe(found)
        if before != after {
            Log.info("notch", "neighbours: \(after.isEmpty ? "none" : after); icon limit \(caps.map { "\($0.key): \(Int($0.value))" }.joined(separator: ", "))")
        }
        neighbours = found
    }

    // MARK: - Panels and drawing

    private func buildPanels() {
        tooltip.hide()
        panels.values.forEach { $0.orderOut(nil) }
        covers.values.forEach { $0.orderOut(nil) }
        panels = [:]
        views = [:]
        covers = [:]
        coverArea = [:]
        // Measured on the old arrangement: a display that moved would get a
        // cover sized from another position.
        menuEnd = [:]
        menuOwner = nil
        hiddenForFullScreen = []
        for screen in NSScreen.screens {
            guard let id = displayID(of: screen) else { continue }
            let frame: NSRect
            var rightArea: NSRect?
            let notch = screen.safeAreaInsets.top
            if notch > 0 {
                let width = screen.auxiliaryTopLeftArea?.width ?? (screen.frame.width / 2 - 90)
                frame = NSRect(x: screen.frame.minX, y: screen.frame.maxY - notch, width: width, height: notch)
                if let right = screen.auxiliaryTopRightArea {
                    rightArea = NSRect(x: screen.frame.maxX - right.width, y: frame.minY, width: right.width, height: notch)
                }
            } else {
                // No notch: the bar sits in the empty middle of the menu bar,
                // as wide as on the MacBook (at most 30% of the display), and
                // covers nothing, so the menus stay where they are.
                guard Setting.allDisplays.isOn, hasMenuBar(screen) else { continue }
                let height = menuBarHeight(screen)
                let notched = NSScreen.screens.compactMap { $0.safeAreaInsets.top > 0 ? $0.auxiliaryTopLeftArea?.width : nil }.first
                let width = min(notched ?? 594, (screen.frame.width * 0.3).rounded())
                frame = NSRect(x: (screen.frame.midX - width / 2).rounded(), y: screen.frame.maxY - height, width: width, height: height)
            }
            let panel = blackPanel(frame)
            panel.acceptsMouseMovedEvents = true
            let view = StripView(frame: NSRect(origin: .zero, size: frame.size), display: id)
            view.delegate = self
            panel.contentView = view
            panel.setFrame(frame, display: false)
            panels[id] = panel
            views[id] = view
            Log.info("panel", "display \(id): strip \(cgRect(fromAppKit: frame)) at level \(stripLevel.rawValue), \(orderIn(panel, display: id))")
            if let area = rightArea {
                let cover = blackPanel(NSRect(x: area.minX, y: area.minY, width: 1, height: area.height))
                cover.contentView = NSView()
                // On screen from the start, transparent while off: ordered in
                // and out on app switches it could end up on one desktop, like
                // the strip (applyFullScreen).
                setShown(cover, false)
                covers[id] = cover
                coverArea[id] = area
                Log.info("cover", "display \(id): ready, transparent, \(orderIn(cover, display: id))")
            }
            if let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() {
                displayUUID[id] = CFUUIDCreateString(nil, uuid) as String
            }
        }
        lastSignature = ""
        overflowed = [:]
        if revealed { panels.values.forEach { setShown($0, false) } }
        updateCovers()
        checkMenuBar()
    }

    /// A display without a notch has a menu bar when every display gets its
    /// own (separate Spaces), or when it is the main one.
    private func hasMenuBar(_ screen: NSScreen) -> Bool {
        NSScreen.screensHaveSeparateSpaces || screen == NSScreen.screens.first
    }

    private func menuBarHeight(_ screen: NSScreen) -> CGFloat {
        let height = screen.frame.maxY - screen.visibleFrame.maxY
        return height >= 20 && height <= 50 ? height : 24
    }

    // MARK: - Showing the menu bar

    /// ⌥⌘ held for 0.45 s with no other key fades the bar out, so the menus
    /// under it show and take clicks, until either key is let go. A key
    /// pressed during the hold (⌥⌘→ to change tabs, say) makes it a shortcut:
    /// no fade until both are let go, and a fade already on ends. Needs
    /// Accessibility, like every key monitor.
    private func startRevealWatch() {
        let handler: (NSEvent) -> Void = { [weak self] event in self?.modifiersChanged(event.modifierFlags) }
        if let monitor = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: handler) { flagMonitors.append(monitor) }
        if let monitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged, handler: { handler($0); return $0 }) { flagMonitors.append(monitor) }
    }

    private static let revealKeys: NSEvent.ModifierFlags = [.command, .option]

    private func modifiersChanged(_ flags: NSEvent.ModifierFlags) {
        let held = flags.intersection([.command, .option, .control, .shift]) == Controller.revealKeys
        if held {
            guard !revealByKeys, revealWork == nil, !keyDuringHold else { return }
            watchKeys(true)
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.revealWork = nil
                guard !self.keyDuringHold,
                      NSEvent.modifierFlags.intersection([.command, .option, .control, .shift]) == Controller.revealKeys else { return }
                self.revealByKeys = true
                Log.debug("reveal", "⌥⌘ held: the bar steps aside")
                self.applyReveal()
            }
            revealWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: work)
        } else {
            revealWork?.cancel()
            revealWork = nil
            if flags.intersection([.command, .option]).isEmpty {
                keyDuringHold = false
                watchKeys(false)
            }
            guard revealByKeys else { return }
            revealByKeys = false
            applyReveal()
        }
    }

    private func watchKeys(_ on: Bool) {
        if on {
            guard keyMonitors.isEmpty else { return }
            let handler: (NSEvent) -> Void = { [weak self] _ in self?.keyPressedDuringHold() }
            if let m = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: handler) { keyMonitors.append(m) }
            if let m = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { handler($0); return $0 }) { keyMonitors.append(m) }
        } else {
            keyMonitors.forEach(NSEvent.removeMonitor)
            keyMonitors = []
        }
    }

    private func keyPressedDuringHold() {
        guard !NSEvent.modifierFlags.intersection([.command, .option]).isEmpty else { watchKeys(false); return }
        keyDuringHold = true
        revealWork?.cancel()
        revealWork = nil
        guard revealByKeys else { return }
        revealByKeys = false
        Log.debug("reveal", "a key was pressed with ⌥⌘: the bar is back")
        applyReveal()
    }

    /// A click on the bar's empty part: the menus show, the same as holding
    /// ⌥⌘, until a menu opens and closes or the pointer leaves the menu bar.
    func emptyClicked(in view: StripView) {
        guard !revealed else { return }
        revealByClick = true
        Log.debug("reveal", "a click on the empty bar: the menus show")
        applyReveal()
        let display = view.display
        clickRevealTimer?.invalidate()
        clickRevealTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] timer in
            guard let self, self.revealByClick else { timer.invalidate(); return }
            // An open menu ends it when it closes (`.menuClosed`).
            if self.revealByMenu { return }
            guard let panel = self.panels[display],
                  let screen = NSScreen.screens.first(where: { displayID(of: $0) == display }) else { self.endClickReveal(); return }
            let band = NSRect(x: screen.frame.minX, y: panel.frame.minY - 2, width: screen.frame.width, height: panel.frame.height + 4)
            if !band.contains(NSEvent.mouseLocation) { self.endClickReveal() }
        }
    }

    private func endClickReveal() {
        clickRevealTimer?.invalidate()
        clickRevealTimer = nil
        guard revealByClick else { return }
        revealByClick = false
        applyReveal()
    }

    /// Fades the strips (and the covers) out while the menus should show,
    /// and back in after. They stay ordered in, as on full-screen Spaces.
    private func applyReveal() {
        let hide = revealed
        for (display, panel) in panels {
            let shown = !hide && !hiddenForFullScreen.contains(display)
            panel.ignoresMouseEvents = !shown
            let alpha: CGFloat = shown ? 1 : 0
            guard panel.alphaValue != alpha else { continue }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.12
                panel.animator().alphaValue = alpha
            }
        }
        updateCovers()
        if hide {
            showWork?.cancel()
            hoveredID = nil
            hoveredTarget = nil
            hideTooltip(now: true)
        } else {
            views.values.forEach { $0.followPointer() }
        }
        writeState()
    }

    /// A borderless black panel on the strip's level, on every Space.
    private func blackPanel(_ frame: NSRect) -> StripPanel {
        let panel = StripPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = stripLevel
        panel.backgroundColor = .black
        panel.isOpaque = true
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isExcludedFromWindowsMenu = true
        // Without .fullScreenAuxiliary, but a panel at this level still
        // shows on full-screen Spaces: `applyFullScreen` hides it.
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        return panel
    }

    /// Puts a strip or cover on screen under a notch island that is already
    /// there (at the same level, found from the display's strip), otherwise
    /// on top of its level.
    private func orderIn(_ panel: StripPanel, display: CGDirectDisplayID) -> String {
        let strip = cgRect(fromAppKit: panels[display]?.frame ?? panel.frame)
        if let island = Notch.neighbours(in: lastList, strip: strip, level: stripLevel.rawValue, ownPid: ownPid)
            .first(where: { $0.win.layer == stripLevel.rawValue }) {
            panel.order(.below, relativeTo: Int(island.win.id))
            return "under \(island.win.owner) #\(island.win.id)"
        }
        panel.orderFrontRegardless()
        return "on top"
    }

    /// A full-screen app gets the whole screen: the strip leaves a display
    /// while it shows a full-screen app's Space, and comes back with the
    /// desktop. Each window list says which displays those are. The strip
    /// stays ordered in and only turns transparent and click-through: ordered
    /// out there and back in as the Space ended, it stayed on one desktop
    /// only (T27).
    private func applyFullScreen(_ fullScreen: Set<String>) {
        var cameBack = false
        for (display, panel) in panels {
            let hide = fullScreen.contains("Main") || displayUUID[display].map { fullScreen.contains($0) } == true
            guard hide != hiddenForFullScreen.contains(display) else { continue }
            setShown(panel, !hide && !revealed)
            if hide {
                hiddenForFullScreen.insert(display)
                if let id = tooltip.windowID, views[display]?.slots.contains(where: { $0.info.id == id }) == true {
                    hoveredID = nil
                    hoveredTarget = nil
                    hideTooltip(now: true)
                }
                Log.info("panel", "display \(display): hidden, a full-screen app is showing")
            } else {
                hiddenForFullScreen.remove(display)
                cameBack = true
                Log.info("panel", "display \(display): back")
            }
            updateCovers()
            writeState()
        }
        // The end of full screen is when the panels have dropped off the other
        // desktops before, so check once the Space change has settled.
        if cameBack {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.keepOnEveryDesktop("the end of full screen")
            }
        }
    }

    /// Hides or shows a strip or cover without ordering it out: ordering
    /// these panels back in can leave them on one desktop (applyFullScreen).
    private func setShown(_ panel: StripPanel, _ shown: Bool) {
        panel.alphaValue = shown ? 1 : 0
        panel.ignoresMouseEvents = !shown
    }

    // MARK: - Every desktop

    /// The strip and the cover belong on every desktop (`.canJoinAllSpaces`).
    /// Once both ended up on one desktop only, so the bar was missing on the
    /// others, while AppKit still had the behaviour set and the window
    /// server's sticky flag still read on. Setting the behaviour again didn't
    /// bring them back; new panels did. So when a shown panel is missing from
    /// a window list, or a full-screen app has just ended, this asks which
    /// desktops they are on (about 0.3 ms) and, if not all of them, rebuilds
    /// the panels once a Space change has settled (a panel ordered in
    /// mid-change may end up on one desktop again). Rebuilds are at least 3 s
    /// apart, and one that didn't last a minute doubles that gap (up to
    /// 5 min), so a cause that keeps coming back can't make the bar flicker.
    private func keepOnEveryDesktop(_ reason: String) {
        let state = SpaceState.now()
        var stuck: [String] = []
        for (display, strip) in panels where !hiddenForFullScreen.contains(display) {
            guard let desktops = state.desktops["Main"] ?? displayUUID[display].flatMap({ state.desktops[$0] }),
                  desktops.count > 1 else { continue }
            for (what, panel) in [("strip", strip), ("cover", covers[display])] {
                guard let panel, panel.isVisible else { continue }
                let on = SpaceState.spaces(of: CGWindowID(panel.windowNumber))
                if !on.isEmpty, !desktops.isSubset(of: on) {
                    stuck.append("display \(display): the \(what) was on \(spaceList(on)) only, not all \(desktops.count) desktops")
                }
            }
        }
        guard !stuck.isEmpty else {
            Log.debug("panel", "on every desktop (checked at \(reason))")
            return
        }
        let now = uptimeNs()
        let ready = max(spaceChangedAt &+ 1_000_000_000, lastDesktopRepair &+ desktopRepairGap)
        if ready > now {
            guard !desktopRepairPending else { return }
            desktopRepairPending = true
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(ready - now) / 1e9) { [weak self] in
                self?.desktopRepairPending = false
                self?.keepOnEveryDesktop(reason)
            }
            return
        }
        let lastedAMinute = lastDesktopRepair == 0 || now &- lastDesktopRepair >= 60_000_000_000
        desktopRepairGap = lastedAMinute ? 3_000_000_000 : min(desktopRepairGap * 2, 300_000_000_000)
        lastDesktopRepair = now
        desktopRepairs += 1
        Log.info("panel", stuck.joined(separator: "; ") + " (seen at \(reason)); rebuilt the panels")
        buildPanels()
        refresh("every desktop")
    }

    private func spaceList(_ spaces: Set<UInt64>) -> String {
        (spaces.count == 1 ? "Space " : "Spaces ") + spaces.sorted().map(String.init).joined(separator: ", ")
    }

    /// A shown strip or cover missing from the on-screen list may have
    /// dropped off this desktop, so this checks the desktops themselves, at
    /// most every 2 s. The list can also predate a panel just ordered in; then
    /// the check finds it on every desktop and changes nothing.
    private func checkShown(_ list: [CGWin]) {
        let now = uptimeNs()
        guard now &- lastDesktopCheck > 2_000_000_000 else { return }
        let listed = Set(list.map(\.id))
        let missing = panels.contains { display, strip in
            !hiddenForFullScreen.contains(display) && [strip, covers[display]].contains { panel in
                guard let panel, panel.isVisible, panel.alphaValue > 0 else { return false }
                return !listed.contains(CGWindowID(panel.windowNumber))
            }
        }
        guard missing else { return }
        lastDesktopCheck = now
        keepOnEveryDesktop("a window list without it")
    }

    /// For the tests only, and only with `defaults write dev.windowstrip
    /// testHooks -bool true`: clears the strip's and the cover's "every
    /// Space" flag, which leaves them on this desktop only, so T28 can check
    /// that they come back on the others.
    @objc private func testDropEveryDesktop() {
        guard UserDefaults.standard.bool(forKey: "testHooks") else { return }
        for (display, strip) in panels {
            for panel in [strip, covers[display]].compactMap({ $0 }) where panel.isVisible {
                dropOwnWindowSticky(CGWindowID(panel.windowNumber))
            }
        }
        Log.info("test", "cleared the every-desktop flag of the strip and the cover")
    }

    // MARK: - Menus right of the notch

    /// Asks where the frontmost app's menus end. When they spill right of
    /// the notch, a cover hides them up to there. When a newly front app's
    /// menus can't be read (it isn't answering yet, or its menu bar is on a
    /// display without a cover), the cover goes off rather than keep another
    /// app's width. An accessory app has no menus of its own: the menu bar
    /// keeps the last app's, so the cover stays.
    private func checkMenuBar() {
        guard !covers.isEmpty, let app = NSWorkspace.shared.frontmostApplication,
              app.activationPolicy == .regular, app.processIdentifier != ownPid else { return }
        let pid = app.processIdentifier
        axWorker.lastMenuFrame(of: pid) { [weak self] frame in
            guard let self, NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
            var ends = self.menuOwner == pid ? self.menuEnd : [:]
            var note = "pid \(pid): menus not readable yet, cover off"
            let displays = NSScreen.screens.compactMap(displayID(of:))
            if let frame, let source = displays.first(where: { CGDisplayBounds($0).contains(CGPoint(x: frame.midX, y: frame.midY)) }) {
                // Every display's menu bar shows the same menus at the same
                // place: AX describes the one on the active display.
                let offset = frame.maxX - CGDisplayBounds(source).minX
                for display in self.covers.keys { ends[display] = CGDisplayBounds(display).minX + offset }
                self.menuOwner = pid
                note = "pid \(pid): menus end \(Int(offset)) pt from a display's left edge"
            }
            guard ends != self.menuEnd else { return }
            self.menuEnd = ends
            Log.debug("cover", note)
            self.updateCovers()
        }
    }

    private func updateCovers() {
        for (display, cover) in covers {
            guard let area = coverArea[display] else { continue }
            let width = min(area.width, max(0, (menuEnd[display] ?? 0) + 6 - area.minX))
            if width < 1 || hiddenForFullScreen.contains(display) || revealed {
                if cover.alphaValue > 0 {
                    setShown(cover, false)
                    Log.info("cover", "display \(display): off")
                }
                continue
            }
            let frame = NSRect(x: area.minX, y: area.minY, width: width, height: area.height)
            if cover.frame != frame { cover.setFrame(frame, display: true) }
            if cover.alphaValue == 0 || !cover.isVisible {
                setShown(cover, true)
                // Only if something took it off screen.
                let how = cover.isVisible ? "" : ", " + orderIn(cover, display: display)
                Log.info("cover", "display \(display): covering the menus right of the notch, x \(Int(area.minX))…\(Int(area.minX + width))\(how)")
            }
        }
    }

    /// Lays out each display's icons. Browser windows show one icon per
    /// site, up to 8, in a pill as wide as its sites. When they don't fit, in
    /// this order: app icons lose some padding (30 to 24 pt; the icons keep
    /// 20 pt); browser pills are cut to the same number of places together;
    /// minimised and hidden windows move to the "+N" list; and whatever
    /// still doesn't fit moves to the list from the end.
    ///
    /// While the pointer is on a bar, nothing there moves under it (`hold`).
    private func render(_ ordered: [WinInfo], front: CGWindowID?) {
        let now = uptimeNs()
        for (display, view) in views {
            let windows = ordered.filter { $0.display == display }
            let limit = caps[display] ?? view.bounds.width
            let tabs = windows.map { w -> TabIcons? in
                guard w.parked == nil, Setting.siteIcons.isOn, let t = tabIcons[w.id], !t.isEmpty else { return nil }
                return t
            }
            let places = tabs.map { $0.map { min($0.groups.count, maxTabIcons) } ?? 0 }
            var sets = windows.indices.map { iconSet(for: windows[$0], tabs: tabs[$0], places: places[$0]) }
            var included = Array(windows.indices)
            var slot = slotWidth
            func width(_ i: Int) -> CGFloat { sets[i].places > 1 ? tabSlotWidth(sets[i].places) : slot }
            func needed(chip: Bool) -> CGFloat {
                var x = leadingInset
                var previous: pid_t?
                for i in included {
                    if let p = previous, p != windows[i].pid { x += groupGap }
                    x += width(i)
                    previous = windows[i].pid
                }
                return x + (chip ? overflowGap + overflowWidth : 0)
            }
            neededWidth[display] = needed(chip: false)
            if needed(chip: false) > limit + 0.5, !windows.isEmpty {
                slot = minSlotWidth
                var cap = places.max() ?? 0
                while needed(chip: false) > limit + 0.5, cap > 1 {
                    cap -= 1
                    for i in windows.indices where places[i] > cap {
                        sets[i] = iconSet(for: windows[i], tabs: tabs[i], places: cap)
                    }
                }
                if needed(chip: false) > limit + 0.5 { included.removeAll { windows[$0].parked != nil } }
                if needed(chip: included.count < windows.count) > limit + 0.5 {
                    while !included.isEmpty, needed(chip: true) > limit + 0.5 { included.removeLast() }
                }
            }
            var x = leadingInset
            var previous: pid_t?
            var slots: [Slot] = []
            for i in included {
                let w = windows[i]
                if let p = previous, p != w.pid { x += groupGap }
                let wide = width(i)
                slots.append(Slot(info: w, frame: NSRect(x: x, y: 0, width: wide, height: view.bounds.height),
                                  icons: sets[i].icons, tabs: sets[i].tabs, moreTabs: sets[i].more, places: sets[i].places,
                                  iconKey: sets[i].key))
                x += wide
                previous = w.pid
            }
            let left = windows.indices.filter { !included.contains($0) }.map { windows[$0] }
            var chip = left.isEmpty ? nil : (count: left.count, frame: NSRect(x: x + overflowGap, y: 0, width: overflowWidth, height: view.bounds.height))
            let slide = slides[display] ?? 0
            if slide == 0, now > noHoldUntil, now &- spaceChangedAt > 1_500_000_000, pointerIsOn(view),
               let held = hold(slots, over: view.slots) {
                if !holding.contains(display) { Log.debug("render", "display \(display): the pointer is on the bar, changes that move icons wait") }
                holding.insert(display)
                slots = held
                chip = view.overflow
            } else {
                holding.remove(display)
                if left.count != overflowed[display]?.count ?? 0 {
                    Log.info("render", "display \(display): \(left.count) windows don't fit and are in the + list")
                }
                overflowed[display] = left
            }
            if view.update(slots: slots, front: front, overflow: chip, slide: slide) {
                Log.debug("render", "display \(display): desktop switch, icons slide \(slide == 1 ? "left" : "right")")
            }
        }
        if let id = hoveredID, !ordered.contains(where: { $0.id == id }) { hideTooltip(now: true) }
    }

    /// The pointer is on this display's bar (and the bar is showing).
    private func pointerIsOn(_ view: StripView) -> Bool {
        guard let window = view.window, window.alphaValue > 0, !window.ignoresMouseEvents else { return false }
        return window.frame.contains(NSEvent.mouseLocation)
    }

    /// When `new` would move an icon of `old`, the old layout with the new
    /// contents where they fit in place: a window that closed leaves a gap,
    /// a new one waits, a pill that would change width keeps its old icons.
    /// Nil when nothing moves, so the new layout can show at once.
    private func hold(_ new: [Slot], over old: [Slot]) -> [Slot]? {
        guard !old.isEmpty else { return nil }
        let oldFrames = Dictionary(old.map { ($0.info.id, $0.frame) }, uniquingKeysWith: { a, _ in a })
        let byID = Dictionary(new.map { ($0.info.id, $0) }, uniquingKeysWith: { a, _ in a })
        let moves = new.contains { oldFrames[$0.info.id] != $0.frame } || old.contains { byID[$0.info.id] == nil }
        guard moves else { return nil }
        return old.compactMap { o in
            guard let n = byID[o.info.id] else { return nil }
            let fits = n.frame.width == o.frame.width
            let source = fits ? n : o
            return Slot(info: n.info, frame: o.frame, icons: source.icons, tabs: source.tabs, moreTabs: source.moreTabs,
                        places: source.places, iconKey: source.iconKey)
        }
    }

    /// The pointer left a bar that holds an older layout: the newer one
    /// shows 0.3 s later, if it hasn't come back.
    func pointerLeft(_ view: StripView) {
        guard !holding.isEmpty else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.releaseHeldLayout() }
    }

    private func releaseHeldLayout() {
        guard !holding.isEmpty, !views.contains(where: { holding.contains($0.key) && pointerIsOn($0.value) }) else { return }
        lastSignature = ""
        Activity.run("apply(release)") { applyList("release") }
    }

    private struct IconSet {
        var icons: [NSImage]
        var tabs: [TabRef]
        /// Tabs no icon stands for, shown as "+5".
        var more: Int
        /// The pill's places; 0 for an app icon.
        var places: Int
        var key: String
    }

    /// A browser window's site icons in a pill of `places` places: every
    /// site when they fit, else the first sites in tab order (the active
    /// tab's always among them) and a "+5" in the last place. With one
    /// place, the active tab's site alone. Anything else gets its window's
    /// icon.
    private func iconSet(for w: WinInfo, tabs t: TabIcons?, places: Int) -> IconSet {
        guard let t, places > 0 else {
            let document = facts[w.id]?.document
            return IconSet(icons: [windowIcon(for: w, document: document)], tabs: [], more: 0, places: 0, key: "app:" + (document ?? ""))
        }
        let groups = t.groups
        var shown = Array(groups.indices)
        if groups.count > places {
            shown = Array(groups.indices.prefix(max(1, places - 1)))
            if let a = groups.firstIndex(where: \.active), !shown.contains(a) {
                shown[shown.count - 1] = a
            }
        }
        let more = places > 1 && groups.count > places ? t.tabs.count - shown.reduce(0) { $0 + groups[$1].tabs.count } : 0
        let key = "tabs:" + shown.map { i -> String in
            let g = groups[i]
            return "\(g.icon?.id ?? 0)x\(g.tabs.count)@\(g.target)\(g.active ? "*" : "")"
        }.joined(separator: ",") + "+\(more)/\(places)"
        return IconSet(icons: shown.map { groups[$0].icon?.image ?? icon(for: w) },
                       tabs: shown.map { TabRef(index: groups[$0].target, active: groups[$0].active, count: groups[$0].tabs.count) },
                       more: more, places: places, key: key)
    }

    /// The icon of the file or folder a window shows, with its app's icon
    /// as a small badge, as the Dock draws a minimised document; else the
    /// app's icon.
    private func windowIcon(for w: WinInfo, document: String?) -> NSImage {
        guard let document else { return icon(for: w) }
        let key = w.appKey + "|" + document
        if let cached = documentIcons[key] { return cached }
        let file = NSWorkspace.shared.icon(forFile: document)
        let app = icon(for: w)
        let image = NSImage(size: NSSize(width: iconSize, height: iconSize), flipped: false) { rect in
            file.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
            app.draw(in: NSRect(x: rect.maxX - 10, y: rect.minY, width: 10, height: 10), from: .zero, operation: .sourceOver, fraction: 1)
            return true
        }
        if documentIcons.count > 64 { documentIcons = [:] }
        documentIcons[key] = image
        return image
    }

    private func icon(for w: WinInfo) -> NSImage {
        if let cached = icons[w.appKey] { return cached }
        let own = NSRunningApplication(processIdentifier: w.pid)?.icon
        let source = own ?? NSImage(named: NSImage.applicationIconName)!
        let image = NSImage(size: NSSize(width: iconSize, height: iconSize))
        if let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(iconSize * 2), pixelsHigh: Int(iconSize * 2),
                                      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) {
            rep.size = NSSize(width: iconSize, height: iconSize)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            NSGraphicsContext.current?.imageInterpolation = .high
            source.draw(in: NSRect(x: 0, y: 0, width: iconSize, height: iconSize))
            NSGraphicsContext.restoreGraphicsState()
            image.addRepresentation(rep)
        }
        if own != nil { icons[w.appKey] = image }   // else ask again next time
        return image
    }

    // MARK: - Browser tabs

    /// A window title changed: the tab matching compares titles, and for a
    /// browser the tabs may have changed too.
    private func titleChanged(_ pid: pid_t, window: CGWindowID, title: String?) {
        if facts[window] != nil { facts[window]?.title = title }
        guard let bundleID = appInfo[pid]?.bundleID, Browsers.chromium[bundleID] != nil else { return }
        let onStrip: (Slot) -> Bool = window != 0 ? { $0.info.id == window } : { $0.info.pid == pid }
        guard views.contains(where: { showing($0.key) && $0.value.slots.contains(where: onStrip) }) else {
            // On another Space, minimised, or on a strip that isn't showing:
            // read when it shows up.
            if window != 0 { tabStale.insert(window); tabAttempts[window] = nil }
            return
        }
        // A page whose title ticks (a timer, a call's length) would mean a
        // read every half second: after three reads in a row that changed
        // nothing, one every 15 s will do until one changes something.
        if let r = tabReads[pid], r.unchanged >= 3, msSince(r.last) < 15_000 { return }
        readTabs(pid, bundleID)
    }

    /// A strip that is on screen; tab reads for anything else wait.
    private func showing(_ display: CGDirectDisplayID) -> Bool {
        pollTimer != nil && views[display] != nil && !hiddenForFullScreen.contains(display)
    }

    /// Tabs can change without a title change (a background tab loads), so
    /// browsers with windows on the bar are read again every 16 s.
    private func readShownBrowsers() {
        let pids = Set(views.filter { showing($0.key) }.values.flatMap { $0.slots.map(\.info.pid) })
        for pid in pids where msSince(tabReads[pid]?.last ?? 0) >= 15_000 {
            if let bundleID = appInfo[pid]?.bundleID, Browsers.chromium[bundleID] != nil { readTabs(pid, bundleID, after: 0) }
        }
    }

    /// Reads a browser's tabs `after` seconds from now: at most every 0.5 s,
    /// one read at a time, and changes during a read get one more after it.
    private func readTabs(_ pid: pid_t, _ bundleID: String, after delay: Double = 0.15) {
        var r = tabReads[pid] ?? TabReads()
        if r.running { r.again = true; tabReads[pid] = r; return }
        guard !r.planned else { return }
        r.planned = true
        tabReads[pid] = r
        let wait = max(delay, 0.5 - msSince(r.last) / 1000)
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self, var r = self.tabReads[pid] else { return }
            r.planned = false
            r.running = true
            r.last = uptimeNs()
            self.tabReads[pid] = r
            self.tabReader.read(pid: pid, bundleID: bundleID) { [weak self] result in
                guard let self, var r = self.tabReads[pid] else { return }
                r.running = false
                let again = r.again
                r.again = false
                self.tabReads[pid] = r
                switch result {
                case .windows(let windows):
                    let changed = self.applyTabs(windows, pid: pid)
                    self.tabReads[pid]?.unchanged = changed > 0 ? 0 : r.unchanged + 1
                case .denied: self.dropTabIcons(of: pid)
                case .failed: break
                }
                if again { self.readTabs(pid, bundleID, after: 0) }
            }
        }
    }

    /// Matches the browser's windows to its windows on screen by frame (the
    /// title breaks a tie) and keeps each one's icons.
    @discardableResult
    private func applyTabs(_ windows: [(window: BrowserWindow, icons: TabIcons)], pid: pid_t) -> Int {
        let open = windows.filter { !$0.window.minimized }
        func near(_ a: CGRect, _ b: CGRect) -> Bool {
            abs(a.minX - b.minX) <= 2 && abs(a.minY - b.minY) <= 2 && abs(a.width - b.width) <= 2 && abs(a.height - b.height) <= 2
        }
        var matched = 0, changed = 0
        for cg in lastList where cg.pid == pid && cg.layer == 0 {
            var matches = open.filter { near($0.window.bounds, cg.frame) }
            if matches.count != 1, let title = facts[cg.id]?.title, !title.isEmpty {
                // Windows of the same size (two filling the screen on
                // different desktops), or none at that size: the title tells
                // them apart. The window's title is its active tab's, often
                // with the browser's name after it ("Inbox - Helium").
                let pool = matches.isEmpty ? open : matches
                matches = pool.filter { w in
                    let name = w.window.name
                    return !name.isEmpty && (title == name || title.hasPrefix(name + " - "))
                }
            }
            guard matches.count == 1 else { continue }
            matched += 1
            tabTried.insert(cg.id)
            tabStale.remove(cg.id)
            tabAttempts[cg.id] = nil
            let icons = matches[0].icons
            // Titles alone (a page that ticks) are kept for the tooltip
            // without counting as a change.
            if tabIcons[cg.id]?.key != icons.key { changed += 1 }
            tabIcons[cg.id] = icons
        }
        Log.debug("tabs", "pid \(pid): \(matched) windows on screen matched, \(changed) changed")
        if matched == 0, !open.isEmpty {
            // Positions only: why no window matched.
            func box(_ r: CGRect) -> String { "\(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))x\(Int(r.height))" }
            let screen = lastList.filter { $0.pid == pid && $0.layer == 0 }.map { box($0.frame) }
            Log.debug("tabs", "pid \(pid): no match; on screen \(screen), the browser's windows \(open.map { box($0.window.bounds) })")
        }
        if changed > 0 {
            lastSignature = ""
            Activity.run("apply(tabs)") { applyList("tabs") }
        }
        return changed
    }

    /// Reading tabs isn't allowed: back to the app icon.
    private func dropTabIcons(of pid: pid_t) {
        let ids = Set(lastList.filter { $0.pid == pid }.map(\.id))
        guard tabIcons.keys.contains(where: ids.contains) else { return }
        tabIcons = tabIcons.filter { !ids.contains($0.key) }
        lastSignature = ""
        Activity.run("apply(tabs)") { applyList("tabs") }
    }

    // MARK: - Hover and tooltip

    /// The first tooltip waits 0.3 s for the pointer to rest, so passing over
    /// the bar doesn't flash labels over the windows below; moving on from
    /// one icon to the next shows the next at once. A window picture is
    /// asked for straight away, so it is usually there when the tooltip is.
    func hoverChanged(to target: Target?, in view: StripView) {
        showWork?.cancel()
        showWork = nil
        hoveredTarget = target
        guard let target, !revealed else {
            hoveredID = nil
            hideTooltip(now: false)
            return
        }
        hideWork?.cancel()
        minute.hovers += 1
        var slot: Slot?
        if case .window(let id, _) = target, let s = view.slot(id) {
            slot = s
            hoveredID = id
            if s.info.parked == nil, let size = previewSize(for: s) {
                let scale = view.window?.backingScaleFactor ?? 2
                previewer.capture(id, size: size, scale: scale) { [weak self] image in
                    self?.tooltip.setPreview(image, for: .window(id, part: nil))
                }
            }
        } else {
            hoveredID = nil
        }
        if tooltip.isVisible || msSince(tooltip.hiddenAt) < 500 {
            showTooltip(target, in: view)
        } else {
            let work = DispatchWorkItem { [weak self, weak view] in
                guard let self, let view, self.hoveredTarget == target else { return }
                self.showTooltip(target, in: view)
            }
            showWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
        }
        guard let slot else { return }
        Log.debug("hover", "#\(slot.info.id) \(slot.info.appName)")
        let id = slot.info.id
        let cached = facts[id]?.title
        axWorker.title(of: id, pid: slot.info.pid) { [weak self, weak view] title in
            guard let self, let view, self.hoveredID == id, title != cached else { return }
            self.facts[id]?.title = title
            if let current = self.hoveredTarget, self.tooltip.target == current { self.showTooltip(current, in: view) }
        }
    }

    private func showTooltip(_ target: Target, in view: StripView) {
        guard let window = view.window, !revealed else { return }
        switch target {
        case .overflow:
            guard let o = view.overflow else { return }
            let anchor = window.convertToScreen(view.convert(o.frame, to: nil))
            tooltip.show(o.count == 1 ? "1 more window" : "\(o.count) more windows", for: target, below: anchor, preview: nil, image: nil, icon: nil)
        case .window(let id, let part):
            guard let slot = view.slot(id) else { return }
            // Under the hovered site icon in a browser pill, else under the slot.
            var rect = slot.frame
            if slot.hasParts, let part, part < slot.partRects.count {
                let r = slot.partRects[part]
                rect = NSRect(x: r.minX - 3, y: slot.frame.minY, width: r.width + 6, height: slot.frame.height)
            }
            let anchor = window.convertToScreen(view.convert(rect, to: nil))
            let size = previewSize(for: slot)
            tooltip.show(label(for: slot, part: part, appName: !slot.isTabs), for: target, below: anchor, preview: size,
                         image: size == nil ? nil : previewer.cached(id), icon: icon(for: slot.info))
        }
        writeState()
    }

    /// "App · window title", or the hovered tab's title for a site icon,
    /// with "minimised" or "hidden" for a faded icon. The tooltip of a site
    /// icon leaves out the browser's name (`appName` false); VoiceOver
    /// keeps it.
    private func label(for slot: Slot, part: Int?, appName: Bool = true) -> String {
        let id = slot.info.id
        let name = slot.info.appName
        if let part, part == slot.morePart {
            let more = slot.moreTabs == 1 ? "1 more tab" : "\(slot.moreTabs) more tabs"
            return appName ? "\(name) · \(more)" : more
        }
        var title = facts[id]?.title
        if let part, part < slot.tabs.count, let t = tabIcons[id] {
            // One tab: its title. Several: the site and how many.
            let ref = slot.tabs[part]
            if ref.count > 1, let group = t.groups.first(where: { $0.tabs.contains(ref.index) }) {
                let site = t.entry(group.tabs[0])?.site
                title = site.map { "\($0) · \(group.tabs.count) tabs" } ?? "\(group.tabs.count) tabs"
            } else {
                title = t.entry(ref.index)?.title
            }
        }
        var text = (title ?? "").isEmpty || title == name ? name : "\(name) · \(title!)"
        if !appName, let title, !title.isEmpty { text = title }
        switch slot.info.parked {
        case .minimized?: text += " (minimised)"
        case .hidden?: text += " (hidden)"
        case nil: break
        }
        return text
    }

    /// The size of a window picture for this icon, or nil for none: none for
    /// browser windows (their site icons tell them apart), nor for a faded
    /// window without an earlier picture (a minimised one can't be taken).
    private func previewSize(for slot: Slot) -> NSSize? {
        guard Setting.previews.isOn, previewsAllowed, !slot.isTabs else { return nil }
        let id = slot.info.id
        if slot.info.parked != nil, previewer.cached(id) == nil { return nil }
        guard let frame = lastList.first(where: { $0.id == id })?.frame ?? parkedList.first(where: { $0.id == id })?.frame else { return nil }
        return Previewer.size(for: frame)
    }

    func accessibilityLabel(for slot: Slot, part: Int?) -> String { label(for: slot, part: part) }

    private func hideTooltip(now: Bool) {
        hideWork?.cancel()
        if now {
            tooltip.hide()
            writeState()
            return
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.hoveredTarget == nil else { return }
            self.tooltip.hide()
            self.writeState()
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: work)
    }

    // MARK: - Clicks

    /// The press brings the window forward at once; the tab switch a site
    /// icon asks for waits for the release (`released`), so dragging a pill
    /// by one of its icons doesn't change tabs.
    func clicked(_ slot: Slot, part: Int?, in view: StripView) {
        pendingTab = nil
        if let part, part == slot.morePart {
            showTabMenu(for: slot, in: view)
            return
        }
        if let part, part < slot.tabs.count, slot.info.parked == nil, let t = tabIcons[slot.info.id], let window = t.window,
           let group = t.groups.first(where: { $0.tabs.contains(slot.tabs[part].index) }) {
            // Another site's icon: its tab. The active tab's site, on the
            // front window: that site's next tab, round and round.
            var tab: Int?
            if !group.active {
                tab = group.target
            } else if slot.info.id == view.frontID, group.tabs.count > 1,
                      let active = t.tabs.first(where: \.active)?.tab, let i = group.tabs.firstIndex(of: active) {
                tab = group.tabs[(i + 1) % group.tabs.count]
            }
            if let tab { pendingTab = (slot.info.id, slot.info.pid, window, tab) }
        }
        bringForward(slot.info)
    }

    func released(_ slot: Slot, part: Int?, in view: StripView) {
        guard let p = pendingTab, p.id == slot.info.id else { return }
        pendingTab = nil
        tabReader.activate(pid: p.pid, window: p.window, tab: p.tab)
    }

    /// Brings one window to the front: from the Dock or a hidden app first,
    /// when it is faded.
    private func bringForward(_ w: WinInfo) {
        if let parked = w.parked {
            restore(w, parked)
            return
        }
        let start = uptimeNs()
        minute.clicks += 1
        optimistic = (w.id, start + 900_000_000)
        views.values.forEach { $0.setFront(w.id) }
        lastRaise = ["windowId": Int(w.id), "requestedAtUptimeNs": start, "result": "pending", "ms": 0.0]
        writeState()
        guard trusted else {
            NSRunningApplication(processIdentifier: w.pid)?.activate(options: [])
            promptForAccessibility()
            Log.info("raise", "#\(w.id) \(w.appName): no Accessibility, asked the app to activate")
            // If the app ignores that, the highlight must not stay on this icon.
            lastSignature = ""
            schedule("click", [0.95])
            return
        }
        clickSeq += 1
        let seq = clickSeq
        latestClick = (w, start, seq)
        axWorker.raise(w.id, pid: w.pid) { [weak self] outcome in
            guard let self else { return }
            guard let outcome else {
                Log.info("raise", "#\(w.id) \(w.appName): skipped, a newer raise was asked for before it started")
                return
            }
            Log.info("raise", "#\(w.id) \(w.appName): \(outcome.summary)")
            self.watchIfLate(w, seq: seq, outcome: outcome)
            guard seq == self.clickSeq else { return }
            self.verifyRaise(w, start: start, attempt: 1, seq: seq)
        }
    }

    /// A faded window: out of the Dock, or its app unhidden, then in front.
    private func restore(_ w: WinInfo, _ kind: Parked) {
        let start = uptimeNs()
        minute.clicks += 1
        optimistic = (w.id, start + 1_500_000_000)
        lastRaise = ["windowId": Int(w.id), "requestedAtUptimeNs": start, "result": "pending", "ms": 0.0]
        clickSeq += 1
        switch kind {
        case .minimized:
            axWorker.restore(w.id, pid: w.pid) { outcome in
                Log.info("raise", "#\(w.id) \(w.appName): \(outcome?.summary ?? "skipped, a newer click came first")")
            }
        case .hidden:
            NSRunningApplication(processIdentifier: w.pid)?.unhide()
            // Unhiding brings the app's windows back; then this one goes in front.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                axWorker.raise(w.id, pid: w.pid) { outcome in
                    Log.info("raise", "#\(w.id) \(w.appName): unhid, \(outcome?.summary ?? "skipped")")
                }
            }
        }
        schedule("restore", Controller.settleDelays + [1.0])
        requestParked("restore")
    }

    // MARK: - Menus

    /// The windows the bar has no room for, in a menu below the "+N" button.
    func overflowClicked(in view: StripView) {
        showWork?.cancel()
        hideTooltip(now: true)
        guard let o = view.overflow, let windows = overflowed[view.display], !windows.isEmpty else { return }
        let menu = NSMenu()
        menu.autoenablesItems = false
        for w in windows {
            let item = menuItem(menuTitle(for: w), #selector(menuBringForward(_:)), w)
            item.image = menuImage(icon(for: w))
            item.state = w.id == view.frontID ? .on : .off
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: o.frame.minX, y: -4), in: view)
        view.followPointer()
    }

    /// Right-click (or Control-click) on an icon: what can be done to that
    /// window and its app, then the bar's own settings. On the bar's empty
    /// part: the settings.
    func menuRequested(for slot: Slot?, part: Int?, in view: StripView) {
        showWork?.cancel()
        hideTooltip(now: true)
        let menu: NSMenu
        if let slot {
            let w = slot.info
            menu = NSMenu()
            menu.autoenablesItems = false
            let header = NSMenuItem(title: label(for: slot, part: part), action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            menu.addItem(.separator())
            switch w.parked {
            case .minimized?:
                menu.addItem(menuItem("Restore Window", #selector(menuBringForward(_:)), w))
                menu.addItem(menuItem("Close Window", #selector(menuClose(_:)), w))
            case .hidden?:
                menu.addItem(menuItem("Show \(w.appName)", #selector(menuBringForward(_:)), w))
            case nil:
                menu.addItem(menuItem("Bring to Front", #selector(menuBringForward(_:)), w))
                if Setting.siteIcons.isOn, let tabs = tabMenu(for: w) {
                    let item = NSMenuItem(title: "Tabs", action: nil, keyEquivalent: "")
                    item.submenu = tabs
                    menu.addItem(item)
                }
                menu.addItem(menuItem("Minimise Window", #selector(menuMinimize(_:)), w))
                menu.addItem(menuItem("Close Window", #selector(menuClose(_:)), w))
                menu.addItem(.separator())
                menu.addItem(menuItem("Hide \(w.appName)", #selector(menuHide(_:)), w))
            }
            menu.addItem(menuItem("Quit \(w.appName)", #selector(menuQuit(_:)), w))
            menu.addItem(.separator())
            let settings = NSMenuItem(title: "WindowStrip", action: nil, keyEquivalent: "")
            settings.submenu = settingsMenu()
            menu.addItem(settings)
        } else {
            menu = settingsMenu()
        }
        let pointer = view.window.map { view.convert($0.mouseLocationOutsideOfEventStream, from: nil) } ?? .zero
        menu.popUp(positioning: nil, at: NSPoint(x: pointer.x, y: -4), in: view)
        view.followPointer()
    }

    private func settingsMenu() -> NSMenu {
        let menu = NSMenu(title: "WindowStrip")
        menu.autoenablesItems = false
        for line in ["Hold ⌥⌘ to See the Menu Bar", "Or Click the Bar's Empty Part"] {
            let hint = NSMenuItem(title: line, action: nil, keyEquivalent: "")
            hint.isEnabled = false
            menu.addItem(hint)
        }
        menu.addItem(.separator())
        for setting in Setting.allCases {
            var title = setting.title
            if setting == .previews, !previewsAllowed { title += " (needs Screen Recording)" }
            let item = NSMenuItem(title: title, action: #selector(toggleSetting(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = setting.rawValue
            item.state = setting.isOn ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        for (title, action) in [("Open the Log", #selector(openLog)), ("Restart WindowStrip", #selector(restartSelf)), ("Quit WindowStrip", #selector(quitSelf))] {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        return menu
    }

    /// Every tab of a browser window, below its "+5", to switch to.
    private func showTabMenu(for slot: Slot, in view: StripView) {
        showWork?.cancel()
        hideTooltip(now: true)
        guard let menu = tabMenu(for: slot.info), let part = slot.morePart else { return }
        let rect = slot.partRects[part]
        menu.popUp(positioning: nil, at: NSPoint(x: rect.minX - 4, y: -4), in: view)
        view.followPointer()
    }

    /// A browser window's tabs in tab order, with their site icons and the
    /// active one ticked.
    private func tabMenu(for w: WinInfo) -> NSMenu? {
        guard let t = tabIcons[w.id], !t.tabs.isEmpty, let window = t.window else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        for e in t.tabs {
            var title = e.title.isEmpty ? (e.site ?? "Untitled") : e.title
            if title.count > 80 { title = String(title.prefix(79)) + "…" }
            let item = NSMenuItem(title: title, action: #selector(menuOpenTab(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = MenuTab(w, window: window, tab: e.tab, active: e.active)
            item.image = menuImage(e.icon?.image ?? icon(for: w))
            item.state = e.active ? .on : .off
            menu.addItem(item)
        }
        return menu
    }

    private final class MenuTab: NSObject {
        let info: WinInfo
        let window: NSAppleEventDescriptor
        let tab: Int
        let active: Bool
        init(_ info: WinInfo, window: NSAppleEventDescriptor, tab: Int, active: Bool) {
            self.info = info; self.window = window; self.tab = tab; self.active = active
        }
    }

    @objc private func menuOpenTab(_ item: NSMenuItem) {
        guard let m = item.representedObject as? MenuTab else { return }
        if !m.active { tabReader.activate(pid: m.info.pid, window: m.window, tab: m.tab) }
        views.values.forEach { $0.setFront(m.info.id) }
        bringForward(m.info)
    }

    /// Menu items draw their image at its own size: 16 pt.
    private func menuImage(_ image: NSImage) -> NSImage {
        let side: CGFloat = 16
        return NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
            return true
        }
    }

    private final class MenuWindow: NSObject {
        let info: WinInfo
        init(_ info: WinInfo) { self.info = info }
    }

    private func menuItem(_ title: String, _ action: Selector, _ w: WinInfo) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.representedObject = MenuWindow(w)
        return item
    }

    private func menuTitle(for w: WinInfo) -> String {
        let title = facts[w.id]?.title ?? ""
        var text = title.isEmpty || title == w.appName ? w.appName : "\(w.appName) · \(title)"
        if text.count > 80 { text = String(text.prefix(79)) + "…" }
        switch w.parked {
        case .minimized?: text += " (minimised)"
        case .hidden?: text += " (hidden)"
        case nil: break
        }
        return text
    }

    private func window(of item: NSMenuItem) -> WinInfo? { (item.representedObject as? MenuWindow)?.info }

    @objc private func menuBringForward(_ item: NSMenuItem) {
        guard let w = window(of: item) else { return }
        views.values.forEach { $0.setFront(w.id) }
        bringForward(w)
    }

    @objc private func menuClose(_ item: NSMenuItem) {
        guard let w = window(of: item) else { return }
        axWorker.close(w.id, pid: w.pid)
    }

    @objc private func menuMinimize(_ item: NSMenuItem) {
        guard let w = window(of: item) else { return }
        axWorker.minimize(w.id, pid: w.pid)
    }

    @objc private func menuHide(_ item: NSMenuItem) {
        guard let w = window(of: item) else { return }
        NSRunningApplication(processIdentifier: w.pid)?.hide()
    }

    @objc private func menuQuit(_ item: NSMenuItem) {
        guard let w = window(of: item) else { return }
        // Asks the app to quit, as Quit in its menu does: it can still ask
        // to save changes.
        NSRunningApplication(processIdentifier: w.pid)?.terminate()
    }

    @objc private func toggleSetting(_ item: NSMenuItem) {
        guard let name = item.representedObject as? String, let setting = Setting(rawValue: name) else { return }
        let on = !setting.isOn
        setting.set(on)
        Log.info("settings", "\(setting.rawValue) is now \(on ? "on" : "off")")
        noHoldUntil = uptimeNs() + 1_000_000_000
        switch setting {
        case .showParked:
            requestParked("setting")
        case .siteIcons:
            if on { tabTried = [] }
        case .previews:
            if on, !previewsAllowed {
                _ = CGRequestScreenCaptureAccess()
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                    NSWorkspace.shared.open(url)
                }
            }
        case .allDisplays:
            buildPanels()
        }
        lastSignature = ""
        refresh("setting")
    }

    @objc private func openLog() {
        NSWorkspace.shared.open(Log.fileURL)
    }

    /// Started by its login agent (KeepAlive), WindowStrip is restarted and
    /// stopped through launchd, which would otherwise start it again.
    private var launchdLabel: String? {
        ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == "dev.windowstrip" ? "gui/\(getuid())/dev.windowstrip" : nil
    }

    @objc private func restartSelf() {
        Log.info("stop", "restart from the menu")
        Log.flush()
        if let label = launchdLabel {
            runLaunchctl(["kickstart", "-k", label])
        } else {
            let config = NSWorkspace.OpenConfiguration()
            config.createsNewApplicationInstance = true
            NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config) { _, _ in
                DispatchQueue.main.async { exit(0) }
            }
        }
    }

    @objc private func quitSelf() {
        Log.info("stop", "quit from the menu (until the next login)")
        Log.flush()
        if let label = launchdLabel { runLaunchctl(["bootout", label]) } else { exit(0) }
    }

    private func runLaunchctl(_ arguments: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        p.arguments = arguments
        do { try p.run() } catch { Log.info("stop", "launchctl failed: \(error.localizedDescription)"); exit(0) }
    }

    /// An icon dragged along the bar: its app moves before `other` (or after
    /// the bar's last app), and the order is kept.
    func moveApp(_ key: String, before other: String?, in view: StripView) {
        guard let from = appOrder.firstIndex(of: key) else { return }
        var keys: [String] = []
        for s in view.slots where keys.last != s.info.appKey { keys.append(s.info.appKey) }
        appOrder.remove(at: from)
        let to: Int
        if let other, let i = appOrder.firstIndex(of: other) {
            to = i
        } else if let last = keys.last(where: { $0 != key }), let i = appOrder.firstIndex(of: last) {
            to = i + 1
        } else {
            to = appOrder.count
        }
        appOrder.insert(key, at: to)
        appRank = [:]
        for (i, k) in appOrder.enumerated() { appRank[k] = i }
        UserDefaults.standard.set(appOrder, forKey: "appOrder")
        Log.info("order", "an app was dragged to a new place on the bar")
        noHoldUntil = uptimeNs() + 1_000_000_000
        lastSignature = ""
        refresh("reorder")
    }

    /// A raise can put its window in front after a newer click: when its app
    /// answered only after that click came, or when the app didn't answer in
    /// time and may still carry the raise out when it wakes up. Such raises
    /// are watched (for 1 s, or 10 s when the app may still act on it); if
    /// the window comes in front of the newest click's window, that one is
    /// raised again, once.
    private func watchIfLate(_ w: WinInfo, seq: Int, outcome: RaiseOutcome) {
        guard seq != clickSeq || outcome.mayLandLate else { return }
        lateRaises[w.pid] = (w, seq, uptimeNs() + (outcome.mayLandLate ? 10_000_000_000 : 1_000_000_000))
        schedule("late raise", outcome.mayLandLate ? [0.06, 0.3, 0.7, 1.5, 3, 6] : [0.06])
    }

    /// Runs on every fresh window list while a raise is watched.
    private func checkLateRaises(_ list: [CGWin]) {
        guard !lateRaises.isEmpty else { return }
        let now = uptimeNs()
        lateRaises = lateRaises.filter { $0.value.until > now }
        guard let latest = latestClick, latest.seq == clickSeq else { lateRaises = [:]; return }
        // A click anywhere or a modifier key (Cmd-Tab) since the newest click
        // may be what brought the other window forward: leave it to the user.
        if actedSince(latest.start) {
            if !lateRaises.isEmpty { Log.debug("raise", "stopped watching late raises: input since the last click") }
            lateRaises = [:]
            return
        }
        let front = frontWindow(on: latest.w.display, in: list, target: latest.w)
        for (pid, late) in lateRaises where late.seq < latest.seq && late.w.id != latest.w.id {
            let covered = pid == latest.w.pid ? front?.id == late.w.id : front?.pid == pid
            guard covered else { continue }
            lateRaises[pid] = nil
            Log.info("raise", "#\(late.w.id) \(late.w.appName) came to the front after the newer click on #\(latest.w.id); raising #\(latest.w.id) again")
            retryRaise(latest.w, start: latest.start, seq: latest.seq)
            return
        }
    }

    /// Did the user click, or press a modifier key, after `start`?
    private func actedSince(_ start: UInt64) -> Bool {
        let elapsed = msSince(start) / 1000
        let types: [CGEventType] = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .flagsChanged]
        return types.contains { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) < elapsed - 0.02 }
    }

    private func verifyRaise(_ w: WinInfo, start: UInt64, attempt: Int, seq: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            self?.lister.request(.onscreen) { reply in
                self?.checkRaise(w, reply.windows, start: start, attempt: attempt, seq: seq)
            }
        }
    }

    private func checkRaise(_ w: WinInfo, _ list: [CGWin], start: UInt64, attempt: Int, seq: Int) {
        // A newer click owns the front now: checking or retrying this one
        // would pull its window back over the one clicked since.
        guard seq == clickSeq else {
            Log.info("raise", "#\(w.id) \(w.appName): a newer click came within \(ms(msSince(start))); not checked")
            return
        }
        let (ok, front) = isFront(w, in: list)
        if ok {
            finishRaise(w, start: start, result: "ok", note: attempt > 1 ? "after a retry" : "")
        } else if attempt == 1 {
            Log.info("raise", "#\(w.id) not in front after \(ms(msSince(start))) (front is \(front)); trying again")
            retryRaise(w, start: start, seq: seq)
        } else {
            if failedSeq != seq { failedSeq = seq; minute.raiseFails += 1 }
            finishRaise(w, start: start, result: "fail", note: "front is \(front)")
        }
    }

    private func retryRaise(_ w: WinInfo, start: UInt64, seq: Int) {
        axWorker.raise(w.id, pid: w.pid) { [weak self] outcome in
            guard let self, let outcome else { return }
            Log.info("raise", "#\(w.id) retry: \(outcome.summary)")
            self.watchIfLate(w, seq: seq, outcome: outcome)
            guard seq == self.clickSeq else { return }
            self.verifyRaise(w, start: start, attempt: 2, seq: seq)
        }
    }

    private func finishRaise(_ w: WinInfo, start: UInt64, result: String, note: String) {
        let took = msSince(start)
        Log.info("raise", "#\(w.id) \(w.appName): \(result) in \(ms(took)) \(note)")
        lastRaise["result"] = result
        lastRaise["ms"] = took
        if optimistic?.id == w.id { optimistic = nil }
        lastSignature = ""
        refresh("raise")
        writeState()
    }

    /// The front app window on `display` in `list`. The target app's other
    /// windows that aren't known document windows (its sheets, for one) are
    /// passed over, so a window with a sheet open counts as in front; the
    /// target itself never is, whatever AX says about it.
    private func frontWindow(on display: CGDirectDisplayID, in list: [CGWin], target: WinInfo) -> CGWin? {
        let displays: [(CGDirectDisplayID, CGRect)] = NSScreen.screens.compactMap { s in displayID(of: s).map { ($0, CGDisplayBounds($0)) } }
        return list.first { c in
            guard c.layer == 0, c.alpha > 0, c.frame.width >= 80, c.frame.height >= 60, c.pid != ownPid,
                  info(for: c.pid)?.regular == true else { return false }
            if c.pid == target.pid, c.id != target.id, facts[c.id]?.isDocument != true { return false }
            let center = CGPoint(x: c.frame.midX, y: c.frame.midY)
            return (displays.first(where: { $0.1.contains(center) })?.0 ?? CGMainDisplayID()) == display
        }
    }

    /// Is `w` the front window on its display in `list`, and its app the active one?
    private func isFront(_ w: WinInfo, in list: [CGWin]) -> (Bool, String) {
        let first = frontWindow(on: w.display, in: list, target: w)
        let active = NSWorkspace.shared.frontmostApplication?.processIdentifier == w.pid
        return (first?.id == w.id && active, "#\(first?.id ?? 0) \(first?.owner ?? "none"), active app pid \(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0)")
    }

    // MARK: - State file and snapshots

    private func writeState() {
        stateSeq += 1
        var panelList: [[String: Any]] = []
        for (display, view) in views {
            guard let panel = panels[display] else { continue }
            // "buttons" are the windows on show; minimised and hidden ones,
            // drawn faded, are listed under "parked".
            func entry(_ slot: Slot) -> [String: Any] {
                let screen = panel.convertToScreen(view.convert(slot.frame, to: nil))
                var e: [String: Any] = ["windowId": Int(slot.info.id), "pid": Int(slot.info.pid), "app": slot.info.appName,
                                        "tabIcons": slot.isTabs ? slot.icons.count : 0, "moreTabs": slot.moreTabs,
                                        "front": slot.info.id == view.frontID && slot.info.parked == nil,
                                        "hovered": slot.info.id == view.hoveredID,
                                        "frame": json(cgRect(fromAppKit: screen))]
                if let parked = slot.info.parked { e["parked"] = parked.rawValue }
                return e
            }
            panelList.append(["display": Int(display), "windowNumber": panel.windowNumber, "level": panel.level.rawValue,
                              "hiddenForFullScreen": hiddenForFullScreen.contains(display),
                              "frame": json(cgRect(fromAppKit: panel.frame)),
                              "iconAreaMaxX": Double(caps[display] ?? panel.frame.width),
                              "buttons": view.slots.filter { $0.info.parked == nil }.map(entry),
                              "parked": view.slots.filter { $0.info.parked != nil }.map(entry),
                              "overflow": view.overflow?.count ?? 0])
        }
        var tip: [String: Any] = ["visible": tooltip.isVisible, "chars": tooltip.text.count]
        if tooltip.isVisible, let id = tooltip.windowID {
            tip["windowId"] = Int(id)
            let pid = views.values.flatMap(\.slots).first(where: { $0.info.id == id })?.info.pid
            if let pid, appInfo[pid]?.bundleID == testAppBundleID { tip["text"] = tooltip.text }
        }
        StateFile.write([
            "version": 2, "engine": "events", "seq": stateSeq, "pid": Int(ownPid),
            "writtenAtUptimeNs": uptimeNs(), "trusted": trusted, "windowServerRaise": Raiser.hasWindowServerCalls,
            "panels": panelList, "tooltip": tip, "desktopRepairs": desktopRepairs, "menusShown": revealed,
            "neighbours": neighbours.map { ["windowId": Int($0.win.id), "owner": $0.win.owner, "pid": Int($0.win.pid),
                                            "layer": $0.win.layer, "frame": json($0.win.frame), "closed": $0.closed] as [String: Any] },
            "lastRaise": lastRaise, "recentRefreshMs": refreshTimes.values,
            "stalls": stalls.recent.map { ["atUptimeNs": $0.at, "ms": $0.ms] as [String: Any] },
        ])
    }

    /// Draws the live bar (and the tooltip, if shown) into PNGs next to the
    /// state file, then posts dev.windowstrip.snapshot.done. Only with
    /// `defaults write dev.windowstrip snapshots -bool true`, read at launch.
    @objc private func snapshotRequested() {
        let dir = StateFile.url.deletingLastPathComponent()
        for (display, view) in views {
            guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
            view.cacheDisplay(in: view.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("snapshot-\(display).png"))
        }
        let tipURL = dir.appendingPathComponent("snapshot-tooltip.png")
        if let rep = tooltip.snapshot() {
            try? rep.representation(using: .png, properties: [:])?.write(to: tipURL)
        } else {
            try? FileManager.default.removeItem(at: tipURL)
        }
        Log.debug("state", "snapshot written")
        DistributedNotificationCenter.default().postNotificationName(Notification.Name("dev.windowstrip.snapshot.done"),
                                                                     object: nil, userInfo: nil, deliverImmediately: true)
    }

    private func screenSummary() -> String {
        NSScreen.screens.map { "\($0.localizedName) \(Int($0.frame.width))×\(Int($0.frame.height)) notch=\($0.safeAreaInsets.top > 0)" }
            .joined(separator: "; ")
    }
}
