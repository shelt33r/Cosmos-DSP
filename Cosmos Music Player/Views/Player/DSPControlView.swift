//
//  DSPControlView.swift
//  Cosmos Music Player
//
//  UI controls for the native AVAudioEngine DSP chain:
//  - Playback rate & Vinyl Mode (AVAudioUnitTimePitch)
//  - Audio Damage RoughRider3 AUv3 compressor & native AUv3 UI sheet
//  - Anti-Clip Peak Limiter (-0.5 dB)
//

import SwiftUI
import UIKit

struct DSPControlView: View {
    @ObservedObject private var dsp = DSPAudioEngineManager.shared

    @State private var presentedRoughRiderVC: PresentedAudioUnitVC?
    @State private var isLoadingRoughRiderUI = false
    @State private var roughRiderErrorMessage: String?

    private var rateBinding: Binding<Double> {
        Binding(
            get: { dsp.currentRate },
            set: { newRate in
                dsp.setPlaybackRate(newRate, pitchLocked: dsp.isPitchLocked)
                dsp.updateZeroCPUBypass()
            }
        )
    }

    /// Vinyl Mode ON == pitch shifts with rate (`pitchLock == false`).
    /// Vinyl Mode OFF == pitch stays locked (`pitchLock == true`).
    private var vinylModeBinding: Binding<Bool> {
        Binding(
            get: { !dsp.isPitchLocked },
            set: { vinylEnabled in
                dsp.setPlaybackRate(dsp.currentRate, pitchLocked: !vinylEnabled)
                dsp.updateZeroCPUBypass()
            }
        )
    }

    private var roughRiderBypassBinding: Binding<Bool> {
        Binding(
            get: { dsp.isRoughRiderBypassed },
            set: { dsp.setRoughRiderBypass($0) }
        )
    }

    private var roughRiderOutputLevelBinding: Binding<Double> {
        Binding(
            get: { dsp.outputLevelDB },
            set: { dsp.setRoughRiderOutputLevel($0) }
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
            // MARK: - Playback Rate
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Скорость")
                        Spacer()
                        Text(String(format: "%.2fx", dsp.currentRate))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: rateBinding, in: 0.5...2.0, step: 0.05)
                }

                Toggle("Vinyl Mode", isOn: vinylModeBinding)

                Button {
                    dsp.resetPlaybackRate()
                    dsp.updateZeroCPUBypass()
                } label: {
                    Label("Сбросить 1.0x", systemImage: "arrow.counterclockwise")
                }
                .disabled(abs(dsp.currentRate - 1.0) < 0.001 && dsp.isPitchLocked)
            } header: {
                Text("Скорость воспроизведения")
            } footer: {
                Text("В режиме Vinyl Mode высота тона изменяется пропорционально скорости воспроизведения.")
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
                        Text(String(format: "%+.1f dB", dsp.outputLevelDB))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: roughRiderOutputLevelBinding, in: -18.0...12.0, step: 0.5)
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
        .navigationTitle("DSP и RoughRider3")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $presentedRoughRiderVC) { wrapper in
            NavigationStack {
                AudioUnitViewControllerHost(viewController: wrapper.viewController)
                    .navigationTitle("RoughRider3")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Готово") {
                                presentedRoughRiderVC = nil
                            }
                        }
                    }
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
                    presentedRoughRiderVC = PresentedAudioUnitVC(viewController: vc)
                } else {
                    roughRiderErrorMessage = "Не удалось открыть интерфейс RoughRider3."
                }
            }
        }
    }
}

private struct PresentedAudioUnitVC: Identifiable {
    let id = UUID()
    let viewController: UIViewController
}

private struct AudioUnitViewControllerHost: UIViewControllerRepresentable {
    let viewController: UIViewController

    func makeUIViewController(context: Context) -> UIViewController {
        viewController
    }

    func updateUIViewController(_ uiViewController: UIViewController, context: Context) {}
}
