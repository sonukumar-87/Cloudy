import SwiftUI

/// Shared by microphone setup and Voice settings, regardless of the input provider.
struct ListeningNotice: View {
    var body: some View {
        Label("While listening, Cloudy can hear anyone nearby and may act on their requests.",
              systemImage: "ear")
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("voice.listeningNotice")
    }
}
