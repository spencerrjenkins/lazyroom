import SwiftUI

extension Room {
    /// What the numbers in this room's record list are.
    func formatRecord(_ raw: Double) -> String {
        let v = raw.clamped(0, kMaxRecordValue)
        if parkour != nil { return "\(Int(v)) m" }
        if laser != nil { return "\(Int(v)) pts" }
        return formatTime(v)
    }
}

// MARK: - Parkour

struct ParkourHUD: View {
    @EnvironmentObject var game: GameState
    let room: Room
    let info: ParkourInfo
    @ViewState private var showRecords = false

    var body: some View {
        let h = game.parkourHUD
        VStack(spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text("\(h.meters) m").font(.system(size: 30, weight: .heavy, design: .rounded)).monospacedDigit()
                Text(String(repeating: "❤️", count: max(0, h.lives)) + String(repeating: "🖤", count: max(0, kParkourLives - h.lives)))
                    .accessibilityLabel("\(h.lives) lives")
            }
            if h.running {
                HStack(spacing: 6) {
                    Text("Difficulty").font(.caption).foregroundStyle(.secondary)
                    ProgressView(value: Double(h.difficulty), total: 100).frame(width: 110)
                        .tint(h.difficulty > 75 ? .red : h.difficulty > 40 ? .orange : .green)
                    Button("Start over") { game.restartParkour(); game.view?.focus(capture: true) }.controlSize(.small).help("R")
                }
            } else {
                Text(h.last.map { "Last run: \($0) m. Step off the green platform to go again." } ?? "Step off the green platform to start. Sprint (W W) and jump; the gold arches save your place.")
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 300)
                HStack(spacing: 8) {
                    Menu("Level \(info.level): \(ParkourInfo.levelName(info.level))") {
                        ForEach(Array(ParkourInfo.levels), id: \.self) { l in
                            Button("\(l == info.level ? "✓ " : "")\(l) · \(ParkourInfo.levelName(l))") { game.setParkour(level: l) }
                        }
                    }
                    .fixedSize()
                    .help("How far apart, how narrow, how unkind. Changing it makes a new course for everyone and clears the records.")
                    Toggle("Gets harder", isOn: Binding(get: { info.ramp }, set: { game.setParkour(ramp: $0) }))
                        .toggleStyle(.checkbox).font(.caption)
                        .help("The farther you get, the harder it gets.")
                    Button { game.setParkour(newCourse: true) } label: { Image(systemName: "shuffle") }.help("A different course")
                    Button { showRecords.toggle() } label: { Image(systemName: "trophy") }.help("Farthest runs")
                }
            }
            others
            if showRecords, !h.running { RecordsList(records: room.records, title: "FARTHEST", format: room.formatRecord) }
        }
        .padding(10)
        .frame(minWidth: 300)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    /// How far along everyone else is right now.
    @ViewBuilder private var others: some View {
        if game.occupants(of: room.id).contains(where: { $0.id != game.myID }) {
            TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                let list = game.avatars.values.filter { $0.id != game.myID }.map { ($0.profile.name, Int(max(0, -$0.pos.z))) }.sorted { $0.1 > $1.1 }.prefix(4)
                Text(list.map { "\($0.0) \($0.1) m" }.joined(separator: " · ")).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Laser tag

struct LaserHUD: View {
    @EnvironmentObject var game: GameState
    let room: Room
    @ViewState private var config = GameState.savedLaserConfig()
    @ViewState private var showRecords = false

    var body: some View {
        VStack(spacing: 8) {
            if let info = game.shownLaser(room.id) {
                switch info.match.phase {
                case .lobby: lobby(info)
                case .countdown: Text("🔫 Get ready…").font(.headline); scores(info); controls(info)
                case .running: running(info)
                case .done: results(info)
                }
            } else {
                setup
            }
        }
        .padding(10)
        .frame(minWidth: 330)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    private var setup: some View {
        VStack(spacing: 8) {
            Text("🔫 \(room.name)").font(.headline)
            Picker("Teams", selection: $config.teams) {
                Text("No teams").tag(0)
                ForEach([2, 3, 4], id: \.self) { Text("\($0) teams").tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            HStack {
                if config.teams == 0 {
                    Stepper(value: $config.solo, in: 2...kLaserMaxPlayers) { Text("\(config.solo) players").monospacedDigit() }
                } else {
                    Stepper(value: $config.perTeam, in: 1...LaserConfig.maxPerTeam(config.teams)) {
                        Text("\(config.perTeam) per team, \(config.teams * config.perTeam) players").monospacedDigit()
                    }
                }
                Spacer()
            }
            .onChange(of: config.teams) { config = config.sanitized() }
            HStack {
                Toggle("Fill empty places with CPU players", isOn: $config.fill).toggleStyle(.checkbox)
                Spacer()
                if config.fill {
                    Picker("Skill", selection: $config.skill) {
                        Text("Easy").tag(0); Text("Normal").tag(1); Text("Sharp").tag(2)
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            }
            .font(.callout)
            HStack(spacing: 8) {
                Button { game.startLaser(config) } label: { Label("Start laser tag", systemImage: "scope") }.buttonStyle(.borderedProminent)
                Button { game.newLaserMap() } label: { Label("New map", systemImage: "shuffle") }
                Button { showRecords.toggle() } label: { Image(systemName: "trophy") }.help("Best scores")
            }
            Text(config.teams == 0 ? "Head 20 · body 10 · arm or leg 5. Most points in 5 minutes wins."
                                   : "Head 20 · body 10 · arm or leg 5 · base 50. Most points in 5 minutes wins, or be first to hit the same enemy base 3 times.")
                .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            if showRecords { RecordsList(records: room.records, title: "BEST SCORES", format: room.formatRecord) }
        }
        .frame(width: 350)
    }

    @ViewBuilder private func lobby(_ info: LaserMatchInfo) -> some View {
        let m = info.match, mine = m.player(game.myID)
        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
            Text("🔫 Starts in \(Int(info.remaining(raceClock()).rounded(.up))) s").font(.headline).monospacedDigit()
        }
        if m.config.teams == 0 {
            Text(m.players.map(\.name).joined(separator: ", ")).font(.callout).lineLimit(3).frame(maxWidth: 320)
            if mine == nil { Button("Join") { game.joinLaser(room.id) } }
        } else {
            HStack(alignment: .top, spacing: 8) {
                ForEach(0..<m.config.teams, id: \.self) { t in
                    let list = m.players.filter { $0.team == t }
                    VStack(spacing: 3) {
                        Text(LaserTeam.names[t]).font(.callout.bold()).foregroundStyle(LaserTeam.colors[t].color)
                        ForEach(list) { Text($0.name).font(.caption).lineLimit(1) }
                        Button(mine?.team == t ? "You're in" : "Join") { game.joinLaser(room.id, team: t) }
                            .controlSize(.small)
                            .disabled(mine?.team == t || list.count >= m.config.perTeam)
                    }
                    .frame(minWidth: 72)
                }
            }
        }
        Text("\(m.players.count) of \(m.config.capacity) places taken" + (m.config.fill ? ", CPU players take the rest" : "")).font(.caption).foregroundStyle(.secondary)
        HStack {
            if mine != nil { Button("Start now") { game.laserGo() } }
            if mine != nil { Button("Leave") { game.leaveLaser() } }
            if mine != nil, m.organizer == game.myID, m.players.count > 1 { Button("Call it off") { game.endLaser() } }
        }
    }

    @ViewBuilder private func running(_ info: LaserMatchInfo) -> some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { _ in
            let left = info.remaining(raceClock())
            Text(String(format: "%d:%02d", Int(left.rounded(.up)) / 60, Int(left.rounded(.up)) % 60))
                .font(.title2.monospacedDigit().bold()).foregroundStyle(left < 30 ? .red : .primary)
        }
        scores(info)
        if let me = info.match.player(game.myID) {
            Text("You: \(me.score) points · \(me.tags) hits · hit \(me.tagged)×").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        } else {
            Text("You're watching this one.").font(.caption).foregroundStyle(.secondary)
        }
        controls(info)
    }

    /// Getting out of a match, or getting everyone out of it.
    @ViewBuilder private func controls(_ info: LaserMatchInfo) -> some View {
        let m = info.match
        if m.player(game.myID) == nil {
            Button("Join in") { game.joinLaser(room.id); game.view?.focus(capture: true) }
                .controlSize(.small)
                .disabled(m.players.filter { !$0.cpu }.count >= m.config.capacity)
        } else {
            HStack(spacing: 8) {
                Button("Leave") { game.leaveLaser(); game.view?.focus() }.help("Stop playing and watch. The match goes on without you.")
                if m.organizer == game.myID {
                    Button("Restart") { game.restartLaser(); game.view?.focus(capture: true) }.help("Everyone back to their start, scores at zero, same map.")
                    Button("End match") { game.endLaser(); game.view?.focus() }.help("Over for everyone. The scores so far decide it.")
                }
            }
            .controlSize(.small)
            if game.firstPerson { Text("Esc frees the mouse for these").font(.caption2).foregroundStyle(.secondary) }
        }
    }

    @ViewBuilder private func scores(_ info: LaserMatchInfo) -> some View {
        let m = info.match
        if m.config.teams > 0 {
            HStack(spacing: 10) {
                ForEach(0..<m.config.teams, id: \.self) { t in
                    let hits = m.bases.first { $0.team == t }?.hitsBy ?? []
                    VStack(spacing: 2) {
                        Text("\(m.teamScores.indices.contains(t) ? m.teamScores[t] : 0)").font(.title3.monospacedDigit().bold())
                            .foregroundStyle(LaserTeam.colors[t].color)
                        // This base's damage: one dot per hit, in the color of whoever made it.
                        HStack(spacing: 2) {
                            Image(systemName: "house.fill").font(.caption2).foregroundStyle(LaserTeam.colors[t].color)
                            let dots = hits.enumerated().flatMap { by, n in Array(repeating: by, count: min(n, kLaserBaseHitsToWin)) }
                            if dots.isEmpty { Text("intact").font(.caption2).foregroundStyle(.secondary) }
                            ForEach(Array(dots.enumerated()), id: \.offset) { _, by in Circle().fill(LaserTeam.colors[min(by, 3)].color).frame(width: 7, height: 7) }
                        }
                    }
                    .frame(minWidth: 62)
                    .help("\(LaserTeam.names[t]): points, and hits on its home base (\(kLaserBaseHitsToWin) by the same team wins the game)")
                }
            }
        } else {
            let top = m.players.sorted { $0.score > $1.score }.prefix(3)
            Text(top.map { "\($0.name) \($0.score)" }.joined(separator: " · ")).font(.callout.monospacedDigit())
        }
    }

    @ViewBuilder private func results(_ info: LaserMatchInfo) -> some View {
        let m = info.match
        Text("🔫 " + game.laserResult(m)).font(.headline).multilineTextAlignment(.center).frame(maxWidth: 330)
        if m.config.teams > 0 { scores(info) }
        LaserScoreboard(match: m, me: game.myID)
        if showRecords { RecordsList(records: room.records, title: "BEST SCORES", format: room.formatRecord) }
        ResultsButtons(again: m.player(game.myID) == nil ? nil : "Play again", left: info.remaining) { game.restartLaser() }
        Button { showRecords.toggle() } label: { Label("Best scores", systemImage: "trophy") }.controlSize(.small)
    }
}

struct LaserScoreboard: View {
    let match: LaserMatch
    let me: UInt32

    var body: some View {
        let list = match.players.sorted { ($0.score, $0.tags) > ($1.score, $1.tags) }
        ScrollView {
            Grid(alignment: .trailing, horizontalSpacing: 12, verticalSpacing: 2) {
                GridRow {
                    Text("Player").gridColumnAlignment(.leading)
                    Text("Points"); Text("Hits"); Text("Was hit")
                }
                .font(.caption2.bold()).foregroundStyle(.secondary)
                ForEach(list) { p in
                    GridRow {
                        HStack(spacing: 5) {
                            if p.team >= 0 { Circle().fill(LaserTeam.colors[min(p.team, 3)].color).frame(width: 8, height: 8) }
                            Text(p.name).fontWeight(p.id == me ? .bold : .regular).lineLimit(1)
                            if p.cpu { Text("CPU").font(.caption2).foregroundStyle(.secondary) }
                        }
                        Text("\(p.score)"); Text("\(p.tags)"); Text("\(p.tagged)")
                    }
                    .font(.callout.monospacedDigit())
                }
            }
        }
        .frame(width: 320, height: min(CGFloat(list.count + 1) * 21, 250))
    }
}

/// Middle of the screen: 3-2-1, what you just hit, and how long until your blaster works again.
struct LaserOverlay: View {
    @EnvironmentObject var game: GameState

    var body: some View {
        if let info = game.laserHere, game.laserPlaying {
            ZStack {
                TimelineView(.periodic(from: .now, by: 0.1)) { _ in
                    let now = raceClock()
                    let down = game.laserMyDown(now)
                    if info.match.phase == .countdown {
                        let n = Int(info.remaining(now).rounded(.up))
                        Text(n > 0 ? "\(n)" : "GO!")
                            .font(.system(size: 96, weight: .heavy, design: .rounded)).foregroundStyle(.white).shadow(color: .black.opacity(0.6), radius: 6)
                            .padding(.bottom, 120)
                    } else if down > 0 {
                        VStack(spacing: 4) {
                            Text("BLASTER OFFLINE").font(.title3.bold())
                            Text(String(format: "%.1f", down)).font(.system(size: 40, weight: .heavy, design: .rounded)).monospacedDigit()
                            ProgressView(value: 1 - down / kLaserPlayerDown).frame(width: 160).tint(.red)
                            Text("Run!").font(.caption)
                        }
                        .foregroundStyle(.white)
                        .padding(12)
                        .background(Color.red.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
                        .padding(.top, 190)
                    }
                }
                if let p = game.laserPopup {
                    Text(p.points > 0 ? "+\(p.points)  \(p.text)" : p.text)
                        .font(.title3.bold()).foregroundStyle(p.points > 0 ? .yellow : .white)
                        .shadow(color: .black.opacity(0.8), radius: 3)
                        .padding(.bottom, 90)
                        .id(p.id)
                        .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(.easeOut(duration: 0.15), value: game.laserPopup)
        }
    }
}

/// "Alex is starting laser tag!" in every other room.
struct LaserInviteBanner: View {
    @EnvironmentObject var game: GameState

    var body: some View {
        let open = game.laserMatches.filter { rid, i in
            i.match.phase == .lobby && i.match.player(game.myID) == nil && rid != game.currentRoomID && !game.dismissedLaser.contains(rid)
        }
        ForEach(open.keys.sorted(), id: \.self) { rid in
            let info = open[rid]!
            HStack(spacing: 10) {
                Text("🔫").font(.title2)
                VStack(alignment: .leading, spacing: 1) {
                    Text("\(info.match.organizerName) is starting laser tag in \(game.rooms.first { $0.id == rid }?.name ?? "the arena")!").font(.callout.bold())
                    TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                        Text("Starts in \(Int(info.remaining(raceClock()).rounded(.up))) s · \(info.match.players.count) of \(info.match.config.capacity) in")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Button("Join") { game.joinLaser(rid) }.disabled(info.match.players.count >= info.match.config.capacity)
                Button { game.dismissedLaser.insert(rid) } label: { Image(systemName: "xmark") }.buttonStyle(.plain)
            }
            .padding(10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        }
    }
}
