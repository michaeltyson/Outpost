// Modified by Michael Tyson for Outpost.
import AVFoundation
import Foundation
@preconcurrency import WebRTC

nonisolated enum VoicePeerEvent: Sendable {
    case offer(String), ready, closed, failed
}

nonisolated protocol VoicePeer: AnyObject, Sendable {
    func start()
    func answer(_ sdp: String)
    func setMuted(_ muted: Bool)
    func close()
}

// All instances share one media queue so teardown always precedes the next
// attempt's use of WebRTC's process-wide audio session.
nonisolated final class CodexVoicePeer: NSObject, VoicePeer, @unchecked Sendable {
    private static let queue = DispatchQueue(label: "Outpost.CodexVoice")
    private static let factory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        let config = RTCAudioSessionConfiguration.webRTC()
        config.category = AVAudioSession.Category.playAndRecord.rawValue
        config.mode = AVAudioSession.Mode.voiceChat.rawValue
        config.categoryOptions = [.defaultToSpeaker, .allowBluetoothHFP]
        RTCAudioSessionConfiguration.setWebRTC(config)
        return RTCPeerConnectionFactory()
    }()

    private let emit: @Sendable (VoicePeerEvent) -> Void
    private var peer: RTCPeerConnection?
    private var channel: RTCDataChannel?
    private var microphone: RTCAudioTrack?
    private var offered = false
    private var connected = false
    private var sessionStarted = false
    private var ready = false
    private var closed = false

    init(emit: @escaping @Sendable (VoicePeerEvent) -> Void) {
        self.emit = emit
    }

    func start() {
        Self.queue.async { [self] in
            guard !closed, peer == nil else { return }
            let audio = RTCAudioSession.sharedInstance()
            audio.add(self)
            audio.useManualAudio = true
            audio.isAudioEnabled = false
            let config = RTCConfiguration()
            config.sdpSemantics = .unifiedPlan
            let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
            guard let connection = Self.factory.peerConnection(with: config, constraints: constraints, delegate: self)
            else { return finish(.failed) }
            peer = connection
            let track = Self.factory.audioTrack(withTrackId: "microphone")
            track.isEnabled = false
            microphone = track
            guard connection.add(track, streamIds: ["audio"]) != nil,
                  let events = connection.dataChannel(forLabel: "oai-events", configuration: RTCDataChannelConfiguration())
            else { return finish(.failed) }
            channel = events
            events.delegate = self
            connection.offer(for: constraints) { [weak self] offer, error in
                self?.enqueue { owner in
                    guard let offer, error == nil else { return owner.finish(.failed) }
                    owner.peer?.setLocalDescription(offer) { [weak owner] error in
                        owner?.enqueue { peer in
                            if error != nil { peer.finish(.failed) }
                            else { peer.publishOfferIfComplete() }
                        }
                    }
                }
            }
        }
    }

    private func enqueue(_ work: @escaping @Sendable (CodexVoicePeer) -> Void) {
        Self.queue.async { [weak self] in
            guard let self, !closed else { return }
            work(self)
        }
    }

    private func publishOfferIfComplete() {
        guard !offered, peer?.iceGatheringState == .complete, let sdp = peer?.localDescription?.sdp else { return }
        offered = true
        emit(.offer(sdp))
    }

    func answer(_ sdp: String) {
        enqueue { owner in
            owner.peer?.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: sdp)) { [weak owner] error in
                if error != nil { owner?.enqueue { $0.finish(.failed) } }
            }
        }
    }

    private func checkReady() {
        guard !ready, connected, channel?.readyState == .open, sessionStarted else { return }
        ready = true
        emit(.ready)
    }

    func setMuted(_ muted: Bool) {
        enqueue { owner in
            guard owner.ready else { return }
            RTCAudioSession.sharedInstance().isAudioEnabled = true
            owner.microphone?.isEnabled = !muted
        }
    }

    func close() {
        Self.queue.async { [self] in finish(.closed) }
    }

    private func finish(_ event: VoicePeerEvent) {
        guard !closed else { return }
        closed = true
        microphone?.isEnabled = false
        RTCAudioSession.sharedInstance().remove(self)
        RTCAudioSession.sharedInstance().isAudioEnabled = false
        channel?.delegate = nil
        channel?.close()
        peer?.delegate = nil
        peer?.close()
        channel = nil
        microphone = nil
        peer = nil
        emit(event)
    }
}

extension CodexVoicePeer: RTCDataChannelDelegate, RTCPeerConnectionDelegate {
    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        enqueue { owner in
            if owner.channel?.readyState == .closed { owner.finish(.closed) }
            else { owner.checkReady() }
        }
    }

    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        guard !buffer.isBinary, let json = try? JSONSerialization.jsonObject(with: buffer.data) as? [String: Any],
              let type = json["type"] as? String else { return }
        enqueue { owner in
            switch type {
            case "session.started":
                owner.sessionStarted = true
                owner.checkReady()
            case "session.closed": owner.finish(.closed)
            case "error": owner.finish(.failed)
            default: break
            }
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange state: RTCPeerConnectionState) {
        enqueue { owner in
            switch state {
            case .connected:
                owner.connected = true
                owner.checkReady()
            case .failed, .disconnected, .closed: owner.finish(.failed)
            default: break
            }
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange state: RTCIceGatheringState) {
        if state == .complete { enqueue { $0.publishOfferIfComplete() } }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange state: RTCIceConnectionState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange state: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
}

extension CodexVoicePeer: RTCAudioSessionDelegate {
    func audioSession(_ session: RTCAudioSession, failedToSetActive active: Bool, error: Error) {
        if active { enqueue { $0.finish(.failed) } }
    }

    func audioSession(_ session: RTCAudioSession, audioUnitStartFailedWithError error: Error) {
        enqueue { $0.finish(.failed) }
    }

    func audioSessionDidBeginInterruption(_ session: RTCAudioSession) {
        enqueue { $0.finish(.closed) }
    }

    func audioSessionDidChangeRoute(_ session: RTCAudioSession, reason: AVAudioSession.RouteChangeReason,
                                    previousRoute: AVAudioSessionRouteDescription) {
        if reason == .oldDeviceUnavailable { enqueue { $0.finish(.closed) } }
    }
}
