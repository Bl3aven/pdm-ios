import SwiftUI

struct ContentView: View {
    @ObservedObject var client: PdmClient

    var body: some View {
        NavigationView {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(client.isConnected ? Color.green : Color.orange)
                        .frame(width: 10, height: 10)
                    Text(client.status).font(.headline)
                }
                Text("Cible \(Defaults.target) — \(Defaults.server)")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Text("iOS suspend la connexion en arrière-plan : laisser l'app au premier plan pour rester joignable.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                ScrollView {
                    Text(client.logText)
                        .font(.system(.caption, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding()
            .navigationTitle("PDM Agent")
        }
        .navigationViewStyle(.stack)
    }
}
