import SwiftUI
import AVFoundation

struct ContentView: View {
    @ObservedObject var controller: CaptureController
    @State private var showVolume = false
    @State private var hideVolume: DispatchWorkItem?
    @State private var isHovering = false
    @State private var showMicNotice = true

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if controller.isRunning {
                PreviewView(controller: controller)
                    .ignoresSafeArea()
                if showVolume {
                    VStack {
                        Spacer()
                        volumeOverlay
                    }
                    .transition(.opacity)
                }
                if controller.micDenied && showMicNotice {
                    VStack {
                        Text("No audio: microphone access denied")
                            .foregroundColor(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(.ultraThinMaterial, in: Capsule())
                            .padding(.top, 24)
                        Spacer()
                    }
                    .transition(.opacity)
                    .task {
                        try? await Task.sleep(nanoseconds: 4_000_000_000)
                        withAnimation(.easeIn(duration: 0.3)) { showMicNotice = false }
                    }
                }
            } else if controller.permissionDenied {
                VStack(spacing: 12) {
                    Text("Camera access denied")
                        .font(.title2)
                        .foregroundColor(.white)
                    Text("Enable camera access in System Settings → Privacy & Security → Camera, then relaunch.")
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 420)
                }
                .padding()
            } else if controller.availableDevices.isEmpty {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("Waiting for capture device…")
                        .foregroundColor(.secondary)
                }
            } else {
                devicePicker
            }
        }
        .onAppear { controller.start() }
        .onContinuousHover { phase in
            if case .active = phase {
                isHovering = true
                revealVolume()
            } else {
                isHovering = false
            }
        }
        // Volume shortcuts give no feedback otherwise.
        .onChange(of: controller.volume) { _ in revealVolume() }
        .onChange(of: controller.isMuted) { _ in revealVolume() }
    }

    private var volumeOverlay: some View {
        HStack(spacing: 10) {
            Button {
                controller.isMuted.toggle()
            } label: {
                Image(systemName: controller.isMuted || controller.volume == 0
                      ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .frame(width: 20)
            }
            .buttonStyle(.plain)
            Slider(value: Binding(
                get: { controller.isMuted ? 0 : controller.volume },
                set: { controller.volume = $0; controller.isMuted = false }
            ), in: 0...1)
            .frame(width: 180)
        }
        .foregroundColor(.white)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: Capsule())
        .padding(.bottom, 24)
    }

    private func revealVolume() {
        guard controller.isRunning else { return }
        withAnimation(.easeOut(duration: 0.15)) { showVolume = true }
        hideVolume?.cancel()
        let work = DispatchWorkItem {
            withAnimation(.easeIn(duration: 0.3)) { showVolume = false }
            if isHovering, NSApp.keyWindow?.styleMask.contains(.fullScreen) == true {
                NSCursor.setHiddenUntilMouseMoves(true)
            }
        }
        hideVolume = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    private var devicePicker: some View {
        VStack(spacing: 16) {
            Text("Select a capture device")
                .font(.title2)
                .foregroundColor(.white)
            ForEach(controller.availableDevices, id: \.uniqueID) { device in
                Button {
                    controller.select(device: device)
                } label: {
                    Text(device.localizedName)
                        .frame(minWidth: 260)
                }
                .controlSize(.large)
            }
        }
        .padding()
    }
}
