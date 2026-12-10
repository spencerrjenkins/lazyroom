import SwiftUI

// MARK: - Kitchen

struct KitchenPanel: View {
    @EnvironmentObject var game: GameState
    @ViewState private var tab = 0

    private func nearest(_ kind: FurnitureKind) -> RoomItem? {
        guard let room = game.currentRoom, let me = game.me else { return nil }
        let at = SIMD2(me.pos.x, me.pos.z)
        return room.items.filter { $0.kind == kind && game.edgeDistance($0, at) < kKitchenReach }
            .min { game.edgeDistance($0, at) < game.edgeDistance($1, at) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("🍳 Kitchen").font(.title2.bold())
                Spacer()
                Button("Close") { game.panel = nil }.keyboardShortcut(.cancelAction)
            }
            HStack(alignment: .top, spacing: 14) {
                VStack(alignment: .leading, spacing: 12) {
                    fridgeSection
                    basketSection
                    stoveSection
                }
                .frame(width: 390)
                Divider()
                recipes.frame(width: 270)
            }
        }
        .padding(16)
        .frame(width: 720, height: 590)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .shadow(radius: 20)
    }

    private var fridgeSection: some View {
        GroupBox("Fridge") {
            if nearest(.fridge) != nil {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 70), spacing: 4)], spacing: 4) {
                    ForEach(Ingredient.allCases.filter { $0.inFridge && !$0.isChopped }) { ing in
                        Button { game.client?.send(.cookTake(ing)) } label: {
                            VStack(spacing: 1) { Text(ing.emoji).font(.title3); Text(ing.label).font(.caption2).lineLimit(1) }
                                .frame(maxWidth: .infinity)
                        }
                        .disabled(game.basket.count >= kBasketSize)
                    }
                }
            } else {
                Text("Walk closer to a fridge.").font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var basketSection: some View {
        GroupBox("Your hands (\(game.basket.count) of \(kBasketSize))") {
            VStack(alignment: .leading, spacing: 4) {
                if game.basket.isEmpty { Text("Nothing yet. Take something from the fridge.").font(.caption).foregroundStyle(.secondary) }
                let counter = nearest(.kitchenCounter) != nil
                let stove = nearest(.stove)
                ForEach(Array(game.basket.enumerated()), id: \.offset) { _, ing in
                    HStack(spacing: 6) {
                        Text("\(ing.emoji) \(ing.label)").font(.callout)
                        Spacer()
                        if ing.chopped != nil {
                            Button("🔪 Chop") { game.client?.send(.cookChop(ing)) }
                                .disabled(!counter)
                                .help(counter ? "Chop it on the counter" : "You need to be near a counter")
                        }
                        if let stove {
                            Button("→ Pot") { game.client?.send(.cookAdd(stove: stove.id, ing)) }
                                .disabled(game.stoveStates[stove.id]?.state.cooking != nil || (game.stoveStates[stove.id]?.state.contents.count ?? 0) >= kPotSize)
                        }
                        Button { game.client?.send(.cookDiscard(ing)) } label: { Image(systemName: "trash") }.buttonStyle(.plain)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private var stoveSection: some View {
        GroupBox("Stove") {
            if let stove = nearest(.stove) {
                let st = game.stoveStates[stove.id]
                VStack(alignment: .leading, spacing: 6) {
                    let contents = st?.state.contents ?? []
                    Text(contents.isEmpty ? "The pot's empty." : contents.map(\.emoji).joined(separator: " ") + "  " + contents.map(\.label).joined(separator: ", "))
                        .font(.callout)
                        .lineLimit(2)
                    if let st, let dish = st.state.cooking {
                        TimelineView(.periodic(from: .now, by: 0.2)) { _ in
                            let t = st.elapsed(CACurrentMediaTime())
                            let q = st.state.quality(at: t)
                            VStack(alignment: .leading, spacing: 3) {
                                Text("\(dish.emoji) \(st.state.chef) is cooking \(dish.label.lowercased())…").font(.callout.bold())
                                ProgressView(value: min(t / st.state.burnsAt, 1))
                                    .tint(q == .burnt ? .red : q == .perfect ? .green : .orange)
                                Text(q == .undercooked ? "Not ready: serve it now and it'll be undercooked."
                                     : q == .perfect ? (t < st.state.total ? "Nearly there. It would pass." : "Done! Serve it.")
                                     : "It's burning!").font(.caption)
                            }
                        }
                        HStack {
                            Button("🍽️ Serve") { game.client?.send(.cookServe(stove: stove.id)); game.panel = nil }
                            Button("Scrape it out", role: .destructive) { game.client?.send(.cookEmpty(stove: stove.id)) }
                        }
                    } else {
                        HStack {
                            let dish = DishKind.match(contents)
                            Button("🔥 Cook") { game.client?.send(.cookStart(stove: stove.id)) }.disabled(contents.isEmpty)
                            Button("Empty") { game.client?.send(.cookEmpty(stove: stove.id)) }.disabled(contents.isEmpty)
                            if !contents.isEmpty { Text("This makes: \(dish.emoji) \(dish == .mysteryStew ? "…something." : dish.label)").font(.caption) }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Text("Walk closer to a stove.").font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var recipes: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Recipe book").font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(DishKind.allCases.filter { $0 != .mysteryStew }) { d in
                        VStack(alignment: .leading, spacing: 1) {
                            Text("\(d.emoji) \(d.label)").font(.callout.bold())
                            Text(d.ingredients.map(\.label).joined(separator: " + ") + " · \(Int(d.cookSeconds)) s").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Text("🫕 Anything else: mystery stew. No refunds.").font(.caption).foregroundStyle(.secondary)
                    Text("Serve it, then F to eat or T to throw it at someone.").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}

// MARK: - Pool

struct PoolHUD: View {
    @EnvironmentObject var game: GameState
    let item: UInt32

    var body: some View {
        let info = game.poolInfos[item]
        VStack {
            HStack(spacing: 14) {
                if let info {
                    ForEach(Array(info.players.enumerated()), id: \.offset) { i, _ in
                        let on = info.turn == i && info.phase != .over
                        Text("\(info.names[i]) · \(info.groups.indices.contains(i) ? PoolTable.groupName(info.groups[i]) : "")")
                            .fontWeight(on ? .bold : .regular)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Capsule().fill(on ? Color.green.opacity(0.5) : .clear))
                    }
                    if info.moon { Text("🌙 low gravity").font(.caption.bold()) }
                    if info.cueGag > 0 && info.current == game.myID && info.phase == .aiming {
                        Text(["", "🦆 Your cue is a duck.", "🥖 Your cue is a baguette.", "🟢 Your cue is a pool noodle."][info.cueGag]).font(.caption.bold())
                    }
                }
                if info?.phase == .over { Button("Rack 'em") { game.poolRerack() } }
                Button("Leave table") { game.closePool() }
            }
            .padding(8)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            .padding(.top, 72)
            if let t = info?.message, !t.isEmpty, game.poolBanner == nil {
                Text(t).font(.callout).padding(6).background(.black.opacity(0.5), in: Capsule()).foregroundStyle(.white)
            }
            Spacer()
            if game.poolMyTurn {
                TimelineView(.animation) { _ in
                    let power = game.poolAim.power(CACurrentMediaTime())
                    let e = game.poolAim.elevation
                    VStack(spacing: 5) {
                        HStack(spacing: 8) {
                            Text("Power").font(.caption.bold())
                            ProgressView(value: Double(power)).frame(width: 220)
                                .tint(power > 0.85 ? .red : .green)
                        }
                        HStack(spacing: 8) {
                            Text("Strike").font(.caption.bold())
                            Text(e < 0.05 ? "center of the ball" : e < 0.4 ? "above center" : e < 0.8 ? "high on the ball" : "the very top (bad idea)")
                                .font(.caption).foregroundStyle(e >= 0.8 ? .red : .primary).frame(width: 220, alignment: .leading)
                        }
                        Text("Mouse/A D: aim · W S: cue height · hold click or Space, let go to shoot · Esc: leave")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    .padding(8)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                }
                .padding(.bottom, 170)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct PoolBannerView: View {
    let banner: PoolBanner
    var body: some View {
        VStack {
            Spacer()
            Text(banner.text)
                .font(banner.big ? .system(size: 34, weight: .heavy, design: .rounded) : .title3.bold())
                .multilineTextAlignment(.center)
                .foregroundStyle(banner.big ? Color.yellow : .white)
                .shadow(color: .black, radius: 3)
                .padding(16)
                .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 14))
                .padding(.horizontal, 90)
            Spacer()
        }
        .id(banner.id)
    }
}

/// Your monitor takes a pool ball to the face.
struct ScreenCrackOverlay: View {
    let start: Double

    var body: some View {
        TimelineView(.animation) { _ in
            let t = CACurrentMediaTime() - start
            Canvas { ctx, size in
                let alpha = t < 5 ? 1.0 : max(0, 1 - (t - 5) / 1.5)
                var rng = SplitMix64(seed: UInt64(start * 1000))
                let hit = CGPoint(x: size.width * 0.52, y: size.height * 0.46)
                ctx.fill(Path(ellipseIn: CGRect(x: hit.x - 9, y: hit.y - 9, width: 18, height: 18)), with: .color(.white.opacity(0.75 * alpha)))
                // Spiderweb rings around the impact, broken up so they don't look drawn with a compass.
                for ring in 0..<4 {
                    let radius = CGFloat(ring + 1) * 46 + CGFloat.random(in: -8...8, using: &rng)
                    var path = Path()
                    let n = 12
                    for k in 0...n where k == n || Int.random(in: 0..<5, using: &rng) > 0 {
                        let a = CGFloat(k % n) / CGFloat(n) * 2 * .pi
                        let w = radius * CGFloat.random(in: 0.86...1.12, using: &rng)
                        let q = CGPoint(x: hit.x + cos(a) * w, y: hit.y + sin(a) * w)
                        if k == 0 { path.move(to: q) } else { path.addLine(to: q) }
                    }
                    ctx.stroke(path, with: .color(.black.opacity(0.45 * alpha)), lineWidth: 2.5)
                    ctx.stroke(path, with: .color(.white.opacity(0.8 * alpha)), lineWidth: 1)
                }
                for _ in 0..<26 {
                    var a = CGFloat.random(in: 0..<(2 * .pi), using: &rng)
                    var p = hit
                    var path = Path()
                    path.move(to: p)
                    let segments = Int.random(in: 4...9, using: &rng)
                    for s in 0..<segments {
                        a += CGFloat.random(in: -0.45...0.45, using: &rng)
                        let len = CGFloat.random(in: 40...160, using: &rng)
                        p = CGPoint(x: p.x + cos(a) * len, y: p.y + sin(a) * len)
                        path.addLine(to: p)
                        if s > 1, Int.random(in: 0..<3, using: &rng) == 0 {
                            let b = a + CGFloat.random(in: 0.5...1.1, using: &rng) * (Bool.random(using: &rng) ? 1 : -1)
                            path.addLine(to: CGPoint(x: p.x + cos(b) * len * 0.6, y: p.y + sin(b) * len * 0.6))
                            path.move(to: p)
                        }
                    }
                    ctx.stroke(path, with: .color(.black.opacity(0.55 * alpha)), lineWidth: 3)
                    ctx.stroke(path, with: .color(.white.opacity(0.9 * alpha)), lineWidth: 1.2)
                }
            }
        }
    }
}

// MARK: - Chase

struct ChaseHUD: View {
    @EnvironmentObject var game: GameState
    let room: Room
    @ViewState private var showRecords = false

    var body: some View {
        let race = game.shownRace(room.id)
        VStack(spacing: 6) {
            Text("👹 \(room.name)").font(.headline)
            if let race {
                raceView(race)
            } else {
                Text("Start a chase: everyone who joins runs. Last one caught wins.").font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Button { game.startRace() } label: { Label("Start a chase", systemImage: "figure.run") }
                    Menu {
                        ForEach(ArenaSize.allCases) { sz in Button(sz.label) { game.newArena(sz) } }
                    } label: { Label("New arena", systemImage: "shuffle") }
                        .fixedSize()
                    Button { showRecords.toggle() } label: { Image(systemName: "trophy") }.help("Longest survivals")
                }
            }
            if showRecords || race?.race.phase == .done { RecordsList(records: room.records, title: "LONGEST SURVIVALS") }
        }
        .padding(10)
        .frame(minWidth: 300)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder private func raceView(_ info: RaceInfo) -> some View {
        let r = info.race
        switch r.phase {
        case .lobby:
            TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                Text("👹 Chase starts in \(Int(info.remaining(raceClock()).rounded(.up))) s").font(.callout.bold())
            }
            Text("Running: " + r.participants.compactMap { game.peers[$0]?.profile.name }.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary)
            if !r.participants.contains(game.myID) { Button("Join the chase") { game.joinRace(room.id) } }
        case .countdown:
            Text("👹 They're waking up…").font(.callout.bold())
        case .running:
            TimelineView(.periodic(from: .now, by: 0.1)) { _ in
                let e = info.elapsed(raceClock())
                Text(formatTime(e) + "  / " + formatTime(kRaceMaxSeconds)).font(.title2.monospacedDigit().bold())
            }
            Text("\(r.participants.count - r.finishers.count) still alive" + (r.participants.contains(game.myID) ? "" : " · you're watching")).font(.caption).foregroundStyle(.secondary)
            if game.chasing {
                HStack(spacing: 6) {
                    Text("Sprint").font(.caption.bold())
                    ProgressView(value: Double(game.staminaShown)).frame(width: 150).tint(game.staminaShown < 0.2 ? .red : .green)
                }
            } else if r.finishers.contains(where: { $0.id == game.myID }) {
                Text("👻 You've been caught. Haunt the others.").font(.caption)
            }
        case .done:
            Text("👹 Results").font(.callout.bold())
            let ranked = r.finishers.sorted { $0.seconds > $1.seconds }
            ForEach(Array(ranked.enumerated()), id: \.offset) { i, f in
                HStack {
                    Text(i < 3 ? ["🥇", "🥈", "🥉"][i] : "#\(i + 1)")
                    Text(f.name)
                    Spacer()
                    Text(formatTime(f.seconds)).monospacedDigit()
                }
                .font(.callout)
                .frame(width: 220)
            }
            ResultsButtons(again: "Run again", left: info.remaining) { game.startRace() }
        }
    }
}

struct JumpScareOverlay: View {
    let scare: JumpScare

    var body: some View {
        TimelineView(.animation) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            ZStack {
                Color.black
                if let img = LurkerArt.image(scare.face) {
                    Image(decorative: img, scale: 1)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .scaleEffect(1.25)
                        .offset(x: 14 * sin(t * 90), y: 14 * cos(t * 73))
                }
            }
        }
    }
}

struct DangerVignette: View {
    let level: Float
    var body: some View {
        RadialGradient(colors: [.clear, Color.red.opacity(Double(level) * 0.75)], center: .center, startRadius: 160, endRadius: 720)
            .ignoresSafeArea()
    }
}

/// Which keys do what, for anyone wondering.
struct NearbyHint: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.callout.weight(.semibold))
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(.black.opacity(0.55), in: Capsule())
            .foregroundStyle(.white)
    }
}

// MARK: - Cat editor

struct CatPreview: View {
    let cat: CatProfile
    var body: some View {
        let u: CGFloat = CGFloat(cat.size)
        ZStack {
            // Tail, body.
            Capsule().fill(cat.accent.color).frame(width: 10 * u, height: 50 * u).rotationEffect(.degrees(30)).offset(x: 34 * u, y: 8 * u)
            Ellipse().fill(cat.fur.color).frame(width: 74 * u, height: 62 * u).offset(y: 22 * u)
            if cat.pattern == .tuxedo { Ellipse().fill(.white).frame(width: 34 * u, height: 42 * u).offset(y: 28 * u) }
            if cat.pattern == .tabby { ForEach(0..<3, id: \.self) { i in Capsule().fill(cat.accent.color).frame(width: 40 * u, height: 5 * u).offset(y: (10 + CGFloat(i) * 13) * u) } }
            if cat.pattern == .spotted { ForEach(0..<4, id: \.self) { i in Circle().fill(cat.accent.color).frame(width: 12 * u).offset(x: CGFloat([-18, 16, -8, 20][i]) * u, y: CGFloat([14, 18, 34, 38][i]) * u) } }
            if cat.pattern == .calico {
                Circle().fill(cat.accent.color).frame(width: 30 * u).offset(x: -14 * u, y: 16 * u)
                Circle().fill(.white).frame(width: 26 * u).offset(x: 14 * u, y: 32 * u)
            }
            // Head.
            Triangle().fill(cat.pattern == .siamese ? cat.accent.color : cat.fur.color).frame(width: 18 * u, height: 22 * u).offset(x: -20 * u, y: -44 * u)
            Triangle().fill(cat.pattern == .siamese ? cat.accent.color : cat.fur.color).frame(width: 18 * u, height: 22 * u).offset(x: 20 * u, y: -44 * u)
            Circle().fill(cat.fur.color).frame(width: 60 * u).offset(y: -22 * u)
            if cat.pattern == .siamese { Ellipse().fill(cat.accent.color).frame(width: 42 * u, height: 32 * u).offset(y: -18 * u) }
            Circle().fill(cat.eyes.color).frame(width: 13 * u).offset(x: -12 * u, y: -26 * u)
            Circle().fill(cat.eyes.color).frame(width: 13 * u).offset(x: 12 * u, y: -26 * u)
            Capsule().fill(.black).frame(width: 3.5 * u, height: 10 * u).offset(x: -12 * u, y: -26 * u)
            Capsule().fill(.black).frame(width: 3.5 * u, height: 10 * u).offset(x: 12 * u, y: -26 * u)
            Circle().fill(Color.pink).frame(width: 6 * u).offset(y: -15 * u)
            // Collar and accessory.
            Capsule().fill(cat.collar.color).frame(width: 40 * u, height: 7 * u).offset(y: 6 * u)
            switch cat.accessory {
            case .none: EmptyView()
            case .bell: Circle().fill(.yellow).frame(width: 12 * u).offset(y: 13 * u)
            case .bow: HStack(spacing: 0) { Triangle().fill(cat.collar.color).rotationEffect(.degrees(90)).frame(width: 14 * u, height: 14 * u); Triangle().fill(cat.collar.color).rotationEffect(.degrees(-90)).frame(width: 14 * u, height: 14 * u) }.offset(y: 8 * u)
            case .partyHat: Triangle().fill(cat.collar.color).frame(width: 24 * u, height: 32 * u).offset(y: -66 * u)
            case .crown: CrownShape().fill(.yellow).frame(width: 34 * u, height: 18 * u).offset(y: -56 * u)
            case .wizardHat: Triangle().fill(Color.purple).frame(width: 40 * u, height: 42 * u).offset(y: -70 * u)
            }
        }
        .frame(width: 130, height: 150)
    }
}

struct CatEditor: View {
    @Binding var profile: AvatarProfile

    private var cat: Binding<CatProfile> {
        Binding(get: { profile.cat ?? CatProfile() }, set: { profile.cat = $0 })
    }
    private var hasCat: Binding<Bool> {
        Binding(get: { profile.cat != nil }, set: { profile.cat = $0 ? (profile.cat ?? CatProfile()) : nil })
    }

    var body: some View {
        HStack(alignment: .top, spacing: 18) {
            VStack {
                if let c = profile.cat { CatPreview(cat: c) } else { Text("No cat :(").frame(width: 130, height: 150).foregroundStyle(.secondary) }
                Button("Surprise me") {
                    var c = cat.wrappedValue
                    c.pattern = CatPattern.allCases.randomElement()!
                    c.accessory = CatAccessory.allCases.randomElement()!
                    c.personality = CatPersonality.allCases.randomElement()!
                    c.fur = RGB(hex: [0xE8A25C, 0x8C8C94, 0x2E2A2A, 0xF2E6D0, 0xB56A3A, 0xD9C2A0].randomElement()!)
                    c.accent = RGB(hex: [0x9C5A28, 0x3A3A40, 0x1A1616, 0xC9A06A, 0x5A3420].randomElement()!)
                    c.eyes = RGB(hex: [0x62C462, 0xE8C23A, 0x4FA8E8, 0xE8843A].randomElement()!)
                    c.collar = RGB(hex: AvatarProfile.palette.randomElement()!)
                    c.size = Float.random(in: 0.8...1.3)
                    profile.cat = c
                }
                .disabled(profile.cat == nil)
            }
            Form {
                Toggle("I have a cat", isOn: hasCat)
                if profile.cat != nil {
                    TextField("Name", text: cat.name)
                    Picker("Pattern", selection: cat.pattern) { ForEach(CatPattern.allCases) { Text($0.label).tag($0) } }
                    ColorPicker("Fur", selection: cat.fur.asColor, supportsOpacity: false)
                    ColorPicker("Markings", selection: cat.accent.asColor, supportsOpacity: false)
                    ColorPicker("Eyes", selection: cat.eyes.asColor, supportsOpacity: false)
                    ColorPicker("Collar", selection: cat.collar.asColor, supportsOpacity: false)
                    Picker("Wearing", selection: cat.accessory) { ForEach(CatAccessory.allCases) { Text($0.label).tag($0) } }
                    Picker("Personality", selection: cat.personality) { ForEach(CatPersonality.allCases) { Text($0.label).tag($0) } }
                    LabeledContent("Size") { Slider(value: cat.size, in: 0.6...1.6) }
                }
            }
            .formStyle(.grouped)
            .frame(minWidth: 330)
        }
    }
}
