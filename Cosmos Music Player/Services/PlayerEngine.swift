//  PlayerEngine.swift
//  Cosmos Music Player
//
//  Audio playback engine using AVAudioEngine for high-resolution FLAC playback
//  with integrated DSP chain: rate shift, RoughRider3 AUv3, and peak limiter
//

import Foundation
import AVFoundation
import Combine
import MediaPlayer
import UIKit
import GRDB
import SFBAudioEngine
import WidgetKit

/// Holds the fast-changing playback position so that only views showing the
/// progress bar/time labels re-render at the 10Hz timer rate. Observing
/// PlayerEngine itself must not subscribe views to these updates.
@MainActor
final class PlaybackProgress: ObservableObject {
    @Published var playbackTime: TimeInterval = 0 {
        didSet { noteReportedTime(playbackTime) }
    }

    /// Where playback was at a known host instant, so a view can extrapolate
    /// the position every frame instead of stepping with the 4Hz timer above.
    /// Only republished on play/pause, a seek or track change, or when the
    /// extrapolation has drifted from the engine - never per tick - so it costs
    /// the progress-bar views nothing extra.
    @Published private(set) var anchor = PlaybackAnchor()

    /// Time between a sample leaving the engine and reaching the ears.
    /// Bluetooth and AirPlay routes add hundreds of milliseconds here, and every
    /// position the engines report is a render position, so anything drawn in
    /// time with the music (synced lyrics) runs early by this much without it.
    /// Deliberately not @Published: it only changes with the route.
    private(set) var outputDelay: TimeInterval = 0

    /// A jump bigger than this between the extrapolation and a reported
    /// position is a seek or a track change, not drift. Comfortably above the
    /// staleness of the cached SFB position (one 0.1s poll plus a main-actor
    /// hop), so a late report is never mistaken for a jump backwards.
    private static let discontinuityThreshold: TimeInterval = 0.35
    /// Drift a fresh reading must exceed before the anchor moves. Smaller
    /// corrections would just make the extrapolated clock jitter.
    private static let driftThreshold: TimeInterval = 0.05

    /// Starts or freezes the extrapolated clock. Called whenever the engine's
    /// playing state flips.
    func setPlaying(_ playing: Bool) {
        let rate: Double = playing ? 1 : 0
        guard rate != anchor.rate else { return }
        let now = CACurrentMediaTime()
        if playing {
            refreshOutputDelay()
            // A (re)start is a discontinuity: nothing is heard until the output
            // pipeline fills, so the floor holds the clock at the start point.
            anchor = PlaybackAnchor(mediaTime: playbackTime, hostTime: now, rate: 1, floorTime: playbackTime)
        } else {
            // Freeze where the extrapolation had got to rather than at the last
            // (up to a quarter-second stale) tick, so a pause never steps back.
            // The engine's own paused position, published next, re-anchors.
            let frozen = anchor.rate > 0 ? anchor.mediaTime(at: now) : playbackTime
            anchor = PlaybackAnchor(mediaTime: frozen, hostTime: now, rate: 0, floorTime: frozen)
        }
    }

    /// Corrects the clock from a *fresh* engine reading - one taken straight
    /// from the render timeline, not a cached copy - when it has drifted.
    func refineAnchor(reportedTime: TimeInterval) {
        guard anchor.rate > 0 else { return }
        let now = CACurrentMediaTime()
        guard abs(reportedTime - anchor.mediaTime(at: now)) > Self.driftThreshold else { return }
        anchor = PlaybackAnchor(mediaTime: reportedTime, hostTime: now, rate: anchor.rate, floorTime: anchor.floorTime)
    }

    func refreshOutputDelay() {
        let session = AVAudioSession.sharedInstance()
        // AirPlay can legitimately report seconds; anything beyond that is a
        // bogus reading, not a route.
        outputDelay = min(max(session.outputLatency + session.ioBufferDuration, 0), 3)
    }

    /// Every write to `playbackTime` passes through here, which is what makes
    /// seeks, track changes and restores move the clock immediately without
    /// each call site having to remember to.
    private func noteReportedTime(_ time: TimeInterval) {
        let now = CACurrentMediaTime()
        if anchor.rate == 0 {
            guard anchor.mediaTime != time else { return }
            anchor = PlaybackAnchor(mediaTime: time, hostTime: now, rate: 0, floorTime: time)
            return
        }
        guard abs(time - anchor.mediaTime(at: now)) > Self.discontinuityThreshold else { return }
        anchor = PlaybackAnchor(mediaTime: time, hostTime: now, rate: anchor.rate, floorTime: time)
    }
}

/// A playback position pinned to a host-clock instant (`CACurrentMediaTime`).
struct PlaybackAnchor: Equatable {
    var mediaTime: TimeInterval = 0
    var hostTime: CFTimeInterval = 0
    /// 1 while playing, 0 while paused.
    var rate: Double = 0
    /// The media time of the last discontinuity (start, seek, track change).
    /// After one, the output pipeline is refilling and nothing new is heard
    /// for `outputDelay`, so the heard position holds here rather than
    /// reading `outputDelay` behind the point that was just jumped to.
    var floorTime: TimeInterval = 0

    /// The engine's render position at `host`.
    func mediaTime(at host: CFTimeInterval) -> TimeInterval {
        mediaTime + max(0, host - hostTime) * rate
    }

    /// What is reaching the listener at `host`.
    func heardTime(at host: CFTimeInterval, outputDelay: TimeInterval) -> TimeInterval {
        guard rate > 0 else { return mediaTime }
        return max(mediaTime(at: host) - outputDelay, floorTime)
    }
}

@MainActor
class PlayerEngine: NSObject, ObservableObject {
    static let shared = PlayerEngine()

    @Published var currentTrack: Track?
    @Published var isPlaying = false {
        didSet {
            DatabaseSuspensionCoordinator.shared.setPlaybackActivityActive(keepsDatabaseActive)
            progress.setPlaying(isPlaying)
        }
    }
    let progress = PlaybackProgress()
    var playbackTime: TimeInterval {
        get { progress.playbackTime }
        set { progress.playbackTime = newValue }
    }
    @Published var duration: TimeInterval = 0
    @Published var playbackState: PlaybackState = .stopped
    @Published var playbackQueue: [Track] = []
    @Published var currentIndex = 0
    // Repeat and shuffle are written to the saved state the moment they
    // change. They were only saved with the rest of the session, every so
    // often or when the app went to the background - so when iOS ended the
    // app in between, the next launch (the "Resume Playback" shortcut, Siri,
    // CarPlay) read the old mode back: Repeat One or Repeat All came back as
    // play once, and playback stopped at the end of the song.
    @Published var isRepeating = false { didSet { persistPlaybackModesIfChanged(oldValue != isRepeating) } }
    @Published var isShuffled = false { didSet { persistPlaybackModesIfChanged(oldValue != isShuffled) } }
    @Published var isLoopingSong = false { didSet { persistPlaybackModesIfChanged(oldValue != isLoopingSong) } }
    /// Why the selected track is not playing, when the reason is something the
    /// user can act on. `playbackState` alone was not enough: no view reads it,
    /// so a track that could not be fetched simply sat there doing nothing.
    /// Cleared by the next selection or successful load.
    @Published var playbackErrorMessage: String?

    private var originalQueue: [String] = []
    private let maxPersistedQueueSize = 2000

    // Generation token to prevent stale completion handlers from firing
    private var scheduleGeneration: UInt64 = 0

    private var seekTimeOffset: TimeInterval = 0
    private var lastSampleRate: Double = 0

    private lazy var audioEngine = AVAudioEngine()
    private lazy var playerNode = AVAudioPlayerNode()
    private var audioFile: AVAudioFile?
    private var playbackTimer: Timer?

    // Gapless playback support
    private var nextAudioFile: AVAudioFile?
    private var nextTrack: Track?
    private var nextTrackIndex: Int?
    private var isPreloadingNext = false
    private var gaplessScheduled = false
    private var preloadNextTask: Task<Void, Never>?
    private var sfbNextTrack: Track?
    private var sfbNextTrackIndex: Int?
    private var sfbPreloadNextTask: Task<Void, Never>?
    private var sfbPreloadGeneration: UInt64 = 0
    private var nodeTimelineStartSampleTime: AVAudioFramePosition = 0
    private var nextTimelineStartSampleTime: AVAudioFramePosition?
    private var engineConfigurationRecoveryTask: Task<Void, Never>?
    private var outputRouteRecoveryTask: Task<Void, Never>?
    private var outputRouteRecoveryGeneration: UInt64 = 0
    private var isRecoveringOutputRoute = false
    /// A route event that arrived while a recovery was already running. The
    /// recovery does a full SFB reload, so that window is easily a second
    /// wide, and the event landing inside it is usually the one describing the
    /// settled route - dropping it left the DSD output safety gate evaluated
    /// against the route the hardware was leaving.
    private var hasPendingOutputRouteRecovery = false
    /// The output ports as of the last route notification, so
    /// .routeConfigurationChange and .newDeviceAvailable can be told apart from
    /// a real device swap. Starts nil so the first event always counts.
    private var lastOutputRouteFingerprint: Set<String>?
    // NotificationCenter may invoke audio callbacks on Core Audio's private
    // queues. Keep block-observer tokens so every callback can explicitly hop
    // to MainActor before it touches player state.
    private nonisolated(unsafe) var notificationObservers: [NSObjectProtocol] = []

    // SFBAudioEngine integration
    private lazy var sfbAudioManager = SFBAudioEngineManager.shared
    private var usingSFBEngine = false
    var isUsingSFBEngine: Bool { usingSFBEngine }
    // EQ integration
    let eqManager = EQManager.shared

    /// The volume-levelling (ReplayGain) factor the native graph plays at, as
    /// the main mixer's output volume. Remembered here rather than read back
    /// because every rebuilt engine brings a new mixer; see setupAudioEngine().
    private var nativeLevellingGain: Float = 1
    /// Waits for the render clock to reach a scheduled gapless boundary, then
    /// moves the mixer to the successor's factor. See armNativeLevellingSwitch().
    private var nativeLevellingSwitchTask: Task<Void, Never>?
    private var nativeLevellingSwitchGeneration: UInt64 = 0

    /// How long a load may wait inline for an iCloud file before it hands the
    /// track to `schedulePendingCloudPlayback`. Long enough for a file that is
    /// nearly there, short enough that the user is not left in silence.
    private static let inlineCloudDownloadTimeout: TimeInterval = 3
    /// How long the parked wait tolerates no progress at all before telling the
    /// user the download has stalled.
    ///
    /// "No progress" now means neither a higher published percentage nor any
    /// new bytes on disk (see `CloudDownloadManager.DownloadProgressMarker`),
    /// which is a far more reliable signal than the percentage alone - but a
    /// provider can still go a while between visible increments, so this sits
    /// at the manager's own default rather than the 30s it used to use.
    private static let pendingCloudStallTimeout: TimeInterval = 45
    /// The total budget for one selection's cloud wait, retries included.
    ///
    /// `pendingCloudStallTimeout` bounds a single `waitUntilLocal` call, but
    /// the transient-failure branch re-arms the whole wait, and each re-arm
    /// starts a fresh stall clock. When the ubiquitous status flaps - ready to
    /// `waitUntilLocal`, still pending to the decoder open a moment later -
    /// that cycle repeats indefinitely with the transport pinned at `.loading`
    /// and no message. This deadline is carried across every retry so the
    /// selection always resolves one way or the other.
    private static let pendingCloudRetryBudget: TimeInterval = 180
    private var isLoadingTrack = false {
        didSet {
            DatabaseSuspensionCoordinator.shared.setPlaybackActivityActive(keepsDatabaseActive)
        }
    }
    /// Set when the last load failed only because an iCloud download had not
    /// landed. The track is fine and will play shortly, so the auto-advance
    /// must not treat it as unplayable and wander off to another song.
    private var lastLoadFailureWasTransient = false
    /// Latches for the whole of an end-of-track transition.
    ///
    /// `handleTrackEnd()` used to guard on `isLoadingTrack` alone, but
    /// `loadTrack` sets that flag inside a child task, so it is still false
    /// across the first main-actor hop. Three paths reach handleTrackEnd for
    /// the same track end - the .dataPlayedBack completion handler, the 0.5s
    /// backgroundCheckTimer's node-stopped check (which never cleared
    /// isPlaying) and its position-based check - and two of them landing in
    /// that gap advanced the queue twice, skipping a song.
    private var isAdvancingTrack = false {
        didSet {
            DatabaseSuspensionCoordinator.shared.setPlaybackActivityActive(keepsDatabaseActive)
        }
    }
    /// Database access remains part of active playback while a decoder is being
    /// replaced or the queue is advancing. `isPlaying` alone deliberately goes
    /// false during cleanup, but suspending GRDB in that gap aborts path repairs,
    /// play-count writes and any other transition work.
    var keepsDatabaseActive: Bool {
        isPlaying || isLoadingTrack || isAdvancingTrack
    }
    private var currentLoadTask: Task<Bool, Never>?
    /// Whether the latest transport decision was "play" - a song was picked,
    /// Play was pressed, or Next/Previous was used while playing - as opposed
    /// to Pause or Stop.
    ///
    /// Next and Previous used to infer that from `isPlaying` alone. But a load
    /// clears `isPlaying` while it swaps decoders, so a second skip landing
    /// during the first one's load read "not playing" and parked the new song
    /// paused. Two or three quick song changes therefore stopped playback,
    /// even though nobody had pressed Pause.
    private var transportWantsPlayback = false
    private var loadGeneration: UInt64 = 0
    /// Identifies the latest user-visible transport decision. Unlike
    /// loadGeneration, this spans an entire queue walk, so a cancelled load
    /// cannot let its stale caller continue through a newly-selected queue.
    private var playbackIntentGeneration: UInt64 = 0
    /// Bumped only when the listener picks what plays: a song, album or
    /// queue row, Next or Previous. A mix still being built compares it to
    /// know whether it may still replace what is playing. The intent
    /// generation above cannot stand for that: pause, play, recovery and
    /// end-of-queue all bump it, while the queue itself also changes under
    /// restore, reshaping and bookmark migration without anyone choosing.
    private(set) var listenerChoiceGeneration: UInt64 = 0
    /// A cloud-only selection remains selected while iCloud materialises it.
    /// The generation prevents an older download from starting after the user
    /// has selected, stopped, or paused something else.
    private var pendingCloudPlaybackTask: Task<Void, Never>?
    private var pendingCloudPlaybackGeneration: UInt64 = 0
    /// Whether the pending cloud wait should start playing when its bytes
    /// land. Mutable so `pause()` can demote a wait rather than cancel it.
    private var pendingCloudPlaybackShouldAutoplay = false
    private var hasRestoredState = false
    /// The one restoration of the saved session; see ensureSavedStateRestored().
    private var savedStateRestoreTask: Task<Void, Never>?
    private var hasSetupAudioEngine = false
    /// Set when AVAudioEngine reported a configuration change at a moment we
    /// could not act on - paused, or mid-interruption. The graph then describes
    /// hardware that is gone, and `start()` answers success before stopping
    /// itself again, so the next playback attempt skips straight to rebuilding.
    /// See `processEngineConfigurationChange` and
    /// `startEngineAndScheduleSegment`.
    private var nativeGraphNeedsReconfiguration = false
    /// When we last rebuilt the graph ourselves. AVAudioEngine posts a
    /// configuration change for our own reconnects, and without this the
    /// repair re-triggers itself - see `processEngineConfigurationChange`.
    private var lastSelfInducedGraphRebuildAt: Date?
    private static let selfInducedConfigurationChangeWindow: TimeInterval = 0.5
    /// When the last stalled-SFB rebuild ran, so a rebuild that stalls again
    /// cannot spin. See `recoverStalledSFBPlayback()`.
    private var lastStalledSFBRecoveryAt: Date?
    private static let stalledSFBRecoveryCooldown: TimeInterval = 10
    private var hasSetupAudioSession = false
    private var hasSetupSiriBackgroundSession = false
    private(set) var isAudioSessionInterrupted = false
    /// True only when nothing is loaded, loading, or paused mid-track - i.e.
    /// when it is genuinely safe to hand the audio session to another app.
    var canReleaseAudioSession: Bool {
        currentTrack == nil && !isLoadingTrack && !isPlaying
    }
    private var wasPlayingBeforeInterruption = false
    /// A load or explicit Play request that reached `play()` while the session
    /// was interrupted. It may resume only when the matching `.ended` event
    /// carries `.shouldResume`; until then no engine or session is touched.
    private var playWasDeferredByInterruption = false
    /// Set when the output device disappears (headphones unplugged, Bluetooth
    /// disconnected). This survives interruption ordering and asynchronous
    /// track loads. iOS 17+ reports an unplug as an *interruption* whose .ended
    /// carries .shouldResume, while other routes report only a route change, so
    /// scoping the latch to one interruption lets either ordering resume into
    /// speaker.
    ///
    /// It is NOT scoped to an explicit playback request either, which is what
    /// it used to be. `.oldDeviceUnavailable` fires for transient flaps as well
    /// as real unplugs - a navigation prompt over Bluetooth or CarPlay drops
    /// the music route for a moment, and `currentRoute.outputs` can read *empty*
    /// mid-transition, which this reads as "fell back to speaker". Latching on
    /// that event with nothing but a user tap to release it meant one Waze
    /// instruction blocked every automatic resume for the rest of the session:
    /// not just that interruption's, but end-of-track advances and route
    /// recoveries too. See `refreshOutputDeviceAvailability()`.
    private var outputDeviceBecameUnavailable = false
    /// The bounded wait for the route to settle after an interruption ended.
    /// See `resumeWhenOutputRouteSettles()`. Never started from a route
    /// notification - only from `.ended`, once the interrupting app is done.
    private var outputRouteSettleResumeTask: Task<Void, Never>?
    private static let routeSettleResumeAttempts = 6
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    /// Coalesces widget publishes so rapid transport taps do not queue one
    /// artwork re-encode each.
    private var widgetUpdateTask: Task<Void, Never>?
    /// Orders widget writes against each other - see updateWidgetData().
    private var widgetUpdateSequence: UInt64 = 0
    /// The track whose cover is currently in the App Group container, so a
    /// play/pause of the same track skips the encode and the file write.
    private var lastWidgetArtworkTrackId: String?
    /// Held so `deinit` can remove it. Deliberately NOT in
    /// `notificationObservers`: that array is emptied and rebuilt by
    /// `setupAudioSessionNotifications()` on every media-services reset, which
    // would drop this observer and never register it again.
    ///
    /// `nonisolated(unsafe)` for the same reason that array is - `deinit` is
    /// nonisolated and cannot touch main-actor state. Only `init` writes it.
    private nonisolated(unsafe) var artworkChangedObserver: NSObjectProtocol?
    private(set) var isInBackground = false
    private var hasSetupRemoteCommands = false
    private nonisolated(unsafe) var hasSetupAudioSessionNotifications = false
    private var backgroundCheckTimer: Timer?

    // Artwork caching
    private var cachedArtwork: MPMediaItemArtwork?
    private var cachedArtworkTrackId: String?
    private var artworkLoadTask: Task<Void, Never>?
    private var artworkLoadTaskTrackId: String?
    private var cachedNowPlayingArtistTrackId: String?
    private var cachedNowPlayingArtistName: String?
    private var cachedNowPlayingAlbumTrackId: String?
    private var cachedNowPlayingAlbumName: String?

    // Security-scoped resource tracking for external files
    private var currentSecurityScopedURL: URL?
    /// Bookmark resolution can change a path-derived stable ID while an
    /// asynchronous playback operation still holds the original Track value.
    /// Keep the migration chain so those operations can distinguish the same
    /// moved track from a genuinely superseded selection.
    private var resolvedBookmarkIdentityAliases: [String: String] = [:]

    private let databaseManager = DatabaseManager.shared
    private let cloudDownloadManager = CloudDownloadManager.shared

    // Enhanced Control Center synchronization (replaces MPNowPlayingSession approach)

    // Silent keepalive used only while explicitly paused in the background.
    // System output volume is already applied by iOS; polling outputVolume and
    // mirroring it onto the mixer caused synchronous audio-session XPC calls on
    // the main thread and effectively applied volume twice.
    private var pausedSilentPlayer: AVAudioPlayer?

    enum PlaybackState {
        case stopped
        case playing
        case paused
        case loading
    }

    private override init() {
        super.init()
        sfbAudioManager.onPlaybackEnded = { [weak self] in
            Task { @MainActor [weak self] in
                await self?.handleSFBPlaybackEnded()
            }
        }
        sfbAudioManager.onPlaybackFailed = { [weak self] error in
            self?.handleSFBPlaybackFailure(error)
        }
        sfbAudioManager.onPlaybackStalled = { [weak self] in
            Task { @MainActor [weak self] in
                await self?.recoverStalledSFBPlayback()
            }
        }
        sfbAudioManager.onGaplessTrackStarted = { [weak self] url in
            self?.promoteSFBGaplessTrack(url)
        }
        // AVAudioUnitEQ cannot change its band count, so a preset with more
        // bands than the live node needs the node replaced. Only this class
        // can do that safely: it owns the engine and has to re-schedule the
        // playing track around the swap.
        eqManager.onNativeEQGraphRebuildNeeded = { [weak self] in
            self?.rebuildNativeEQGraph()
        }
        // The widget's copy of the cover is skipped for a track it already
        // holds - see updateWidgetData(). Artwork that arrives *after* that
        // decision was made has to reopen it.
        artworkChangedObserver = NotificationCenter.default.addObserver(
            forName: ArtworkManager.artworkChangedNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let stableId = note.userInfo?["trackStableId"] as? String else { return }
            // Registered on .main, so this already runs on the main thread -
            // but the closure itself is nonisolated.
            MainActor.assumeIsolated {
                self?.handleArtworkChanged(forTrack: stableId)
            }
        }
        // AVAudioEngine stops itself when the system reconfigures the audio
        // hardware (CarPlay mixing in nav prompts, sample rate changes, Siri
        // chimes). Without handling this, playback goes silent.
        // Do not use a selector here. PlayerEngine is @MainActor, so Swift adds
        // a main-executor check to its Objective-C entry thunk. AVAudioEngine
        // posts this notification on its private `engine` queue, which traps in
        // _dispatch_assert_queue_fail before a selector method can hop actors.
        //setupAudioSessionNotifications()
        setupPeriodicStateSaving()
        restoreSavedPlaybackModes()
    }