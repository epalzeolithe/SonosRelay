import SwiftUI

struct ContentView: View {
    @Environment(RelayModel.self) private var model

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

            Section("Réglages") {
                HStack(spacing: 16) {
                    Toggle("Auto-démarrage", isOn: $model.autoStart)
                    Toggle("Ouvrir à la connexion", isOn: $model.launchAtLogin)
                    Toggle("Page web", isOn: $model.webEnabled)
                    Spacer(minLength: 0)
                }
                .toggleStyle(.checkbox)
                if model.webEnabled {
                    LabeledContent("Adresse web") {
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
                    }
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
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Circle().fill(color(for: group)).frame(width: 7, height: 7)
                Text(group.name).font(.headline).lineLimit(1)
                Spacer()
                Picker("Protocole", selection: $g.airplay2) {
                    Text("AirPlay 1").tag(false)
                    Text("AirPlay 2").tag(true)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .fixedSize()
            }
            HStack(spacing: 6) {
                Text(group.receiverName).textSelection(.enabled)
                Text("·")
                Text(group.statusText)
                if !group.sonosStatus.isEmpty { Text("·"); Text(group.sonosStatus) }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            HStack(spacing: 6) {
                if group.streaming && group.canControl {
                    HStack(spacing: 8) {
                        Button { group.control(.previous) } label: { Image(systemName: "backward.fill") }
                            .help("Piste précédente")
                        Button { group.control(.playPause) } label: {
                            Image(systemName: group.isPlaying ? "pause.fill" : "play.fill").frame(width: 14)
                        }
                        .help(group.isPlaying ? "Pause" : "Lecture")
                        Button { group.control(.next) } label: { Image(systemName: "forward.fill") }
                            .help("Piste suivante")
                    }
                    .buttonStyle(.borderless)
                    .padding(.trailing, 6)
                }
                Image(systemName: "speaker.fill").foregroundStyle(.secondary)
                Slider(value: Binding(get: { Double(group.volume ?? 0) }, set: { group.setVolume(Int($0.rounded())) }),
                       in: 0...100)
                    .controlSize(.small)
                    .disabled(group.volume == nil)
                Text(group.volume.map(String.init) ?? "–")
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    .frame(width: 24, alignment: .trailing)
            }
            if group.streaming, let t = group.title {
                Text([t, group.artist].compactMap(\.self).joined(separator: " — "))
                    .font(.caption).lineLimit(1)
            }
        }
        .padding(.vertical, 2)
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
                .font(.title2)
                .symbolEffect(.pulse, isActive: model.streaming)
                .foregroundStyle(statusColor)
                .frame(width: 40, height: 40)
                .glassEffect(.regular.tint(statusColor.opacity(0.15)), in: .circle)
            VStack(alignment: .leading, spacing: 1) {
                Text("SonosRelay").font(.headline)
                HStack(spacing: 5) {
                    Circle().fill(statusColor).frame(width: 6, height: 6)
                    Text(model.statusText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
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
        .background(.background.secondary)
        .animation(.smooth, value: playing.map(\.id))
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
            .clipShape(.rect(cornerRadius: 14))
            .shadow(color: .black.opacity(g?.artwork == nil ? 0 : 0.25), radius: 10, y: 4)

            VStack(alignment: .leading, spacing: 2) {
                Text(g != nil ? (g?.title ?? "Lecture en cours") : "Aucune lecture")
                    .font(.headline)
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
                    HStack(spacing: 4) {
                        Text(Self.mmss(t))
                        if let d = g.duration { Text("/ " + Self.mmss(d)).foregroundStyle(.tertiary) }
                    }
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.top, 2)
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
