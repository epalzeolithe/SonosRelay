import SwiftUI

struct ContentView: View {
    @Environment(RelayModel.self) private var model

    var body: some View {
        @Bindable var model = model
        ScrollView {
            VStack(spacing: 16) {
                header
                if model.streaming { nowPlaying }
                GroupBox("Récepteur AirPlay") {
                    VStack(alignment: .leading, spacing: 10) {
                        TextField("Nom visible sur le réseau", text: $model.name)
                            .textFieldStyle(.roundedBorder)
                            .disabled(model.isActive)
                        Toggle("Démarrer au lancement de l’app", isOn: $model.autoStart)
                        Toggle("Jouer sur ce Mac", isOn: $model.localPlayback)
                    }
                    .padding(.vertical, 4)
                }
                sonosBox
                Button {
                    model.isActive ? model.stop() : model.start()
                } label: {
                    Label(model.isActive ? "Arrêter" : "Démarrer", systemImage: model.isActive ? "stop.fill" : "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .controlSize(.large)
                .buttonStyle(.borderedProminent)
                .tint(model.isActive ? .red : .accentColor)

                GroupBox("Journal") {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(model.log.prefix(12)) { e in
                            HStack(alignment: .firstTextBaseline) {
                                Text(e.date, format: .dateTime.hour().minute().second())
                                    .monospacedDigit().foregroundStyle(.secondary)
                                Text(e.text)
                            }
                            .font(.caption)
                        }
                        if model.log.isEmpty { Text("Aucun événement").font(.caption).foregroundStyle(.secondary) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 2)
                }
                Text(BuildInfo.summary).font(.footnote).foregroundStyle(.secondary)
            }
            .padding(24)
        }
        .background(.background)
        .task { model.launch() }
    }

    private var sonosBox: some View {
        @Bindable var model = model
        return GroupBox("Relais Sonos") {
            VStack(alignment: .leading, spacing: 10) {
                Toggle("Envoyer l’audio vers une enceinte Sonos", isOn: $model.sonosEnabled)
                    .onChange(of: model.sonosEnabled) { _, on in if on && model.speakers.isEmpty { model.scan() } }
                if model.sonosEnabled {
                    HStack {
                        Picker("Enceinte", selection: $model.sonosIP) {
                            if !model.sonosIP.isEmpty, !model.speakers.contains(where: { $0.ip == model.sonosIP }) {
                                Text(model.sonosIP).tag(model.sonosIP)
                            }
                            Text("Choisir…").tag("")
                            ForEach(model.speakers) { Text("\($0.name) (\($0.ip))").tag($0.ip) }
                        }
                        Button { model.scan() } label: {
                            if model.isScanning { ProgressView().controlSize(.small) } else { Image(systemName: "arrow.clockwise") }
                        }
                        .help("Rechercher les enceintes")
                    }
                    TextField("ou adresse IP", text: $model.sonosIP).textFieldStyle(.roundedBorder)
                    HStack {
                        Text("Flux : \(model.relayFormat)").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        if !model.sonosStatus.isEmpty { Text(model.sonosStatus).font(.caption).foregroundStyle(.secondary) }
                    }
                }
            }
            .padding(.vertical, 4)
        }
    }

    private var nowPlaying: some View {
        HStack(spacing: 14) {
            Group {
                if let data = model.artwork, let img = NSImage(data: data) {
                    Image(nsImage: img).resizable().scaledToFill()
                } else {
                    Image(systemName: "music.note").font(.largeTitle).foregroundStyle(.secondary)
                }
            }
            .frame(width: 72, height: 72)
            .background(.quaternary)
            .clipShape(.rect(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 2) {
                Text(model.title ?? "Lecture en cours").font(.headline).lineLimit(1)
                if let a = model.artist { Text(a).foregroundStyle(.secondary).lineLimit(1) }
                if let a = model.album { Text(a).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer()
        }
        .padding(12)
        .background(.thinMaterial, in: .rect(cornerRadius: 14))
    }

    private var header: some View {
        HStack(spacing: 16) {
            Image(systemName: "airplayaudio")
                .font(.system(size: 34))
                .symbolEffect(.pulse, isActive: model.streaming)
                .foregroundStyle(statusColor)
                .frame(width: 64, height: 64)
                .background(.thinMaterial, in: .circle)
            VStack(alignment: .leading, spacing: 2) {
                Text("SonosRelay").font(.title.bold())
                HStack(spacing: 6) {
                    Circle().fill(statusColor).frame(width: 8, height: 8)
                    Text(statusText).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            Spacer()
        }
    }

    private var statusText: String {
        if model.streaming { return "Reçoit de \(model.clientName)" }
        switch model.state {
        case .stopped: return "Arrêté"
        case .starting: return "Démarrage…"
        case .running: return "Visible sur le réseau"
        case .failed(let m): return "Erreur : \(m)"
        }
    }

    private var statusColor: Color {
        if model.streaming { return .blue }
        switch model.state {
        case .stopped: return .secondary
        case .starting: return .orange
        case .running: return .green
        case .failed: return .red
        }
    }
}
