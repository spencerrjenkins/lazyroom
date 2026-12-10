import AppKit
import Network
import SwiftUI
import simd

/// Render-side state for one avatar. Deliberately not @Published: positions
/// change 60 times a second and must not trigger SwiftUI updates.
final class AvatarState {
    let id: UInt32
    var profile: AvatarProfile
    var pos: SIMD3<Float>
    var targetPos: SIMD3<Float>
    var yaw: Float
    var targetYaw: Float
    var walking = false
    var lastHeard = CACurrentMediaTime()   // last pose from the network (remote avatars)
    var walkPhase: Float = 0
    var emote: Emote = .none
    var emoteStart: Double = 0
    var emoteSeq = false
    var crouching = false
    var sprinting = false
    var crouchAmount: Float = 0        // smoothed 0...1, for drawing

    var bubbleText: String?
    var bubbleToken = 0
    var nameLabel: LabelTexture?
    var nameKey = ""
    var bubbleLabel: LabelTexture?
    var bubbleKey = ""

    init(id: UInt32, profile: AvatarProfile, pose: Pose) {
        self.id = id
        self.profile = profile
        pos = SIMD3(pose.x, pose.y, pose.z)
        targetPos = pos
        yaw = pose.yaw
        targetYaw = pose.yaw
        walking = pose.walking
        emote = pose.emote
        emoteSeq = pose.emoteSeq
        crouching = pose.crouching
        sprinting = pose.sprinting
        crouchAmount = pose.crouching ? 1 : 0
    }

    var pose: Pose {
        Pose(x: pos.x, y: pos.y, z: pos.z, yaw: wrapAngle(yaw),
             flags: Pose.flags(walking: walking, emote: emote, seq: emoteSeq, crouching: crouching, sprinting: sprinting))
    }

    /// A timed emote (wave, jump, dance) is still playing.
    func emoteBusy(at now: Double) -> Bool {
        guard let d = emote.duration else { return false }
        return now - emoteStart < d
    }
}

/// A drone in the current room, smoothed toward the host's positions.
final class DroneState {
    let id: UInt32
    let owner: UInt32
    var pos: SIMD3<Float>
    var target: SIMD3<Float>
    var yaw: Float = 0
    var tilt: Float = 0
    var lastSeen: Double

    init(id: UInt32, owner: UInt32, pos: SIMD3<Float>, now: Double) {
        self.id = id; self.owner = owner; self.pos = pos; target = pos; lastSeen = now
    }
}

/// A one-shot spark burst (drone swatted, teleport, trophy).
struct Burst {
    var pos: SIMD3<Float>
    var color: RGB
    var start: Double
}

/// Solo run timer: arm on the start pad, the clock starts when you step off, stops at the trophy.
enum MazeTimer: Equatable {
    case idle, armed, running(start: Double), finished(Double)
}

/// Seconds on a clock that keeps counting while the Mac sleeps (CACurrentMediaTime pauses),
/// so a race countdown/clock is still right after the lid was closed.
func raceClock() -> Double { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1e9 }

/// A race as last heard from the host, with the local time it arrived (on `raceClock()`).
struct RaceInfo: Equatable {
    var race: MazeRace
    var received: Double

    func remaining(_ now: Double) -> Double { max(0, race.remaining - (now - received)) }
    func elapsed(_ now: Double) -> Double { race.phase == .running ? race.elapsed + (now - received) : race.elapsed }
}

/// System sounds, with one switch to silence them (headless tests).
enum Sfx {
    static var muted = false
    static func play(_ name: String) { if !muted { NSSound(named: name)?.play() } }
}

func formatTime(_ s: Double) -> String {
    let t = s.clamped(0, 359_999)   // NaN/∞ would crash Int(); nothing real takes 100 hours
    let m = Int(t) / 60
    return String(format: "%d:%04.1f", m, t - Double(m * 60))
}

/// Client-side state of a toy. Positions are smoothed toward the host's
/// physics updates; rolling and spinning are derived locally from motion.
final class PropState {
    let id: UInt32
    var kind: PropKind
    var color: RGB
    var holder: UInt32
    var on: Bool
    var pos: SIMD3<Float>
    var target: SIMD3<Float>
    var orientation = simd_quatf(angle: 0, axis: [0, 1, 0])
    var spin: Float
    var dish: Dish?

    init(_ p: Prop) {
        dish = p.dish
        id = p.id
        kind = p.kind
        color = p.color
        holder = p.holder
        on = p.on
        pos = p.pos
        target = p.pos
        spin = Float(p.id % 628) / 100
    }
}

struct ChatLine: Identifiable, Equatable {
    let id = UUID()
    let who: String?
    let color: RGB?
    let text: String
    let roomNote: String?
}

struct RenderSettings: Codable, Equatable {
    /// Fraction of the screen's native pixels; 0 = automatic (whatever the GPU can keep up with, up to 2×).
    var renderScale: Float = 0
    var msaa = true
    var maxFPS = 0                    // 0 = as fast as the display goes
    /// Light and shadow: 0 off, 1 standard, 2 ultra.
    var effects = 2
    var showFPS = false
    var mouseSensitivity: Float = 1.0
    var invertY = false
    // Depth of field.
    var dofAmount: Float = 0          // 0 = off ... 1 = a very expensive lens
    var dofAuto = true                // focus on what you look at
    var dofDistance: Float = 5        // meters, when not automatic
    /// Which generation of the renderer these were chosen for (see load).
    var engine = RenderSettings.currentEngine

    static let currentEngine = 2
    static let scales: [Float] = [0, 0.5, 0.75, 1, 1.5, 2]
    static let frameRates = [0, 30, 60, 120]

    init(renderScale: Float = 0, msaa: Bool = true, maxFPS: Int = 0, effects: Int = 2, showFPS: Bool = false) {
        self.renderScale = renderScale; self.msaa = msaa; self.maxFPS = maxFPS; self.effects = effects; self.showFPS = showFPS
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func f(_ k: CodingKeys, _ d: Float, _ r: ClosedRange<Float>) throws -> Float {
            let v = try c.decodeIfPresent(Float.self, forKey: k) ?? d
            return v.isFinite ? min(max(v, r.lowerBound), r.upperBound) : d
        }
        // Stored values are snapped to what the settings screen offers.
        let scale = try f(.renderScale, 0, 0...2)
        renderScale = Self.scales.min { abs($0 - scale) < abs($1 - scale) }!
        msaa = try c.decodeIfPresent(Bool.self, forKey: .msaa) ?? true
        let fps = try c.decodeIfPresent(Int.self, forKey: .maxFPS) ?? 0
        maxFPS = Self.frameRates.min { abs(Double($0) - Double(fps)) < abs(Double($1) - Double(fps)) }!
        effects = min(max(try c.decodeIfPresent(Int.self, forKey: .effects) ?? 2, 0), 2)
        showFPS = try c.decodeIfPresent(Bool.self, forKey: .showFPS) ?? false
        mouseSensitivity = try f(.mouseSensitivity, 1, 0.2...3)
        invertY = try c.decodeIfPresent(Bool.self, forKey: .invertY) ?? false
        dofAmount = try f(.dofAmount, 0, 0...1)
        dofAuto = try c.decodeIfPresent(Bool.self, forKey: .dofAuto) ?? true
        dofDistance = try f(.dofDistance, 5, 1...30)
        engine = try c.decodeIfPresent(Int.self, forKey: .engine) ?? 1
    }

    static let presets: [(String, RenderSettings)] = [
        ("Battery saver", RenderSettings(renderScale: 0.5, msaa: false, maxFPS: 30, effects: 0)),
        ("Balanced", RenderSettings(renderScale: 0.75, msaa: true, maxFPS: 60, effects: 1)),
        ("Maximum", RenderSettings()),
    ]

    /// Same picture quality (whatever else is set: mouse, focus, the FPS counter).
    func looksLike(_ p: RenderSettings) -> Bool {
        renderScale == p.renderScale && msaa == p.msaa && maxFPS == p.maxFPS && effects == p.effects
    }

    func applying(_ p: RenderSettings) -> RenderSettings {
        var s = self
        s.renderScale = p.renderScale; s.msaa = p.msaa; s.maxFPS = p.maxFPS; s.effects = p.effects
        return s
    }

    static func load() -> RenderSettings {
        guard let d = UserDefaults.standard.data(forKey: "lazyroom.render"),
              var s = try? JSONDecoder().decode(RenderSettings.self, from: d) else { return RenderSettings() }
        if s.engine < currentEngine {
            // Chosen for the old renderer, which left most of the Mac idle. Start on Maximum, once;
            // whatever is picked after that stays.
            s = s.applying(RenderSettings())
            s.engine = currentEngine
            s.save()
        }
        return s
    }

    /// Off for snapshots and tests, which try things out without changing anyone's settings.
    static var persist = true

    func save() {
        guard Self.persist else { return }
        if let d = try? JSONEncoder().encode(self) { UserDefaults.standard.set(d, forKey: "lazyroom.render") }
    }
}

enum Key {
    static let w: UInt16 = 13, a: UInt16 = 0, s: UInt16 = 1, d: UInt16 = 2
    static let up: UInt16 = 126, down: UInt16 = 125, left: UInt16 = 123, right: UInt16 = 124
    static let space: UInt16 = 49, ret: UInt16 = 36, esc: UInt16 = 53, del: UInt16 = 51, fwdDel: UInt16 = 117
    static let e: UInt16 = 14, r: UInt16 = 15, b: UInt16 = 11, v: UInt16 = 9
    static let one: UInt16 = 18, two: UInt16 = 19, three: UInt16 = 20
    static let x: UInt16 = 7, g: UInt16 = 5, f: UInt16 = 3, t: UInt16 = 17, q: UInt16 = 12, m: UInt16 = 46
}

final class GameState: ObservableObject {
    enum Phase: Equatable { case lobby, connecting(String), inRoom }

    // MARK: UI-facing state (changes rarely)
    @Published var phase: Phase = .lobby
    @Published var profile = AvatarProfile.load()
    @Published var rooms: [Room] = []
    @Published var peers: [UInt32: PeerInfo] = [:]
    @Published var myID: UInt32 = 0
    @Published var currentRoomID: UInt32 = 0
    @Published var houseName = ""
    @Published var chatLog: [ChatLine] = []
    @Published var editMode = false {
        didSet {
            guard oldValue != editMode else { return }   // e.g. leaving sets it false again: no cursor games
            if editMode && roomLock == .running {
                editMode = false
                note("No editing while a run is on. It wouldn't be fair!")
                return
            }
            cancelWalk()
            if !editMode { selectedItemID = nil; selectedPropID = nil }
            view?.updateMouseCapture()   // editing needs a visible cursor
            if !editMode { view?.focus() }   // a text field in the edit panel may have had the keys
            touchRoom()
        }
    }
    @Published var selectedItemID: UInt32? {
        didSet {
            // Nothing can be selected unless it could also be edited.
            if selectedItemID != nil && (!editMode || roomLock != .none) { selectedItemID = nil }
            // One thing at a time, or Delete would remove the toy picked earlier instead of this.
            if selectedItemID != nil, selectedPropID != nil { selectedPropID = nil }
            if oldValue != selectedItemID { touchRoom() }
        }
    }
    @Published var lobbyMessage: String?
    @Published var settings = RenderSettings.load() { didSet { settings.save(); view?.applySettings() } }
    @Published var hosting: (port: UInt16, address: String?)?
    /// The household's shared secret (formatted XXXX-XXXX-XXXX, or "" if none yet).
    /// Hosting uses it (making one up if needed); joining needs the same one.
    @Published var houseCode: String = GameState.loadHouseCode()
    var lastPokeAlert: Double = -100
    @Published var chatFocusRequest = 0
    @Published var fps = 0
    @Published var gpuNote = ""
    var framesDrawn = 0
    /// First-person camera: you see through your avatar's eyes and don't see yourself.
    @Published var firstPerson = UserDefaults.standard.bool(forKey: "lazyroom.firstPerson") {
        didSet {
            guard oldValue != firstPerson else { return }
            if !firstPerson && mazeForcedFP {
                firstPerson = true   // no peeking over the walls
                note("First person only in here. No peeking from above!")
                return
            }
            if !mazeForcedFP { UserDefaults.standard.set(firstPerson, forKey: "lazyroom.firstPerson") }
            zoomPush = 0
            if firstPerson {
                fpPitch = -0.12
            } else {
                camDist = max(camDist, 3.5)
            }
            view?.updateMouseCapture()
            touchRoom()   // the ceiling is only drawn in first person
        }
    }

    // MARK: Simulation state (changes every frame, not published)
    var avatars: [UInt32: AvatarState] = [:]
    var propStates: [UInt32: PropState] = [:]          // toys in the current room
    @Published var heldKind: PropKind?                 // what I'm holding (drives the HUD)
    @Published var selectedPropID: UInt32? { didSet { if oldValue != selectedPropID { wake() } } }
    @Published var charging = false                    // holding the throw button
    var heldID: UInt32?
    var throwChargeStart: Double?
    var grabTarget: UInt32?
    var myVelocity = SIMD3<Float>(0, 0, 0)
    let epoch = CACurrentMediaTime()                    // particle clock origin
    var keys = Set<UInt16>()

    // Moving your feet: jumps, stances, and whether a held key is really still held.
    var vertVel: Float = 0
    var jumpBufferedAt: Double = -10
    var shiftHeld = false
    var ctrlHeld = false
    var sprintLatched = false
    var lastForwardTap: Double = -10
    var eyeHeight: Float = kEyeStanding
    var fovKick: Float = 0
    /// Asks the system whether a key is physically down (set by GameView; tests supply their own).
    var keyIsDown: ((UInt16) -> Bool)?
    var keyTrust = Set<UInt16>()
    var keyPressedAt: [UInt16: Double] = [:]

    // Panels and things you can walk up to and use.
    @Published var panel: GamePanel? { didSet { if oldValue != panel { panelChanged() } } }
    @Published var nearbyHint: String?
    var interactTarget: UInt32?
    var interactCache: (key: Int, items: [RoomItem])?

    // House options and locks.
    @Published var houseOptions = HouseOptions()
    @Published var soloRunners: [UInt32: Set<UInt32>] = [:]

    // Computers.
    @Published var arcadeTables: [UInt32: ArcadeTable] = [:]
    @Published var arcadeViews: [UInt32: ArcadeSeatView] = [:]
    @Published var openTable: UInt32?
    @Published var pendingInvite: ArcadeInvite?

    // Pool.
    @Published var poolInfos: [UInt32: PoolInfo] = [:]         // by table
    var poolBalls: [UInt32: [PoolBallState]] = [:]
    @Published var poolAiming: UInt32?
    var poolAim = PoolAim()
    var poolCam: (eye: SIMD3<Float>, look: SIMD3<Float>)?
    @Published var crackStart: Double?
    @Published var poolBanner: PoolBanner?
    var poolCache: (key: Int, tables: [RoomItem])?

    // Cooking.
    @Published var basket: [Ingredient] = []
    @Published var stoveStates: [UInt32: StoveClientState] = [:]

    // Cats.
    var cats: [UInt32: CatState] = [:]

    // Chase arenas.
    var lurkers: [UInt32: LurkerState] = [:]
    var consumedPickups: [UInt32: Set<UInt32>] = [:]
    var pickupSentAt: [UInt32: Double] = [:]
    @Published var jumpScare: JumpScare?
    @Published var dangerLevel: Float = 0
    @Published var staminaShown: Float = 1
    var stamina: Float = 1
    var staminaEmptyAt: Double = -10
    var sprintBonusUntil: Double = 0
    let growl = GrowlSynth()

    // Parkour.
    var parkour: ParkourPlay?
    @Published var parkourHUD = ParkourHUDState()
    var clockOffset: Double = 0              // host's house clock minus ours

    // Laser tag.
    @Published var laserMatches: [UInt32: LaserMatchInfo] = [:]   // by room
    @Published var dismissedLaser = Set<UInt32>()
    @Published var skippedResults = Set<UInt32>()     // rooms whose results I'm done with
    @Published var laserPopup: LaserPopup?
    var laserBeams: [LaserBeam] = []
    var laserTrigger = false
    var laserLastShot: Double = -10
    var laserKick: Float = 0
    var laserBoxCache: (key: Int, boxes: [Box])?

    // Depth of field.
    var focusDistance: Float = 5

    // Click-to-walk: a pathfound list of waypoints, plus what to do on arrival.
    var path: [SIMD2<Float>] = []
    /// When room settings last changed here; the host's moved furniture and toys follow a moment later.
    var roomResizedAt: Double = 0
    /// Still walking somewhere or being shoved (tests: others legitimately see a slightly older spot).
    var isMoving: Bool { !path.isEmpty || sitTarget != nil || simd_length(knock) > 0.01 || !keys.isEmpty }
    var pathGoal: SIMD2<Float>?
    var pathReplans = 0
    var progressBest: Float = .infinity
    var progressTimer: Float = 0
    var sitTarget: (pos: SIMD2<Float>, height: Float, yaw: Float)?
    var navCache: (key: Int, grid: NavGrid)?
    var lastNote: (String, Double) = ("", 0)
    var knock = SIMD2<Float>(0, 0)            // shove from a drone, decays
    var lastCameraInput: Double = -1          // orbit / look / zoom: draw at full rate meanwhile

    // Mazes
    @Published var races: [UInt32: RaceInfo] = [:]   // by room
    @Published var mazeTimer: MazeTimer = .idle
    @Published var dismissedInvites = Set<UInt32>()
    var raceFinishSent = false
    var raceFinishSentAt: Double = 0
    var mazeForcedFP = false
    var fpBeforeMaze = false
    var teleportLock: UInt32?                // the pad we arrived on; must step off before it works again

    // Drones
    var drones: [UInt32: DroneState] = [:]
    var bursts: [Burst] = []
    var camYaw: Float = 0.5
    var camPitch: Float = 0.62
    var camDist: Float = 8
    var fpPitch: Float = -0.12          // first-person look up/down
    @Published var mouseCaptured = false
    var zoomPush: Float = 0     // zooming past the limits switches camera mode
    var camTarget = SIMD3<Float>(0, 1, 0)
    var aspect: Float = 1.5
    var eye = SIMD3<Float>(0, 5, 8)
    var viewProj = M4.identity
    /// What turns a depth-buffer value back into meters, and the projection's x and y scale.
    var projParams = SIMD4<Float>(0, 1, 1, 1)
    var camRight = SIMD3<Float>(1, 0, 0)
    var camUp = SIMD3<Float>(0, 1, 0)
    var camForward = SIMD3<Float>(0, 0, -1)
    var roomRevision = 0
    var lastSentPose: Pose?
    var lastSendTime: Double = 0
    var lastItemSend: Double = 0
    /// Latest unsent change per piece of furniture (a drag sends at most ~15/s).
    var pendingItems: [UInt32: (room: UInt32, item: RoomItem)] = [:]
    var saveScheduled = false
    /// Off for offline demo/test states, which must never overwrite the real saved house.
    var persistWorld = true

    weak var view: GameView?
    var server: RoomServer?
    var client: RoomClient?

    var me: AvatarState? { avatars[myID] }
    var currentRoom: Room? { rooms.first { $0.id == currentRoomID } }
    var currentRoomIndex: Int? { rooms.firstIndex { $0.id == currentRoomID } }

    func wake() { view?.wake() }

    func touchRoom() {
        roomRevision &+= 1
        wake()
    }

    // MARK: - Connecting

    static let codeKey = "lazyroom.houseCode"

    static func loadHouseCode() -> String {
        if let env = ProcessInfo.processInfo.environment["LAZYROOM_CODE"], let c = HouseCode.normalize(env) { return HouseCode.format(c) }
        return UserDefaults.standard.string(forKey: codeKey).flatMap(HouseCode.normalize).map(HouseCode.format) ?? ""
    }

    /// Saves a code typed or pasted in the lobby. Returns false if it isn't a valid code.
    @discardableResult
    func setHouseCode(_ text: String) -> Bool {
        guard let c = HouseCode.normalize(text) else { return false }
        houseCode = HouseCode.format(c)
        UserDefaults.standard.set(houseCode, forKey: Self.codeKey)
        return true
    }

    func newHouseCode() {
        setHouseCode(HouseCode.generate())
    }

    func host(name: String) {
        if HouseCode.normalize(houseCode) == nil { newHouseCode() }
        guard let code = HouseCode.normalize(houseCode) else { return }
        let house = name.limited(40).isEmpty ? defaultHouseName() : name.limited(40)
        let srv = RoomServer(houseName: house, rooms: WorldStore.load() ?? Room.defaultHouse(), code: code)
        server = srv
        phase = .connecting("Opening \(house)…")
        srv.onReady = { [weak self, weak srv] port in
            // Only once, and only if we're still hosting this very server (Leave may have been clicked).
            guard let self, let srv, self.server === srv, self.client == nil else { return }
            self.hosting = (port, NetUtil.lanAddress())
            self.connect(to: .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!), label: house)
        }
        srv.onFailure = { [weak self] msg in
            self?.disconnect(reason: msg)
        }
        srv.start()
    }

    func join(_ endpoint: NWEndpoint, label: String) {
        guard HouseCode.normalize(houseCode) != nil else {
            lobbyMessage = "Enter the house code first (it's shown in the host's toolbar)."
            return
        }
        connect(to: endpoint, label: label)
    }

    func connect(to endpoint: NWEndpoint, label: String) {
        phase = .connecting("Knocking on \(label)…")
        lobbyMessage = nil
        profile.save()
        let c = RoomClient()
        client = c
        c.onMessage = { [weak self] in self?.handle($0) }
        c.onSnapshot = { [weak self] in self?.applySnapshot($0) }
        c.onProps = { [weak self] in self?.applyPropPositions($0) }
        c.onDrones = { [weak self] in self?.applyDrones($0) }
        c.onLurkers = { [weak self] in self?.applyLurkers($0) }
        c.onPool = { [weak self] in self?.applyPoolFrame($0) }
        c.onDisconnect = { [weak self] reason in
            self?.disconnect(reason: reason ?? "Disconnected from the host.")
        }
        c.connect(to: endpoint, profile: profile.sanitized(), code: HouseCode.normalize(houseCode) ?? "")
    }

    func leave() { disconnect(reason: nil) }

    func disconnect(reason: String?) {
        PowerClaim.release()
        // Edits from the last moment (a save is pending) would be lost with the rooms below.
        if saveScheduled && persistWorld && !rooms.isEmpty { WorldStore.save(rooms) }
        saveScheduled = false
        pendingItems.removeAll()
        pendingSettings.removeAll()
        deferredSettings.removeAll()
        localSettingsChange.removeAll()
        cancelThrowCharge()
        client?.close()
        client = nil
        server?.stop()
        server = nil
        hosting = nil
        avatars.removeAll()
        peers.removeAll()
        rooms.removeAll()
        myID = 0
        editMode = false
        keys.removeAll()
        cancelWalk()
        knock = .zero
        races.removeAll()
        drones.removeAll()
        bursts.removeAll()
        mazeTimer = .idle
        resetFeatureState()
        resetChallengeState()
        if mazeForcedFP {
            mazeForcedFP = false
            firstPerson = fpBeforeMaze
        }
        lastSentPose = nil
        phase = .lobby
        lobbyMessage = reason
        touchRoom()
    }

    func defaultHouseName() -> String {
        let n = profile.name.isEmpty ? "Our" : "\(profile.name)'s"
        return "\(n) place"
    }

    // MARK: - Server messages

    func handle(_ msg: ServerMsg) {
        switch msg {
        case let .welcome(yourID, house, rooms, peers):
            myID = yourID
            houseName = house
            self.rooms = rooms
            self.peers = Dictionary(uniqueKeysWithValues: peers.map { ($0.id, $0) })
            currentRoomID = self.peers[yourID]?.roomID ?? rooms.first?.id ?? 0
            rebuildAvatars()
            snapCamera()
            phase = .inRoom
            if persistWorld { WorldStore.houseEntered() }
            PowerClaim.hold()
            addSystem("Welcome to \(house)! WASD or click to walk, drag to look around, V for first person, Return to chat.")
            roomEntered()
            saveWorldSoon()
        case .roomUpserted(let r):
            let old = rooms.first { $0.id == r.id }
            if let i = rooms.firstIndex(where: { $0.id == r.id }) { rooms[i] = r } else if rooms.count < kMaxRooms { rooms.append(r) } else { return }
            if r.id == currentRoomID {
                if let old, r.isChallenge, old.maze?.seed != r.maze?.seed || old.arena?.seed != r.arena?.seed || old.laser != r.laser || old.parkour != r.parkour {
                    // Someone generated a brand-new layout in here: everyone starts over.
                    rebuildProps()
                    if let me {
                        let st = r.mazeStart
                        let p = r.spawnPoint()
                        let yaw = st?.angle ?? (r.parkour != nil ? .pi : me.yaw)
                        me.emote = .none
                        place(me, Pose(x: p.x, y: 0, z: p.y, yaw: yaw, flags: 0))
                        vertVel = 0
                    }
                    roomEntered()
                    snapCamera()
                    addSystem(r.parkour != nil ? "🏃 A new course! Level \(r.parkour!.level), \(ParkourInfo.levelName(r.parkour!.level).lowercased())."
                              : r.laser != nil ? "🔫 A brand-new laser tag map!"
                              : r.arena != nil ? "👹 A brand-new arena! Everyone's back on the start pad." : "🧩 A brand-new maze! Everyone's back on the start pad.")
                }
                if let sel = selectedItemID, !r.items.contains(where: { $0.id == sel }) { selectedItemID = nil }
                for st in propStates.values where !r.props.contains(where: { $0.id == st.id }) { propStates[st.id] = nil }
                for p in r.props where propStates[p.id] == nil { propStates[p.id] = PropState(p) }
                refreshHeld()
                roomShapeChanged()
                touchRoom()
            }
            saveWorldSoon()
        case .roomSettings(let st):
            guard let i = rooms.firstIndex(where: { $0.id == st.id }) else { return }
            // The host echoes our own changes back. While we're still dragging a slider, the echoes
            // lag behind what we see: hold the newest one and use it once we've stopped.
            if CACurrentMediaTime() - (localSettingsChange[st.id] ?? 0) < 0.4 || pendingSettings[st.id] != nil {
                let first = deferredSettings[st.id] == nil
                deferredSettings[st.id] = st
                if first { scheduleDeferredSettings(st.id) }
                return
            }
            deferredSettings[st.id] = nil
            rooms[i].apply(st, clampContents: false)   // the host sends anything it moves
            roomResizedAt = CACurrentMediaTime()
            if st.id == currentRoomID {
                if let sel = selectedItemID, !rooms[i].items.contains(where: { $0.id == sel }) { selectedItemID = nil }
                roomShapeChanged()
                touchRoom()
            }
            saveWorldSoon()
        case .roomRemoved(let id):
            rooms.removeAll { $0.id == id }
            races[id] = nil
            laserMatches[id] = nil
            skippedResults.remove(id)
            if id == currentRoomID { roomVanished() }
            saveWorldSoon()
        case let .itemUpserted(rid, item):
            guard let i = rooms.firstIndex(where: { $0.id == rid }) else { return }
            // Already placed by the host (re-clamping against our own, possibly newer, size would drift).
            let item = item.sanitized()
            if let j = rooms[i].items.firstIndex(where: { $0.id == item.id }) { rooms[i].items[j] = item }
            else if rooms[i].items.count < kMaxItemsPerRoom { rooms[i].items.append(item) } else { return }
            if rid == currentRoomID { roomShapeChanged(); touchRoom() }
            saveWorldSoon()
        case let .itemRemoved(rid, itemID):
            guard let i = rooms.firstIndex(where: { $0.id == rid }) else { return }
            rooms[i].items.removeAll { $0.id == itemID }
            if selectedItemID == itemID { selectedItemID = nil }
            pendingItems[itemID] = nil
            if rid == currentRoomID { roomShapeChanged(); touchRoom() }
            saveWorldSoon()
        case .peerUpserted(let p):
            let old = peers[p.id]
            if old == nil && peers.count >= 512 { return }
            peers[p.id] = p
            if p.id == myID {
                let mine = profile.name
                profile = p.profile
                profile.name = mine          // the host may call me "Alex (2)"; that's for this house only
                if old?.roomID != p.roomID {
                    currentRoomID = p.roomID
                    selectedItemID = nil
                    rebuildAvatars()
                    snapCamera()
                    roomEntered()
                    touchRoom()
                } else {
                    me?.profile = p.profile
                    wake()
                }
                return
            }
            if old == nil, !p.isBot { addSystem("\(p.profile.name) came online.") }
            if p.roomID == currentRoomID {
                if let a = avatars[p.id] {
                    a.profile = p.profile
                    if old?.roomID != p.roomID { place(a, p.pose) }
                    else { a.targetPos = SIMD3(p.pose.x, p.pose.y, p.pose.z) }   // the host's latest
                } else {
                    avatars[p.id] = AvatarState(id: p.id, profile: p.profile, pose: p.pose)
                }
            } else {
                avatars.removeValue(forKey: p.id)
            }
            wake()
        case .peerLeft(let id):
            if let p = peers.removeValue(forKey: id), !p.isBot { addSystem("\(p.profile.name) went offline.") }
            avatars.removeValue(forKey: id)
            wake()
        case let .chat(from, roomID, text):
            let p = peers[from]
            let note = roomID == currentRoomID ? nil : rooms.first { $0.id == roomID }?.name
            chatLog.append(ChatLine(who: p?.profile.name ?? "?", color: p?.profile.bodyColor, text: text, roomNote: note))
            if chatLog.count > 200 { chatLog.removeFirst(chatLog.count - 200) }
            if let a = avatars[from] { showBubble(a, text) }
        case .poked(let from):
            let name = peers[from]?.profile.name ?? "Someone"
            // However many pokes arrive, bounce the Dock icon and chime at most every 10 s.
            alert("👉 \(name) poked you!")
            jump()
        case let .propUpserted(rid, prop):
            guard let ri = rooms.firstIndex(where: { $0.id == rid }) else { return }
            let prop = prop.sanitized(in: rooms[ri])
            if let j = rooms[ri].props.firstIndex(where: { $0.id == prop.id }) { rooms[ri].props[j] = prop }
            else if rooms[ri].props.count < kMaxPropsPerRoom { rooms[ri].props.append(prop) } else { return }
            if rid == currentRoomID {
                if let st = propStates[prop.id] {
                    let wasHeld = st.holder != 0
                    st.holder = prop.holder
                    st.on = prop.on
                    st.color = prop.color
                    st.dish = prop.dish
                    st.target = prop.pos
                    if wasHeld && prop.holder == 0 { st.pos = prop.pos }   // thrown: start from the hand, don't glide
                } else {
                    propStates[prop.id] = PropState(prop)
                }
                refreshHeld()
                wake()
            }
            saveWorldSoon()
        case let .propRemoved(rid, pid):
            guard let ri = rooms.firstIndex(where: { $0.id == rid }) else { return }
            rooms[ri].props.removeAll { $0.id == pid }
            if rid == currentRoomID {
                propStates.removeValue(forKey: pid)
                if selectedPropID == pid { selectedPropID = nil }
                refreshHeld()
                wake()
            }
            saveWorldSoon()
        case let .propEvent(rid, pid, event):
            guard rid == currentRoomID, let st = propStates[pid] else { return }
            let at = st.holder != 0 ? (avatars[st.holder]?.pos ?? st.pos) : st.pos
            if event == "squeak" {
                play("Pop", at: at)
                if let a = avatars[st.holder] { showBubble(a, "Squeak! 🦆", seconds: 1.5) }
            } else if event == "fire" {
                play("Bottle", at: at)
            } else if event == "eat" {
                play("Pop", at: at)
                if let a = avatars[st.holder], let dish = st.dish { showBubble(a, dish.eatLine, seconds: 3) }
                bursts.append(Burst(pos: at + SIMD3(0, 1.3, 0), color: st.dish?.kind.mainColor ?? st.color, start: CACurrentMediaTime()))
            }
        case let .mazeRace(rid, race):
            guard rooms.contains(where: { $0.id == rid }) || race == nil else { return }
            let old = races[rid]?.race
            if let race { races[rid] = RaceInfo(race: race, received: raceClock()) } else { races[rid] = nil }
            if race?.phase != .done { skippedResults.remove(rid) }
            raceChanged(rid, old: old, new: race)
        case let .mazeRecords(rid, records):
            guard let i = rooms.firstIndex(where: { $0.id == rid }) else { return }
            rooms[i].records = Array(records.prefix(kMaxRecords))
            saveWorldSoon()
        case let .droneRemoved(rid, id, popped):
            guard rid == currentRoomID, let d = drones.removeValue(forKey: id) else { return }
            if popped {
                bursts.append(Burst(pos: d.pos, color: peers[d.owner]?.profile.bodyColor ?? PropKind.droneLauncher.defaultColor, start: CACurrentMediaTime()))
                play("Pop", at: d.pos)
            }
            wake()
        case let .droneBump(rid, target, _, dir):
            guard rid == currentRoomID, let a = avatars[target] else { return }
            showBubble(a, "Bzzt! ⚡️", seconds: 1.2)
            play("Funk", at: a.pos)
            if target == myID {
                var d = SIMD2(dir.x, dir.z)
                d = simd_length(d) > 1e-3 ? simd_normalize(d) : SIMD2(1, 0)
                knock = d * 4.5
                cancelWalk()
            }
            wake()
        case .error(let text):
            lobbyMessage = text
        default:
            handleFeature(msg)
        }
    }

    // MARK: - Rooms, mazes and races

    /// Called whenever we arrive in a room (or the room we're in gets rebuilt).
    func roomEntered() {
        cancelWalk()
        knock = .zero
        drones.removeAll()
        bursts.removeAll()
        teleportLock = nil
        raceFinishSent = false
        setTimer(.idle)
        roomEnteredFeatures()
        roomEnteredChallenges()
        if currentRoom?.parkour != nil {
            addSystem("🏃 Parkour! It never ends, and neither do you: run off the green pad and see how far you get. Double-tap W to sprint, Space to jump, hold Ctrl to slide under gates. Three lives, checkpoints every \(kParkourCheckpointEvery) platforms.")
        }
        if currentRoom?.firstPersonOnly == true {
            if !mazeForcedFP {
                fpBeforeMaze = firstPerson
                mazeForcedFP = true
                addSystem(currentRoom?.laser != nil
                    ? "🔫 Laser tag! Start a match, then click to fire. Head 20, body 10, arms and legs 5; whoever you hit can't shoot for 10 seconds. With teams, every base has a glowing core: 50 points, and three hits on one base win on the spot."
                    : currentRoom?.arena != nil
                    ? "👹 A chase arena! Start a chase and everyone in it runs for their life. Double-tap W to sprint, jump the low orange walls, crouch through the green-lit gaps. Longest survivor wins."
                    : "🧩 A maze! It's first person only in here. Step off the green pad to start the clock, find the golden trophy. Glowing pads in dead ends are teleporters: some are shortcuts, some aren't.")
            }
            if !firstPerson { firstPerson = true }
        } else if mazeForcedFP {
            mazeForcedFP = false
            firstPerson = fpBeforeMaze
        }
    }

    /// True while I'm lined up for a race that hasn't started yet (no moving!).
    var raceFrozen: Bool {
        if laserFrozen { return true }
        guard let r = races[currentRoomID] else { return false }
        return r.race.phase == .countdown && r.race.participants.contains(myID)
    }

    /// I'm in a race in this room that's counting down or running, and haven't finished.
    var racing: Bool {
        guard let r = races[currentRoomID] else { return false }
        return (r.race.phase == .countdown || r.race.phase == .running) && r.race.participants.contains(myID)
            && !r.race.finishers.contains { $0.id == myID }
    }

    func raceChanged(_ rid: UInt32, old: MazeRace?, new: MazeRace?) {
        let roomName = rooms.first { $0.id == rid }?.name ?? "the maze"
        guard let new else { return }
        let mine = new.participants.contains(myID)
        enforceEditLock()
        let isArena = rooms.first { $0.id == rid }?.arena != nil
        if old == nil && new.phase == .lobby {
            dismissedInvites.remove(rid)
            if new.organizer == myID {
                addSystem(isArena ? "👹 You started a chase! Everyone's been invited; it begins in \(Int(kRaceLobbySeconds)) seconds."
                                  : "🏁 You started a race! Everyone's been invited; it begins in \(Int(kRaceLobbySeconds)) seconds.")
            } else {
                alert(isArena ? "👹 \(new.organizerName) is starting a chase in \(roomName)! Hit Join to run for your life."
                              : "🏁 \(new.organizerName) is starting a maze race in \(roomName)! Hit Join to race.")
            }
        }
        if new.phase == .countdown && old?.phase != .countdown && mine && rid == currentRoomID {
            // Line up on the start pad.
            cancelWalk()
            knock = .zero
            raceFinishSent = false
            setTimer(.idle)
            if let me, let st = currentRoom?.mazeStart {
                let i = Float(new.participants.firstIndex(of: myID) ?? 0)
                let a = i * 2.4
                me.pos = SIMD3(st.x + 0.28 * cos(a) * min(i, 1), 0, st.z + 0.28 * sin(a) * min(i, 1))
                me.targetPos = me.pos
                me.yaw = st.angle
                me.targetYaw = st.angle
                if me.emote == .sit { me.emote = .none }
                vertVel = 0
                stamina = 1
                sprintBonusUntil = 0
                if panel != nil { panel = nil }
                if poolAiming != nil { closePool() }
                snapCamera()
            }
            Sfx.play("Tink")
            wake()
        }
        if new.phase == .running && old?.phase == .countdown && mine {
            Sfx.play("Hero")
            addSystem("🏁 GO!")
        }
        let before = old?.finishers.count ?? 0
        if new.finishers.count > before {
            for (k, f) in new.finishers.enumerated().dropFirst(before) {
                let place = ["🥇", "🥈", "🥉"].indices.contains(k) ? ["🥇", "🥈", "🥉"][k] : "#\(k + 1)"
                if isArena {
                    addSystem("👹 \(f.id == myID ? "You" : f.name) lasted \(formatTime(f.seconds)).")
                } else {
                    addSystem("\(place) \(f.id == myID ? "You" : f.name) finished in \(formatTime(f.seconds))!")
                }
            }
        }
        if new.phase == .done && old?.phase == .running {
            if isArena {
                addSystem("👹 Chase over!")
            } else {
                addSystem(new.finishers.isEmpty ? "🏁 Race over: nobody found the trophy in time!" : "🏁 Race over!")
            }
        }
    }

    func startRace() { client?.send(.raceStart(currentRoomID)) }

    func joinRace(_ rid: UInt32) {
        client?.send(.raceJoin(rid))
        dismissedInvites.insert(rid)
    }

    func newMaze(_ size: MazeSize) { client?.send(.regenMaze(room: currentRoomID, size: size.rawValue)) }

    func setTimer(_ t: MazeTimer) {
        guard mazeTimer != t else { return }
        var wasRunning = false, isRunning = false
        if case .running = mazeTimer { wasRunning = true }
        if case .running = t { isRunning = true }
        mazeTimer = t
        // A timed run locks the course for everyone until it ends.
        if wasRunning != isRunning { client?.send(.soloRun(room: currentRoomID, running: isRunning)) }
    }

    /// Something worth a chime and a bounce in the Dock. However many arrive, from whomever and about
    /// whatever, that happens at most every 10 s. (Invitations themselves still show up on screen.)
    func alert(_ text: String) {
        let now = CACurrentMediaTime()
        guard now - lastPokeAlert > 10 else { return }
        lastPokeAlert = now
        addSystem(text)
        Sfx.play("Glass")
        NSApp?.requestUserAttention(.informationalRequest)
    }

    /// A system message, but not the same one over and over.
    func note(_ text: String) {
        let now = CACurrentMediaTime()
        if lastNote.0 == text && now - lastNote.1 < 4 { return }
        lastNote = (text, now)
        addSystem(text)
    }

    func applyDrones(_ entries: [(id: UInt32, owner: UInt32, pos: SIMD3<Float>)]) {
        let now = CACurrentMediaTime()
        if drones.count > entries.count {
            // Every frame lists all of them; a mass recall doesn't announce each one separately.
            let alive = Set(entries.map(\.id))
            drones = drones.filter { alive.contains($0.key) }
        }
        for e in entries {
            if let d = drones[e.id] {
                d.target = e.pos
                d.lastSeen = now
            } else {
                drones[e.id] = DroneState(id: e.id, owner: e.owner, pos: e.pos, now: now)
            }
        }
        wake()
    }

    func addSystem(_ text: String) {
        chatLog.append(ChatLine(who: nil, color: nil, text: text, roomNote: nil))
        if chatLog.count > 200 { chatLog.removeFirst(chatLog.count - 200) }
    }

    func showBubble(_ a: AvatarState, _ text: String, seconds: Double? = nil) {
        a.bubbleText = text.count > 140 ? String(text.prefix(140)) + "…" : text
        a.bubbleToken += 1
        let token = a.bubbleToken
        let secs = seconds ?? min(4 + Double(text.count) * 0.06, 10)
        DispatchQueue.main.asyncAfter(deadline: .now() + secs) { [weak self, weak a] in
            guard let a, a.bubbleToken == token else { return }
            a.bubbleText = nil
            self?.wake()
        }
        wake()
    }

    func place(_ a: AvatarState, _ pose: Pose) {
        a.pos = SIMD3(pose.x, pose.y, pose.z)
        a.targetPos = a.pos
        a.yaw = pose.yaw
        a.targetYaw = pose.yaw
    }

    func rebuildAvatars() {
        avatars.removeAll()
        for p in peers.values where p.roomID == currentRoomID {
            avatars[p.id] = AvatarState(id: p.id, profile: p.profile, pose: p.pose)
        }
        lastSentPose = nil
        rebuildProps()
        touchRoom()
    }

    func rebuildProps() {
        propStates.removeAll()
        for p in currentRoom?.props ?? [] { propStates[p.id] = PropState(p) }
        selectedPropID = nil
        grabTarget = nil
        refreshHeld()
    }

    func refreshHeld() {
        let mine = propStates.values.first { $0.holder == myID && myID != 0 }
        heldID = mine?.id
        if heldKind != mine?.kind { heldKind = mine?.kind }
        if mine == nil { cancelThrowCharge() }
    }

    func applyPropPositions(_ entries: [(UInt32, SIMD3<Float>)]) {
        var changed = false
        for (id, p) in entries {
            guard let st = propStates[id], st.holder == 0 else { continue }
            st.target = p
            changed = true
        }
        if changed { wake() }
    }

    /// Plays a system sound, quieter the farther away it happens.
    func play(_ name: String, at p: SIMD3<Float>) {
        guard !Sfx.muted, let snd = NSSound(named: name)?.copy() as? NSSound else { return }
        let d = me.map { simd_distance($0.pos, p) } ?? 0
        snd.volume = max(0.12, 1 - d / 12)
        snd.play()
    }

    func applySnapshot(_ entries: [(UInt32, Pose)]) {
        let now = CACurrentMediaTime()
        var changed = false
        for (id, pose) in entries where id != myID {
            guard let a = avatars[id] else { continue }
            a.targetPos = SIMD3(pose.x, pose.y, pose.z)
            a.targetYaw = pose.yaw
            a.walking = pose.walking
            a.crouching = pose.crouching
            a.sprinting = pose.sprinting
            a.lastHeard = now
            if pose.emote != a.emote || pose.emoteSeq != a.emoteSeq {
                a.emote = pose.emote
                a.emoteSeq = pose.emoteSeq
                a.emoteStart = now
            }
            changed = true
        }
        if changed { wake() }
    }

    /// Quitting: write pending edits now, and wait until they're on disk.
    func saveBeforeQuit() {
        if saveScheduled && persistWorld && !rooms.isEmpty { WorldStore.save(rooms) }
        saveScheduled = false
        WorldStore.flush()
    }

    func saveWorldSoon() {
        guard persistWorld, !saveScheduled else { return }
        saveScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self else { return }
            self.saveScheduled = false
            if !self.rooms.isEmpty { WorldStore.save(self.rooms) }
        }
    }

    // MARK: - Player actions

    func sendChat(_ text: String) {
        let t = text.limited(280)
        guard !t.isEmpty else { return }
        client?.send(.chat(t))
    }

    var lastPokeSent: Double = -100
    func poke(_ id: UInt32) {
        let now = CACurrentMediaTime()
        guard now - lastPokeSent > 4 else { note("Easy! One poke every few seconds."); return }
        lastPokeSent = now
        client?.send(.poke(id))
    }

    func saveProfile(_ p: AvatarProfile) {
        profile = p.sanitized()
        profile.save()
        me?.profile = profile
        client?.send(.setProfile(profile))
        wake()
    }

    func setStatus(emoji: String, text: String? = nil) {
        var p = profile
        p.statusEmoji = emoji
        if let text { p.statusText = text }
        saveProfile(p)
    }

    func switchRoom(_ id: UInt32) {
        guard id != currentRoomID else { return }
        client?.send(.joinRoom(id))
    }

    func emote(_ e: Emote) {
        guard let me else { return }
        if e == .sit { toggleSit(); return }
        if e == .jump { jump(); return }
        setEmote(e, on: me)
    }

    func setEmote(_ e: Emote, on a: AvatarState) {
        let now = CACurrentMediaTime()
        if a.emoteBusy(at: now) { return }   // let the current animation finish first
        if a.emote == .sit { standUp(a) }
        a.emote = e
        a.emoteStart = now
        a.emoteSeq.toggle()                  // tells everyone else this is a new one
        wake()
    }

    func toggleSit() {
        guard let me, let room = currentRoom else { return }
        if me.emoteBusy(at: CACurrentMediaTime()) || raceFrozen { return }
        if me.emote == .sit { standUp(me); wake(); return }
        let p = SIMD2(me.pos.x, me.pos.z)
        var best: (pos: SIMD2<Float>, height: Float, yaw: Float)?
        var bestD: Float = 1.8
        for item in room.items {
            for s in item.seats {
                let d = simd_distance(s.pos, p)
                if d < bestD { bestD = d; best = s }
            }
        }
        if let best { sit(me, best) } else { addSystem("Nothing to sit on nearby. Walk up to a couch, chair, bed or beanbag.") }
    }

    func sit(_ a: AvatarState, _ s: (pos: SIMD2<Float>, height: Float, yaw: Float)) {
        a.pos = SIMD3(s.pos.x, s.height - 0.34, s.pos.y)
        a.targetPos = a.pos
        a.yaw = s.yaw
        a.targetYaw = s.yaw
        a.emote = .sit
        a.walking = false
        if a.id == myID { vertVel = 0 }
        if firstPerson && a.id == myID {
            camYaw = wrapAngle(s.yaw + .pi)   // look where the seat faces
            fpPitch = -0.12
        }
        if a.id == myID { cancelWalk() }
        wake()
    }

    func standUp(_ a: AvatarState) {
        a.pos.y = 0
        a.emote = .none
        // Step off the seat to the front, or whichever way is free: at a desk, the front is the desk.
        guard a.id == myID, let room = currentRoom else { return }
        let seat = SIMD2(a.pos.x, a.pos.z)
        let f = SIMD2(sin(a.yaw), cos(a.yaw)), r = SIMD2(cos(a.yaw), -sin(a.yaw))
        var spot: SIMD2<Float>?
        for d in [f * 0.6, r * 0.75, r * -0.75, f * -0.75, f * 0.9, r * 1.1, r * -1.1, f * -1.1] {
            let p = seat + d
            if simd_distance(resolveCollisions(p, room), p) < 0.01 { spot = p; break }
        }
        if spot == nil {
            let grid = NavGrid(room: room)
            spot = grid.nearestFree(seat).map(grid.center)
        }
        let p = resolveCollisions(spot ?? seat, room)
        a.pos.x = p.x
        a.pos.z = p.y
        a.targetPos = a.pos
    }

    // MARK: - Input from the 3D view

    /// Drag / two-finger swipe: orbits in third person, looks around in first person.
    func orbit(dx: Float, dy: Float) {
        lastCameraInput = CACurrentMediaTime()
        if firstPerson {
            camYaw = wrapAngle(camYaw - dx * 0.006)
            fpPitch = min(max(fpPitch - dy * 0.005, -1.45), 1.45)
        } else {
            camYaw = wrapAngle(camYaw - dx * 0.008)
            camPitch = min(max(camPitch + dy * 0.006, 0.12), 1.45)
        }
        wake()
    }

    /// Raw mouse movement while the cursor is locked (first person).
    /// `dy` is positive when the mouse moves toward the user.
    func look(dx: Float, dy: Float) {
        lastCameraInput = CACurrentMediaTime()
        let k = 0.0022 * settings.mouseSensitivity
        camYaw = wrapAngle(camYaw - dx * k)
        fpPitch = min(max(fpPitch - (settings.invertY ? -dy : dy) * k, -1.45), 1.45)
        wake()
    }

    /// Zooming all the way in enters first person; zooming out of it returns to third person.
    func zoom(_ delta: Float) {
        lastCameraInput = CACurrentMediaTime()
        let minDist: Float = 2.5
        if firstPerson {
            zoomPush = delta < 0 ? zoomPush - delta : 0
            if zoomPush > 0.2 {
                zoomPush = 0
                if mazeForcedFP { note("First person only in here. No peeking from above!") } else { firstPerson = false; camDist = 3.5 }
            }
        } else if camDist <= minDist + 0.001 && delta > 0 {
            zoomPush += delta
            if zoomPush > 0.2 { firstPerson = true }
        } else {
            zoomPush = 0
            camDist = min(max(camDist * (1 - delta), minDist), 22)
        }
        wake()
    }

    func click(ndc: SIMD2<Float>) {
        guard let room = currentRoom, let me else { return }
        let (o, d) = ray(ndc)
        // Any click replaces whatever we were walking to (or about to sit on / grab).
        cancelWalk()
        if editMode {
            if let pid = pickProp(o, d) {
                selectedItemID = nil
                selectedPropID = pid
            } else {
                selectedPropID = nil
                selectedItemID = pickItem(o, d, room)
            }
            return
        }
        if raceFrozen || room.parkour != nil { return }
        if laserPlaying { fireLaser(); return }
        if swat(o, d) { return }
        if petCat(o, d) { return }
        // Toys: grab if close, otherwise walk over and grab on arrival.
        if let pid = pickProp(o, d), let st = propStates[pid] {
            if simd_distance(SIMD2(st.pos.x, st.pos.z), SIMD2(me.pos.x, me.pos.z)) < 2.2 {
                client?.send(.grabProp(pid))
            } else if startWalk(to: SIMD2(st.pos.x, st.pos.z)) {
                grabTarget = pid
            }
            return
        }
        // Effects: click to switch on/off.
        if let id = pickItem(o, d, room), let ri = currentRoomIndex,
           let ii = rooms[ri].items.firstIndex(where: { $0.id == id }), rooms[ri].items[ii].kind.clickToggles {
            rooms[ri].items[ii].on = !rooms[ri].items[ii].isOn
            touchRoom()
            client?.send(.upsertItem(room: currentRoomID, item: rooms[ri].items[ii]))
            saveWorldSoon()
            return
        }
        // Computers, the fridge, the stove, the pool table: walk up and use.
        if let id = pickItem(o, d, room), let item = room.items.first(where: { $0.id == id }), item.kind.interaction != nil {
            walkAndUse(item)
            return
        }
        // Seats: walk up to the front of the seat, then sit.
        if let id = pickItem(o, d, room), let item = room.items.first(where: { $0.id == id }), !item.seats.isEmpty {
            let p = SIMD2(me.pos.x, me.pos.z)
            let seat = item.seats.min { simd_distance($0.pos, p) < simd_distance($1.pos, p) }!
            if me.emote == .sit { standUp(me) }
            let front = seat.pos + SIMD2(sin(seat.yaw), cos(seat.yaw)) * (item.halfExtents.y > 0.4 ? 0.8 : 0.55)
            if startWalk(to: front) { sitTarget = seat }
            return
        }
        if let hit = floorHit(o, d) {
            startWalk(to: hit)
        }
    }

    /// Clicking a drone swats it out of the air. Returns true if there was a drone under the cursor.
    @discardableResult
    func swat(ndc: SIMD2<Float>) -> Bool {
        let (o, d) = ray(ndc)
        return swat(o, d)
    }

    func swat(_ o: SIMD3<Float>, _ d: SIMD3<Float>) -> Bool {
        guard let me else { return false }
        var best: (UInt32, Float)?
        for dr in drones.values {
            let oc = o - dr.pos
            let b = simd_dot(oc, d)
            let c = simd_dot(oc, oc) - 0.42 * 0.42   // generous: they're small and fast
            let disc = b * b - c
            guard disc >= 0 else { continue }
            let t = -b - disc.squareRoot()
            if t > 0, best == nil || t < best!.1 { best = (dr.id, t) }
        }
        guard let (id, _) = best, let dr = drones[id] else { return false }
        if simd_distance(dr.pos, me.pos + SIMD3(0, 1.2, 0)) > 4.5 {
            note("Too far away to swat that drone. Get closer!")
        } else {
            client?.send(.swatDrone(id))
        }
        return true
    }

    // MARK: - Walking (click to walk, with pathfinding)

    /// Walking somewhere by itself (click-to-walk in progress).
    var autoWalking: Bool { !path.isEmpty }

    /// Stops any click-to-walk in progress, including sitting down or grabbing on arrival.
    func cancelWalk() {
        path.removeAll()
        pathGoal = nil
        sitTarget = nil
        grabTarget = nil
        interactTarget = nil
    }

    func navGrid(_ room: Room) -> NavGrid {
        if let c = navCache, c.key == roomRevision { return c.grid }
        let g = NavGrid(room: room)
        navCache = (roomRevision, g)
        return g
    }

    func resetProgress() {
        progressBest = .infinity
        progressTimer = 0
    }

    /// Plans a route around furniture to `goal`. Returns false (and says why) if there's none.
    @discardableResult
    func startWalk(to goal: SIMD2<Float>) -> Bool {
        guard let room = currentRoom, let me, room.parkour == nil else { return false }
        let here = SIMD2(me.pos.x, me.pos.z)
        guard let route = navGrid(room).findPath(from: here, to: goal) else {
            note("Can't find a way there.")
            return false
        }
        if room.arena != nil && racing || laserPlaying {
            note("No autopilot in the middle of this. Run (WASD)!")
            return false
        }
        if room.maze != nil {
            // Click-to-walk would solve the maze for you, so it only works for short hops.
            let straight = simd_distance(here, goal)
            if route.length > 9 || route.length > straight * 1.6 + 1.5 {
                note("No autopilot in the maze. Find the way yourself (WASD)!")
                return false
            }
        }
        path = route.points
        pathGoal = goal
        pathReplans = 0
        resetProgress()
        wake()
        return true
    }

    func pickProp(_ o: SIMD3<Float>, _ d: SIMD3<Float>) -> UInt32? {
        var best: (UInt32, Float)?
        for st in propStates.values where st.holder == 0 {
            // Generous hit spheres: toys are small.
            let r = max(st.kind.phys.radius, 0.18) + 0.08
            let oc = o - st.pos
            let b = simd_dot(oc, d)
            let c = simd_dot(oc, oc) - r * r
            let disc = b * b - c
            guard disc >= 0 else { continue }
            let t = -b - disc.squareRoot()
            guard t > 0 else { continue }
            if best == nil || t < best!.1 { best = (st.id, t) }
        }
        return best?.0
    }

    // MARK: - Toys

    func spawnProp(_ kind: PropKind) {
        guard roomLock == .none else { lockedNote(); return }
        guard let me, (currentRoom?.props.count ?? 0) < kMaxPropsPerRoom else { return }
        let fwd = SIMD2(sin(me.yaw), cos(me.yaw))
        let p = SIMD2(me.pos.x, me.pos.z) + fwd * 1.2
        let prop = Prop(id: randomID(), kind: kind, color: kind.defaultColor, pos: SIMD3(p.x, 1.0, p.y))
        client?.send(.spawnProp(room: currentRoomID, prop: prop))
    }

    func removeSelectedProp() {
        guard roomLock == .none else { lockedNote(); return }
        guard let id = selectedPropID else { return }
        client?.send(.removeProp(room: currentRoomID, prop: id))
        selectedPropID = nil
    }

    func removeAllProps() {
        guard roomLock == .none else { lockedNote(); return }
        for id in propStates.keys { client?.send(.removeProp(room: currentRoomID, prop: id)) }
    }

    /// G: pick up the nearest toy, or drop what you're holding.
    func grabOrDrop() {
        if heldID != nil { dropHeld(); return }
        guard let me else { return }
        let here = SIMD2(me.pos.x, me.pos.z)
        let near = propStates.values
            .filter { $0.holder == 0 }
            .map { ($0, simd_distance(SIMD2($0.pos.x, $0.pos.z), here)) }
            .filter { $0.1 < 2.2 }
            .min { $0.1 < $1.1 }
        if let (st, _) = near { client?.send(.grabProp(st.id)) } else { addSystem("Nothing to pick up within reach.") }
    }

    func useHeld() {
        guard let id = heldID else { return }
        client?.send(.useProp(id))
    }

    func dropHeld() {
        guard let id = heldID, let me else { return }
        let fwd = SIMD3(sin(me.yaw), 0, cos(me.yaw))
        client?.send(.throwProp(id, origin: me.pos + SIMD3(0, 1.0, 0) + fwd * 0.45, velocity: fwd * 0.8 + myVelocity))
    }

    /// Throwing: hold T (or the mouse button in first person) to wind up; longer = farther.
    func beginThrowCharge() {
        if poolAiming != nil { return }
        if heldKind == .droneLauncher { fireDrone(); return }   // the launcher fires instead of being thrown
        guard heldID != nil, throwChargeStart == nil else { return }
        throwChargeStart = CACurrentMediaTime()
        charging = true
    }

    func releaseThrow() {
        guard let start = throwChargeStart else { return }
        throwChargeStart = nil
        charging = false
        guard let id = heldID, let st = propStates[id], let me else { return }
        let power = Float(min(max((CACurrentMediaTime() - start) / 0.8, 0), 1))
        let speed = st.kind.phys.throwSpeed * (0.3 + 0.7 * power)
        let dir: SIMD3<Float>
        let origin: SIMD3<Float>
        if firstPerson {
            dir = simd_normalize(camForward + SIMD3(0, 0.12, 0))   // a slight arc above the crosshair
            origin = eye + dir * 0.45 - SIMD3(0, 0.2, 0)
        } else {
            dir = simd_normalize(SIMD3(sin(me.yaw), 0.45, cos(me.yaw)))
            origin = me.pos + SIMD3(0, 1.25, 0) + SIMD3(sin(me.yaw), 0, cos(me.yaw)) * 0.45
        }
        client?.send(.throwProp(id, origin: origin, velocity: dir * speed + myVelocity))
    }

    /// Drone launcher: send a drone flying where you're aiming.
    func fireDrone() {
        guard let id = heldID, heldKind == .droneLauncher, let me, !raceFrozen else { return }
        let dir: SIMD3<Float>
        let origin: SIMD3<Float>
        if firstPerson {
            dir = camForward
            origin = eye + camForward * 0.5 - SIMD3(0, 0.15, 0)
        } else {
            let fwd = SIMD3(sin(me.yaw), 0, cos(me.yaw))
            dir = simd_normalize(fwd + SIMD3(0, 0.12, 0))
            origin = me.pos + SIMD3(0, 1.3, 0) + fwd * 0.5
        }
        client?.send(.fireDrone(id, origin: origin, dir: dir))
    }

    func cancelThrowCharge() {
        throwChargeStart = nil
        if charging { charging = false }
    }

    /// Called for every key release anywhere in the app (see GameView's key monitor).
    func keyReleased(_ code: UInt16) {
        keys.remove(code)
        keyTrust.remove(code)
        if code == Key.t { releaseThrow() }
        if code == Key.t || code == Key.f { laserTrigger = false }
        if code == Key.space { poolChargeEnd() }
        if !keys.contains(Key.w) && !keys.contains(Key.up) { sprintLatched = false }
        wake()
    }

    /// True while something animates on its own (effects), which keeps
    /// the renderer running at the low "ambient" frame rate.
    var hasAmbientEffects: Bool {
        if currentRoom?.items.contains(where: { $0.kind.spec.isEffect && $0.isOn }) == true { return true }
        if !drones.isEmpty { return true }
        if featuresAnimating || parkourAnimating { return true }
        if let r = currentRoom, r.laser != nil, r.laserBases.count > 0 { return true }
        return propStates.values.contains { $0.kind == .sparkler && $0.on }
    }

    /// Edit mode drag: returns the grabbed item id and offset from its center.
    func beginItemDrag(ndc: SIMD2<Float>) -> (UInt32, SIMD2<Float>)? {
        guard editMode, roomLock == .none, let room = currentRoom else { return nil }
        let (o, d) = ray(ndc)
        guard let id = pickItem(o, d, room), let item = room.items.first(where: { $0.id == id }), let hit = floorHit(o, d) else { return nil }
        selectedItemID = id
        return (id, SIMD2(item.x, item.z) - hit)
    }

    func dragItem(_ id: UInt32, offset: SIMD2<Float>, ndc: SIMD2<Float>, snap: Bool) {
        let (o, d) = ray(ndc)
        guard editMode, roomLock == .none, let ri = currentRoomIndex, let ii = rooms[ri].items.firstIndex(where: { $0.id == id }) else {
            // Deleted (by us or someone else) or the room changed mid-drag: don't bring it back.
            pendingItems[id] = nil
            return
        }
        guard let hit = floorHit(o, d) else { return }
        var p = hit + offset
        if snap { p = (p * 10).rounded(.toNearestOrAwayFromZero) / 10 }
        var item = rooms[ri].items[ii]
        item.x = p.x
        item.z = p.y
        item = rooms[ri].clampedIntoRoom(item)
        rooms[ri].items[ii] = item
        touchRoom()
        sendItemThrottled(item)
    }

    func endItemDrag() {
        flushPendingItems()
        saveWorldSoon()
    }

    func sendItemThrottled(_ item: RoomItem) {
        let wasEmpty = pendingItems.isEmpty
        pendingItems[item.id] = (currentRoomID, item)
        if CACurrentMediaTime() - lastItemSend > 1.0 / 15 {
            flushPendingItems()
        } else if wasEmpty {
            // Make sure the last change goes out even if no mouse-up ever comes.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.flushPendingItems() }
        }
    }

    /// Sends every piece of furniture with an unsent change (each once, its latest state),
    /// skipping any that were deleted meanwhile.
    func flushPendingItems() {
        guard !pendingItems.isEmpty else { return }
        lastItemSend = CACurrentMediaTime()
        let pending = pendingItems
        pendingItems.removeAll()
        for (_, p) in pending {
            if let r = rooms.first(where: { $0.id == p.room }), r.items.contains(where: { $0.id == p.item.id }) {
                client?.send(.upsertItem(room: p.room, item: p.item))
            }
        }
    }

    func ray(_ ndc: SIMD2<Float>) -> (SIMD3<Float>, SIMD3<Float>) {
        let inv = viewProj.inverse
        var a = inv * SIMD4(ndc.x, ndc.y, 0, 1)
        var b = inv * SIMD4(ndc.x, ndc.y, 1, 1)
        a /= a.w; b /= b.w
        let o = SIMD3(a.x, a.y, a.z)
        return (o, simd_normalize(SIMD3(b.x, b.y, b.z) - o))
    }

    func floorHit(_ o: SIMD3<Float>, _ d: SIMD3<Float>) -> SIMD2<Float>? {
        guard d.y < -1e-4 else { return nil }
        let t = -o.y / d.y
        return SIMD2(o.x + d.x * t, o.z + d.z * t)
    }

    func pickItem(_ o: SIMD3<Float>, _ d: SIMD3<Float>, _ room: Room) -> UInt32? {
        var best: (UInt32, Float)?
        for item in room.items {
            let bb = item.aabb
            if let t = rayAABB(origin: o, dir: d, lo: bb.lo, hi: bb.hi + SIMD3(0, 0.02, 0)) {
                // Prefer things on top of rugs.
                let tt = item.kind.spec.solid ? t : t + 0.5
                if best == nil || tt < best!.1 { best = (item.id, tt) }
            }
        }
        return best?.0
    }

    // MARK: - Room editing

    func addItem(_ kind: FurnitureKind) {
        guard roomLock == .none else { lockedNote(); return }
        guard let ri = currentRoomIndex, let me, rooms[ri].items.count < kMaxItemsPerRoom else { return }
        let fwd = SIMD2(sin(me.yaw), cos(me.yaw))
        let p = SIMD2(me.pos.x, me.pos.z) + fwd * 1.6
        let rot = Int(((me.yaw + .pi) / (.pi / 2)).rounded()) & 3   // face back toward the player
        var item = RoomItem(id: randomID(), kind: kind, x: p.x, z: p.y, rot: rot, color: kind.spec.defaultColor)
        item = rooms[ri].clampedIntoRoom(item)
        rooms[ri].items.append(item)
        selectedItemID = item.id
        touchRoom()
        client?.send(.upsertItem(room: currentRoomID, item: item))
        saveWorldSoon()
    }

    var selectedItem: RoomItem? {
        guard let id = selectedItemID else { return nil }
        return currentRoom?.items.first { $0.id == id }
    }

    func updateSelected(_ change: (inout RoomItem) -> Void) {
        guard roomLock == .none else { lockedNote(); return }
        guard let ri = currentRoomIndex, let id = selectedItemID,
              let ii = rooms[ri].items.firstIndex(where: { $0.id == id }) else { return }
        var item = rooms[ri].items[ii]
        change(&item)
        item = rooms[ri].clampedIntoRoom(item)
        rooms[ri].items[ii] = item
        touchRoom()
        sendItemThrottled(item)   // color wheels send dozens of changes a second
        saveWorldSoon()
    }

    func rotateSelected() { updateSelected { $0.rot = ($0.rot + 1) & 3 } }

    func duplicateSelected() {
        guard roomLock == .none else { lockedNote(); return }
        guard let ri = currentRoomIndex, var item = selectedItem, rooms[ri].items.count < kMaxItemsPerRoom else { return }
        item.id = randomID()
        item.x += 0.5
        item.z += 0.5
        item = rooms[ri].clampedIntoRoom(item)
        rooms[ri].items.append(item)
        selectedItemID = item.id
        touchRoom()
        client?.send(.upsertItem(room: currentRoomID, item: item))
        saveWorldSoon()
    }

    func deleteSelected() {
        guard roomLock == .none else { lockedNote(); return }
        if selectedPropID != nil { removeSelectedProp(); return }
        guard let ri = currentRoomIndex, let id = selectedItemID else { return }
        rooms[ri].items.removeAll { $0.id == id }
        selectedItemID = nil
        pendingItems[id] = nil
        touchRoom()
        client?.send(.removeItem(room: currentRoomID, item: id))
        saveWorldSoon()
    }

    func updateRoomSettings(_ change: (inout RoomSettings) -> Void) {
        guard roomLock != .running else { lockedNote(); return }
        guard let ri = currentRoomIndex else { return }
        var s = rooms[ri].settings
        change(&s)
        rooms[ri].apply(s, clampContents: false)   // the host moves furniture in and sends it back
        localSettingsChange[rooms[ri].id] = CACurrentMediaTime()
        roomResizedAt = CACurrentMediaTime()
        roomShapeChanged()
        touchRoom()
        sendSettingsThrottled(rooms[ri].settings)   // the cleaned-up values (raw NaN can't even be encoded)
        saveWorldSoon()
    }

    var lastSettingsSend: Double = 0
    var localSettingsChange: [UInt32: Double] = [:]
    var deferredSettings: [UInt32: RoomSettings] = [:]

    func scheduleDeferredSettings(_ rid: UInt32) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self, let st = self.deferredSettings[rid] else { return }
            self.deferredSettings[rid] = nil
            self.handle(.roomSettings(st))   // applies it, or defers again if still dragging
        }
    }
    var pendingSettings: [UInt32: RoomSettings] = [:]   // per room: latest unsent

    /// Color wheels and sliders change settings dozens of times a second: send at most ~8/s,
    /// and always the final value (of every room that changed).
    func sendSettingsThrottled(_ st: RoomSettings) {
        let wasEmpty = pendingSettings.isEmpty
        pendingSettings[st.id] = st
        if CACurrentMediaTime() - lastSettingsSend > 0.12 {
            flushPendingSettings()
        } else if wasEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.13) { [weak self] in self?.flushPendingSettings() }
        }
    }

    func flushPendingSettings() {
        guard !pendingSettings.isEmpty else { return }
        lastSettingsSend = CACurrentMediaTime()
        let pending = pendingSettings
        pendingSettings.removeAll()
        for st in pending.values where rooms.contains(where: { $0.id == st.id }) { client?.send(.updateRoom(st)) }
    }

    enum RoomTemplate: String, CaseIterable, Identifiable {
        case empty = "Empty", living = "Living room", gaming = "Gaming den", kitchen = "Kitchen", maze = "Maze", arena = "Chase arena"
        case parkour = "Endless parkour", laser = "Laser tag"
        var id: String { rawValue }
    }

    func createRoom(name: String, template: RoomTemplate, mazeSize: MazeSize = .medium, arenaSize: ArenaSize = .medium,
                    parkour: ParkourInfo = ParkourInfo(seed: 0, level: 3, ramp: true), laser: LaserConfig = LaserConfig()) {
        guard rooms.count < kMaxRooms else { return }
        let n = name.limited(32).isEmpty ? template.rawValue : name.limited(32)
        let room: Room
        switch template {
        case .empty: room = .blank(name: n)
        case .living: room = .livingRoom(name: n)
        case .gaming: room = .gamingDen(name: n)
        case .kitchen: room = .kitchen(name: n)
        case .maze: room = MazeGenerator.makeRoom(name: n, size: mazeSize)
        case .arena: room = ArenaGenerator.makeRoom(name: n, size: arenaSize)
        case .parkour: room = .parkourRoom(name: n, info: ParkourInfo(seed: randomID(), level: parkour.level, ramp: parkour.ramp))
        case .laser: room = LaserMapGenerator.makeRoom(name: n, info: LaserInfo(seed: randomID(), size: LaserMapGenerator.size(for: laser.sanitized()), teams: laser.sanitized().teams))
        }
        // Not added locally: the host confirms (and cleans up) every new room, so all Macs agree.
        client?.send(.createRoom(room))
        client?.send(.joinRoom(room.id))
    }

    func deleteCurrentRoom() {
        guard rooms.count > 1 else { return }
        guard roomLock != .running else { lockedNote(); return }
        let id = currentRoomID
        // The host confirms with roomRemoved (to everyone, us included) and moves everyone inside.
        client?.send(.deleteRoom(id))
    }

    /// The room I'm in was resized or rearranged: don't stay outside the new walls or
    /// inside furniture, and drop a walk route that may now lead through walls.
    func roomShapeChanged() {
        guard let room = currentRoom, let me, room.parkour == nil else { return }
        if path.contains(where: { abs($0.x) > room.width / 2 || abs($0.y) > room.depth / 2 }) { cancelWalk() }
        if me.emote == .sit {
            // Still on a seat that's inside the room? Stay seated; otherwise stand up where it is.
            // (A seat beyond walls that just moved in is about to be moved inside by the host.)
            let hx = room.width / 2 - 0.27, hz = room.depth / 2 - 0.27
            let stillSeated = abs(me.pos.x) <= hx + 0.01 && abs(me.pos.z) <= hz + 0.01 &&
                room.items.contains { $0.seats.contains { simd_distance($0.pos, SIMD2(me.pos.x, me.pos.z)) < 0.05 } }
            if stillSeated { return }
            standUp(me)
        }
        let p = resolveCollisions(SIMD2(me.pos.x, me.pos.z), room, feet: me.pos.y, crouching: me.crouching)
        me.pos.x = p.x
        me.pos.z = p.y
        me.targetPos = me.pos
        for st in propStates.values where st.holder == 0 {
            if let prop = room.props.first(where: { $0.id == st.id }) { st.target = prop.pos }
        }
    }

    /// The room I'm in was deleted. The host moves everyone inside to the first room;
    /// go there right away instead of standing in a room that no longer exists until
    /// that message arrives.
    func roomVanished() {
        guard let first = rooms.first, var mine = peers[myID] else { return }
        currentRoomID = first.id
        let sp = first.spawnPoint()
        mine.roomID = first.id
        mine.pose = Pose(x: sp.x, y: 0, z: sp.y, yaw: mine.pose.yaw, flags: 0)
        peers[myID] = mine
        selectedItemID = nil
        cancelWalk()
        rebuildAvatars()   // recreates me at the new spot, and the toys
        snapCamera()
        roomEntered()
        touchRoom()
    }

    func occupants(of roomID: UInt32) -> [PeerInfo] {
        peers.values.filter { $0.roomID == roomID && !$0.isBot }.sorted { $0.profile.name < $1.profile.name }
    }

    // MARK: - Per-frame simulation

    func snapCamera() {
        if let me {
            camTarget = me.pos + SIMD3(0, 1.1, 0)
            camYaw = wrapAngle(me.yaw + .pi)
            fpPitch = -0.12
        }
        updateCamera()
    }

    func updateCamera() {
        let view: M4
        let proj: M4
        // A zero-width or zero-height view (minimized, mid-resize) would make the projection infinite.
        let aspect = self.aspect.isFinite ? min(max(self.aspect, 0.05), 20) : 1.5
        if let cam = poolCam {
            eye = cam.eye
            view = M4.lookAt(eye: cam.eye, center: cam.look, up: SIMD3(0, 1, 0))
            proj = M4.perspective(fovY: 55 * .pi / 180, aspect: aspect, near: 0.05, far: 150)
        } else if firstPerson, let me {
            var y = me.pos.y + eyeHeight
            if me.walking && vertVel == 0 { y += abs(sin(me.walkPhase)) * 0.035 }
            eye = SIMD3(me.pos.x, y, me.pos.z)
            let cp = cos(fpPitch)
            let look = SIMD3(-sin(camYaw) * cp, sin(fpPitch), -cos(camYaw) * cp)
            view = M4.lookAt(eye: eye, center: eye + look, up: SIMD3(0, 1, 0))
            proj = M4.perspective(fovY: (70 + fovKick) * .pi / 180, aspect: aspect, near: 0.05, far: 150)
        } else {
            let cp = cos(camPitch)
            eye = camTarget + SIMD3(sin(camYaw) * cp, sin(camPitch), cos(camYaw) * cp) * camDist
            view = M4.lookAt(eye: eye, center: camTarget, up: SIMD3(0, 1, 0))
            proj = M4.perspective(fovY: 50 * .pi / 180, aspect: aspect, near: 0.1, far: 150)
        }
        viewProj = proj * view
        projParams = SIMD4(proj.columns.2.z, proj.columns.3.z, proj.columns.0.x, proj.columns.1.y)
        camRight = SIMD3(view.columns.0.x, view.columns.1.x, view.columns.2.x)
        camUp = SIMD3(view.columns.0.y, view.columns.1.y, view.columns.2.y)
        camForward = -SIMD3(view.columns.0.z, view.columns.1.z, view.columns.2.z)
    }

    func frameUniforms() -> FrameUniforms {
        // Maze corridors are all tall vertical walls, which the overhead sun barely
        // reaches, so mazes get a brighter ambient fill.
        let maze = currentRoom?.isChallenge == true
        return FrameUniforms(viewProj: viewProj,
                      lightDir: SIMD4(simd_normalize(SIMD3<Float>(0.35, 0.85, 0.4)), 0),
                      sky: maze ? SIMD4(0.8, 0.8, 0.84, 0) : SIMD4(0.62, 0.62, 0.66, 0),
                      ground: maze ? SIMD4(0.52, 0.49, 0.46, 0) : SIMD4(0.34, 0.31, 0.29, 0),
                      sun: SIMD4(0.5, 0.47, 0.42, 0),
                      camRight: SIMD4(camRight, 0),
                      camUp: SIMD4(camUp, 0))
    }

    /// Advances the simulation. Returns true while anything is still moving,
    /// which keeps the render loop running; false lets it go to sleep.
    func update(dt rawDt: Double, now: Double) -> Bool {
        let dt = Float(min(max(rawDt, 0), 0.1))
        // Turning the camera is motion too: full frame rate while it happens (and a moment after).
        var active = now - lastCameraInput < 0.25
        guard let room = currentRoom, let me else { updateCamera(); return false }

        pollHeldKeys(now: now)
        if !keys.isEmpty { active = true }

        // First person: left/right arrows turn (handy on a trackpad); A/D strafe.
        if firstPerson && poolAiming == nil {
            var turn: Float = 0
            if keys.contains(Key.left) { turn += 1 }
            if keys.contains(Key.right) { turn -= 1 }
            if turn != 0 {
                camYaw = wrapAngle(camYaw + turn * 2.2 * dt)
                active = true
            }
        }

        // Local movement, relative to where the camera looks.
        var input = SIMD2<Float>(0, 0)
        let fwd = SIMD2(-sin(camYaw), -cos(camYaw))
        let right = SIMD2(cos(camYaw), -sin(camYaw))
        if keys.contains(Key.w) || keys.contains(Key.up) { input += fwd }
        if keys.contains(Key.s) || keys.contains(Key.down) { input -= fwd }
        if keys.contains(Key.d) || (!firstPerson && keys.contains(Key.right)) { input += right }
        if keys.contains(Key.a) || (!firstPerson && keys.contains(Key.left)) { input -= right }
        let frozen = raceFrozen
        // A panel on screen or a cue in hand: your feet stay put.
        let pinned = panel != nil || poolAiming != nil || (laserFrozen && parkour == nil)
        if frozen || pinned {
            input = .zero
            if !path.isEmpty { cancelWalk() }
        }

        var dir: SIMD2<Float>?
        let stance = currentStance(input: input, room: room, now: now, dt: dt)
        var speed = stance.speed
        me.crouching = stance.crouching
        me.sprinting = stance.sprinting
        let here = SIMD2(me.pos.x, me.pos.z)
        if simd_length_squared(input) > 0 {
            // Keys always win over click-to-walk.
            if !path.isEmpty || sitTarget != nil || grabTarget != nil { cancelWalk() }
            dir = simd_normalize(input)
        } else if !path.isEmpty {
            // Shortcut: head straight for the next waypoint when nothing's in the way.
            if path.count > 1, navGrid(room).lineFree(here, path[1]) {
                path.removeFirst()
                resetProgress()
            }
            // Reached waypoints are dropped, and we steer for the next one in the same frame
            // (no stop-and-go at every corner).
            while let t = path.first {
                let delta = t - here
                let len = simd_length(delta)
                let last = path.count == 1
                if len < (last ? 0.06 : 0.18) {
                    path.removeFirst()
                    resetProgress()
                    continue
                }
                dir = delta / len
                if last {
                    speed *= min(1, len / 0.4 + 0.35)
                    speed = min(speed, len / max(dt, 1e-4))   // never overshoot the end (slow frames)
                }
                break
            }
        }

        if let pk = parkour {
            if updateParkour(pk, me, dir: dir, speed: speed, dt: dt, now: now) { active = true }
        } else if let dir {
            if me.emote == .sit { standUp(me) }
            if me.emote != .none && me.emote != .jump { me.emote = .none }
            // Small steps: at a sprint, one slow frame covers more than a maze wall is thick.
            let from = SIMD2(me.pos.x, me.pos.z)
            let step = dir * speed * dt
            let n = max(1, Int((simd_length(step) / 0.15).rounded(.up)))
            var p = from
            for _ in 0..<n { p = resolveCollisions(p + step / Float(n), room, feet: me.pos.y, crouching: me.crouching) }
            if !path.isEmpty {
                // Watchdog: if we stop getting closer to the next waypoint (someone moved
                // furniture into the way, a toy is in the way...), plan again; after a couple
                // of tries, give up instead of pushing against something forever.
                let rem = simd_distance(p, path[0])
                if rem < progressBest - 0.02 {
                    progressBest = rem
                    progressTimer = 0
                } else {
                    progressTimer += dt
                    if progressTimer > 0.6 {
                        if pathReplans < 2, let g = pathGoal, let np = navGrid(room).findPath(from: p, to: g), !np.points.isEmpty {
                            path = np.points
                            pathReplans += 1
                            resetProgress()
                        } else {
                            path.removeAll()   // stop here; sitting/grabbing below still happens if it's in reach
                        }
                    }
                }
            }
            if me.emote != .sit {
                me.pos.x = p.x
                me.pos.z = p.y
                me.targetYaw = firstPerson ? camYaw + .pi : atan2(dir.x, dir.y)
                me.walking = true
                me.walkPhase = (me.walkPhase + dt * 11 * speed / kWalkSpeed).truncatingRemainder(dividingBy: 2 * .pi * 64)
            }
            active = true
        } else if me.walking {
            me.walking = false
        }

        // Shoved by a drone (not while lined up for a race: no free head starts).
        if frozen || parkour != nil { knock = .zero }
        if simd_length_squared(knock) > 1e-4 {
            if me.emote == .sit { standUp(me) }
            // Small steps, so a shove on a slow frame can't carry us through a thin maze wall.
            var p = SIMD2(me.pos.x, me.pos.z)
            let total = knock * dt
            let n = max(1, Int((simd_length(total) / 0.15).rounded(.up)))
            for _ in 0..<n { p = resolveCollisions(p + total / Float(n), room, feet: me.pos.y, crouching: me.crouching) }
            me.pos.x = p.x
            me.pos.z = p.y
            knock *= exp(-dt * 5)
            if simd_length(knock) < 0.05 { knock = .zero }
            active = true
        }

        if firstPerson && me.emote != .sit {
            // Your avatar faces where you look, so housemates can see it.
            me.targetYaw = wrapAngle(camYaw + .pi)
            me.yaw = me.targetYaw
        }
        if angleDiff(me.yaw, me.targetYaw) > 0.002 {
            me.yaw = lerpAngle(me.yaw, me.targetYaw, 1 - exp(-dt * 14))
            active = true
        }
        if parkour == nil, updateVertical(me, room: room, dt: dt, now: now) { active = true }
        if updateStanceVisuals(dt: dt) { active = true }
        me.targetPos = me.pos
        let at = SIMD2(me.pos.x, me.pos.z)
        // A walk, sit or grab in progress must keep the loop running even on a frame where
        // nothing visibly moved (e.g. the frame a waypoint is reached).
        if !path.isEmpty || sitTarget != nil || grabTarget != nil || interactTarget != nil { active = true }

        // Arrived (or gave up): sit down if that's what the click was for.
        if path.isEmpty {
            pathGoal = nil
            if let s = sitTarget {
                if simd_distance(s.pos, at) < 1.7 {
                    if me.emoteBusy(at: now) { active = true } else { sit(me, s) }   // wait for a jump to land
                } else {
                    sitTarget = nil
                }
            }
        }
        // Walked up to a toy we clicked: grab it.
        if let gid = grabTarget {
            if let st = propStates[gid], st.holder == 0 {
                let tp = SIMD2(st.pos.x, st.pos.z)
                if simd_distance(tp, at) < 1.6 {
                    client?.send(.grabProp(gid))
                    cancelWalk()
                } else if path.isEmpty {
                    grabTarget = nil       // got as close as we could
                } else if let g = pathGoal, simd_distance(g, tp) > 1.0 {
                    // It rolled away: follow it (or give up if there's no allowed route).
                    if !startWalk(to: tp) { grabTarget = nil }
                }
            } else {
                cancelWalk()               // someone else got it first (or it's gone): stop walking
            }
        }

        // Teleporter pads: step on one, come out of the other pad of the same color.
        if let lock = teleportLock {
            if let pad = room.items.first(where: { $0.id == lock }), simd_distance(SIMD2(pad.x, pad.z), at) < 0.75 {
                // still standing on the pad we arrived on
            } else {
                teleportLock = nil
            }
        }
        if teleportLock == nil, !frozen, me.emote != .sit,
           let pad = room.items.first(where: { $0.kind == .teleporter && $0.isOn && simd_distance(SIMD2($0.x, $0.z), at) < 0.4 }) {
            let twins = room.items.filter { $0.kind == .teleporter && $0.isOn && sameColor($0.color, pad.color) }
            if twins.count > 1, let i = twins.firstIndex(where: { $0.id == pad.id }) {
                let dest = twins[(i + 1) % twins.count]
                bursts.append(Burst(pos: me.pos + SIMD3(0, 0.9, 0), color: pad.color, start: now))
                me.pos.x = dest.x
                me.pos.z = dest.z
                me.targetPos = me.pos
                teleportLock = dest.id
                cancelWalk()
                knock = .zero
                bursts.append(Burst(pos: me.pos + SIMD3(0, 0.9, 0), color: pad.color, start: now))
                Sfx.play("Submarine")
                camTarget = me.pos + SIMD3(0, 1.1, 0)
                active = true
            }
        }

        // Start pad → trophy: race finish, or the solo timer.
        if !room.hasCourse, mazeTimer != .idle { setTimer(.idle) }   // a pad was deleted mid-run
        if let st = room.mazeStart, let goal = room.mazeGoal {
            let atGoal = simd_distance(SIMD2(goal.x, goal.z), at) < 0.9
            if racing {
                if let r = races[currentRoomID], r.race.phase == .running, atGoal,
                   !r.race.finishers.contains(where: { $0.id == myID }),
                   !raceFinishSent || now - raceFinishSentAt > 1.5 {   // the host may have had an older position: try again
                    let first = !raceFinishSent
                    raceFinishSent = true
                    raceFinishSentAt = now
                    client?.send(.raceFinish(currentRoomID))
                    if first { trophyCelebration(goal, now: now) }
                }
            } else {
                let dStart = simd_distance(SIMD2(st.x, st.z), at)
                switch mazeTimer {
                case .idle, .finished:
                    if dStart < 0.6, !editMode { setTimer(.armed) }   // decorating isn't running
                case .armed:
                    if editMode { setTimer(.idle) } else if dStart > 0.7 { setTimer(.running(start: now)) }
                case .running(let t0):
                    if atGoal {
                        let secs = now - t0
                        setTimer(.finished(secs))
                        client?.send(.mazeSoloTime(room: currentRoomID, seconds: secs))
                        addSystem("🏆 You found the trophy in \(formatTime(secs))!")
                        trophyCelebration(goal, now: now)
                    } else if dStart < 0.6 {
                        setTimer(.armed)   // back on the start pad: reset
                    }
                }
            }
        }

        if updateFeatures(room: room, me: me, at: at, dt: dt, now: now) { active = true }
        if updateLaser(dt: dt, now: now) { active = true }

        // Emotes.
        for a in avatars.values {
            guard let dur = a.emote.duration else { continue }
            if now - a.emoteStart < dur { active = true }
            else if a.id == myID { a.emote = .none }
        }

        // Remote avatars glide toward their latest network position.
        let k = 1 - exp(-dt * 14)
        for a in avatars.values where a.id != myID {
            let c = (a.crouching ? Float(1) : 0) - a.crouchAmount
            if abs(c) > 0.003 { a.crouchAmount += c * (1 - exp(-dt * 12)); active = true }
            let d = a.targetPos - a.pos
            let dist = simd_length(d)
            if dist > 4 { a.pos = a.targetPos } else if dist > 0.002 { a.pos += d * k; active = true } else { a.pos = a.targetPos }
            if angleDiff(a.yaw, a.targetYaw) > 0.002 { a.yaw = lerpAngle(a.yaw, a.targetYaw, k); active = true }
            // Nothing heard for a second: they stopped (or their window is hidden); don't
            // animate a walk forever, which would also keep this Mac from ever idling.
            if a.walking && now - a.lastHeard > 1.0 { a.walking = false }
            if a.walking { a.walkPhase = (a.walkPhase + dt * (a.sprinting ? 18 : a.crouching ? 6 : 11)).truncatingRemainder(dividingBy: 2 * .pi * 64); active = true }
        }

        // Drones glide toward the host's positions, facing (and leaning) where they fly.
        let kd = 1 - exp(-dt * 18)
        if !drones.isEmpty {
            // Each drone only touches itself, so thousands of them can be spread over the cores.
            let swarm = Array(drones.values)
            Par.chunks(swarm.count, grain: 400) { _, range in
                for i in range {
                    let d = swarm[i]
                    let step = (d.target - d.pos) * kd
                    d.pos += step
                    let h = SIMD2(step.x, step.z)
                    let hs = simd_length(h) / max(dt, 1e-4)
                    if hs > 0.05 { d.yaw = lerpAngle(d.yaw, atan2(h.x, h.y), 1 - exp(-dt * 8)) }
                    d.tilt += (min(hs * 0.07, 0.4) - d.tilt) * (1 - exp(-dt * 6))
                }
            }
            for d in swarm where now - d.lastSeen > 0.6 { drones[d.id] = nil }
            active = true
        }
        bursts.removeAll { now - $0.start > 0.9 }
        if !bursts.isEmpty { active = true }

        myVelocity = dir.map { SIMD3($0.x, 0, $0.y) * speed } ?? .zero

        // Toys glide toward the host's physics positions; balls roll, frisbees spin.
        let kp = 1 - exp(-dt * 20)
        for st in propStates.values where st.holder == 0 {
            let d = st.target - st.pos
            let dist = simd_length(d)
            if dist > 3 { st.pos = st.target; continue }
            guard dist > 0.0005 else { st.pos = st.target; continue }
            let step = d * kp
            st.pos += step
            let h = SIMD3(step.x, 0, step.z)
            let hl = simd_length(h)
            if hl > 1e-5 {
                switch st.kind {
                case .beachBall:
                    let axis = simd_normalize(simd_cross(SIMD3(0, 1, 0), h))
                    st.orientation = simd_normalize(simd_quatf(angle: hl / st.kind.phys.radius, axis: axis) * st.orientation)
                case .frisbee: st.spin += hl * 8
                default: st.spin += hl * 1.5
                }
            }
            active = true
        }
        if charging { active = true }

        // Camera follows smoothly.
        let desired = me.pos + SIMD3(0, me.emote == .sit ? 1.4 : (me.crouching ? 0.75 : 1.1), 0)
        let cd = desired - camTarget
        if firstPerson {
            camTarget = desired       // keep in sync so switching back doesn't swoop
        } else if simd_length(cd) > 0.002 {
            camTarget += cd * (1 - exp(-dt * 10))
            active = true
        } else {
            camTarget = desired
        }
        updateCamera()
        if updateFocus(dt: dt) { active = true }

        // Network: send our pose at most every 50 ms, and only when it changed.
        let pose = me.pose
        if pose != lastSentPose {
            if now - lastSendTime >= 0.05 {
                client?.sendPose(pose)
                lastSentPose = pose
                lastSendTime = now
            } else {
                active = true   // keep ticking until the final pose goes out
            }
        }
        return active
    }

    func sameColor(_ a: RGB, _ b: RGB) -> Bool {
        simd_distance(a.v3, b.v3) < 0.04
    }

    func trophyCelebration(_ goal: RoomItem, now: Double) {
        Sfx.play("Hero")
        for k in 0..<3 {
            bursts.append(Burst(pos: SIMD3(goal.x, 1.5, goal.z), color: RGB(hex: 0xF2C14E), start: now + Double(k) * 0.25))
        }
        if let me { showBubble(me, "🏆") }
    }

    /// - feet: how high my feet are. Anything whose top is below them is under me, not in my way.
    /// - crouching: crawl gaps are passable.
    func resolveCollisions(_ p0: SIMD2<Float>, _ room: Room, feet: Float = 0, crouching: Bool = false) -> SIMD2<Float> {
        let r: Float = 0.28
        var p = p0
        for _ in 0..<2 {
            for item in room.items where item.kind.spec.solid && !passable(item, feet: feet, crouching: crouching) {
                let h = item.halfExtents + r
                let dx = p.x - item.x, dz = p.y - item.z
                if abs(dx) < h.x && abs(dz) < h.y {
                    let px = h.x - abs(dx), pz = h.y - abs(dz)
                    if px < pz { p.x += dx >= 0 ? px : -px } else { p.y += dz >= 0 ? pz : -pz }
                }
            }
        }
        p.x = min(max(p.x, -room.width / 2 + r), room.width / 2 - r)
        p.y = min(max(p.y, -room.depth / 2 + r), room.depth / 2 - r)
        return p
    }

    // MARK: - Offline demo scene (for --snapshot)

    func loadDemo() {
        persistWorld = false
        rooms = Room.defaultHouse()
        currentRoomID = rooms[0].id
        myID = 1
        let demo: [(UInt32, String, UInt32, HatStyle, FaceStyle, String, String, Pose)] = [
            (1, "Spencer", 0x4C8DE2, .cap, .dots, "💻", "coding", Pose(x: 0, y: 0, z: 1.2, yaw: 3.14, flags: 0)),
            (2, "Alex", 0xE2574C, .beanie, .wide, "🎮", "gaming", Pose(x: -0.45, y: 0.16, z: -2.55, yaw: 0, flags: Pose.flags(walking: false, emote: .sit))),
            (3, "Sam", 0x52B865, .headphones, .visor, "🎧", "music", Pose(x: 2.0, y: 0, z: 0.4, yaw: -1.2, flags: 0)),
            (4, "Jo", 0x9B5DE5, .party, .sleepy, "😴", "napping", Pose(x: -1.6, y: 0, z: 0.9, yaw: 2.2, flags: Pose.flags(walking: false, emote: .wave))),
        ]
        for (id, name, color, hat, face, emoji, status, pose) in demo {
            let prof = AvatarProfile(name: name, bodyColor: RGB(hex: color), headColor: RGB(hex: 0xF0C8A0), hatColor: RGB(hex: 0xF2C14E),
                                     hat: hat, face: face, statusEmoji: emoji, statusText: status)
            peers[id] = PeerInfo(id: id, profile: prof, roomID: currentRoomID, pose: pose)
            avatars[id] = AvatarState(id: id, profile: prof, pose: pose)
        }
        avatars[3]?.bubbleText = "anyone want pizza? 🍕"
        // Effects and toys, so --snapshot shows them.
        func fx(_ k: FurnitureKind, _ x: Float, _ z: Float, _ rot: Int = 0) {
            rooms[0].items.append(RoomItem(id: randomID(), kind: k, x: x, z: z, rot: rot, color: k.spec.defaultColor))
        }
        fx(.fogMachine, -4.2, 2.6, 1)
        fx(.sparkFountain, -2.6, -3.4)
        fx(.campfire, 3.6, -0.2)
        fx(.bubbleMachine, 4.4, -3.4, 3)
        fx(.confettiCannon, -3.6, -2.0)
        rooms[0].props.append(Prop(id: 9001, kind: .sparkler, color: PropKind.sparkler.defaultColor, pos: [0, 1, 0], holder: 3, on: true))
        rooms[0].props.append(Prop(id: 9002, kind: .umbrella, color: PropKind.umbrella.defaultColor, pos: [0, 1, 0], holder: 4, on: true))
        rooms[0].props.append(Prop(id: 9003, kind: .balloon, color: PropKind.balloon.defaultColor, pos: [0, 1, 0], holder: 1))
        rebuildProps()
        camYaw = 0.35
        camTarget = SIMD3(0, 1.1, 0.5)
        camDist = 9
        // A few drones buzzing around, one fresh pop.
        let now = CACurrentMediaTime()
        rooms[0].props.append(Prop(id: 9004, kind: .droneLauncher, color: PropKind.droneLauncher.defaultColor, pos: [0, 1, 0], holder: 2))
        rebuildProps()
        for (i, p) in [SIMD3<Float>(1.2, 1.6, 0.2), SIMD3(-0.9, 1.9, -1.3), SIMD3(2.6, 1.3, 1.3)].enumerated() {
            let d = DroneState(id: UInt32(100 + i), owner: 2, pos: p, now: now + 1000)
            d.yaw = Float(i) * 1.7
            d.tilt = 0.25
            drones[d.id] = d
        }
        bursts.append(Burst(pos: [-1.8, 1.7, 1.4], color: RGB(hex: 0xE2574C), start: now - 0.2))
        touchRoom()
        updateCamera()
    }

    /// Offline maze (for --snapshot --maze). `overview` looks down from high above instead.
    func loadMazeDemo(overview: Bool, size: MazeSize = .medium) {
        persistWorld = false
        var maze = MazeGenerator.makeRoom(name: "Maze", size: size, seed: 20261209)
        if overview { maze.maze = nil }   // third person allowed, so we can see the layout
        rooms = [maze]
        currentRoomID = maze.id
        myID = 1
        let st = maze.mazeStart!
        let prof = AvatarProfile(name: "Spencer", bodyColor: RGB(hex: 0x4C8DE2), headColor: RGB(hex: 0xF0C8A0), hatColor: RGB(hex: 0xF2C14E),
                                 hat: .cap, face: .dots, statusEmoji: "🧩", statusText: "lost")
        let pose = Pose(x: st.x, y: 0, z: st.z, yaw: st.angle, flags: 0)
        peers[1] = PeerInfo(id: 1, profile: prof, roomID: maze.id, pose: pose)
        avatars[1] = AvatarState(id: 1, profile: prof, pose: pose)
        rebuildProps()
        if overview {
            firstPerson = false
            camTarget = SIMD3(0, 0, 0)
            camYaw = 0
            camPitch = 1.42
            camDist = maze.width * 1.55
        } else {
            firstPerson = true
            camYaw = wrapAngle(st.angle + .pi)
            fpPitch = -0.05
            // --tp: stand next to a teleporter pad instead, looking at it.
            if CommandLine.arguments.contains("--tp"), let pad = maze.items.first(where: { $0.kind == .teleporter }), let me {
                let dirs: [SIMD2<Float>] = [[1, 0], [-1, 0], [0, 1], [0, -1]]
                let grid = NavGrid(room: maze)
                let from = dirs.map { SIMD2(pad.x, pad.z) + $0 * 1.3 }.first { grid.lineFree(SIMD2(pad.x, pad.z), $0) } ?? SIMD2(pad.x, pad.z)
                me.pos = SIMD3(from.x, 0, from.y)
                let look = SIMD2(pad.x, pad.z) - from
                camYaw = atan2(-look.x, -look.y)
                fpPitch = -0.35
            }
        }
        touchRoom()
        updateCamera()
    }
}

// MARK: - Consistency checks (used by --uxtest)

extension GameState {
    /// Everything that should always be true about the game state. Returns what's broken.
    func invariantViolations() -> [String] {
        var v: [String] = []
        func fin(_ x: Float) -> Bool { x.isFinite }
        func fin3(_ p: SIMD3<Float>) -> Bool { p.x.isFinite && p.y.isFinite && p.z.isFinite }
        guard phase == .inRoom else {
            if client == nil && !avatars.isEmpty { v.append("avatars left over after leaving") }
            return v
        }
        guard let room = currentRoom else { v.append("in a room that doesn't exist (\(currentRoomID))"); return v }
        guard let me else { v.append("no avatar for myself"); return v }
        if !fin3(me.pos) || !fin(me.yaw) { v.append("my position is not finite") }
        let r: Float = 0.27
        if room.parkour == nil, abs(me.pos.x) > room.width / 2 - r + 0.01 || abs(me.pos.z) > room.depth / 2 - r + 0.01 {
            v.append(String(format: "outside the room walls at (%.2f, %.2f) in %.1f×%.1f", me.pos.x, me.pos.z, room.width, room.depth))
        }
        if room.parkour == nil, me.pos.y < -0.01 || me.pos.y > 2 { v.append("floating/sunk: y=\(me.pos.y)") }
        for x in [camYaw, camPitch, camDist, fpPitch] where !fin(x) { v.append("camera value not finite") }
        if camDist < 0.5 || camDist > 40 { v.append("camera distance out of range: \(camDist)") }
        if abs(fpPitch) > 1.6 { v.append("first-person pitch past straight up/down: \(fpPitch)") }
        if !(0...1.6).contains(camPitch) { v.append("orbit pitch out of range: \(camPitch)") }
        if !fin3(eye) { v.append("eye position not finite") }
        if !(0..<4).allSatisfy({ c in (0..<4).allSatisfy { viewProj[c][$0].isFinite } }) { v.append("view matrix not finite") }
        if let s = selectedItemID, !room.items.contains(where: { $0.id == s }) { v.append("selected furniture \(s) no longer exists") }
        if let s = selectedPropID, propStates[s] == nil { v.append("selected toy \(s) no longer exists") }
        if !editMode && selectedItemID != nil { v.append("furniture still selected outside edit mode") }
        let mineHeld = propStates.values.filter { $0.holder == myID }.map(\.id)
        if mineHeld.count > 1 { v.append("holding \(mineHeld.count) toys at once") }
        if let h = heldID {
            if propStates[h]?.holder != myID { v.append("heldID \(h) but that toy isn't in my hand") }
            if heldKind != propStates[h]?.kind { v.append("HUD shows the wrong held toy") }
        } else {
            if !mineHeld.isEmpty { v.append("a toy is in my hand but heldID is nil") }
            if heldKind != nil { v.append("HUD shows a held toy but I hold nothing") }
        }
        if charging && heldID == nil { v.append("charging a throw with nothing in hand") }
        for p in path where !(p.x.isFinite && p.y.isFinite) || abs(p.x) > room.width / 2 || abs(p.y) > room.depth / 2 {
            v.append("walk path point outside the room"); break
        }
        let roomProps = Set(room.props.map(\.id))
        if Set(propStates.keys) != roomProps { v.append("toy states (\(propStates.count)) don't match the room's toys (\(roomProps.count))") }
        for st in propStates.values where !fin3(st.pos) || !fin3(st.target) { v.append("toy \(st.id) position not finite"); break }
        for (id, a) in avatars {
            if !fin3(a.pos) || !fin3(a.targetPos) { v.append("avatar \(id) position not finite") }
            if id != myID && peers[id]?.roomID != currentRoomID { v.append("avatar \(id) shown but they're in another room") }
        }
        for p in peers.values where p.roomID == currentRoomID && avatars[p.id] == nil { v.append("\(p.profile.name) is here but not shown") }
        if peers[myID]?.roomID != currentRoomID { v.append("host thinks I'm in room \(peers[myID]?.roomID ?? 0), I think \(currentRoomID)") }
        if !houseOptions.unlimitedDrones && drones.count > 64 { v.append("\(drones.count) drones tracked") }
        if bursts.count > 64 { v.append("\(bursts.count) bursts pending") }
        if chatLog.count > 200 { v.append("chat log grew to \(chatLog.count)") }
        if room.firstPersonOnly && !firstPerson { v.append("third person inside a first-person-only room") }
        v += featureViolations(room: room, me: me)
        v += challengeViolations(room: room, me: me)
        if !room.firstPersonOnly && mazeForcedFP { v.append("still forced into first person outside a maze") }
        if !room.hasCourse, mazeTimer != .idle { v.append("maze timer active with no start pad + trophy in the room") }
        if let t = teleportLock, !room.items.contains(where: { $0.id == t }) { v.append("teleport lock on a pad that's gone") }
        if me.emote == .sit && me.walking { v.append("walking while sitting") }
        if !fin(knock.x) || !fin(knock.y) { v.append("knockback not finite") }
        if room.items.count > kMaxItemsPerRoom || room.props.count > kMaxPropsPerRoom { v.append("room over its limits") }
        // Toys at rest (as last confirmed by the host) are inside the room and not inside furniture.
        for p in room.props where p.holder == 0 {
            let r = p.kind.phys.radius
            if CACurrentMediaTime() - roomResizedAt > 1, abs(p.pos.x) > room.width / 2 - r + 0.01 || abs(p.pos.z) > room.depth / 2 - r + 0.01 { v.append("toy \(p.kind.rawValue) rests outside the walls"); break }
            if let it = room.items.first(where: { it in
                guard it.kind.spec.solid else { return false }
                let bb = it.aabb
                return p.pos.x > bb.lo.x + 0.02 && p.pos.x < bb.hi.x - 0.02 && p.pos.z > bb.lo.z + 0.02 && p.pos.z < bb.hi.z - 0.02
                    && p.pos.y > bb.lo.y + 0.02 && p.pos.y < bb.hi.y - 0.02
            }) {
                let bb = it.aabb
                v.append(String(format: "toy %@ #%u is inside a %@ #%u: toy (%.2f, %.2f, %.2f) box (%.2f…%.2f, %.2f…%.2f, %.2f…%.2f)",
                                p.kind.rawValue, p.id, it.kind.rawValue, it.id, p.pos.x, p.pos.y, p.pos.z, bb.lo.x, bb.hi.x, bb.lo.y, bb.hi.y, bb.lo.z, bb.hi.z))
                break
            }
        }
        if Set(room.items.map(\.id)).count != room.items.count { v.append("duplicate furniture ids") }
        return v
    }

    /// For comparing what different Macs believe (positions rounded to centimeters).
    func worldFingerprint() -> [String] {
        rooms.sorted { $0.id < $1.id }.map { r in
            let items = r.items.sorted { $0.id < $1.id }.map { "\($0.id):\($0.kind.rawValue):\(Int(($0.x * 100).rounded())),\(Int(($0.z * 100).rounded())):\($0.rot):\($0.isOn)" }
            let props = r.props.sorted { $0.id < $1.id }.map { "\($0.id):\($0.kind.rawValue):h\($0.holder):\($0.on)" }
            return "\(r.id) \(r.name) \(r.width)x\(r.depth) maze=\(r.maze?.seed ?? r.laser?.seed ?? r.parkour?.seed ?? 0) rec=\(r.records.count) [\(items.joined(separator: " "))] {\(props.joined(separator: " "))}"
        }
    }

    var isAuthenticatedClient: Bool { client != nil }
    var debugLastSentPose: String { lastSentPose.map { String(format: "(%.2f, %.2f)", $0.x, $0.z) } ?? "nil" }
    var debugServer: RoomServer? { server }
}
