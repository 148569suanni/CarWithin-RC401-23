// SPDX-License-Identifier: AGPL-3.0-only
// The volume-channel mapping was contributed by XiAn-JackMa in CarWithin #103.
import AVFoundation
import UIKit

@MainActor
final class HandlebarBluetoothControl {
    var onControl: ((CarPlayControl) -> Void)?

    private let audio = AVAudioSession.sharedInstance()
    private var routeID: String?
    private var volumeObservation: NSKeyValueObservation?
    private var singleTapActions = false
    private var pendingVolumeTap: (up: Bool, work: DispatchWorkItem)?

    func update(volume: Bool, singleTapActions: Bool) {
        if self.singleTapActions != singleTapActions {
            pendingVolumeTap?.work.cancel()
            pendingVolumeTap = nil
            self.singleTapActions = singleTapActions
        }
        guard volume else { stop(); return }
        let outputs = audio.currentRoute.outputs
        let route = outputs.first { $0.portType == .bluetoothA2DP || $0.portType == .bluetoothHFP }
        if routeID != route?.uid {
            stop()
            routeID = route?.uid
        }
        guard routeID != nil else { return }

        if volumeObservation == nil {
            let observedRoute = routeID
            volumeObservation = audio.observe(\.outputVolume, options: [.old, .new]) { [weak self] _, change in
                guard let old = change.oldValue, let new = change.newValue, abs(new - old) > 0.004 else { return }
                DispatchQueue.main.async {
                    guard let self, self.volumeObservation != nil, self.routeID == observedRoute,
                          self.hasCurrentRoute else { return }
                    self.handleVolumeTap(up: new > old)
                }
            }
        }
    }

    func stop() {
        routeID = nil
        volumeObservation?.invalidate()
        volumeObservation = nil
        pendingVolumeTap?.work.cancel()
        pendingVolumeTap = nil
    }

    private var hasCurrentRoute: Bool {
        guard let routeID else { return false }
        return audio.currentRoute.outputs.contains { $0.uid == routeID }
    }

    private func handleVolumeTap(up: Bool) {
        if singleTapActions {
            onControl?(up ? .select : .back)
            return
        }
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

}
