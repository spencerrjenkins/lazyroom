import SwiftUI

struct LobbyView: View {
    @EnvironmentObject var game: GameState
    @StateObject private var browser = HouseBrowser()
    @ViewState private var houseName = ""
    @ViewState private var address = ""
    @ViewState private var codeText = ""

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 4) {
                Text("LazyRoom").font(.system(size: 34, weight: .heavy, design: .rounded))
                Text("Hang out with your housemates without leaving your desk.")
                    .foregroundStyle(.secondary)
            }
            .padding(.top, 26)
            .padding(.bottom, 14)

            if let msg = game.lobbyMessage {
                Label(msg, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .padding(.bottom, 8)
            }

            HStack(alignment: .top, spacing: 20) {
                GroupBox {
                    ProfileEditor(profile: $game.profile)
                        .padding(4)
                } label: {
                    Label("You", systemImage: "person.fill")
                }
                .frame(maxWidth: 640)

                VStack(alignment: .leading, spacing: 16) {
                    GroupBox {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                TextField("House code", text: $codeText, prompt: Text("XXXX-XXXX-XXXX"))
                                    .textFieldStyle(.roundedBorder)
                                    .font(.body.monospaced())
                                    .onChange(of: codeText) { _, new in game.setHouseCode(new) }
                                Button {
                                    game.newHouseCode()
                                    codeText = game.houseCode
                                } label: { Image(systemName: "dice") }
                                .help("Make up a new random code (then share it with your housemates)")
                            }
                            Text(codeStatus).font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(4)
                    } label: {
                        Label("House code", systemImage: "key.fill")
                    }

                    GroupBox {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Anyone can host. Your Mac keeps the rooms and everyone else joins it.")
                                .font(.callout).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            TextField("House name", text: $houseName, prompt: Text(game.defaultHouseName()))
                                .textFieldStyle(.roundedBorder)
                            Button {
                                game.host(name: houseName)
                            } label: {
                                Label("Host", systemImage: "house.fill").frame(maxWidth: .infinity)
                            }
                            .controlSize(.large)
                            .buttonStyle(.borderedProminent)
                        }
                        .padding(4)
                    } label: {
                        Label("Host on this Mac", systemImage: "antenna.radiowaves.left.and.right")
                    }

                    GroupBox {
                        VStack(alignment: .leading, spacing: 8) {
                            if browser.houses.isEmpty {
                                HStack {
                                    ProgressView().controlSize(.small)
                                    Text("Looking for hosts on your network…").foregroundStyle(.secondary)
                                }
                            }
                            ForEach(browser.houses) { h in
                                HStack {
                                    Image(systemName: "house")
                                    Text(h.name).lineLimit(1)
                                    Spacer()
                                    Button("Join") { game.join(h.endpoint, label: h.name) }
                                        .buttonStyle(.borderedProminent)
                                }
                            }
                            Divider()
                            HStack {
                                TextField("or type an address", text: $address, prompt: Text("192.168.1.20 or name.local"))
                                    .textFieldStyle(.roundedBorder)
                                    .onSubmit(joinAddress)
                                Button("Join", action: joinAddress).disabled(address.isEmpty)
                            }
                        }
                        .padding(4)
                    } label: {
                        Label("Join a house", systemImage: "person.3.fill")
                    }
                }
                .frame(width: 330)
            }
            .padding(.horizontal, 24)
            Spacer(minLength: 16)
        }
        .onAppear {
            codeText = game.houseCode
            browser.start()
            // Developer convenience: LAZYROOM_AUTOHOST=1 hosts immediately on launch.
            if ProcessInfo.processInfo.environment["LAZYROOM_AUTOHOST"] == "1", game.lobbyMessage == nil {
                game.host(name: houseName)
            }
        }
        .onDisappear { browser.stop() }
    }

    private var codeStatus: String {
        if codeText.isEmpty && game.houseCode.isEmpty {
            return "Everyone in the house uses the same code. Host to make one up, or type the one the host shows."
        }
        if HouseCode.normalize(codeText) == nil { return "A code is 12 letters and digits, like 7K3M-Q9XA-2PRD." }
        return "Saved. Everything is encrypted, and only Macs with this code can join. Host only on your home network."
    }

    private func joinAddress() {
        guard let ep = NetUtil.endpoint(from: address) else {
            game.lobbyMessage = "That address doesn't look right."
            return
        }
        game.join(ep, label: address)
    }
}
