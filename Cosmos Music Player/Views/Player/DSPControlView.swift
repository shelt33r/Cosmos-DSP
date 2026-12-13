//
//  DSPControlView.swift
//  Cosmos Music Player
//
//  UI controls for the native AVAudioEngine DSP chain:
//  - Clean Varispeed resampling (Speed + Pitch, 0.01 step)
//  - Audio Damage RoughRider3 AUv3 compressor & native AUv3 UI sheet
//  - Anti-Clip Peak Limiter (-0.5 dB)
//

import SwiftUI
import UIKit

struct DSPControlView: View {
    @ObservedObject private var dsp = DSPAudioEngineManager.shared

    @State private var sliderRate: Double = 1.0
    @State private var sliderPreamp: Double = 0.0
    @State private var sliderOutputLevel: Double = 0.0
    @State private var showPluginUI = false
    @State private var roughRiderVC: UIViewController?
    @State private var isLoadingRoughRiderUI = false
    @State private var roughRiderErrorMessage: String?

    private var roughRiderBypassBinding: Binding<Bool> {
        Binding(
            get: { dsp.isRoughRiderBypassed },
            set: { dsp.setRoughRiderBypass($0) }
        )
    }

    private var antiClipBinding: Binding<Bool> {
        Binding(
            get: { dsp.antiClipEnabled },
            set: { dsp.setAntiClipEnabled($0) }
        )
    }

    private var isRoughRiderReady: Bool {
        dsp.isRoughRiderAvailable || dsp.activeRoughRiderNode != nil
    }

    var body: some View {
        Form {
            // MARK: - Playback Rate (Varispeed)
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Скорость")
                        Spacer()
                        Text(String(format: "%.2fx", sliderRate))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }

                    HStack(spacing: 10) {
                        Button("-0.01") {
                            let updated = max(0.50, ((sliderRate - 0.01) * 100.0).rounded() / 100.0)
                            sliderRate = updated
                            dsp.setPlaybackRate(updated, persist: false)
                            dsp.saveSettings()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(sliderRate <= 0.501)

                        Slider(value: $sliderRate, in: 0.50...2.00, step: 0.01) {
                            EmptyView()
                        } onEditingChanged: { editing in
                            if !editing {
                                dsp.setPlaybackRate(sliderRate, persist: false)
                                dsp.saveSettings()
                            }
                        }
                        .onChange(of: sliderRate) { _, newValue in
                            dsp.setPlaybackRate(newValue, persist: false)
                        }

                        Button("+0.01") {
                            let updated = min(2.00, ((sliderRate + 0.01) * 100.0).rounded() / 100.0)
                            sliderRate = updated
                            dsp.setPlaybackRate(updated, persist: false)
                            dsp.saveSettings()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(sliderRate >= 1.999)
                    }
                }

                Button {
                    sliderRate = 1.0
                    dsp.resetPlaybackRate()
                } label: {
                    Label("Сбросить 1.0x", systemImage: "arrow.counterclockwise")
                }
                .disabled(abs(sliderRate - 1.0) < 0.001)
            } header: {
                Text("Скорость воспроизведения")
            } footer: {
                Text("Чистый ресемплинг (Speed + Pitch)")
            }

            // MARK: - EQ Preamp (Global Gain)
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Preamp")
                        Spacer()
                        Text(abs(sliderPreamp) < 0.05 ? "0.0 dB" : String(format: "%+.1f dB", sliderPreamp))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $sliderPreamp, in: -12.0...12.0, step: 0.5) {
                        EmptyView()
                    } onEditingChanged: { editing in
                        if !editing {
                            EQManager.shared.globalGain = sliderPreamp
                        }
                    }
                    .onChange(of: sliderPreamp) { _, newValue in
                        EQManager.shared.setLiveGlobalGain(newValue)
                    }
                }

                Button {
                    sliderPreamp = 0.0
                    EQManager.shared.setLiveGlobalGain(0.0)
                    EQManager.shared.globalGain = 0.0
                } label: {
                    Label("0.0 dB", systemImage: "arrow.counterclockwise")
                }
                .disabled(abs(sliderPreamp) < 0.01)
            } header: {
                Text("Общее усиление (EQ Preamp)")
            }

            // MARK: - Audio Damage RoughRider3 (AUv3)
            Section {
                HStack {
                    Text("Статус плагина")
                    Spacer()
                    if isRoughRiderReady {
                        Label("Установлен", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                    } else {
                        Label("Не найден", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                }

                Toggle("Bypass", isOn: roughRiderBypassBinding)
                    .disabled(!isRoughRiderReady)

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Output Level")
                        Spacer()
                        Text(String(format: "%+.1f dB", sliderOutputLevel))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $sliderOutputLevel, in: -18.0...12.0, step: 0.5) {
                        EmptyView()
                    } onEditingChanged: { editing in
                        if !editing {
                            dsp.setRoughRiderOutputLevel(sliderOutputLevel, persist: false)
                            dsp.saveSettings()
                        }
                    }
                    .onChange(of: sliderOutputLevel) { _, newValue in
                        dsp.setRoughRiderOutputLevel(newValue, persist: false)
                    }
                    .disabled(!isRoughRiderReady)
                }

                Button {
                    openRoughRiderUI()
                } label: {
                    HStack {
                        Label("Открыть окно RoughRider3", systemImage: "slider.horizontal.below.rectangle")
                        Spacer()
                        if isLoadingRoughRiderUI {
                            ProgressView()
                                .controlSize(.small)
                        }
                    }
                }
                .disabled(isLoadingRoughRiderUI || !isRoughRiderReady)

                if let errorMessage = roughRiderErrorMessage {
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Audio Damage RoughRider3 (AUv3)")
            }

            // MARK: - Anti-Clip Limiter
            Section {
                Toggle("Anti-Clip Limiter (-0.5 dB)", isOn: antiClipBinding)
            } header: {
                Text("Защита от клиппинга")
            } footer: {
                Text("Ограничивает пики сигнала на уровне -0.5 dB после микшера, предотвращая цифровые искажения.")
            }
        }
        .scrollContentBackground(.visible)
        .navigationTitle("DSP и RoughRider3")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            sliderRate = dsp.currentRate
            sliderPreamp = min(max(EQManager.shared.globalGain, -12.0), 12.0)
            sliderOutputLevel = dsp.outputLevelDB
        }
        .fullScreenCover(isPresented: $showPluginUI) {
            ZStack {
                Color.black.ignoresSafeArea()

                VStack(spacing: 0) {
                    // Compact control bar strictly inside Safe Area above the plugin
                    HStack {
                        Text("RoughRider3")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.9))

                        Spacer()

                        Button {
                            showPluginUI = false
                        } label: {
                            Label("Готово", systemImage: "xmark.circle.fill")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 6)
                                .background(Color.white.opacity(0.16), in: Capsule())
                        }
                        .accessibilityLabel("Готово")
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)

                    GeometryReader { proxy in
                        VStack(spacing: 0) {
                            Spacer(minLength: 0)
                            if let vc = roughRiderVC {
                                AudioUnitViewControllerHost(viewController: vc)
                                    .frame(width: proxy.size.width, height: proxy.size.height, alignment: .center)
                            }
                            Spacer(minLength: 0)
                        }
                        .frame(width: proxy.size.width, height: proxy.size.height, alignment: .center)
                    }
                }
            }
            .onAppear {
                AppDelegate.allowLandscapeForPlugin = true
                updateInterfaceOrientation(.allButUpsideDown)
            }
            .onDisappear {
                AppDelegate.allowLandscapeForPlugin = false
                updateInterfaceOrientation(.portrait)
                roughRiderVC = nil
            }
        }
    }

    private func updateInterfaceOrientation(_ mask: UIInterfaceOrientationMask) {
        guard let windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene else { return }
        if #available(iOS 16.0, *) {
            for window in windowScene.windows {
                window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
                var top = window.rootViewController?.presentedViewController
                while let current = top {
                    current.setNeedsUpdateOfSupportedInterfaceOrientations()
                    top = current.presentedViewController
                }
            }
            windowScene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { error in
                print("⚠️ Geometry update failed: \(error.localizedDescription)")
            }
        }
    }

    private func openRoughRiderUI() {
        guard !isLoadingRoughRiderUI else { return }
        isLoadingRoughRiderUI = true
        roughRiderErrorMessage = nil

        Task {
            let vc = await dsp.requestRoughRiderViewController()
            await MainActor.run {
                isLoadingRoughRiderUI = false
                if let vc {
                    roughRiderVC = vc
                    showPluginUI = true
                } else {
                    roughRiderErrorMessage = "Не удалось открыть интерфейс RoughRider3."
                }
            }
        }
    }
}

private struct AudioUnitViewControllerHost: UIViewControllerRepresentable {
    let viewController: UIViewController

    func makeUIViewController(context: Context) -> UIViewController {
        viewController.preferredContentSize = .zero
        viewController.view.backgroundColor = .black
        viewController.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        return viewController
    }

    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {
        uiViewController.preferredContentSize = .zero
        uiViewController.view.backgroundColor = .black
        uiViewController.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    }
}
