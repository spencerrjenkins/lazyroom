import AppKit
import SwiftUI

struct EditPanel: View {
    @EnvironmentObject var game: GameState
    @Binding var showNewRoom: Bool
    @ViewState private var confirmDelete = false
    @ViewState private var roomName = ""
    @FocusState private var naming: Bool

    /// Return, clicking elsewhere and closing the panel all count as "done typing".
    private func commitName(_ id: UInt32? = nil) {
        guard let room = game.currentRoom, id == nil || id == room.id, !roomName.limited(32).isEmpty, roomName.limited(32) != room.name else { return }
        game.updateRoomSettings { $0.name = roomName }
    }

    private func catalog(_ title: String, _ kinds: [FurnitureKind]) -> some View {
        GroupBox(title) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 74), spacing: 6)], spacing: 6) {
                ForEach(kinds) { k in
                    Button { game.addItem(k) } label: {
                        VStack(spacing: 3) {
                            Image(systemName: k.spec.symbol).font(.title3)
                            Text(k.spec.label).font(.caption2).lineLimit(1)
                        }
                        .frame(maxWidth: .infinity, minHeight: 44)
                    }
                }
            }
            .padding(4)
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Edit room").font(.headline)
                Text("Click to select · drag to move (hold ⌥ for no snapping) · R rotate · ⌫ delete")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if game.roomLock != .none {
                    Label(game.roomLock == .running ? "A run is on: editing is paused." : "This layout is part of the challenge. Furniture and toys stay put; you can still rename it and change its colors, or generate a new one.",
                          systemImage: "lock.fill")
                        .font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if game.roomLock == .none {
                if let pid = game.selectedPropID, let st = game.propStates[pid] {
                    GroupBox("\(st.kind.emoji) \(st.kind.label)") {
                        Button(role: .destructive) { game.removeSelectedProp() } label: { Label("Remove", systemImage: "trash") }
                            .padding(4)
                    }
                }

                if let item = game.selectedItem {
                    GroupBox(item.kind.spec.label) {
                        VStack(alignment: .leading, spacing: 8) {
                            if item.kind.spec.isEffect {
                                Toggle("On", isOn: Binding(get: { item.isOn }, set: { v in game.updateSelected { $0.on = v } }))
                            }
                            ColorPicker("Color", selection: Binding(
                                get: { item.color.color },
                                set: { c in game.updateSelected { $0.color = RGB(c) } }
                            ), supportsOpacity: false)
                            HStack {
                                Button { game.rotateSelected() } label: { Label("Rotate", systemImage: "rotate.right") }
                                Button { game.duplicateSelected() } label: { Label("Copy", systemImage: "plus.square.on.square") }
                                Button(role: .destructive) { game.deleteSelected() } label: { Image(systemName: "trash") }
                            }
                        }
                        .padding(4)
                    }
                }

                catalog("Add furniture", FurnitureKind.allCases.filter { !$0.spec.isEffect && !$0.isMazePiece && !$0.isArenaPiece && !$0.isLaserPiece })
                catalog("Add effects", FurnitureKind.allCases.filter { $0.spec.isEffect && !$0.isMazePiece && !$0.isArenaPiece && !$0.isLaserPiece })
                catalog("Maze pieces", FurnitureKind.allCases.filter { $0.isMazePiece })
                catalog("Obstacle pieces", FurnitureKind.allCases.filter { $0.isArenaPiece })
                Text("A start pad plus a trophy turns any room into a timed course. Teleporters link to the other pad of the same color.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                GroupBox("Add toys") {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 74), spacing: 6)], spacing: 6) {
                        ForEach(PropKind.allCases.filter { $0 != .dish }) { k in
                            Button { game.spawnProp(k) } label: {
                                VStack(spacing: 3) {
                                    Text(k.emoji).font(.title3)
                                    Text(k.label).font(.caption2).lineLimit(1)
                                }
                                .frame(maxWidth: .infinity, minHeight: 44)
                            }
                        }
                    }
                    .padding(4)
                    if !game.propStates.isEmpty {
                        Button("Remove all toys in this room", role: .destructive) { game.removeAllProps() }
                            .font(.caption)
                            .padding(.horizontal, 4)
                    }
                }
                }

                if let room = game.currentRoom {
                    GroupBox("Room") {
                        VStack(alignment: .leading, spacing: 8) {
                            TextField("Name", text: $roomName)
                                .textFieldStyle(.roundedBorder)
                                .focused($naming)
                                .onSubmit { commitName() }
                                .onChange(of: naming) { if !naming { commitName() } }
                                .onDisappear { commitName(room.id) }
                            if !room.isChallenge {
                                Stepper(value: Binding(get: { Double(room.width) }, set: { v in game.updateRoomSettings { $0.width = Float(v) } }),
                                        in: Double(kRoomSizeRange.lowerBound)...Double(kRoomSizeRange.upperBound), step: 0.5) {
                                    Text("Width \(room.width, specifier: "%.1f") m")
                                }
                                Stepper(value: Binding(get: { Double(room.depth) }, set: { v in game.updateRoomSettings { $0.depth = Float(v) } }),
                                        in: Double(kRoomSizeRange.lowerBound)...Double(kRoomSizeRange.upperBound), step: 0.5) {
                                    Text("Depth \(room.depth, specifier: "%.1f") m")
                                }
                            } else {
                                Text(room.arena != nil ? "Arenas keep their size. Use New arena in the arena panel for a different one."
                                     : room.laser != nil ? "Laser tag maps keep their size. Use New map in the laser tag panel for a different one."
                                     : room.parkour != nil ? "The course goes on forever, so there's no size to change."
                                     : "Maze rooms keep their size. Use New maze in the maze panel for a different one.")
                                    .font(.caption).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if room.parkour == nil {
                            ColorPicker("Walls", selection: Binding(get: { room.wallColor.color },
                                                                    set: { c in game.updateRoomSettings { $0.wallColor = RGB(c) } }), supportsOpacity: false)
                            ColorPicker("Floor", selection: Binding(get: { room.floorColor.color },
                                                                    set: { c in game.updateRoomSettings { $0.floorColor = RGB(c) } }), supportsOpacity: false)
                            }
                            HStack {
                                Button { showNewRoom = true } label: { Label("New room", systemImage: "plus") }
                                Spacer()
                                Button(role: .destructive) { confirmDelete = true } label: { Label("Delete", systemImage: "trash") }
                                    .disabled(game.rooms.count <= 1 || game.roomLock == .running)
                            }
                        }
                        .padding(4)
                    }
                    .onAppear { roomName = room.name }
                    .onChange(of: game.currentRoomID) { roomName = game.currentRoom?.name ?? "" }
                    .onChange(of: room.name) { if !naming { roomName = room.name } }
                }

                // No Return shortcut here: Return opens chat in the room (and confirms text fields).
                Button("Done") { game.editMode = false; game.view?.focus() }
            }
            .padding(12)
        }
        .frame(width: 280)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .confirmationDialog("Delete \(game.currentRoom?.name ?? "this room") for everyone?", isPresented: $confirmDelete) {
            Button("Delete room", role: .destructive) { game.deleteCurrentRoom() }
        }
    }
}

struct NewRoomSheet: View {
    @EnvironmentObject var game: GameState
    @Environment(\.dismiss) var dismiss
    @ViewState private var name = ""
    @ViewState private var template = GameState.RoomTemplate.empty
    @ViewState private var mazeSize = MazeSize.medium
    @ViewState private var arenaSize = ArenaSize.medium
    @ViewState private var level = 3
    @ViewState private var ramp = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New room").font(.title2.bold())
            TextField("Name", text: $name, prompt: Text(template.rawValue))
                .textFieldStyle(.roundedBorder)
            Picker("Start from", selection: $template) {
                ForEach(GameState.RoomTemplate.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.radioGroup)
            if template == .maze {
                Picker("Size", selection: $mazeSize) {
                    ForEach(MazeSize.allCases) { Text($0.label).tag($0) }
                }
                Text("A randomly generated maze built from furniture: hedges, library stacks, crates and neon walls. It has teleporters, toys in dead ends, timed runs and races you can invite everyone to.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if template == .arena {
                Picker("Size", selection: $arenaSize) {
                    ForEach(ArenaSize.allCases) { Text($0.label).tag($0) }
                }
                Text("A challenge map: start a chase and flat-faced lurkers hunt everyone who joined. They only get faster. Sprint, jump low walls (they can't), crouch through gaps, grab energy drinks. Longest survivor wins.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if template == .parkour {
                HStack {
                    Slider(value: Binding(get: { Double(level) }, set: { level = Int($0.rounded()) }), in: 1...10, step: 1) { Text("Difficulty") }
                    Text("\(level) · \(ParkourInfo.levelName(level))").font(.callout).frame(width: 120, alignment: .leading)
                }
                Toggle("Gets harder the farther you go", isOn: $ramp)
                Text("A course in the sky that never ends: jumps, beams, hurdles, crawl gates, moving platforms, bouncers and tiles that crumble. Three lives, a checkpoint every \(kParkourCheckpointEvery) platforms. Everyone gets the same course, and you can change the difficulty any time.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if template == .laser {
                Text("2 to 4 teams, or everyone for themselves, up to \(kLaserMaxPlayers) players with CPU players filling in. Chase-arena cover, with blocks of tight maze in between. You pick the teams when you start a match.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Create & go there") { game.createRoom(name: name, template: template, mazeSize: mazeSize, arenaSize: arenaSize,
                                                                      parkour: ParkourInfo(seed: 0, level: level, ramp: ramp), laser: GameState.savedLaserConfig()); dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 360)
    }
}

struct SettingsSheet: View {
    @EnvironmentObject var game: GameState
    @Environment(\.dismiss) var dismiss

    /// Refresh rate of the screen the game window is on (the most it can show).
    private var screenHz: Int? {
        let screen = NSApp?.keyWindow?.screen ?? NSScreen.main
        return screen.map { $0.maximumFramesPerSecond }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Settings").font(.title2.bold())
            HStack {
                ForEach(RenderSettings.presets, id: \.0) { name, preset in
                    Button { game.settings = game.settings.applying(preset) } label: {
                        Label(name, systemImage: game.settings.looksLike(preset) ? "checkmark.circle.fill" : "circle")
                    }
                }
            }
            Form {
                Section("Graphics") {
                    Picker("Light and shadow", selection: $game.settings.effects) {
                        Text("Off (flat, coolest)").tag(0)
                        Text("Standard (sun shadows, glow)").tag(1)
                        Text("Ultra (lamps, finer shadows, more sparks)").tag(2)
                    }
                    Picker("Resolution", selection: $game.settings.renderScale) {
                        Text("Automatic (as sharp as this Mac can manage)").tag(Float(0))
                        Text("50%").tag(Float(0.5))
                        Text("75%").tag(Float(0.75))
                        Text("100% (native Retina)").tag(Float(1.0))
                        Text("150%").tag(Float(1.5))
                        Text("200% (4× the pixels)").tag(Float(2))
                    }
                    Toggle("Smooth edges (4× MSAA, nearly free on Apple GPUs)", isOn: $game.settings.msaa)
                    Picker("Frame rate", selection: $game.settings.maxFPS) {
                        Text(screenHz.map { "As fast as the display (\($0))" } ?? "As fast as the display").tag(0)
                        Text("30").tag(30)
                        Text("60").tag(60)
                        Text("120").tag(120)
                    }
                    if let hz = screenHz, hz < game.settings.maxFPS {
                        Text("This display refreshes \(hz) times a second, so it can't show more than \(hz) fps.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section("Depth of field") {
                    LabeledContent("Blur") {
                        HStack {
                            Slider(value: $game.settings.dofAmount, in: 0...1)
                            Text(game.settings.dofAmount < 0.005 ? "Off" : "\(Int((game.settings.dofAmount * 100).rounded()))%")
                                .monospacedDigit().frame(width: 42, alignment: .trailing)
                        }
                    }
                    Picker("Focus", selection: $game.settings.dofAuto) {
                        Text("Automatic").tag(true)
                        Text("Fixed distance").tag(false)
                    }
                    .disabled(game.settings.dofAmount < 0.005)
                    if !game.settings.dofAuto {
                        LabeledContent("Distance") {
                            HStack {
                                Slider(value: $game.settings.dofDistance, in: 1...30)
                                Text(String(format: "%.1f m", game.settings.dofDistance)).monospacedDigit().frame(width: 52, alignment: .trailing)
                            }
                        }
                        .disabled(game.settings.dofAmount < 0.005)
                    }
                    Text("Blurs what's nearer or farther than the focus. Automatic focuses on whatever the crosshair is on, or on you in third person. Name tags always stay sharp.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Toggle("Show frame counter", isOn: $game.settings.showFPS)
                Section("First-person mouse look") {
                    LabeledContent("Sensitivity") {
                        HStack {
                            Slider(value: $game.settings.mouseSensitivity, in: 0.2...3.0)
                            Text(String(format: "%.1f×", game.settings.mouseSensitivity))
                                .monospacedDigit().frame(width: 38, alignment: .trailing)
                        }
                    }
                    Toggle("Invert vertical look", isOn: $game.settings.invertY)
                }
                Section("Experimental") {
                    Toggle("Unlimited drones (no maximum, they never power down)", isOn: Binding(
                        get: { game.houseOptions.unlimitedDrones },
                        set: { v in var o = game.houseOptions; o.unlimitedDrones = v; game.setHouseOptions(o) }))
                    Text("For everyone in this house. Hundreds of drones will slow things down, and that is rather the point. Each person's still fires at most about 3 a second.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Power down every drone in the house", role: .destructive) { game.recallAllDrones() }
                }
            }
            .formStyle(.grouped)
            .frame(height: 500)      // scrolls: there's more here than fits a small laptop
            Text("Maximum uses everything this Mac has while something moves, and the battery to match. When nothing moves, LazyRoom still does no GPU work at all and the frame counter reads 0.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520)
    }
}
