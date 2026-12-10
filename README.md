# LazyRoom

A tiny 3D hangout for housemates on the same Wi-Fi. Every Mac runs the same
app. Anyone can **host**, and everyone else **joins**. You walk around as a
simple avatar, sit on the couch, chat, change rooms, poke each other and
rearrange furniture together.

Native Swift + Metal + Apple's Network framework. No third-party code.
Requires an Apple-silicon Mac on macOS 14 or newer.

## Build

You need the Xcode Command Line Tools (`xcode-select --install`), not full Xcode.

```bash
./build.sh            # creates build/LazyRoom.app and build/LazyRoom.zip
./build.sh install    # also copies it to /Applications
```

## Giving it to housemates

Choose one of these:

1. **Each person builds it** (easiest, no security warnings): copy this folder
   over, then run `./build.sh install`.
2. **Send `build/LazyRoom.zip`** (AirDrop, etc.). The app isn't notarized by
   Apple, so the first launch is blocked. Unblock it in either of these ways:
   - Open **System Settings → Privacy & Security**, scroll down and click **Open Anyway**.
   - Or run `xattr -dr com.apple.quarantine /Applications/LazyRoom.app` once.

On first use, macOS asks to let LazyRoom **find devices on your local network**
(say Allow). If the firewall is on, the host is also asked to **accept incoming
connections** (also Allow).

## Using it

1. Set up your avatar in the lobby: name, colors, face, hat and status.
2. One person clicks **Host**. That Mac makes up a **house code** (e.g.
   `7K3M-Q9XA-2PRD`) and shows it in the toolbar; click it to copy it. Everyone
   else types the code into **House code** in the lobby once (it's remembered),
   then sees the house under **Join a house** and clicks **Join**. If discovery is blocked, type the
   host's address, which is shown in their toolbar (e.g. `192.168.1.162`).
3. Whoever hosts loads the room layout their Mac saw most recently, so the
   house carries over no matter who hosts next time. If the host quits,
   everyone returns to the lobby.

| Action | Keys / mouse |
|---|---|
| Walk | WASD / arrow keys, or click the floor (the avatar finds its way around furniture; any key, click or **Esc** stops it) |
| Sit | click a couch/chair/bed/beanbag (walks over, then sits), or **E** near one |
| Look around | drag; on a trackpad, two-finger swipe; pinch or scroll wheel to zoom |
| First person | **V** or the *First person* button (zooming all the way in also switches). **Click to capture the mouse**, then move it to aim, like most first-person games; a crosshair marks the center. Clicking acts on what's under the crosshair (sit, walk there). WASD walk and strafe, ←/→ turn, **Esc** frees the mouse. Sensitivity and invert-Y are in Settings ⚙︎ |
| Chat | **Return**, type, **Return** (Esc to cancel) |
| Emotes | **1** wave · **2** dance · **3**/Space jump (a new one can't start until the current one finishes) |
| Edit room | **B** or *Edit room*: click to select, drag to move (⌥ = no snap), **R** rotate, **⌫** delete |
| Toys | click one (or **G** near it) to pick up · **T** throw, hold longer to throw farther (first person: click/hold) · **F** use (first person: right-click) · **G**/**Q** drop. Walk into a beach ball to kick it |
| Effects | click a fog machine, bubble machine, spark fountain, confetti cannon or campfire to switch it on/off |
| Drone launcher | hold it like a toy · **T** (first person: click) launches a drone · **F** (right-click) recalls yours · click a drone to swat it |
| Mazes | step off the green start pad to start the clock, reach the golden trophy · *Start a race* invites the whole house · teleporter pads link to the pad of the same color |

Other features:
- Multiple rooms: create one from a template or empty, rename, resize,
  recolor or delete it.
- A people list shows where everyone is.
- Quick status emoji.
- **Effects**: fog machine, bubble machine, spark fountain, confetti cannon and campfire. Add them in the editor.
- **Toys**: beach ball, frisbee, rubber duck, balloon, umbrella and sparkler. The host runs their physics,
  so everyone sees the same bounce. Toys you hold show in your hand, and in first person at the bottom of the view.
- **Poke** plays a sound on the other person's Mac and bounces the app in their Dock.
- **Maze rooms** (New room → Maze; small 8×8, medium 12×12 or large 16×16 cells). Each is randomly
  generated out of furniture, in four districts: garden hedges, library stacks, warehouse crates (with
  fog) and a neon arcade. Plazas with campfires make landmarks. Dead ends hide toys, decorations and
  teleporter pairs: some are shortcuts, some send you back. Hugging one wall doesn't always work because
  of the loops. The trophy sits at the spot farthest from the start, typically 4–5× the straight-line
  distance on foot. Mazes are first person only, name tags don't show through walls, and click-to-walk
  only does short hops.
  - **Solo runs** are timed automatically. **Races**: anyone in the maze clicks *Start a race*. Everyone in the
    house gets an invite with a *Join* button (from any room). After 12 s there's a 3-2-1 countdown on the
    start pad, then the race runs (up to 5 minutes). The host times it and keeps the top 5 per maze.
  - *New maze* rebuilds it for everyone in the room. Maze pieces (walls, pillars, start pad, trophy,
    teleporters) are also in the editor, so you can build your own course in any room.
- **Drone launcher** (in the editor's toys, and hidden in bigger mazes): fires little rotor drones that
  hunt down the nearest other person, bump them (a harmless shove and a "Bzzt!") and climb over walls they
  get stuck behind. Up to 10 per room; each powers down after 25 s.

## Why it's light on the GPU

- **Draw on demand.** The display loop runs only while something is moving
  (an avatar, the camera, an animation). When nothing moves, it does no GPU work.
  While you walk or turn the camera it runs at the frame-rate cap. When only
  effects are moving (fog, fire, teleporter pads), it runs at a gentle 30 fps.
- **Frame rate follows your screen.** Frames are timed by the display the window
  is on, even after you drag the window to another screen. The cap in Settings
  (30/60/120) is a maximum: a screen can't show more frames than it refreshes.
  The MacBook Air's built-in display is 60 Hz, so it tops out at 60 fps. ProMotion
  MacBook Pros and 120/144 Hz external monitors can reach 120 fps.
  Measured on an M2 MacBook Air: 0% CPU idle, about 3–6% while someone walks
  around (including hosting).
- **About 10 draw calls a frame.** Everything is built from 6 primitive meshes
  and drawn with one instanced call per mesh. Room geometry is uploaded once
  and re-uploaded only when the room changes.
- **Tile-memory MSAA and depth.** The anti-aliasing and depth buffers use
  `.memoryless` storage, so they exist only in the GPU's on-chip tile memory
  and cost no RAM bandwidth.
- **Trivial pixel shaders.** Lighting is computed per vertex on flat-shaded
  low-poly meshes, and the fragment shader only writes a color.
- **Render scale.** Defaults to 75% of Retina pixels (Settings: 50/75/100%,
  MSAA on/off, 30/60/120 fps cap). The *Battery saver* preset uses 50%, no
  MSAA and 30 fps.
- **GPU particles.** Every particle's position is computed on the GPU from time and a random seed.
  The CPU sends 64 bytes per emitter and never updates individual particles. When only effects
  are animating (nobody moving), the app draws at 30 fps instead of your cap. Measured: about 2–3% CPU with
  fog, sparks and a campfire running.
- **Network.** TCP with Nagle disabled. Movement is a 17-byte binary packet sent
  at most 20×/s and only when it changes. The host merges updates into one
  snapshot per room every 30 ms, and only while someone moves. JSON is used
  only for rare events like chat and edits.

## Security

LazyRoom opens a port on your network while you host, so it's built to be safe
on a home network that also has guests' phones, smart TVs and other gadgets on it.

- **House code.** Only Macs that know the code can join. The code is 12 random
  characters (60 bits) and never crosses the network, not even scrambled. Each
  connection does a key exchange (X25519) mixed with the code
  (PBKDF2-SHA256, 600 000 rounds), and both sides prove they know the code
  before anything else happens. The joiner checks the host first, so a fake host
  pretending to be your housemate learns nothing.
- **Everything is encrypted** (ChaCha20-Poly1305, fresh keys each connection).
  Nobody on the Wi-Fi can read chat or names, or slip in, change, replay or
  reorder messages.
- **The host only answers its own network.** It accepts connections only from
  this Mac and from addresses on the same Wi-Fi/Ethernet subnet, never through a
  VPN, a cellular link or the internet. It also caps connections per address and
  overall. After 5 wrong codes in 10 minutes, it ignores that address for
  10 minutes.
- **Flood protection.** Each player's chat, pokes, profile changes, room creation
  and movement are rate-limited. Anyone who keeps flooding is disconnected. A
  connection has 6 seconds to finish the handshake, and messages are size-capped
  (256 bytes before the handshake, 1 MB after).
- **Nothing from the network is trusted.** Every name, number, list and room size
  that arrives (in either direction) is bounded and cleaned. That includes
  invisible direction-flipping characters and "Zalgo" text, which could fake
  names. A broken or hostile host can't crash or freeze a joiner.
- **macOS containment.** The app is signed with the hardened runtime and runs in
  the App Sandbox. It can use the network and its own rooms folder, but it has no
  access to your files, camera, microphone or other apps.
- **Backups.** Before the rooms file is overwritten, the previous copy is kept as
  `rooms.previous.json` (at most once an hour). If a room gets wrecked, quit
  LazyRoom and copy it back over `rooms.json`.

What it can't protect against: **anyone with the house code is trusted.** They
can rearrange or delete rooms, and since each Mac reports its own movement, they
could cheat at races. Only give the code to housemates. If it leaks, click the
dice next to the code in the lobby to make a new one, host again, and give
everyone the new one. Also keep in mind:
- The house *name* is visible to everything on the network (that's how others find it).
- The code is kept in the app's preferences, not the Keychain.
- Host on your home network, not on café or hotel Wi-Fi.

`--securitytest` runs 55 checks. It attacks a real host the way a stranger on the
network would (wrong codes, garbage, giant length headers, old-protocol traffic,
low-order keys, silent connections, chat/poke/profile floods, connection
floods, code guessing), then fuzzes every parser with tens of thousands of
corrupted messages.

## Files

```
Sources/LazyRoom/
  Model/    data types: avatar profile, rooms, furniture catalog
  Net/      wire protocol + framing, host (server), client, Bonjour discovery, save file
  Render/   Metal renderer, shaders, procedural meshes, scene batching, text labels
  Game/     simulation (movement, collisions, camera, editing) and the Metal view
  UI/       SwiftUI screens
```

Saved rooms: `~/Library/Application Support/LazyRoom/rooms.json`

Developer flags (run the binary inside the app):
`--selftest` (offline checks: maze solvability, pathfinding, click-to-walk, teleporters, emotes; then an
in-process network test incl. toys, drones and races), `--snapshot out.png [--fp]` (offscreen render + timing;
`--maze [--overview] [--small|--large] [--tp]` for a maze), `--maze-world path.json` (write a test house
whose first room is a maze), `LAZYROOM_BOT_RACE=1` with `--bot` (the bot starts a race),
`--bot [host]` (a fake housemate that walks laps), `LAZYROOM_AUTOHOST=1` (host on launch),
`LAZYROOM_WORLD=/path/rooms.json` (use a different rooms file), `LAZYROOM_DEBUG=1` (log frame-loop state),
`--securitytest` (attack and fuzz tests, see Security), `--uxtest [seed] [seconds]` (a real host plus three
simulated housemates doing normal and bizarre things: key mashing, clicks everywhere, editing mid-race,
leaving mid-throw, absurd text. It checks ~40 invariants every frame and, after each burst, that every Mac
agrees on the rooms, toys and who is where. It saves rooms, so it requires `LAZYROOM_WORLD`), `LAZYROOM_CODE=XXXX-XXXX-XXXX` (house code for `--bot`
and auto-hosting). Developer flags that write files are easiest with the unsandboxed
`.build/debug/LazyRoom`, since the sandboxed app can only write its own rooms folder.

All Macs need the same version: older copies are told to update when they try to join.
(Copies from before the house code can't connect to new ones at all, and vice versa, so everyone updates together.)
