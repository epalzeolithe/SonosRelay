import SwiftUI

struct ContentView: View {
    @Environment(RelayModel.self) private var model
    /// Section Réglages dépliée (repliée par défaut, état mémorisé).
    @AppStorage("settingsExpanded") private var settingsExpanded = false

    var body: some View {
        HStack(spacing: 0) {
            artworkPane
            Divider()
            form
        }
        .overlay {
            if let g = model.pairingGroup, let pin = g.pairingPIN { pinOverlay(pin, group: g) }
        }
        .animation(.smooth, value: model.pairingPIN)
    }

    /// Code d'appairage AirPlay 2 à saisir sur l'iPhone.
    private func pinOverlay(_ pin: String, group: GroupRelay) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "lock.iphone")
                .font(.largeTitle)
                .foregroundStyle(.tint)
            Text("Code AirPlay").font(.headline)
            Text(pin)
                .font(.system(size: 56, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .tracking(8)
                .textSelection(.enabled)
            Text("Saisissez ce code sur l’iPhone pour appairer « \(group.receiverName) ».")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(28)
        .frame(maxWidth: 340)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black.opacity(0.15))
        .transition(.opacity.combined(with: .scale(scale: 0.95)))
    }

    private var form: some View {
        @Bindable var model = model
        return Form {
            Section { header }

            Section("Groupes Sonos") {
                if model.groups.isEmpty {
                    Text(model.isActive ? (model.isScanning ? "Recherche des groupes…" : "Aucun groupe Sonos trouvé") : "Service arrêté")
                        .font(.caption).foregroundStyle(.secondary)
                }
                ForEach(model.groups) { groupRow($0) }
                HStack {
                    Spacer()
                    Button { model.scan() } label: {
                        if model.isScanning { ProgressView().controlSize(.mini) } else { Label("Rechercher", systemImage: "arrow.clockwise") }
                    }
                    .buttonStyle(.borderless)
                    .help("Rechercher les groupes Sonos")
                }
            }

            Section {
                DisclosureGroup(isExpanded: $settingsExpanded) {
                    Group {
                        Toggle(isOn: $model.autoStart) { settingLabel("Auto-démarrage", "bolt.fill", .orange) }
                        Toggle(isOn: $model.launchAtLogin) { settingLabel("Ouvrir à la connexion", "person.crop.circle.fill", .indigo) }
                        Toggle(isOn: $model.webEnabled) { settingLabel("Page web", "globe", .teal) }
                    }
                    .toggleStyle(.switch)
                    if model.webEnabled {
                        LabeledContent {
                            HStack(spacing: 6) {
                                Text(model.webURL).textSelection(.enabled)
                                Button {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(model.webURL, forType: .string)
                                } label: {
                                    Image(systemName: "doc.on.doc")
                                }
                                .buttonStyle(.borderless)
                                .help("Copier l'adresse")
                                if let url = URL(string: model.webURL) {
                                    Link(destination: url) { Image(systemName: "safari") }
                                        .help("Ouvrir dans le navigateur")
                                }
                            }
                        } label: {
                            settingLabel("Adresse web", "link", .blue)
                        }
                    }
                } label: {
                    Label("Réglages", systemImage: "gearshape")
                }
            }

            Section {
                DisclosureGroup(isExpanded: $model.logExpanded) {
                    logContent
                } label: {
                    HStack {
                        Label("Journal", systemImage: "list.bullet.rectangle")
                        Spacer()
                        Button { copyLog() } label: {
                            Label("Copier", systemImage: "doc.on.doc")
                        }
                        .buttonStyle(.borderless)
                        .help("Copier le journal dans le presse-papiers")
                        .disabled(model.log.isEmpty)
                    }
                }
            } footer: {
                Text(BuildInfo.summary)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity)
            }
        }
        .formStyle(.grouped)
        .controlSize(.small)
        .onChange(of: model.logExpanded) { _, expanded in resizeWindow(by: expanded ? Self.logHeight : -Self.logHeight) }
    }

    /// Libellé de réglage avec pastille colorée, à la manière des Réglages Système.
    private func settingLabel(_ title: String, _ symbol: String, _ tint: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 20, height: 20)
                .background(tint.gradient, in: .rect(cornerRadius: 5))
            Text(title)
        }
    }

    /// Hauteur de la zone du journal déplié ; la fenêtre grandit / rétrécit de cette valeur.
    static let logHeight: CGFloat = 190

    /// Copie tout le journal (du plus ancien au plus récent) dans le presse-papiers.
    private func copyLog() {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        let text = model.log.reversed().map { "\(f.string(from: $0.date)) \($0.text)" }.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    /// Change la hauteur de la fenêtre vers le bas (le bord supérieur reste en place).
    private func resizeWindow(by delta: CGFloat) {
        guard let w = NSApp.keyWindow ?? NSApp.mainWindow else { return }
        var frame = w.frame
        frame.size.height = max(w.minSize.height, frame.height + delta)
        frame.origin.y += w.frame.height - frame.height
        w.setFrame(frame, display: true, animate: true)
    }

    // MARK: - Sections

    /// Un groupe Sonos : état, protocole (réglage propre au groupe) et lecture en cours.
    private func groupRow(_ group: GroupRelay) -> some View {
        @Bindable var g = group
        let tint = color(for: group)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: group.streaming ? "hifispeaker.fill" : "hifispeaker")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(tint)
                    .symbolEffect(.pulse, isActive: group.streaming)
                    .frame(width: 32, height: 32)
                    .background(tint.opacity(0.14), in: .rect(cornerRadius: 9))
                VStack(alignment: .leading, spacing: 2) {
                    Text(group.name).font(.headline).lineLimit(1)
                    HStack(spacing: 6) {
                        statusBadge(group.statusText, tint: tint)
                        Text(group.receiverName).textSelection(.enabled)
                        if !group.sonosStatus.isEmpty { Text("·"); Text(group.sonosStatus) }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
                Spacer()
                Picker("Mode", selection: $g.mode) {
                    Text("AirPlay 1").tag(GroupRelay.Mode.r1)
                    Text("AirPlay 2").tag(GroupRelay.Mode.r3)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
                .help("AirPlay 1 → MP3 · AirPlay 2 → AirPlay 2 (latence réduite)")
            }
            if group.streaming, let t = group.title {
                Label([t, group.artist].compactMap(\.self).joined(separator: " — "), systemImage: "music.note")
                    .font(.caption)
                    .lineLimit(1)
                    .padding(.leading, 42)
            }
            HStack(spacing: 8) {
                if group.streaming && group.canControl {
                    GlassEffectContainer(spacing: 4) {
                        HStack(spacing: 4) {
                            Button { group.control(.previous) } label: { Image(systemName: "backward.fill") }
                                .help("Piste précédente")
                            Button { group.control(.playPause) } label: {
                                Image(systemName: group.isPlaying ? "pause.fill" : "play.fill")
                                    .contentTransition(.symbolEffect(.replace))
                            }
                            .help(group.isPlaying ? "Pause" : "Lecture")
                            Button { group.control(.next) } label: { Image(systemName: "forward.fill") }
                                .help("Piste suivante")
                        }
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .padding(.trailing, 4)
                }
                Image(systemName: "speaker.fill").font(.caption).foregroundStyle(.secondary)
                Slider(value: Binding(get: { Double(group.volume ?? 0) }, set: { group.setVolume(Int($0.rounded())) }),
                       in: 0...100)
                    .controlSize(.small)
                    .disabled(group.volume == nil)
                Image(systemName: "speaker.wave.3.fill").font(.caption).foregroundStyle(.secondary)
                Text(group.volume.map(String.init) ?? "–")
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    .frame(width: 24, alignment: .trailing)
            }
            .padding(.leading, 42)
            if group.mode == .r3 {
                HStack(spacing: 8) {
                    Image(systemName: "timer").font(.caption).foregroundStyle(.secondary)
                    Slider(value: $g.delay, in: 0.2...2, step: 0.1)
                        .controlSize(.small)
                    Text(String(format: "%.1f s", group.delay))
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        .frame(width: 36, alignment: .trailing)
                }
                .padding(.leading, 42)
                .help("Délai AirPlay 2 : plus court = moins de retard, mais le son peut sauter. Pris en compte à la prochaine lecture.")
            }
        }
        .padding(.vertical, 4)
        .animation(.smooth, value: group.streaming)
    }

    /// Pastille d'état colorée.
    private func statusBadge(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(tint.opacity(0.14), in: .capsule)
    }

    private var logContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 3) {
            ForEach(model.log) { e in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(e.date, format: .dateTime.hour().minute().second())
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                    Text(e.text)
                        .foregroundStyle(.secondary)
                }
                .font(.caption)
            }
            if model.log.isEmpty {
                Text("Aucun événement").font(.caption).foregroundStyle(.tertiary)
            }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
        }
        .frame(height: Self.logHeight - 30)
    }

    // MARK: - En-tête

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "airplayaudio")
                .font(.system(size: 20, weight: .semibold))
                .symbolEffect(.pulse, isActive: model.streaming)
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .background(statusColor.gradient, in: .rect(cornerRadius: 12))
                .shadow(color: statusColor.opacity(0.35), radius: 6, y: 2)
            VStack(alignment: .leading, spacing: 3) {
                Text("SonosRelay").font(.system(.title3, design: .rounded, weight: .bold))
                statusBadge(model.statusText, tint: statusColor)
            }
            Spacer()
            Button {
                model.isActive ? model.stop() : model.start()
            } label: {
                Label(model.isActive ? "Arrêter" : "Démarrer",
                      systemImage: model.isActive ? "stop.fill" : "play.fill")
                    .contentTransition(.symbolEffect(.replace))
            }
            .buttonStyle(.glassProminent)
            .tint(model.isActive ? .red : .accentColor)
            .controlSize(.regular)
            Button {
                Task {
                    await model.stopForQuit()
                    NSApp.terminate(nil)
                }
            } label: {
                Label("Quitter", systemImage: "power")
            }
            .buttonStyle(.glass)
            .controlSize(.regular)
            .help("Arrête le récepteur et la lecture Sonos, puis quitte l’app")
        }
        .animation(.snappy, value: model.isActive)
    }

    // MARK: - Volet pochette

    /// Une fiche par groupe en lecture (défilement s'il y en a plusieurs).
    private var artworkPane: some View {
        let playing = model.groups.filter(\.streaming)
        return ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if playing.isEmpty {
                    nowPlayingCard(nil)
                } else {
                    ForEach(playing) { nowPlayingCard($0) }
                }
            }
            .padding(16)
        }
        .scrollIndicators(.never)
        .frame(width: 228)
        .frame(maxHeight: .infinity, alignment: .top)
        .background { ambientBackground(playing.first?.artwork) }
        .animation(.smooth, value: playing.map(\.id))
    }

    /// Fond du volet : pochette en cours très floutée, ou fond neutre.
    private func ambientBackground(_ artwork: Data?) -> some View {
        ZStack {
            Rectangle().fill(.background.secondary)
            if let artwork, let img = NSImage(data: artwork) {
                Image(nsImage: img)
                    .resizable()
                    .scaledToFill()
                    .blur(radius: 60)
                    .opacity(0.55)
                    .transition(.opacity)
            }
        }
        .clipped()
    }

    private func nowPlayingCard(_ g: GroupRelay?) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Group {
                if let data = g?.artwork, let img = NSImage(data: data) {
                    Image(nsImage: img).resizable().scaledToFill()
                } else {
                    Image(systemName: g != nil ? "music.note" : "airplayaudio")
                        .font(.system(size: 48, weight: .light))
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(.quaternary.opacity(0.5))
                }
            }
            .frame(width: 196, height: 196)
            .clipShape(.rect(cornerRadius: 18))
            .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(.white.opacity(0.12)) }
            .shadow(color: .black.opacity(g?.artwork == nil ? 0 : 0.3), radius: 16, y: 8)

            VStack(alignment: .leading, spacing: 2) {
                Text(g != nil ? (g?.title ?? "Lecture en cours") : "Aucune lecture")
                    .font(.system(.headline, design: .rounded))
                    .lineLimit(2)
                if let g {
                    Text(g.name).font(.caption).foregroundStyle(.tint).lineLimit(1)
                    if let a = g.artist { Text(a).font(.subheadline).foregroundStyle(.secondary).lineLimit(1) }
                    if let a = g.album { Text(a).font(.caption).foregroundStyle(.tertiary).lineLimit(1) }
                    progressView(g)
                } else {
                    Text("Diffusez depuis un appareil Apple")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    /// Position / durée de la piste (mm:ss), mise à jour chaque seconde.
    @ViewBuilder private func progressView(_ g: GroupRelay) -> some View {
        if g.progressBase != nil {
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                if let t = g.elapsed(at: ctx.date) {
                    VStack(spacing: 4) {
                        if let d = g.duration, d > 0 {
                            ProgressView(value: min(t, d), total: d)
                                .progressViewStyle(.linear)
                                .controlSize(.small)
                        }
                        HStack {
                            Text(Self.mmss(t))
                            Spacer()
                            if let d = g.duration { Text(Self.mmss(d)).foregroundStyle(.tertiary) }
                        }
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    }
                    .padding(.top, 6)
                }
            }
        }
    }

    static func mmss(_ t: Double) -> String {
        let s = Int(t)
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    private var statusColor: Color {
        if model.streaming { return .blue }
        guard model.isActive else { return .secondary }
        if model.groups.contains(where: { if case .failed = $0.state { true } else { false } }) { return .red }
        if model.groups.contains(where: { $0.state == .starting }) { return .orange }
        return model.groups.isEmpty ? .orange : .green
    }

    private func color(for g: GroupRelay) -> Color {
        if g.streaming { return .blue }
        switch g.state {
        case .stopped: return .secondary
        case .starting: return .orange
        case .running: return .green
        case .failed: return .red
        }
    }
}

