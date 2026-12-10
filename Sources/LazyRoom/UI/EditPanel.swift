import AppKit
import SwiftUI

struct EditPanel: View {
    @EnvironmentObject var game: GameState
    @Binding var showNewRoom: Bool
    @ViewState private var confirmDelete = false
    @ViewState private var roomName = ""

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

                catalog("Add furniture", FurnitureKind.allCases.filter { !$0.spec.isEffect && !$0.isMazePiece && !$0.isArenaPiece })
                catalog("Add effects", FurnitureKind.allCases.filter { $0.spec.isEffect && !$0.isMazePiece && !$0.isArenaPiece })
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
                                .onSubmit { game.updateRoomSettings { $0.name = roomName } }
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
                                Text(room.arena != nil ? "Arenas keep their size. Use New arena in the arena panel for a different one." : "Maze rooms keep their size. Use New maze in the maze panel for a different one.")
                                    .font(.caption).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            ColorPicker("Walls", selection: Binding(get: { room.wallColor.color },
                                                                    set: { c in game.updateRoomSettings { $0.wallColor = RGB(c) } }), supportsOpacity: false)
                            ColorPicker("Floor", selection: Binding(get: { room.floorColor.color },
                                                                    set: { c in game.updateRoomSettings { $0.floorColor = RGB(c) } }), supportsOpacity: false)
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
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Create & go there") { game.createRoom(name: name, template: template, mazeSize: mazeSize, arenaSize: arenaSize); dismiss() }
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
                    Button(name) {
                        var s = preset
                        s.showFPS = game.settings.showFPS
                        s.mouseSensitivity = game.settings.mouseSensitivity
                        s.invertY = game.settings.invertY
                        game.settings = s
                    }
                }
            }
            Form {
                Picker("Resolution", selection: $game.settings.renderScale) {
                    Text("50% (fastest)").tag(Float(0.5))
                    Text("75%").tag(Float(0.75))
                    Text("100% (native Retina)").tag(Float(1.0))
                }
                Toggle("Smooth edges (4× MSAA, nearly free on Apple GPUs)", isOn: $game.settings.msaa)
                Picker("Frame rate cap", selection: $game.settings.maxFPS) {
                    Text("30").tag(30)
                    Text("60").tag(60)
                    Text("120 (ProMotion)").tag(120)
                }
                if let hz = screenHz, hz < game.settings.maxFPS {
                    Text("This display refreshes \(hz) times a second, so it can't show more than \(hz) fps. On a 120 Hz screen (MacBook Pro, many external monitors) this cap applies.")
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
            Text("LazyRoom draws only while something moves. When nobody is moving, it does no GPU work at all, so the frame counter reads 0.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}
