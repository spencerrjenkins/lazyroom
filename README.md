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
| Move faster or slower | double-tap **W** sprint · **Shift** slow walk · **Control** crouch (fits through crawl gaps) |
| Jump | **Space** or **3**: a real jump. Clears low walls and gets you onto tables and counters; never clears a maze wall |
| Use things | **E** next to a computer, fridge, counter, stove or pool table (or click it); **E** still sits if a seat is right there |
| Cat | **M** to make yours meow, click a cat to pet it. Set one up under *Avatar → Your cat* |
| Emotes | **1** wave · **2** dance (a new one can't start until the current one finishes) |
| Edit room | **B** or *Edit room*: click to select, drag to move (⌥ = no snap), **R** rotate, **⌫** delete |
| Toys | click one (or **G** near it) to pick up · **T** throw, hold longer to throw farther (first person: click/hold) · **F** use (first person: right-click) · **G**/**Q** drop. Walk into a beach ball to kick it |
| Effects | click a fog machine, bubble machine, spark fountain, confetti cannon or campfire to switch it on/off |
| Drone launcher | hold it like a toy · **T** (first person: click) launches a drone · **F** (right-click) recalls yours · click a drone to swat it |
| Mazes | step off the green start pad to start the clock, reach the golden trophy · *Start a race* invites the whole house · teleporter pads link to the pad of the same color |
| Score screens | **X** or *Skip* closes one right away; *Race again*, *Run again* or *Play again* starts the next round (races, chases, laser tag) |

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
  get stuck behind. Up to 10 per room; each powers down after 25 s (see Experimental for removing both limits).

### Computers: 14 games

Use any computer (the desks, the arcade cabinets) to open **LazyOS**: Chess, Checkers, Reversi, Connect
Four, Tic-Tac-Toe, Gomoku, Dots & Boxes, Battleship, Mancala, Nine Men's Morris, Memory Match, Go 9×9,
Hex and Nim. Play the computer, open a table anyone can join or watch, or invite someone: they get a
banner wherever they are in the house. The host runs the rules, and only sends a player what that seat
may see: the other fleet and face-down cards never leave the host.

### Pool

The Gaming Den has a table, and it's in the furniture list. Eight-ball for two (alone, you just keep shooting). Mouse or A/D aims, W/S raises the cue, hold click or Space and let go at the right power.

Strike the very top of the ball and you'll find out why you shouldn't. The ball can land in the room,
bonk housemates, lodge in the ceiling and upset the furniture; a hard enough one may come back for your
screen. Keep scratching and gravity gets low. Sometimes your cue is a duck.

### Kitchen

Take ingredients from a fridge, chop them on a counter and cook on a stove; you have to be near the thing
you're using. There are 16 recipes (the recipe book is in the panel), and anything else makes mystery stew.
Take it off too early and it's undercooked; leave it and it burns, with flames. Serve it to get a plate you
can eat (F) or throw at someone (T). Older saved kitchens get a stove added next to their counter.

### Chase arenas

*New room → Chase arena*, then **Start a chase**. Original, flat-faced lurkers hunt everyone who joined, get
faster over time, and more turn up every 30 s. Sprinting runs on stamina here; energy drinks refill it,
and each one grows back 20 s after someone drinks it. Low
walls stop lurkers but not a jumping player, and crawl gaps stop them but not a crouching one. If you're caught
you become a ghost and watch. The longest survival wins and goes on the room's records. Arenas are
first person, and lurkers are the host's: everyone sees the same ones.

### Laser tag

*New room → Laser tag*, then pick the sides and start: the whole house gets an invitation.

- **Players**: everyone for themselves (2 to 20), or 2, 3 or 4 teams of equal size. The most per team is whatever
  keeps the total within 20: 10, 6 or 5. *Fill empty places with CPU players* is optional, with three skill levels.
- **Shooting** (click, or **T**): head 20 points, body 10, arm or leg 5. Whoever is hit can't shoot for 5 seconds,
  and hitting them again in that time scores nothing. Teammates can't be hit and don't block your beam. Walls do.
- **Bases** (team games): hitting a rival base scores 50 and puts it out of action for 30 seconds.
- **Winning**: the most points after 5 minutes, or, in a team game, the first team to hit the same rival base
  three times. Best scores go on the room's list.
- **Maps** are generated and symmetric, so every side is as good as the others. They mix chase-arena cover (low walls
  to jump, gaps to crawl through, crates, tables, pillars) with dense blocks of maze. No base can be shot from another.

- **Leaving, restarting, ending**: the buttons are under the clock (in first person, **Esc** frees the mouse first).
  *Leave* is for anyone, and the match goes on without you. *Restart* (same players and sides, scores back to zero) and
  *End match* are for whoever started it; if they leave, that passes to another player. Before the start it's *Call it off*.

The host decides every hit, from where everyone was when the shooter fired.

### Parkour

*New room → Parkour*. An endless course of platforms in the sky, always in the same direction. Walk off the start
platform and the run begins: three lives, a checkpoint every 8 platforms, and a life back every 5th checkpoint.
There are beams, stairs, hurdles to jump, gates to crouch under, platforms that move, bounce or fall apart.
**Difficulty** goes from 1 to 10 (gap length, width and how many nasty platforms there are), and *Gets harder* as
you go can be on or off. Either can be changed at any time, for everyone in the room; that makes a new course and
clears the distances, since they wouldn't compare. Everyone in the room is on the same course at the same time.

### Editing locks

Mazes, arenas, laser tag maps and parkour courses can't have their furniture or toys changed at all: the host refuses, whoever asks and however.
Only the room's name and colors can change, or a whole new layout be generated. While a race, chase or solo
timed run is on, not even that: edit mode closes, and the room can't be resized, deleted or regenerated.
A solo runner left idle keeps the course locked until they finish or leave.

### Experimental

*Settings → Experimental → Unlimited drones* removes the launcher's drone limit and the drones' time limit
for the whole house, until it's switched off. Firing is still limited to about 3 a second per person, and
*Power down every drone* clears the room. Enough drones will slow every Mac in the house; it's that kind of option.

### Keys that macOS may keep

Control is crouch, so a Control-arrow or Control-Space that macOS has bound (Mission Control, input source)
goes to macOS: crouch with W/A/S/D, or free those shortcuts in System Settings. In play, Control-click no
longer means right click (it still does in edit mode).

## Graphics settings

*Settings* has three presets. **Maximum** is the default: it uses as much of the Mac as it can while something is
moving, and as much battery. **Balanced** and **Battery saver** are there for when you'd rather not.

- **Light and shadow**: off, standard (sun shadows, contact shadows, glow) or ultra (lamps light the room, finer
  shadows, more sparks).
- **Resolution**: *Automatic* measures every frame and draws as sharply as this GPU can keep up with, from half to
  twice the display's own resolution. It also eases off when the Mac gets hot.
- **Depth of field**: how strongly things nearer or farther than the focus blur, from off to very. The focus is
  automatic (what the crosshair is on; you, in third person) or a fixed distance.
- **Frame rate**: as fast as the display goes, or capped.

## How it uses the Mac

**All the CPU cores.** Work is cut into chunks that Grand Central Dispatch hands to whichever core is free, about
three per core, so it spreads over any number of fast and slow cores by itself. If there's too little work to
be worth waking a core, it runs on the spot. What runs in parallel:

- on the host: each room's toys, drones, lurkers, laser tag CPU players and pool tables; decoding, encoding and
  encrypting for every connection (each has its own queue); computer opponents, which search every first move at once
- on every Mac: building the scene, moving drones, furniture geometry, and start-up shader compilation
- drawing commands are prepared on their own thread, so waiting for the display never holds up the game

**The GPU**, for more than drawing:

- It decides what's visible: a compute pass tests every object against the camera and writes its own draw commands.
- It builds drones (13 parts each) from one position, and every particle from time and a seed.
- Swarms of 1500 or more drones are simulated on the GPU by the host. Below that the CPU cores are faster, because
  asking the GPU takes about 0.2 ms however little there is to do.
- Lighting per pixel with shadow maps and up to 16 lamps, ambient occlusion, glow and depth of field.

**What isn't parallel**: the interface (SwiftUI only works on the main thread), your own walking and camera (there's
only one of you, and it takes microseconds), and the order in which the host applies what people do.

**Game Mode**: the app is marked as a game, so macOS gives it priority over background work when it's full screen.

**Draw on demand** stays: when nothing moves, nothing is drawn, at any setting.

Measured with `--bench` on an 8-core M2 (release build):

| | one core | all cores | GPU |
|---|---|---|---|
| Host tick with 2 000 drones | 0.39 ms | 0.12 ms | 0.29 ms |
| Host tick with 20 000 drones | 3.94 ms | 0.73 ms | 0.45 ms |
| 20 laser tag CPU players thinking | 0.024 ms | 0.004 ms | |
| A chess move | 1.6 ms | 0.4 ms | |

**Network.** TCP with Nagle disabled. Movement is a 17-byte binary packet sent at most 20×/s and only when it
changes. The host merges updates into one snapshot per room every 30 ms, and only while someone moves. JSON is used
only for rarer events like chat, edits and laser beams.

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
  10 minutes. Strangers without the code wait in a line of their own, so they can't
  take up the players' places.
- **Flood protection.** Each player's chat, pokes, profile changes, room creation
  and movement are rate-limited. Anyone who keeps flooding is disconnected. A
  connection has 6 seconds to finish the handshake, and messages are size-capped
  (256 bytes before the handshake; after it 16 KB, or 1 MB for a new room).
  Reconnecting doesn't reset the limits. A host that floods a joiner is hung up on.
- **Nothing from the network is trusted.** Every name, number, list and room size
  that arrives (in either direction) is bounded and cleaned. That includes
  invisible direction-flipping characters and "Zalgo" text, which could fake
  names. This is meant to keep a broken or hostile host from crashing or freezing
  a joiner, and the tests try it.
- **Names are unique.** Taking a name someone already has, or one that looks the
  same in another alphabet, gets you a "(2)".
- **macOS containment.** The app is signed with the hardened runtime and runs in
  the App Sandbox. It can use the network and its own rooms folder, but it has no
  access to your files, camera, microphone or other apps.
- **Backups.** Before the rooms file is overwritten, the previous copy is kept as
  `rooms.previous.json` (at most once an hour). If a room gets wrecked, quit
  LazyRoom and copy it back over `rooms.json`. Visiting a house replaces your saved
  rooms with that house's, so your rooms are also set aside each time you enter one,
  in the `Backups` folder next to `rooms.json` (the newest 20).

What it can't protect against: **anyone with the house code is trusted.** They
can rearrange or delete rooms, and since each Mac reports its own movement, they
could cheat at races. Only give the code to housemates. If it leaks, click the
dice next to the code in the lobby to make a new one, host again, and give
everyone the new one. Also keep in mind:
- The house *name* is visible to everything on the network (that's how others find it).
- The code is kept in the app's preferences, not the Keychain.
- Host on your home network, not on café or hotel Wi-Fi.

`--securitytest` runs 69 checks. It attacks a real host the way a stranger on the
network would (wrong codes, garbage, giant length headers, old-protocol traffic,
low-order keys, silent connections, chat/poke/profile floods, connection
floods, reconnecting to dodge limits, crowding out players, code guessing), and
plays a hostile host that floods a joiner. It also fuzzes every parser with tens of thousands of
corrupted messages.

## Files

```
Sources/LazyRoom/
  Model/    data types: avatar profile, rooms, furniture catalog
  Net/      wire protocol + framing, host (server), client, Bonjour discovery, save file
  Render/   Metal renderer, shaders, procedural meshes, scene batching, text labels
  Engine/   parallel jobs, the drone simulation on the CPU cores and on the GPU
  Arcade/   the rules and computer opponents of the 14 games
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
`--bench` (one core against all of them against the GPU, and drawing times), `--livetest` (opens the real window for half a minute and prints the frame rate in each mode),
`--featuretest [--offline]` (needs LAZYROOM_WORLD: a robot that plays parkour courses, laser tag maps and real matches, GPU and parallel results against serial ones, chess perft and every game's rules and clicks, pool, jumping, stances, held keys, then two real clients playing each feature through a real host), `--securitytest` (attack and fuzz tests, see Security), `--uxtest [seed] [seconds]` (a real host plus three
simulated housemates doing normal and bizarre things: key mashing, clicks everywhere, editing mid-race,
leaving mid-throw, absurd text. It checks ~40 invariants every frame and, after each burst, that every Mac
agrees on the rooms, toys and who is where. It saves rooms, so it requires `LAZYROOM_WORLD`), `LAZYROOM_CODE=XXXX-XXXX-XXXX` (house code for `--bot`
and auto-hosting). Developer flags that write files are easiest with the unsandboxed
`.build/debug/LazyRoom`, since the sandboxed app can only write its own rooms folder.

All Macs need the same version: older copies are told to update when they try to join.
(Copies from before the house code can't connect to new ones at all, and vice versa, so everyone updates together.)
