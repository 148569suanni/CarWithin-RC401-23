// SPDX-License-Identifier: AGPL-3.0-only
// The volume-channel mapping was contributed by XiAn-JackMa in CarWithin #103.
import AVFoundation
import MediaPlayer
import UIKit

@MainActor
final class HandlebarBluetoothControl {
    enum Mapping: Int, CaseIterable {
        case navigation, confirmBack, siriBack

        var title: String {
            switch self {
            case .navigation: CWL("单击上下／双击确认返回")
            case .confirmBack: CWL("单击确认／返回")
            case .siriBack: CWL("单击 Siri／返回")
            }
        }
    }

    var onControl: ((CarPlayControl) -> Void)?
    var onLog: ((String) -> Void)?

    private struct VolumeWrite {
        let id = UUID()
        let from: Float
        let target: Float

        func matches(from old: Float, to new: Float) -> Bool {
            (target > from) == (new > old) && abs(new - target) < 0.022
        }
    }

    private let audio = AVAudioSession.sharedInstance()
    private var routeID: String?
    private var observationID = UUID()
    private var volumeView: MPVolumeView?
    private var anchor: Float?
    private var volumeWrite: VolumeWrite?
    private let boundaryStep: Float = 0.125
    private var volumeObservation: NSKeyValueObservation?
    private var mapping: Mapping = .navigation
    private var pendingVolumeTap: (up: Bool, work: DispatchWorkItem)?

    func update(volume: Bool, mapping: Mapping, restoreVolume: Bool, host: UIView) {
        if self.mapping != mapping {
            pendingVolumeTap?.work.cancel()
            pendingVolumeTap = nil
            self.mapping = mapping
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
            let observationID = UUID()
            self.observationID = observationID
            volumeObservation = audio.observe(\.outputVolume, options: [.old, .new]) { [weak self] _, change in
                guard let old = change.oldValue, let new = change.newValue, abs(new - old) > 0.004 else { return }
                DispatchQueue.main.async {
                    guard let self, self.observationID == observationID, self.hasCurrentRoute else { return }
                    self.volumeChanged(from: old, to: new)
                }
            }
        }
        guard restoreVolume else {
            clearVolumeRestore()
            return
        }
        if volumeView == nil {
            let view = MPVolumeView(frame: CGRect(x: -300, y: -300, width: 120, height: 30))
            view.showsRouteButton = false
            view.isUserInteractionEnabled = false
            view.accessibilityElementsHidden = true
            host.addSubview(view)
            volumeView = view
        }
        if anchor == nil {
            let current = audio.outputVolume
            anchor = interiorVolume(current)
            if let anchor, anchor != current { restore(to: anchor) }
        }
    }

    func stop() {
        routeID = nil
        observationID = UUID()
        clearVolumeRestore()
        volumeObservation?.invalidate()
        volumeObservation = nil
        pendingVolumeTap?.work.cancel()
        pendingVolumeTap = nil
    }

    private var hasCurrentRoute: Bool {
        guard let routeID else { return false }
        return audio.currentRoute.outputs.contains { $0.uid == routeID }
    }

    private func clearVolumeRestore() {
        anchor = nil
        volumeWrite = nil
        volumeView?.removeFromSuperview()
        volumeView = nil
    }

    private func interiorVolume(_ value: Float) -> Float {
        if value <= 0.004 { return boundaryStep }
        if value >= 0.996 { return 1 - boundaryStep }
        return value
    }

    private func volumeChanged(from old: Float, to new: Float) {
        if let write = volumeWrite, write.matches(from: old, to: new) {
            anchor = new
            volumeWrite = nil
            return
        }
        if let anchor { restore(to: anchor) }
        handleVolumeTap(up: new > old)
    }

    private func restore(to target: Float) {
        let current = audio.outputVolume
        guard abs(current - target) > 0.004 else { return }
        let write = VolumeWrite(from: current, target: target)
        volumeWrite = write
        if !tds_set_system_volume(target) {
            writeThroughVolumeView(target)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) { [weak self] in
            guard let self, self.hasCurrentRoute, self.volumeWrite?.id == write.id else { return }
            if abs(self.audio.outputVolume - target) >= 0.022 {
                self.writeThroughVolumeView(target)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.24) { [weak self] in
                guard let self, self.volumeWrite?.id == write.id else { return }
                self.volumeWrite = nil
                if abs(self.audio.outputVolume - target) >= 0.022 {
                    self.onLog?("车把音量键：系统未应用音量拨回")
                }
            }
        }
    }

    private func writeThroughVolumeView(_ target: Float) {
        guard let volumeView, let slider = findSlider(in: volumeView) else { return }
        slider.setValue(target, animated: false)
        slider.sendActions(for: .touchUpInside)
    }

    private func findSlider(in view: UIView) -> UISlider? {
        (view as? UISlider) ?? view.subviews.lazy.compactMap { self.findSlider(in: $0) }.first
    }

    private func handleVolumeTap(up: Bool) {
        switch mapping {
        case .confirmBack:
            onControl?(up ? .select : .back)
            return
        case .siriBack:
            onControl?(up ? .siri : .back)
            return
        case .navigation:
            break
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
