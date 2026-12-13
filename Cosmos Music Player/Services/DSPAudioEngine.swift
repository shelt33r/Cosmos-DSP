//  DSPAudioEngine.swift
//  Cosmos Music Player
//
//  Modernized audio engine with AVAudioEngine DSP chain:
//  - AVAudioUnitVarispeed for clean resampling (Speed + Pitch, 0.01 step)
//  - AUv3 RoughRider3 integration
//  - AUPeakLimiter for anti-clip protection
//  - Zero-CPU Bypass optimization
//
//  Created by Cosmos Team for optimal native iOS playback.

import Foundation
import AVFoundation
import UIKit
import AudioToolbox
import CoreAudioKit

// MARK: - Swift 6 Concurrency compatibility for AVAudioUnit and UIViewController
// These extensions are required because AVAudioUnit methods like
// withCheckedContinuation, requestViewController, etc. are not marked @Sendable
// in older deployment targets, but we need them for modern async/await patterns.
extension AVAudioUnit: @retroactive @unchecked Sendable {}
extension UIViewController: @retroactive @unchecked Sendable {}

// MARK: - DSP Settings Storage

@MainActor
final class DSPSettings {
    var playbackRate: Double = 1.0
    var pitchLock: Bool = false
    var roughRiderBypass: Bool = false
    var roughRiderOutputLevel: Double = 0.0
    var antiClipEnabled: Bool = true

    private let userDefaults = UserDefaults.standard
    private let rateKey = "dsp_playback_rate"
    private let pitchLockKey = "dsp_pitch_lock"
    private let bypassKey = "dsp_rough_rider_bypass"
    private let levelKey = "dsp_output_level"
    private let antiClipKey = "dsp_anti_clip_enabled"
    private var saveWorkItem: DispatchWorkItem?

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

    func saveAll() {
        saveWorkItem?.cancel()
        saveWorkItem = nil
        userDefaults.setValue(playbackRate, forKey: rateKey)
        userDefaults.setValue(pitchLock, forKey: pitchLockKey)
        userDefaults.setValue(roughRiderBypass, forKey: bypassKey)
        userDefaults.setValue(roughRiderOutputLevel, forKey: levelKey)
        userDefaults.setValue(antiClipEnabled, forKey: antiClipKey)
    }

    func scheduleSave(delay: TimeInterval = 0.4) {
        saveWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.saveAll()
            }
        }
        saveWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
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
    @Published var isRoughRiderAvailable: Bool = false
    @Published var antiClipEnabled: Bool = true
    @Published var outputLevelDB: Double = 0.0

    // AVAudioEngine components
    private let audioEngine = AVAudioEngine()
    private var playerNode: AVAudioPlayerNode!
    private var varispeedNode: AVAudioUnitVarispeed?
    private var roughRiderNode: AVAudioUnit?
    private var peakLimiterNode: AVAudioUnitEffect?
    private var mixerNode: AVAudioMixerNode!

    // External engine tracking (when DSP nodes are hosted inside PlayerEngine)
    private weak var activeExternalEngine: AVAudioEngine?
    private weak var activeExternalMixerNode: AVAudioMixerNode?
    private var isLoadingRoughRider = false

    // DSP Settings
    private let dspSettings = DSPSettings()

    // Equalizer (native AVAudioUnitEQ)
    private var eqNode: AVAudioUnitEQ?

    private init() {
        currentRate = dspSettings.playbackRate
        isPitchLocked = dspSettings.pitchLock
        isRoughRiderBypassed = dspSettings.roughRiderBypass
        antiClipEnabled = dspSettings.antiClipEnabled
        outputLevelDB = dspSettings.roughRiderOutputLevel
    }

    // MARK: - Setup Audio Engine

    func setupEngine() async {
        // Reset engine
        audioEngine.stop()
        audioEngine.reset()

        // Create player node
        playerNode = AVAudioPlayerNode()
        audioEngine.attach(playerNode)

        // Create and configure AVAudioUnitVarispeed for clean max-quality resampling
        let node = makeVarispeedNode()
        audioEngine.attach(node)
        varispeedNode = node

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
        // player -> varispeed -> [RoughRider] -> EQ -> mixer -> limiter -> mainMixer -> output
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

    // MARK: - External AVAudioEngine Integration (PlayerEngine)

    /// Exposed active DSP nodes for embedding directly inside PlayerEngine's audio graph.
    var activeVarispeedNode: AVAudioUnitVarispeed? { varispeedNode }
    var activeRoughRiderNode: AVAudioUnit? { roughRiderNode }
    var activePeakLimiterNode: AVAudioUnitEffect? { peakLimiterNode }

    /// Synchronously prepares and attaches `varispeedNode` and `peakLimiterNode`
    /// onto an external `AVAudioEngine` (e.g. `PlayerEngine.audioEngine`) and
    /// applies persisted `DSPSettings`. Safe to call multiple times or after
    /// `PlayerEngine` replaces its `AVAudioEngine` instance.
    func prepareNodes(for engine: AVAudioEngine, mixer: AVAudioMixerNode? = nil) {
        activeExternalEngine = engine
        activeExternalMixerNode = mixer

        // Varispeed node (clean max-quality resampling)
        if varispeedNode == nil || varispeedNode?.engine !== engine {
            let newNode = makeVarispeedNode()
            engine.attach(newNode)
            varispeedNode = newNode
        }

        // Peak Limiter (-0.5 dB ceiling)
        if peakLimiterNode == nil || peakLimiterNode?.engine !== engine {
            let limiter = makePeakLimiterNode()
            engine.attach(limiter)
            peakLimiterNode = limiter
        }

        // If RoughRider3 was previously attached to a different engine, drop it
        // so `loadRoughRiderIfNeeded(for:)` re-instantiates it for the new engine.
        if let existingRR = roughRiderNode, existingRR.engine !== engine {
            roughRiderNode = nil
            isRoughRiderAvailable = false
        }

        applyAllSettings()
    }

    /// Asynchronously loads RoughRider3 AUv3 onto `engine` if installed and not
    /// already attached. Returns `true` if a new node was attached (caller should
    /// reconnect the audio graph to splice it in).
    @discardableResult
    func loadRoughRiderIfNeeded(for engine: AVAudioEngine) async -> Bool {
        if let existing = roughRiderNode, existing.engine === engine {
            applyAllSettings()
            return false
        }
        guard !isLoadingRoughRider else { return false }
        isLoadingRoughRider = true
        defer { isLoadingRoughRider = false }

        guard let unit = await instantiateRoughRiderUnit() else {
            return false
        }

        // Make sure the caller didn't swap out engines while awaiting instantiation.
        guard activeExternalEngine === engine || activeExternalEngine == nil else {
            return false
        }

        roughRiderNode = unit
        isRoughRiderAvailable = true
        engine.attach(unit)
        applyAllSettings()
        print("✅ RoughRider3 AUv3 attached to external AVAudioEngine")
        return true
    }

    /// Persists the latest in-memory DSP settings immediately and syncs published values.
    func saveSettings() {
        currentRate = dspSettings.playbackRate
        outputLevelDB = dspSettings.roughRiderOutputLevel
        dspSettings.saveAll()
    }

    /// Applies all saved settings (`playbackRate`, `roughRiderBypass`,
    /// `roughRiderOutputLevel`, `antiClipEnabled`) to the currently active nodes.
    func applyAllSettings() {
        setPlaybackRate(dspSettings.playbackRate, persist: false)
        currentRate = dspSettings.playbackRate
        setRoughRiderBypass(dspSettings.roughRiderBypass)
        setRoughRiderOutputLevel(dspSettings.roughRiderOutputLevel, persist: false)
        outputLevelDB = dspSettings.roughRiderOutputLevel
        setAntiClipEnabled(dspSettings.antiClipEnabled)
        updateZeroCPUBypass()
    }

    private func instantiateRoughRiderUnit() async -> AVAudioUnit? {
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
            return nil
        }

        return await withCheckedContinuation { continuation in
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
    }

    private func makeVarispeedNode() -> AVAudioUnitVarispeed {
        let node = AVAudioUnitVarispeed()
        node.rate = 1.0
        node.bypass = true
        var quality: UInt32 = 127 // kRenderQuality_Max
        AudioUnitSetProperty(
            node.audioUnit,
            kAudioUnitProperty_RenderQuality,
            kAudioUnitScope_Global,
            0,
            &quality,
            UInt32(MemoryLayout<UInt32>.size)
        )
        return node
    }

    private func makePeakLimiterNode() -> AVAudioUnitEffect {
        let description = AudioComponentDescription(
            componentType: kAudioUnitType_Effect,
            componentSubType: kAudioUnitSubType_PeakLimiter,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        let peakLimiter = AVAudioUnitEffect(audioComponentDescription: description)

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
        peakLimiter.auAudioUnit.shouldBypassEffect = !dspSettings.antiClipEnabled
        return peakLimiter
    }

    // MARK: - Configure RoughRider3 AUv3

    private func configureRoughRider() async {
        guard let unit = await instantiateRoughRiderUnit() else {
            roughRiderNode = nil
            isRoughRiderAvailable = false
            return
        }

        roughRiderNode = unit
        isRoughRiderAvailable = true
        audioEngine.attach(unit)

        // Configure RoughRider parameters
        setRoughRiderBypass(dspSettings.roughRiderBypass)
        setRoughRiderOutputLevel(dspSettings.roughRiderOutputLevel, persist: false)
        outputLevelDB = dspSettings.roughRiderOutputLevel

        print("✅ RoughRider3 AUv3 plugin instantiated successfully")
    }

    // Set RoughRider bypass state
    func setRoughRiderBypass(_ bypass: Bool) {
        isRoughRiderBypassed = bypass
        dspSettings.roughRiderBypass = bypass
        dspSettings.scheduleSave()
        if let roughRider = roughRiderNode {
            // RoughRider uses shouldBypassEffect on the underlying AUAudioUnit
            roughRider.auAudioUnit.shouldBypassEffect = bypass
        }
    }

    // Set RoughRider output level (-18 dB to +12 dB)
    func setRoughRiderOutputLevel(_ levelDB: Double, persist: Bool = true) {
        // Clamp to valid range: -18 ... +12
        let clampedLevel = min(max(levelDB, -18.0), 12.0)
        dspSettings.roughRiderOutputLevel = clampedLevel

        let gainFactor = Float(pow(10.0, clampedLevel / 20.0))
        if let mixer = activeExternalMixerNode ?? mixerNode, roughRiderNode != nil {
            // Apply the level via the mixer's output volume after the effect
            // chain; AVAudioMixerNode exposes .outputVolume, not .gain.
            mixer.outputVolume = gainFactor
        }

        if persist {
            outputLevelDB = clampedLevel
            dspSettings.scheduleSave()
        }
    }

    // Request RoughRider3 UI view controller (via CoreAudioKit)
    func requestRoughRiderViewController() async -> UIViewController? {
        // Use CoreAudioKit to present the Audio Unit's view controller
        // This requires import CoreAudioKit at the module level
        guard let roughRider = roughRiderNode else {
            print("⚠️ No RoughRider3 unit available to present UI")
            return nil
        }
        return await withCheckedContinuation { continuation in
            roughRider.auAudioUnit.requestViewController { viewController in
                continuation.resume(returning: viewController)
            }
        }
    }

    // MARK: - Configure Peak Limiter (AUPeakLimiter)

    private func configurePeakLimiter() {
        let peakLimiter = makePeakLimiterNode()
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
        dspSettings.scheduleSave()

        if let limiter = peakLimiterNode {
            limiter.auAudioUnit.shouldBypassEffect = !enabled
        }
    }

    // MARK: - Connect Audio Graph

    private func connectAudioGraph() {
        // Connect: playerNode -> varispeedNode -> [roughRiderNode] -> eqNode
        // -> mixerNode -> peakLimiterNode -> mainMixerNode -> outputNode

        var upstream: AVAudioNode = playerNode
        if let varispeed = varispeedNode {
            audioEngine.connect(upstream, to: varispeed, format: nil)
            upstream = varispeed
        }

        // Effect input: upstream feeds RoughRider when present, EQ otherwise.
        let effectInput: AVAudioNode
        if let roughRider = roughRiderNode {
            audioEngine.connect(upstream, to: roughRider, format: nil)
            effectInput = roughRider
            print("✅ Connected varispeed -> RoughRider3")
        } else {
            if let eqNode = eqNode {
                audioEngine.connect(upstream, to: eqNode, format: nil)
                effectInput = eqNode
            } else {
                audioEngine.connect(upstream, to: mixerNode, format: nil)
                effectInput = mixerNode
            }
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

        print("✅ Audio graph connected: player -> varispeed -> [RoughRider] -> EQ -> mixer -> limiter -> mainMixer -> output")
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

    // MARK: - Playback Rate Shift (Clean Varispeed Resampling)

    func setPlaybackRate(_ rate: Double, persist: Bool = true) {
        // Clamp rate to 0.50x - 2.00x with 0.01 step precision
        let clampedRate = (min(max(rate, 0.50), 2.00) * 100.0).rounded() / 100.0
        dspSettings.playbackRate = clampedRate

        if let varispeed = varispeedNode {
            if abs(clampedRate - 1.0) < 0.001 {
                varispeed.rate = 1.0
                varispeed.bypass = true
            } else {
                varispeed.bypass = false
                varispeed.rate = Float(clampedRate)
            }
        }

        if persist {
            currentRate = clampedRate
            dspSettings.scheduleSave()
        }
    }

    // Reset rate to 1.0x
    func resetPlaybackRate() {
        setPlaybackRate(1.0, persist: true)
        saveSettings()
    }

    // MARK: - Zero-CPU Bypass Logic

    func updateZeroCPUBypass() {
        // 1. Check EQ bands
        checkEQZeroCPUBypass()

        // 2. Check Varispeed node: bypass cleanly at 1.00x for zero CPU & bit-perfect path.
        if let varispeed = varispeedNode {
            if abs(currentRate - 1.0) < 0.001 {
                varispeed.rate = 1.0
                varispeed.bypass = true
            } else {
                varispeed.bypass = false
            }
        }
    }

    // MARK: - Background/Foreground Optimization

    func optimizeForBackground() {
        // Increase buffer size for background stability
        try? AVAudioSession.sharedInstance().setPreferredIOBufferDuration(0.100)

        // Do NOT force-bypass eqNode, RoughRider3, or PeakLimiter in background:
        // EQ, compression, and -0.5 dB anti-clip protection stay active while
        // the screen is locked.

        print("🔒 DSP Audio Engine optimized for background mode (effects preserved)")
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
