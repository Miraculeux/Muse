import AppKit
import IOKit.hidsystem
import MediaPlayer

enum VolumeKey {
    case up, down, mute

    @MainActor static func handle(_ data: Int, on model: MuseModel) -> Bool {
        guard model.acceptsVolumeKeys else { return false }
        let key: Self
        switch Int32(truncatingIfNeeded: data >> 16) {
        case NX_KEYTYPE_SOUND_UP: key = .up
        case NX_KEYTYPE_SOUND_DOWN: key = .down
        case NX_KEYTYPE_MUTE: key = .mute
        default: return false
        }
        switch (data >> 8) & 0xff {
        case 0x0b: return true // Consume the matching key-up without changing volume twice.
        case 0x0a: break
        default: return false
        }
        let floor = MuseVolumeScale.range.lowerBound
        switch key {
        case .up: model.setVolumeDecibels(model.volume == 0 ? floor : model.volumeDecibels + 1)
        case .down: model.setVolumeDecibels(model.volumeDecibels <= floor ? -.infinity : model.volumeDecibels - 1)
        case .mute: if data & 1 == 0 { model.toggleMute() }
        }
        return true
    }
}

enum MediaKeyAction {
    case play, pause, toggle, previous, next

    @MainActor func perform(on model: MuseModel) -> MPRemoteCommandHandlerStatus {
        guard model.current != nil || !model.upcoming.isEmpty else { return .noSuchContent }
        switch self {
        case .play: if !model.playing { model.toggle() }
        case .pause: if model.playing { model.toggle() }
        case .toggle: model.toggle()
        case .previous:
            guard model.current != nil else { return .noSuchContent }
            model.previous()
        case .next: model.next()
        }
        return .success
    }
}

@MainActor
final class MediaKeys {
    private weak var model: MuseModel?
    private var volumeTap: CFMachPort?
    private var lastPermissionCheck = -Double.infinity
    private var reportedTapFailure = false
    private let info = MPNowPlayingInfoCenter.default()
    private var targets: [(MPRemoteCommand, Any)] = []
    private var lastSong: Song?
    private var wasPlaying = false
    private var lastPosition = 0.0, lastUpdate = 0.0

    init(model: MuseModel) {
        self.model = model
        let center = MPRemoteCommandCenter.shared()
        let actions: [(MPRemoteCommand, MediaKeyAction)] = [
            (center.playCommand, .play), (center.pauseCommand, .pause),
            (center.togglePlayPauseCommand, .toggle), (center.previousTrackCommand, .previous),
            (center.nextTrackCommand, .next)
        ]
        for (command, action) in actions {
            command.isEnabled = true
            targets.append((command, command.addTarget(handler: Self.handler(for: action, model: model))))
        }
        update(model)
    }

    private nonisolated static func handler(for action: MediaKeyAction, model: MuseModel)
        -> (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus {
        { [weak model] _ in
            let run: @MainActor () -> MPRemoteCommandHandlerStatus = {
                guard let model else { return .commandFailed }
                return action.perform(on: model)
            }
            if Thread.isMainThread { return MainActor.assumeIsolated { run() } }
            return DispatchQueue.main.sync { run() }
        }
    }

    func update(_ model: MuseModel) {
        let now = ProcessInfo.processInfo.systemUptime
        if model.acceptsVolumeKeys, volumeTap == nil, now - lastPermissionCheck >= 3 {
            lastPermissionCheck = now
            installVolumeTap()
        }
        guard let song = model.current else {
            if lastSong != nil { clear() }
            return
        }
        let expected = lastPosition + (wasPlaying ? now - lastUpdate : 0)
        guard song != lastSong || model.playing != wasPlaying || abs(expected - model.position) > 1 else { return }
        var metadata: [String: Any] = [
            MPMediaItemPropertyTitle: song.museTitle,
            MPMediaItemPropertyArtist: song.museArtist,
            MPMediaItemPropertyAlbumTitle: song.museAlbum,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: model.position,
            MPNowPlayingInfoPropertyPlaybackRate: model.playing ? 1.0 : 0.0
        ]
        if song.duration > 0 { metadata[MPMediaItemPropertyPlaybackDuration] = song.duration }
        info.nowPlayingInfo = metadata
        info.playbackState = model.playing ? .playing : .paused
        lastSong = song; wasPlaying = model.playing
        lastPosition = model.position; lastUpdate = now
    }

    private func clear() {
        info.playbackState = .stopped
        info.nowPlayingInfo = nil
        lastSong = nil
    }

    func requestVolumeKeys() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if AXIsProcessTrustedWithOptions(options) { installVolumeTap() }
    }

    private func installVolumeTap() {
        guard volumeTap == nil, AXIsProcessTrusted() else { return }
        let mask = CGEventMask(1) << NSEvent.EventType.systemDefined.rawValue
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                          eventsOfInterest: mask, callback: { _, type, event, context in
            MainActor.assumeIsolated {
                let keys = Unmanaged<MediaKeys>.fromOpaque(context!).takeUnretainedValue()
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    if let tap = keys.volumeTap { CGEvent.tapEnable(tap: tap, enable: true) }
                } else if let model = keys.model, model.acceptsVolumeKeys,
                          let nsEvent = NSEvent(cgEvent: event), nsEvent.type == .systemDefined,
                          nsEvent.subtype.rawValue == 8, VolumeKey.handle(nsEvent.data1, on: model) {
                    return nil
                }
                return Unmanaged.passUnretained(event)
            }
        }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            if !reportedTapFailure { model?.reportVolumeKeyFailure(); reportedTapFailure = true }
            return
        }
        volumeTap = tap
        reportedTapFailure = false
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    func stop() {
        if let volumeTap { CFMachPortInvalidate(volumeTap); self.volumeTap = nil }
        for (command, target) in targets { command.removeTarget(target) }
        targets.removeAll()
        if lastSong != nil { clear() }
    }
}
