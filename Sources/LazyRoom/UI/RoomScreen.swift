import SwiftUI

struct RoomScreen: View {
    @EnvironmentObject var game: GameState
    @ViewState private var showProfile = false
    @ViewState private var showSettings = false
    @ViewState private var showNewRoom = false

    var body: some View {
        ZStack {
            GameViewRepresentable(game: game)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                HStack(alignment: .top) {
                    HousePanel(showNewRoom: $showNewRoom)
                    Spacer()
                    toolbar
                }
                Spacer()
                HStack(alignment: .bottom) {
                    ChatPanel()
                    Spacer()
                    if let kind = game.heldKind, !game.laserPlaying {
                        HeldHint(kind: kind, charging: game.charging, firstPerson: game.firstPerson && game.mouseCaptured)
                        Spacer()
                    }
                    EmoteBar()
                }
            }
            .padding(12)

            // Maze timer / race panel and race invites: top middle, under the toolbar.
            VStack(spacing: 8) {
                RaceInviteBanner()
                LaserInviteBanner()
                if let i = game.pendingInvite { ArcadeInviteBanner(invite: i) }
                if let room = game.currentRoom, room.laser != nil { LaserHUD(room: room) }
                else if let room = game.currentRoom, let info = room.parkour { ParkourHUD(room: room, info: info) }
                else if let room = game.currentRoom, room.arena != nil, game.panel == nil { ChaseHUD(room: room) }
                else if let room = game.currentRoom, room.hasCourse { MazeHUD(room: room) }
                Spacer()
            }
            .padding(.top, 72)

            if game.firstPerson && !game.editMode && game.poolAiming == nil && game.panel == nil {
                FirstPersonOverlay(captured: game.mouseCaptured, armed: game.laserPlaying)
                    .allowsHitTesting(false)
            }
            LaserOverlay().allowsHitTesting(false)

            if let hint = game.nearbyHint {
                VStack {
                    Spacer()
                    NearbyHint(text: hint).padding(.bottom, 210)
                }
                .allowsHitTesting(false)
            }

            if let item = game.poolAiming { PoolHUD(item: item) }
            if let banner = game.poolBanner { PoolBannerView(banner: banner).allowsHitTesting(false) }

            if game.dangerLevel > 0 { DangerVignette(level: game.dangerLevel).allowsHitTesting(false) }

            if let r = game.races[game.currentRoomID], r.race.participants.contains(game.myID),
               r.race.phase == .countdown || r.race.phase == .running {
                CountdownOverlay(info: r)
                    .allowsHitTesting(false)
            }

            if game.editMode {
                HStack {
                    Spacer()
                    EditPanel(showNewRoom: $showNewRoom)
                        .padding(.top, 60)
                        .padding(.trailing, 12)
                        .padding(.bottom, 70)
                }
            }

            // In front of everything except the things that are meant to be a shock.
            if game.panel != nil {
                Color.black.opacity(0.35).ignoresSafeArea()
                switch game.panel {
                case .computer: ComputerPanel()
                case .kitchen: KitchenPanel()
                case nil: EmptyView()
                }
            }
            if let s = game.crackStart { ScreenCrackOverlay(start: s).ignoresSafeArea().allowsHitTesting(false) }
            if let scare = game.jumpScare { JumpScareOverlay(scare: scare).ignoresSafeArea().allowsHitTesting(false) }
        }
        .sheet(isPresented: $showProfile) { ProfileSheet().environmentObject(game) }
        .sheet(isPresented: $showSettings) { SettingsSheet().environmentObject(game) }
        .sheet(isPresented: $showNewRoom) { NewRoomSheet().environmentObject(game) }
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            if game.settings.showFPS {
                Text("\(game.fps) fps" + (game.fps > 0 && !game.gpuNote.isEmpty ? " · \(game.gpuNote)" : "")).font(.caption.monospacedDigit()).padding(.horizontal, 6)
            }
            if let h = game.hosting {
                Label(h.address.map { "Hosting · \($0)\(h.port == kDefaultPort ? "" : ":\(h.port)")" } ?? "Hosting", systemImage: "antenna.radiowaves.left.and.right")
                    .font(.caption)
                    .help("Others can find you automatically, or type this address.")
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(game.houseCode, forType: .string)
                } label: {
                    Label(game.houseCode, systemImage: "key.fill").font(.caption.monospaced())
                }
                .help("The house code. Housemates need it to join; click to copy. Only share it with people you trust.")
            }
            Toggle(isOn: $game.firstPerson) { Label("First person", systemImage: "eye") }
                .toggleStyle(.button)
                .disabled(game.mazeForcedFP)
                .help(game.mazeForcedFP ? "Challenge rooms are first person only." : "See through your avatar's eyes (V). Zooming all the way in or out also switches.")
            Toggle(isOn: $game.editMode) { Label("Edit room", systemImage: "hammer.fill") }
                .toggleStyle(.button)
                .disabled(game.roomLock == .running)
                .help(game.roomLock == .running ? "No editing while a run is on." : "Rearrange furniture (B)")
            Button { showProfile = true } label: { Label("Avatar", systemImage: "person.crop.circle") }
            Button { showSettings = true } label: { Image(systemName: "gearshape") }
                .help("Graphics and experimental settings")
            Button(role: .destructive) { game.leave() } label: { Label("Leave", systemImage: "door.left.hand.open") }
        }
        .padding(8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }
}

struct HousePanel: View {
    @EnvironmentObject var game: GameState
    @Binding var showNewRoom: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(game.houseName).font(.headline)
            Text("ROOMS").font(.caption2.bold()).foregroundStyle(.secondary)
            // Both lists scroll once they're long, so the chat below never gets pushed off a small window.
            ScrollView {
            VStack(alignment: .leading, spacing: 8) {
            ForEach(game.rooms) { room in
                let people = game.occupants(of: room.id)
                Button {
                    game.switchRoom(room.id)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: room.id == game.currentRoomID ? "door.left.hand.open" : "door.left.hand.closed")
                            .frame(width: 16)
                        Text(room.name).fontWeight(room.id == game.currentRoomID ? .semibold : .regular)
                        Spacer(minLength: 8)
                        if !people.isEmpty {
                            HStack(spacing: -4) {
                                ForEach(people.prefix(4)) { p in
                                    Circle().fill(p.profile.bodyColor.color).frame(width: 12, height: 12)
                                        .overlay(Circle().stroke(.background, lineWidth: 1.5))
                                }
                            }
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            }
            }
            .frame(height: min(CGFloat(game.rooms.count) * 24, 192))
            Button { showNewRoom = true } label: { Label("New room", systemImage: "plus") }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .disabled(game.rooms.count >= kMaxRooms)

            Divider()
            Text("PEOPLE").font(.caption2.bold()).foregroundStyle(.secondary)
            ScrollView {
            VStack(alignment: .leading, spacing: 8) {
            ForEach(game.peers.values.filter { !$0.isBot }.sorted { $0.profile.name < $1.profile.name }) { p in
                HStack(spacing: 6) {
                    Circle().fill(p.profile.bodyColor.color).frame(width: 10, height: 10)
                    VStack(alignment: .leading, spacing: 0) {
                        Text("\(p.profile.statusEmoji) \(p.profile.name)\(p.id == game.myID ? " (you)" : "")").lineLimit(1)
                        let roomName = game.rooms.first { $0.id == p.roomID }?.name ?? ""
                        Text([p.profile.statusText, p.roomID == game.currentRoomID ? "" : "in \(roomName)"].filter { !$0.isEmpty }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    if p.id != game.myID {
                        Button { game.poke(p.id) } label: { Image(systemName: "hand.point.right.fill") }
                            .buttonStyle(.plain)
                            .help("Poke \(p.profile.name): plays a sound and bounces LazyRoom in their Dock")
                    }
                }
            }
            }
            }
            .frame(height: min(CGFloat(game.peers.values.filter { !$0.isBot }.count) * 38, 152))
            Divider()
            HStack(spacing: 2) {
                ForEach(AvatarProfile.statusChoices.prefix(8), id: \.self) { e in
                    Button(e) { game.setStatus(emoji: e) }
                        .buttonStyle(.plain)
                        .padding(2)
                        .background(RoundedRectangle(cornerRadius: 4).fill(game.profile.statusEmoji == e ? Color.accentColor.opacity(0.3) : .clear))
                }
            }
            .help("Quick status")
        }
        .padding(12)
        .frame(width: 230)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }
}

struct ChatPanel: View {
    @EnvironmentObject var game: GameState
    @ViewState private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(game.chatLog.suffix(60)) { line in
                            chatRow(line).id(line.id)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 130)
                .onChange(of: game.chatLog.last?.id) {   // not .count: it stops changing at the 200-line cap
                    if let last = game.chatLog.last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
            TextField("Press Return to chat", text: $text)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit {
                    game.sendChat(text)
                    text = ""
                    focused = false
                    game.view?.focus(capture: true)   // straight back into mouse look
                }
                .onExitCommand {
                    focused = false
                    game.view?.focus()
                }
        }
        .padding(10)
        .frame(width: 340)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .onChange(of: game.chatFocusRequest) { focused = true }
    }

    @ViewBuilder private func chatRow(_ line: ChatLine) -> some View {
        if let who = line.who {
            (Text(who).bold().foregroundColor(line.color?.scaled(0.9).color ?? .primary)
             + Text(line.roomNote.map { " (\($0))" } ?? "").foregroundColor(.secondary)
             + Text(": " + line.text))
                .font(.callout)
                .textSelection(.enabled)
        } else {
            Text(line.text).font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct EmoteBar: View {
    @EnvironmentObject var game: GameState

    var body: some View {
        HStack(spacing: 4) {
            emote("👋", "Wave (1)", .wave)
            emote("💃", "Dance (2)", .dance)
            emote("🦘", "Jump (Space)", .jump)
            emote("🪑", "Sit / stand (E)", .sit)
        }
        .padding(8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    private func emote(_ icon: String, _ help: String, _ e: Emote) -> some View {
        Button { game.emote(e); game.view?.focus() } label: { Text(icon).font(.title2) }
            .buttonStyle(.plain)
            .padding(4)
            .help(help)
    }
}

/// Crosshair, plus a hint while the mouse isn't captured.
struct FirstPersonOverlay: View {
    let captured: Bool
    var armed = false

    var body: some View {
        ZStack {
            ZStack {
                Rectangle().frame(width: 2, height: 14)
                Rectangle().frame(width: 14, height: 2)
            }
            .foregroundStyle(.white.opacity(captured ? 0.9 : 0.4))
            .shadow(color: .black.opacity(0.6), radius: 1)

            VStack {
                Spacer()
                Text(captured ? (armed ? "Click: fire (hold to keep firing) · " : "") + "Esc to free the mouse · W W sprint · Shift slow · Ctrl crouch · Space jump" : "Click to look around")
                    .font(.callout.weight(.medium))
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(.black.opacity(0.45), in: Capsule())
                    .foregroundStyle(.white)
                    .opacity(captured ? 0.6 : 1)
                    .padding(.bottom, 170)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Controls for whatever you're holding.
struct HeldHint: View {
    let kind: PropKind
    let charging: Bool
    let firstPerson: Bool

    var body: some View {
        VStack(spacing: 4) {
            Text("\(kind.emoji) \(kind.label)").font(.headline)
            if kind == .droneLauncher {
                Text(firstPerson
                     ? "Click: launch a drone · Right-click/F: recall yours · G: drop · click a drone with empty hands to swat it"
                     : "T: launch a drone · F: recall yours · G: drop · click a drone to swat it")
                    .font(.caption).foregroundStyle(.secondary)
            } else if charging {
                Text("Winding up… release to throw").font(.caption).foregroundStyle(.orange)
            } else {
                Text(firstPerson
                     ? "Click: throw (hold = farther) · Right-click/F: \(kind.useLabel) · G: drop"
                     : "T: throw (hold = farther) · F: \(kind.useLabel) · G: drop")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }
}

/// Timer, race controls and best times for rooms with a start pad and a trophy.
struct MazeHUD: View {
    @EnvironmentObject var game: GameState
    let room: Room
    @ViewState private var showRecords = false

    var body: some View {
        let race = game.shownRace(room.id)
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                Text("🧩 \(room.name)").font(.headline)
                if let m = room.maze { Text("\(m.cols)×\(m.rows)").font(.caption).foregroundStyle(.secondary) }
            }
            if let race {
                raceView(race)
            } else {
                soloView
                HStack(spacing: 8) {
                    Button { game.startRace() } label: { Label("Start a race", systemImage: "flag.checkered") }
                        .help("Invites everyone in the house. The race starts \(Int(kRaceLobbySeconds)) seconds later.")
                    if room.maze != nil {
                        Menu {
                            ForEach(MazeSize.allCases) { sz in Button(sz.label) { game.newMaze(sz) } }
                        } label: { Label("New maze", systemImage: "shuffle") }
                        .fixedSize()
                        .help("Generates a brand-new maze for everyone in this room (and clears its best times).")
                    }
                    Button { showRecords.toggle() } label: { Image(systemName: "trophy") }
                        .help("Best times")
                }
            }
            if showRecords || race?.race.phase == .done {
                RecordsList(records: room.records)
            }
        }
        .padding(10)
        .frame(minWidth: 300)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder private var soloView: some View {
        switch game.mazeTimer {
        case .idle:
            Text("Stand on the green start pad to get timed").font(.caption).foregroundStyle(.secondary)
        case .armed:
            Text("⏱ Ready: the clock starts when you step off the pad").font(.callout)
        case .running(let start):
            TimelineView(.periodic(from: .now, by: 0.1)) { _ in
                Text("⏱ " + formatTime(CACurrentMediaTime() - start))
                    .font(.title2.monospacedDigit().bold())
            }
            Button("Stop this run") { game.setTimer(.idle) }.controlSize(.small)
                .help("Gives up on this run, so the room can be edited again.")
        case .finished(let secs):
            Text("🏆 " + formatTime(secs) + " · back to the start pad to try again").font(.callout.bold())
        }
    }

    @ViewBuilder private func raceView(_ info: RaceInfo) -> some View {
        let r = info.race
        let names = r.participants.compactMap { game.peers[$0]?.profile.name }
        switch r.phase {
        case .lobby:
            TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                Text("🏁 Race starts in \(Int(info.remaining(raceClock()).rounded(.up))) s").font(.callout.bold())
            }
            Text("Racers: " + names.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary)
            if !r.participants.contains(game.myID) {
                Button("Join the race") { game.joinRace(room.id) }
            }
        case .countdown:
            Text("🏁 Get ready…").font(.callout.bold())
        case .running:
            TimelineView(.periodic(from: .now, by: 0.1)) { _ in
                Text("🏁 " + formatTime(info.elapsed(raceClock()))).font(.title2.monospacedDigit().bold())
            }
            Text("\(r.finishers.count) of \(r.participants.count) finished" + (r.participants.contains(game.myID) ? "" : " · you're watching"))
                .font(.caption).foregroundStyle(.secondary)
        case .done:
            Text("🏁 Results").font(.callout.bold())
            if r.finishers.isEmpty {
                Text("Nobody made it. The maze wins this round.").font(.caption)
            }
            ForEach(Array(r.finishers.enumerated()), id: \.offset) { i, f in
                HStack {
                    Text(i < 3 ? ["🥇", "🥈", "🥉"][i] : "#\(i + 1)")
                    Text(f.name)
                    Spacer()
                    Text(formatTime(f.seconds)).monospacedDigit()
                }
                .font(.callout)
                .frame(width: 220)
            }
            ResultsButtons(again: "Race again", left: info.remaining) { game.startRace() }
        }
    }
}

/// Under every score screen: on to the next thing without waiting for it to go away by itself.
struct ResultsButtons: View {
    @EnvironmentObject var game: GameState
    let again: String?
    let left: (Double) -> Double
    var play: () -> Void = {}

    var body: some View {
        HStack(spacing: 8) {
            if let again { Button(again) { play(); game.view?.focus(capture: true) }.buttonStyle(.borderedProminent) }
            Button { game.skipResults(); game.view?.focus() } label: {
                TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                    Text("Skip (X) · \(max(0, Int(left(raceClock()).rounded(.up))))").monospacedDigit()
                }
            }
            .help("Closes the results and goes back to setting up the next game. Only for you; the others can keep reading.")
        }
        .padding(.top, 4)
    }
}

struct RecordsList: View {
    let records: [MazeRecord]
    var title = "BEST TIMES"
    var format: (Double) -> String = formatTime

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption2.bold()).foregroundStyle(.secondary)
            if records.isEmpty {
                Text("None yet. Be the first!").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(Array(records.enumerated()), id: \.offset) { i, r in
                HStack {
                    Text("\(i + 1).").frame(width: 18, alignment: .trailing)
                    Text(r.name + (r.race ? " 🏁" : ""))
                    Spacer()
                    Text(format(r.seconds)).monospacedDigit()
                }
                .font(.caption)
            }
        }
        .frame(width: 220)
    }
}

/// "Alex is starting a race!" with a Join button, shown in any room.
struct RaceInviteBanner: View {
    @EnvironmentObject var game: GameState

    var body: some View {
        let invites = game.races.filter { rid, r in
            r.race.phase == .lobby && !r.race.participants.contains(game.myID) && !game.dismissedInvites.contains(rid)
                && rid != game.currentRoomID   // in the room itself, the maze panel has the Join button
        }
        let order = invites.keys.sorted()
        ForEach(order, id: \.self) { rid in
            let info = invites[rid]!
            let roomName = game.rooms.first { $0.id == rid }?.name ?? "a maze"
            HStack(spacing: 10) {
                Text("🏁").font(.title2)
                VStack(alignment: .leading, spacing: 1) {
                    Text("\(info.race.organizerName) is starting a race in \(roomName)!").font(.callout.bold())
                    TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                        Text("Starts in \(Int(info.remaining(raceClock()).rounded(.up))) s · \(info.race.participants.count) racing")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Button("Join") { game.joinRace(rid) }
                    // Only one button can own ⌘J: the first invite.
                    .keyboardShortcut(rid == order.first ? KeyboardShortcut("j", modifiers: [.command]) : nil)
                Button { game.dismissedInvites.insert(rid) } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain)
            }
            .padding(10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        }
    }
}

/// Big 3-2-1-GO in the middle of the screen.
struct CountdownOverlay: View {
    let info: RaceInfo

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.1)) { _ in
            let now = raceClock()
            let text: String? = {
                switch info.race.phase {
                case .countdown:
                    let left = info.remaining(now)
                    let n = Int((left - 0.5).rounded(.up))   // 3, 2, 1 for one second each, then GO
                    return n > 0 ? "\(n)" : "GO!"
                case .running:
                    return info.elapsed(now) < 1.2 ? "GO!" : nil
                default:
                    return nil
                }
            }()
            if let text {
                Text(text)
                    .font(.system(size: 96, weight: .heavy, design: .rounded))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.6), radius: 6)
                    .padding(.bottom, 120)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
