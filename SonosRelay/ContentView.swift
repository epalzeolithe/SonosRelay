import SwiftUI

struct ContentView: View {
    @Environment(AirPlayAdvertiser.self) private var server

    var body: some View {
        @Bindable var server = server
        VStack(spacing: 20) {
            header
            GroupBox("Nom du récepteur AirPlay") {
                TextField("Nom", text: $server.name)
                    .textFieldStyle(.roundedBorder)
                    .disabled(server.isActive)
                    .padding(.vertical, 4)
            }
            Button {
                server.isActive ? server.stop() : server.start()
            } label: {
                Label(server.isActive ? "Arrêter" : "Démarrer",
                      systemImage: server.isActive ? "stop.fill" : "play.fill")
                    .frame(maxWidth: .infinity)
            }
            .controlSize(.large)
            .buttonStyle(.borderedProminent)
            .tint(server.isActive ? .red : .accentColor)
            .disabled(server.name.trimmingCharacters(in: .whitespaces).isEmpty)

            GroupBox("Journal · \(server.connectionCount) connexion(s)") {
                List(server.log) { entry in
                    HStack(alignment: .firstTextBaseline) {
                        Text(entry.date, format: .dateTime.hour().minute().second())
                            .monospacedDigit().foregroundStyle(.secondary)
                        Text(entry.text)
                    }
                    .font(.callout)
                }
                .listStyle(.plain)
                .frame(minHeight: 140)
            }
            Text(BuildInfo.summary)
                .font(.footnote).foregroundStyle(.secondary)
        }
        .padding(24)
        .background(.background)
    }

    private var header: some View {
        HStack(spacing: 16) {
            Image(systemName: "airplayaudio")
                .font(.system(size: 34))
                .symbolEffect(.pulse, isActive: server.state == .running)
                .foregroundStyle(statusColor)
                .frame(width: 64, height: 64)
                .background(.thinMaterial, in: .circle)
            VStack(alignment: .leading, spacing: 2) {
                Text("SonosRelay").font(.title.bold())
                Label(statusText, systemImage: "circle.fill")
                    .labelStyle(StatusLabel(color: statusColor))
                    .font(.subheadline)
            }
            Spacer()
        }
    }

    private var statusText: String {
        switch server.state {
        case .stopped: "Arrêté"
        case .starting: "Démarrage…"
        case .running: "Visible sur le réseau"
        case .failed(let m): "Erreur : \(m)"
        }
    }

    private var statusColor: Color {
        switch server.state {
        case .stopped: .secondary
        case .starting: .orange
        case .running: .green
        case .failed: .red
        }
    }
}

private struct StatusLabel: LabelStyle {
    let color: Color
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) {
            configuration.icon.font(.system(size: 8)).foregroundStyle(color)
            configuration.title.foregroundStyle(.secondary)
        }
    }
}
