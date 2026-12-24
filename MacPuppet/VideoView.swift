import SwiftUI

/// The screen for a helper connection (Video or Trackpad): `RemoteViewController`
/// with a connecting overlay.
struct VideoScreen: View {
    @ObservedObject var video: VideoSession

    @State private var showOffline = false

    var body: some View {
        ZStack {
            VideoRemoteView(video: video)
                .ignoresSafeArea()
            if video.phase == .connecting {
                VStack(spacing: 16) {
                    ProgressView(video.usingDirect ? "Connecting locally…" :
                                 (video.isReconnecting ? "Reconnecting…" : "Connecting…"))
                        .tint(.white)
                        .foregroundStyle(.white)
                    Button("Cancel") { video.disconnect() }
                        .buttonStyle(.bordered)
                    if !video.usingDirect {
                        Button("Use local offline connection") { video.switchToDirect() }
                            .font(.footnote)
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                            .frame(minHeight: 36)
                            .opacity(showOffline ? 1 : 0)
                            .disabled(!showOffline)
                    }
                }
                .task {
                    showOffline = false
                    try? await Task.sleep(for: .seconds(2))
                    if !Task.isCancelled { withAnimation { showOffline = true } }
                }
                .padding()
                .disabled(video.inputLocked)
                .background(.black.opacity(0.9), in: RoundedRectangle(cornerRadius: 18))
                .environment(\.colorScheme, .dark)
            }
        }
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
    }
}

private struct VideoRemoteView: UIViewControllerRepresentable {
    let video: VideoSession

    func makeUIViewController(context: Context) -> RemoteViewController {
        RemoteViewController(video: video)
    }

    func updateUIViewController(_ controller: RemoteViewController, context: Context) {}
}
