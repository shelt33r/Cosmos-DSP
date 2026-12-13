//  DSPAudioEngine.swift
//  Cosmos Music Player
//
//  Modernized audio engine with AVAudioEngine DSP chain:
//  - AVAudioUnitTimePitch for rate shifting with pitch lock
//  - AUv3 RoughRider3 integration
//  - AUPeakLimiter for anti-clip protection
//  - Zero-CPU Bypass optimization
//
//  Created by Cosmos Team for optimal native iOS playback.

import Foundation
import AVFoundation
import UIKit
import AudioToolbox

// MARK: - Swift 6 Concurrency compatibility for AVAudioUnit and UIViewController
// These extensions are required because AVAudioUnit methods like
// withCheckedContinuation, requestViewController, etc. are not marked @Sendable
// in older deployment targets, but we need them for modern async/await patterns.
extension AVAudioUnit: @retroactive @unchecked Sendable {}
extension UIViewController: @retroactive @unchecked Sendable {}

// MARK: - DSP Settings Storage

@MainActor
final class DSPSettings: ObservableObject {
    @Published var playbackRate: Double = 1.0 {
        didSet { saveRate() }
    }
    @Published var pitchLock: Bool = false {
        didSet { savePitchLock() }
    }
    @Published var roughRiderBypass: Bool = false {
        didSet { saveRoughRiderBypass() }
    }
    @Published var roughRiderOutputLevel: Double = 0.0 {
        didSet { saveOutputLevel() }
    }
    @Published var antiClipEnabled: Bool = true {
        didSet { saveAntiClipEnabled() }
    }

    private let userDefaults = UserDefaults.standard
    private let rateKey = "dsp_playback_rate"
    private let pitchLockKey = "dsp_pitch_lock"
    private let bypassKey = "dsp_rough_rider_bypass"
    private let levelKey = "dsp_output_level"
    private let antiClipKey = "dsp_anti_clip_enabled"

    init() {
        loadSettings()
    }

    private func loadSettings() {
        if userDefaults.object(forKey: rateKey) != nil {
            playbackRate = userDefaults.double(forKey: rateKey)
        }
        if userDefaults.object(forKey: pitchLockKey) != nil {
            pitchLock = userDefaults.bool(forKey: pitchLockKey)
        }
        if userDefaults.object(forKey: bypassKey) != nil {
            roughRiderBypass = userDefaults.bool(forKey: bypassKey)
        }
        if userDefaults.object(forKey: levelKey) != nil {
            roughRiderOutputLevel = userDefaults.double(forKey: levelKey)
        }
        if userDefaults.object(forKey: antiClipKey) != nil {
            antiClipEnabled = userDefaults.bool(forKey: antiClipKey)
        }
    }

    private func saveRate() {
        userDefaults.setValue(playbackRate, forKey: rateKey)
    }

    private func savePitchLock() {
        userDefaults.setValue(pitchLock, forKey: pitchLockKey)
    }

    private func saveRoughRiderBypass() {
        userDefaults.setValue(roughRiderBypass, forKey: bypassKey)
    }

    private func saveOutputLevel() {
        userDefaults.setValue(roughRiderOutputLevel, forKey: levelKey)
    }

    private func saveAntiClipEnabled() {
        userDefaults.setValue(antiClipEnabled, forKey: antiClipKey)
    }
}

// MARK: - Audio Engine Manager with DSP Chain

@MainActor
final class DSPAudioEngineManager: ObservableObject {
    // Singleton
    static let shared = DSPAudioEngineManager()

    // Published state
    @Published var isRunning = false
    @Published var currentRate: Double = 1.0
    @Published var isPitchLocked = false
    @Published var isRoughRiderBypassed: Bool = false
    @Published var antiClipEnabled: Bool = true
    @Published var outputLevelDB: Double = 0.0

    // AVAudioEngine components
    private let audioEngine = AVAudioEngine()
    private var playerNode: AVAudioPlayerNode!
    private var timePitchNode: AVAudioUnitTimePitch!
    private var roughRiderNode: AVAudioUnit?
    private var peakLimiterNode: AVAudioUnitEffect?
    private var mixerNode: AVAudioMixerNode!

    // DSP Settings
    private let dspSettings = DSPSettings()

    // Equalizer (native AVAudioUnitEQ)
    private var eqNode: AVAudioUnitEQ?

    private init() {}

    // MARK: - Setup Audio Engine

    func setupEngine() async {
        // Reset engine
        audioEngine.stop()
        audioEngine.reset()

        // Create player node
        playerNode = AVAudioPlayerNode()
        audioEngine.attach(playerNode)

        // Create and configure AVAudioUnitTimePitch for rate shifting
        timePitchNode = AVAudioUnitTimePitch()
        timePitchNode.bypass = true
        timePitchNode.rate = 1.0
        timePitchNode.pitch = 1.0  // 1.0 = normal pitch
        audioEngine.attach(timePitchNode)

        // Create mixer node
        mixerNode = AVAudioMixerNode()
        audioEngine.attach(mixerNode)

        // Configure EQ (native 16-band)
        eqNode = AVAudioUnitEQ(numberOfBands: 16)
        if let eqNode = eqNode {
            audioEngine.attach(eqNode)
            // Set default bands to 0 (flat)
            configureEQBandsToZero()
        }

        // Configure Peak Limiter
        configurePeakLimiter()

        // Configure RoughRider3 AUv3 (may instantiate asynchronously)
        await configureRoughRider()

        // Connect the audio graph:
        // player -> timePitch -> [RoughRider] -> EQ -> mixer -> limiter -> mainMixer -> output
        connectAudioGraph()

        // Set preferred IO buffer duration for battery savings
        setIoBufferDuration(0.023)

        // Prepare the engine
        audioEngine.prepare()

        isRunning = true
        print("✅ DSP Audio Engine setup complete with rate shift, RoughRider3, and peak limiter")
    }

    // MARK: - Configure EQ Bands to Zero (Zero-CPU Bypass)

    private func configureEQBandsToZero() {
        guard let eqNode = eqNode, eqNode.bands.count > 0 else { return }
        for i in 0..<eqNode.bands.count {
            eqNode.bands[i].gain = 0.0
            eqNode.bands[i].bypass = true
        }
        eqNode.globalGain = 0.0
    }

    // Automatic zero-CPU bypass when all bands and preamp are 0
    func checkEQZeroCPUBypass() {
        guard let eqNode = eqNode else { return }
        let allBandsZero = eqNode.bands.allSatisfy { $0.gain == 0.0 }
        let preampZero = eqNode.globalGain == 0.0

        if allBandsZero && preampZero {
            eqNode.bypass = true
        } else {
            eqNode.bypass = false
        }
    }

    // MARK: - Configure RoughRider3 AUv3

    private func configureRoughRider() async {
        // Try to find and instantiate the system-installed Audio Damage
        // RoughRider3 AUv3. Match by component type only and filter by name,
        // so any RoughRider version from the vendor is picked up.
        let componentManager = AVAudioUnitComponentManager.shared()
        let matchingComponents = componentManager.components(
            matching: AudioComponentDescription(
                componentType: kAudioUnitType_Effect,
                componentSubType: 0,
                componentManufacturer: 0,
                componentFlags: 0,
                componentFlagsMask: 0
            )
        )
        guard let roughRiderComponent = matchingComponents.first(where: {
            $0.name.contains("RoughRider")
        }) else {
            print("⚠️ RoughRider3 AUv3 not found in system components")
            roughRiderNode = nil
            return
        }

        let unit: AVAudioUnit? = await withCheckedContinuation { continuation in
            AVAudioUnit.instantiate(
                with: roughRiderComponent.audioComponentDescription,
                options: []
            ) { avAudioUnit, error in
                if let error = error {
                    print("⚠️ Failed to instantiate RoughRider3: \(error.localizedDescription)")
                }
                continuation.resume(returning: avAudioUnit)
            }
        }

        guard let unit = unit else {
            roughRiderNode = nil
            return
        }

        roughRiderNode = unit
        audioEngine.attach(unit)

        // Configure RoughRider parameters
        setRoughRiderBypass(dspSettings.roughRiderBypass)
        setRoughRiderOutputLevel(dspSettings.roughRiderOutputLevel)

        print("✅ RoughRider3 AUv3 plugin instantiated successfully")
    }

    // Set RoughRider bypass state
    func setRoughRiderBypass(_ bypass: Bool) {
        if let roughRider = roughRiderNode {
            // RoughRider uses shouldBypassEffect on the underlying AUAudioUnit
            roughRider.auAudioUnit.shouldBypassEffect = bypass
            isRoughRiderBypassed = bypass
            dspSettings.roughRiderBypass = bypass
        }
    }

    // Set RoughRider output level (-18 dB to +12 dB)
    func setRoughRiderOutputLevel(_ levelDB: Double) {
        // Clamp to valid range: -18 ... +12
        let clampedLevel = min(max(levelDB, -18.0), 12.0)
        outputLevelDB = clampedLevel

        if let roughRider = roughRiderNode {
            // Apply the level via the mixer's output volume after the effect
            // chain; AVAudioMixerNode exposes .outputVolume, not .gain.
            let gainFactor = pow(10.0, clampedLevel / 20.0)
            mixerNode?.outputVolume = Float(gainFactor)
            dspSettings.roughRiderOutputLevel = clampedLevel
        }
    }

    // Request RoughRider3 UI view controller (via CoreAudioKit)
    func requestRoughRiderViewController() async -> UIViewController? {
        // Use CoreAudioKit to present the Audio Unit's view controller
        // This requires import CoreAudioKit at the module level
        if let roughRider = roughRiderNode {
            do {
                return try await roughRider.auAudioUnit.requestViewController()
            } catch {
                print("⚠️ Failed to request RoughRider3 UI view controller: \(error.localizedDescription)")
                return nil
            }
        }
        print("⚠️ No RoughRider3 unit available to present UI")
        return nil
    }

    // MARK: - Configure Peak Limiter (AUPeakLimiter)

    private func configurePeakLimiter() {
        // AVAudioUnitPeakLimiter does not exist in AVFoundation; the system
        // peak limiter is reached through a plain AVAudioUnitEffect wrapping
        // Apple's AUPeakLimiter component.
        let description = AudioComponentDescription(
            componentType: kAudioUnitType_Effect,
            componentSubType: kAudioUnitSubType_PeakLimiter,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        let peakLimiter = AVAudioUnitEffect(audioComponentDescription: description)

        // -0.5 dB ceiling: AUPeakLimiter's parameters are raw AudioUnit
        // parameters - PreGain in dB, AttackTime in seconds.
        AudioUnitSetParameter(
            peakLimiter.audioUnit,
            kLimiterParam_PreGain,
            kAudioUnitScope_Global,
            0,
            -0.5,
            0
        )
        AudioUnitSetParameter(
            peakLimiter.audioUnit,
            kLimiterParam_AttackTime,
            kAudioUnitScope_Global,
            0,
            0.001,
            0
        )
        AudioUnitSetParameter(
            peakLimiter.audioUnit,
            kLimiterParam_DecayTime,
            kAudioUnitScope_Global,
            0,
            0.1,
            0
        )

        audioEngine.attach(peakLimiter)

        self.peakLimiterNode = peakLimiter
        antiClipEnabled = dspSettings.antiClipEnabled
        // Bypass when the protection is disabled, not when it is on.
        peakLimiter.auAudioUnit.shouldBypassEffect = !dspSettings.antiClipEnabled

        print("✅ AUPeakLimiter configured with -0.5 dB ceiling")
    }

    // Set Anti-Clip limiter enabled/disabled
    func setAntiClipEnabled(_ enabled: Bool) {
        antiClipEnabled = enabled
        dspSettings.antiClipEnabled = enabled

        if let limiter = peakLimiterNode {
            limiter.auAudioUnit.shouldBypassEffect = !enabled
        }
    }

    // MARK: - Connect Audio Graph

    private func connectAudioGraph() {
        // Connect: playerNode -> timePitchNode -> [roughRiderNode] -> eqNode
        // -> mixerNode -> peakLimiterNode -> mainMixerNode -> outputNode

        // Connect player to timePitch
        audioEngine.connect(playerNode, to: timePitchNode, format: nil)

        // Effect input: the timePitch output feeds RoughRider when present,
        // the EQ otherwise.
        let effectInput: AVAudioNode
        if let roughRider = roughRiderNode {
            audioEngine.connect(timePitchNode, to: roughRider, format: nil)
            effectInput = roughRider
            print("✅ Connected timePitch -> RoughRider3")
        } else {
            effectInput = eqNode ?? mixerNode
        }

        // Connect the effect chain into the mixer
        if let eqNode = eqNode {
            if effectInput !== eqNode {
                audioEngine.connect(effectInput, to: eqNode, format: nil)
            }
            audioEngine.connect(eqNode, to: mixerNode, format: nil)
        } else if effectInput !== mixerNode {
            audioEngine.connect(effectInput, to: mixerNode, format: nil)
        }

        // Connect mixer through the peak limiter to the main mixer node
        if let peakLimiter = peakLimiterNode {
            audioEngine.connect(mixerNode, to: peakLimiter, format: nil)
            audioEngine.connect(peakLimiter, to: audioEngine.mainMixerNode, format: nil)
        } else {
            audioEngine.connect(mixerNode, to: audioEngine.mainMixerNode, format: nil)
        }

        // Connect main mixer to output
        audioEngine.connect(audioEngine.mainMixerNode, to: audioEngine.outputNode, format: nil)

        print("✅ Audio graph connected: player -> timePitch -> [RoughRider] -> EQ -> mixer -> limiter -> mainMixer -> output")
    }

    // MARK: - Set IO Buffer Duration (Battery Optimization)

    private func setIoBufferDuration(_ duration: TimeInterval) {
        do {
            try AVAudioSession.sharedInstance().setPreferredIOBufferDuration(duration)
            print("✅ IO buffer duration set to \(Int(duration * 1000))ms for battery optimization")
        } catch {
            print("⚠️ Failed to set IO buffer duration: \(error.localizedDescription)")
        }
    }

    // MARK: - Start/Stop Playback

    func startEngine() async {
        do {
            try audioEngine.start()
            isRunning = true
            print("▶️ DSP Audio Engine started")
        } catch {
            print("❌ Failed to start DSP Audio Engine: \(error.localizedDescription)")
        }
    }

    func stopEngine() {
        audioEngine.stop()
        isRunning = false
        print("⏹️ DSP Audio Engine stopped")
    }

    // MARK: - Playback Rate Shift

    func setPlaybackRate(_ rate: Double, pitchLocked: Bool = false) {
        // Clamp rate to 0.5x - 2.0x
        let clampedRate = min(max(rate, 0.5), 2.0)
        currentRate = clampedRate

        if let timePitch = timePitchNode {
            timePitch.rate = Float(clampedRate)
            // Pitch in cents: 0.0 cents = no pitch change
            // Vinyl mode: pitch shift = 1200 * log2(rate) cents
            // When pitchLocked = true: keep pitch at 0 cents (no shift)
            // When pitchLocked = false: shift pitch proportionally to rate change
            let pitchInCents: Float = pitchLocked ? 0.0 : Float(1200.0 * log2(clampedRate))
            timePitchNode.pitch = pitchInCents
        }

        dspSettings.playbackRate = clampedRate
        dspSettings.pitchLock = pitchLocked
        isPitchLocked = pitchLocked

        print("▶️ Playback rate set to \(clampedRate)x (pitch lock: \(pitchLocked))")
    }

    // Reset rate to 1.0x
    func resetPlaybackRate() {
        setPlaybackRate(1.0, pitchLocked: true)
    }

    // MARK: - Zero-CPU Bypass Logic

    func updateZeroCPUBypass() {
        // 1. Check EQ bands
        checkEQZeroCPUBypass()

        // 2. Check timePitch node: if rate is 1.0x and pitch is within 1 cent,
        //    set bypass. Using 1.0 cent threshold instead of exact match for stability.
        if let timePitch = timePitchNode {
            let rateIsOne = abs(timePitch.rate - 1.0) < 0.01
            let pitchIsNormal = abs(timePitch.pitch) < 1.0

            if rateIsOne && pitchIsNormal {
                timePitch.bypass = true
            } else {
                timePitch.bypass = false
            }
        }
    }

    // MARK: - Background/Foreground Optimization

    func optimizeForBackground() {
        // Increase buffer size for background stability
        try? AVAudioSession.sharedInstance().setPreferredIOBufferDuration(0.100)

        // Keep EQ bypassed to save CPU, but preserve RoughRider3 and PeakLimiter
        // compression/protection in background - user experience depends on them
        if let eqNode = eqNode {
            eqNode.bypass = true
        }
        // Note: RoughRider3 bypass is NOT forced here - compression stays active
        // Note: PeakLimiter bypass is NOT forced here - -0.5 dB protection stays active

        print("🔒 DSP Audio Engine optimized for background mode")
    }

    func optimizeForForeground() {
        // Restore normal buffer size
        try? AVAudioSession.sharedInstance().setPreferredIOBufferDuration(0.023)

        // Restore effect states
        if let eqNode = eqNode {
            checkEQZeroCPUBypass()
        }
        // RoughRider3: restore previous bypass state (was never forced to bypass in background)
        if let roughRider = roughRiderNode {
            roughRider.auAudioUnit.shouldBypassEffect = isRoughRiderBypassed
        }
        // PeakLimiter: restore previous state - enabled when antiClipEnabled, disabled otherwise
        peakLimiterNode?.auAudioUnit.shouldBypassEffect = !antiClipEnabled

        print("🔓 DSP Audio Engine restored for foreground mode")
    }
}
