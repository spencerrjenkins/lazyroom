import SwiftUI

/// Cheap 2D preview of the avatar (no second 3D view needed).
struct AvatarPreview: View {
    let profile: AvatarProfile
    var size: CGFloat = 120

    var body: some View {
        let u = size / 120
        ZStack {
            Capsule().fill(profile.bodyColor.color)
                .frame(width: 60 * u, height: 92 * u)
                .offset(y: 30 * u)
            Circle().fill(profile.bodyColor.scaled(0.85).color).frame(width: 16 * u).offset(x: -40 * u, y: 30 * u)
            Circle().fill(profile.bodyColor.scaled(0.85).color).frame(width: 16 * u).offset(x: 40 * u, y: 30 * u)
            Circle().fill(profile.headColor.color)
                .frame(width: 58 * u, height: 58 * u)
                .offset(y: -32 * u)
            face(u)
            hat(u)
        }
        .frame(width: size, height: size * 1.25)
    }

    @ViewBuilder private func face(_ u: CGFloat) -> some View {
        switch profile.face {
        case .dots:
            HStack(spacing: 12 * u) { Circle().frame(width: 8 * u); Circle().frame(width: 8 * u) }
                .foregroundStyle(.black).offset(y: -36 * u)
        case .wide:
            HStack(spacing: 8 * u) {
                ForEach(0..<2, id: \.self) { _ in
                    Circle().fill(.white).frame(width: 13 * u).overlay(Circle().fill(.black).frame(width: 6 * u))
                }
            }.offset(y: -36 * u)
        case .sleepy:
            HStack(spacing: 10 * u) { Capsule().frame(width: 10 * u, height: 3 * u); Capsule().frame(width: 10 * u, height: 3 * u) }
                .foregroundStyle(.black).offset(y: -35 * u)
        case .visor:
            Capsule().fill(Color(red: 0.33, green: 0.88, blue: 1)).frame(width: 46 * u, height: 11 * u).offset(y: -36 * u)
        }
        if profile.face != .visor {
            Capsule().fill(.black).frame(width: 9 * u, height: 2.5 * u).offset(y: -22 * u)
        }
    }

    @ViewBuilder private func hat(_ u: CGFloat) -> some View {
        let c = profile.hatColor.color
        switch profile.hat {
        case .none: EmptyView()
        case .cap:
            ZStack {
                Ellipse().fill(c).frame(width: 60 * u, height: 24 * u).offset(y: -60 * u)
                Capsule().fill(profile.hatColor.scaled(0.85).color).frame(width: 30 * u, height: 6 * u).offset(x: 22 * u, y: -52 * u)
            }
        case .beanie:
            ZStack {
                Ellipse().fill(c).frame(width: 62 * u, height: 30 * u).offset(y: -62 * u)
                Circle().fill(profile.hatColor.scaled(1.3).color).frame(width: 13 * u).offset(y: -79 * u)
            }
        case .topHat:
            ZStack {
                Rectangle().fill(c).frame(width: 36 * u, height: 38 * u).offset(y: -78 * u)
                Capsule().fill(c).frame(width: 62 * u, height: 6 * u).offset(y: -58 * u)
            }
        case .party:
            Triangle().fill(c).frame(width: 30 * u, height: 42 * u).offset(y: -78 * u)
        case .crown:
            CrownShape().fill(c).frame(width: 42 * u, height: 22 * u).offset(y: -66 * u)
        case .headphones:
            ZStack {
                Circle().trim(from: 0, to: 0.5).rotation(.degrees(180)).stroke(c, lineWidth: 5 * u).frame(width: 64 * u).offset(y: -32 * u)
                Capsule().fill(Color(white: 0.15)).frame(width: 10 * u, height: 22 * u).offset(x: -31 * u, y: -32 * u)
                Capsule().fill(Color(white: 0.15)).frame(width: 10 * u, height: 22 * u).offset(x: 31 * u, y: -32 * u)
            }
        }
    }
}

struct Triangle: Shape {
    func path(in r: CGRect) -> Path {
        Path { p in
            p.move(to: CGPoint(x: r.midX, y: r.minY))
            p.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
            p.addLine(to: CGPoint(x: r.minX, y: r.maxY))
            p.closeSubpath()
        }
    }
}

struct CrownShape: Shape {
    func path(in r: CGRect) -> Path {
        Path { p in
            p.move(to: CGPoint(x: r.minX, y: r.maxY))
            p.addLine(to: CGPoint(x: r.minX, y: r.minY))
            p.addLine(to: CGPoint(x: r.minX + r.width * 0.25, y: r.midY))
            p.addLine(to: CGPoint(x: r.midX, y: r.minY))
            p.addLine(to: CGPoint(x: r.minX + r.width * 0.75, y: r.midY))
            p.addLine(to: CGPoint(x: r.maxX, y: r.minY))
            p.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
            p.closeSubpath()
        }
    }
}

struct ProfileEditor: View {
    @Binding var profile: AvatarProfile

    var body: some View {
        HStack(alignment: .top, spacing: 18) {
            AvatarPreview(profile: profile)
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color.secondary.opacity(0.12)))
            Form {
                TextField("Name", text: $profile.name)
                ColorPicker("Body", selection: $profile.bodyColor.asColor, supportsOpacity: false)
                ColorPicker("Head", selection: $profile.headColor.asColor, supportsOpacity: false)
                Picker("Face", selection: $profile.face) {
                    ForEach(FaceStyle.allCases) { Text($0.label).tag($0) }
                }
                Picker("Hat", selection: $profile.hat) {
                    ForEach(HatStyle.allCases) { Text($0.label).tag($0) }
                }
                ColorPicker("Hat color", selection: $profile.hatColor.asColor, supportsOpacity: false)
                    .disabled(profile.hat == .none)
                LabeledContent("Status") {
                    HStack(spacing: 2) {
                        ForEach(AvatarProfile.statusChoices, id: \.self) { e in
                            Button(e) { profile.statusEmoji = e }
                                .buttonStyle(.plain)
                                .padding(3)
                                .background(RoundedRectangle(cornerRadius: 5).fill(profile.statusEmoji == e ? Color.accentColor.opacity(0.3) : .clear))
                        }
                    }
                }
                TextField("Status text", text: $profile.statusText, prompt: Text("e.g. doing homework"))
            }
            .formStyle(.grouped)
            .frame(minWidth: 330)
        }
    }
}

struct ProfileSheet: View {
    @EnvironmentObject var game: GameState
    @Environment(\.dismiss) var dismiss
    @ViewState private var draft = AvatarProfile.load()
    @ViewState private var tab = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("", selection: $tab) {
                Text("Your avatar").tag(0)
                Text("Your cat").tag(1)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            if tab == 0 { ProfileEditor(profile: $draft) } else { CatEditor(profile: $draft) }
            HStack {
                Button("Randomize colors") {
                    draft.bodyColor = RGB(hex: AvatarProfile.palette.randomElement()!)
                    draft.hatColor = RGB(hex: AvatarProfile.palette.randomElement()!)
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { game.saveProfile(draft); dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 600)
        .onAppear { draft = game.profile }
    }
}
