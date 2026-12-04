// SPDX-License-Identifier: AGPL-3.0-only
// The volume-channel mapping was contributed by XiAn-JackMa in CarWithin #103.
import AVFoundation
import MediaPlayer
import UIKit

@MainActor
final class HandlebarBluetoothControl {
    var onControl: ((CarPlayControl) -> Void)?

    private let audio = AVAudioSession.sharedInstance()
    private var routeID: String?
    private var volumeObservation: NSKeyValueObservation?
    private var remoteTargets: [(MPRemoteCommand, Any)] = []
    private var pendingVolumeTap: (up: Bool, work: DispatchWorkItem)?

    func update(volume: Bool, media: Bool) {
        let outputs = audio.currentRoute.outputs
        let route = outputs.first { $0.portType == .bluetoothA2DP || $0.portType == .bluetoothHFP }
        if routeID != route?.uid {
            stop()
            routeID = route?.uid
        }
        guard routeID != nil else { return }

        if volume, volumeObservation == nil {
            let observedRoute = routeID
            volumeObservation = audio.observe(\.outputVolume, options: [.old, .new]) { [weak self] _, change in
                guard let old = change.oldValue, let new = change.newValue, abs(new - old) > 0.004 else { return }
                DispatchQueue.main.async {
                    guard let self, self.volumeObservation != nil, self.routeID == observedRoute,
                          self.hasCurrentRoute else { return }
                    self.handleVolumeTap(up: new > old)
                }
            }
        } else if !volume {
            volumeObservation?.invalidate()
            volumeObservation = nil
            pendingVolumeTap?.work.cancel()
            pendingVolumeTap = nil
        }

        if media, remoteTargets.isEmpty {
            let center = MPRemoteCommandCenter.shared()
            install(center.previousTrackCommand, control: .knobPrevious)
            install(center.nextTrackCommand, control: .knobNext)
        } else if !media {
            removeRemoteTargets()
        }
    }

    func stop() {
        routeID = nil
        volumeObservation?.invalidate()
        volumeObservation = nil
        pendingVolumeTap?.work.cancel()
        pendingVolumeTap = nil
        removeRemoteTargets()
    }

    private var hasCurrentRoute: Bool {
        guard let routeID else { return false }
        return audio.currentRoute.outputs.contains { $0.uid == routeID }
    }

    private func handleVolumeTap(up: Bool) {
        if let previous = pendingVolumeTap {
            previous.work.cancel()
            pendingVolumeTap = nil
            if previous.up == up {
                onControl?(up ? .select : .back)
                return
            }
            onControl?(previous.up ? .knobPrevious : .knobNext)
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.hasCurrentRoute else { return }
            self.pendingVolumeTap = nil
            self.onControl?(up ? .knobPrevious : .knobNext)
        }
        pendingVolumeTap = (up, work)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.28, execute: work)
    }

    private func install(_ command: MPRemoteCommand, control: CarPlayControl) {
        let token = command.addTarget { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, !self.remoteTargets.isEmpty, self.hasCurrentRoute else { return }
                self.onControl?(control)
            }
            return .success
        }
        remoteTargets.append((command, token))
    }

    private func removeRemoteTargets() {
        for (command, token) in remoteTargets { command.removeTarget(token) }
        remoteTargets.removeAll()
    }
}
