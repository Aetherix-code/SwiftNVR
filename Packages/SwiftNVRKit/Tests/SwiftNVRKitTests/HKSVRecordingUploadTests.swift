import AVFoundation
import Foundation
import Testing
@testable import SwiftNVRKit

extension HKSVRecordingTests {
    // MARK: Uploader configuration

    @Test func uploaderConfigurationBuildsUserAgentAndValidatesInputs() throws {
        let cameraKey = hksvRecordingContentKey()
        let identity = HKSVUploaderSoftwareIdentity()
        #expect(identity.userAgent == "HKSV/3.0 SwiftNVR (SwiftNVR; Mac; 1.0)")

        // Special characters are sanitized by the shared HAPCMAFUserAgent builder.
        let custom = HKSVUploaderSoftwareIdentity(
            software: "My NVR/1.0 (beta)",
            vendor: "Acme; Inc",
            model: "Hub:2",
            firmware: "1.2.3"
        )
        #expect(custom.userAgent.hasPrefix("HKSV/3.0 My-NVR-1.0--beta-"))
        #expect(custom.userAgent.contains("(Acme Inc; Hub 2; 1.2.3)"))
        #expect(HAPCMAFUserAgent.make(software: "X", vendor: "V", model: "M", firmware: "F") == "HKSV/3.0 X (V; M; F)")

        let httpsPoint = HKSVCameraRecordingPublishingPoint(url: "https://publish.example.com/hksv/")
        let configuration = HKSVClipUploaderConfiguration(
            publishingPoint: httpsPoint,
            cameraKey: cameraKey,
            softwareIdentity: custom
        )
        #expect(configuration.userAgent == custom.userAgent)
        #expect(configuration.trustPublishingPointCertificates)
        #expect(configuration.allowsInsecureHTTP == false)
        // Construction succeeds without a custom session; the default URLSession is used.
        let uploader = try HKSVClipUploader(
            configuration: configuration,
            sessionCounter: HAPCMAFSessionCounter(startingAt: 41)
        )
        #expect(uploader.userAgent == custom.userAgent)
        #expect(uploader.contentKey == cameraKey)
        #expect(uploader.nextSessionFolder() == 42)
        #expect(uploader.nextSessionFolder() == 43)

        // HTTPS is required unless explicitly relaxed.
        let httpPoint = HKSVCameraRecordingPublishingPoint(url: "http://127.0.0.1:8080/publish/")
        #expect(throws: HAPCMAFError.invalidConfiguration("publishing point must use HTTPS")) {
            _ = try HKSVClipUploader(configuration: HKSVClipUploaderConfiguration(
                publishingPoint: httpPoint,
                cameraKey: cameraKey
            ))
        }
        let insecure = try HKSVClipUploader(configuration: HKSVClipUploaderConfiguration(
            publishingPoint: httpPoint,
            cameraKey: cameraKey,
            allowsInsecureHTTP: true
        ))
        #expect(insecure.userAgent.hasPrefix("HKSV/3.0 "))

        // Camera Key must be 32 bytes.
        #expect(throws: HAPCMAFError.invalidCameraKeyLength(16)) {
            _ = try HKSVClipUploader(configuration: HKSVClipUploaderConfiguration(
                publishingPoint: httpsPoint,
                cameraKey: HAPCMAFContentKey(cameraKey: Data(repeating: 1, count: 16), keyNumber: 1)
            ))
        }
        // Explicit User-Agent must carry the HKSV/3.0 prefix.
        #expect(throws: HAPCMAFError.invalidUserAgent) {
            _ = try HKSVClipUploader(configuration: HKSVClipUploaderConfiguration(
                publishingPoint: httpsPoint,
                cameraKey: cameraKey,
                userAgentOverride: "SwiftNVR/1.0"
            ))
        }
        // Invalid publishing point URL.
        #expect(throws: HAPCMAFError.invalidConfiguration("invalid publishing point URL: not a url")) {
            _ = try HKSVClipUploader(configuration: HKSVClipUploaderConfiguration(
                publishingPoint: HKSVCameraRecordingPublishingPoint(url: "not a url"),
                cameraKey: cameraKey
            ))
        }
        // Explicit User-Agent override is used verbatim when valid.
        let override = try HKSVClipUploader(configuration: HKSVClipUploaderConfiguration(
            publishingPoint: httpsPoint,
            cameraKey: cameraKey,
            userAgentOverride: "HKSV/3.0 CustomCam-2.0 (Vendor; Model; 9.9)"
        ))
        #expect(override.userAgent == "HKSV/3.0 CustomCam-2.0 (Vendor; Model; 9.9)")
    }

    // MARK: Loopback upload + sealing + Buffer Upload Command

    @Test func pipelineUploadsSealedClipAndHandlesBufferUploadCommands() async throws {
        let server = HKSVRecordingLoopbackHTTPServer()
        let port = try await server.start { _ in 201 }
        defer { server.stop() }

        let cameraKey = hksvRecordingContentKey()
        let derivedKey = try cameraKey.deriveContentKey()
        let uploader = try HKSVClipUploader(
            configuration: HKSVClipUploaderConfiguration(
                publishingPoint: HKSVCameraRecordingPublishingPoint(url: "http://127.0.0.1:\(port)/publish/"),
                cameraKey: cameraKey,
                softwareIdentity: HKSVUploaderSoftwareIdentity(software: "SwiftNVR", vendor: "SwiftNVR", model: "Test Mac", firmware: "2.0"),
                maximumRetries: 1,
                retryDelay: .zero,
                allowsInsecureHTTP: true
            ),
            sessionCounter: HAPCMAFSessionCounter(startingAt: 0),
            urlSession: URLSession(configuration: .ephemeral)
        )
        let expectedUserAgent = "HKSV/3.0 SwiftNVR (SwiftNVR; Test Mac; 2.0)"
        #expect(uploader.userAgent == expectedUserAgent)

        let pipeline = try hksvRecordingMakePipeline(configuration: HKSVRecordingConfiguration(
            videoWidth: 320,
            videoHeight: 180,
            videoBitRate: 250_000,
            audioBitRate: 24_000,
            retainDuration: 10.0,
            segmentDuration: 4.0
        ))
        let base = hksvRecordingBaseDate
        try await hksvRecordingFeedSynthetic(pipeline, seconds: 6.0, sourceWidth: 640, sourceHeight: 360)
        await pipeline.stop()

        // MARK: Explicit Date-range upload: window [1.0, 5.0) -> keyframe at 0.0, origin = 0.0.
        let uploadResult = try await pipeline.uploadClip(
            from: base.addingTimeInterval(1.0),
            to: base.addingTimeInterval(5.0),
            using: uploader,
            sensorUUID: UUID(uuidString: "A1B2C3D4-E5F6-4A1B-8C2D-3E4F50617283"),
            validate: true
        )
        #expect(uploadResult.sessionFolder == 1)
        let clip = uploadResult.clip
        #expect(clip.sessionFolder == 1)
        #expect(uploadResult.build.startDate == base)
        #expect(uploadResult.build.videoSegmentCount == 2) // 4 s + 1 s partial (frames 0..<150)
        #expect(uploadResult.build.audioSegmentCount == 1) // 4 s of audio (packets 1.0..4.98)
        #expect(clip.tracks.map(\.name) == ["high", "audio1"])

        // Multivariant playlist is uploaded first and carries the sealed start date.
        let requests = server.requests()
        let expectedRequestCount = 1 + 5 + 4 // multivariant + video (2 playlists, init, 2 segments) + audio (2 playlists, init, 1 segment)
        #expect(requests.count == expectedRequestCount)
        let firstRequest = try #require(requests.first)
        #expect(firstRequest.method == "PUT")
        #expect(firstRequest.path == "/publish/session_1/index.m3u8")
        #expect(firstRequest.headers["content-type"] == "application/vnd.apple.mpegurl")
        #expect(firstRequest.headers["user-agent"] == expectedUserAgent)
        #expect(firstRequest.body == Data(clip.multivariantPlaylist.utf8))
        let sealedDate = try hksvRecordingOpenSealedDate(
            playlist: String(decoding: firstRequest.body, as: UTF8.self),
            contentKey: cameraKey
        )
        #expect(sealedDate == "2027-01-15T08:00:00.000Z")

        // Every request is an authenticated PUT with the required User-Agent.
        for request in requests {
            #expect(request.method == "PUT")
            #expect(request.headers["user-agent"] == expectedUserAgent)
        }

        // Per track: opening playlist, sealed init, sealed segments, closing playlist.
        let videoTrack = clip.tracks[0]
        let audioTrack = clip.tracks[1]
        var allIVs: [Data] = []
        for track in clip.tracks {
            let prefix = "/publish/session_1/\(track.name)/"
            let trackRequests = requests.filter { $0.path.hasPrefix(prefix) }
            #expect(trackRequests.count == 2 + 1 + track.segments.count, "unexpected objects for \(track.name)")

            let playlists = trackRequests.filter { $0.path == "\(prefix)index.m3u8" }
            #expect(playlists.count == 2)
            let opening = try #require(playlists.first)
            let closing = try #require(playlists.last)
            #expect(opening.headers["content-type"] == "application/vnd.apple.mpegurl")
            #expect(closing.headers["content-type"] == "application/vnd.apple.mpegurl")
            let openingText = String(decoding: opening.body, as: UTF8.self)
            #expect(openingText == HAPCMAFPlaylistBuilder.mediaPlaylist(HAPCMAFMediaPlaylist(
                trackName: track.name,
                targetDuration: clip.targetDuration,
                mediaSequence: 1001,
                contentKey: cameraKey,
                initializationSegmentIsSealed: true,
                segments: [],
                closing: false
            )))
            #expect(!openingText.contains("#EXTINF"))
            #expect(openingText.contains("#EXT-X-KEY:METHOD=AES-256-GCM,URI=\"hksv3:\(cameraKey.keyIdentifierHex).key\"\n#EXT-X-MAP:URI=\"\(track.name).init\"\n"))
            let closingText = String(decoding: closing.body, as: UTF8.self)
            #expect(closingText == HAPCMAFPlaylistBuilder.mediaPlaylist(HAPCMAFMediaPlaylist(
                trackName: track.name,
                targetDuration: clip.targetDuration,
                mediaSequence: 1001,
                contentKey: cameraKey,
                initializationSegmentIsSealed: true,
                segments: track.segments,
                closing: true
            )))
            #expect(closingText.contains("#EXT-X-ENDLIST\n"))
            let expectedSegmentLines = track.segments.map { segment in
                String(format: "#EXTINF:%.6f,\nsegment_%llu.m4s", segment.duration, segment.sequence)
            }
            for line in expectedSegmentLines {
                #expect(closingText.contains(line), "closing playlist missing \(line)")
            }

            // Sealed initialization segment opens to the plaintext fMP4 init.
            let initRequest = try #require(trackRequests.first { $0.path == "\(prefix)\(track.name).init" })
            #expect(initRequest.headers["content-type"] == "video/mp4")
            #expect(initRequest.body.count == 16 + track.initializationSegment.count + 16)
            #expect(try HAPCMAFSealer.open(initRequest.body, contentKey: derivedKey) == track.initializationSegment)
            allIVs.append(Data(initRequest.body.prefix(16)))

            // Sealed media segments open to the fMP4 segment bytes.
            for segment in track.segments {
                let sequence = segment.sequence
                let segmentRequest = try #require(trackRequests.first { $0.path == "\(prefix)segment_\(sequence).m4s" })
                #expect(segmentRequest.headers["content-type"] == "video/iso.segment")
                let plaintext = try #require(segment.data)
                #expect(segmentRequest.body.count == 16 + plaintext.count + 16)
                #expect(try HAPCMAFSealer.open(segmentRequest.body, contentKey: derivedKey) == plaintext)
                // Sealed payload is ciphertext, not the plaintext segment.
                #expect(segmentRequest.body != plaintext)
                allIVs.append(Data(segmentRequest.body.prefix(16)))
                // The decrypted bytes are a CMAF segment (styp + moof + mdat).
                let decrypted = try HAPCMAFSealer.open(segmentRequest.body, contentKey: derivedKey)
                #expect(HKSVFMP4.parseBoxes(in: decrypted).map(\.type) == ["styp", "moof", "mdat"])
            }
        }
        // Fresh IV for every sealed object.
        #expect(Set(allIVs).count == allIVs.count)
        #expect(allIVs.count == 2 + videoTrack.segments.count + audioTrack.segments.count)

        // Reassembling the uploaded (opened) objects yields files AVFoundation reads.
        for track in clip.tracks {
            let reassembled = try await HKSVClipValidator.validateTrack(HAPCMAFTrack(
                name: track.name,
                kind: track.kind,
                initializationSegment: try HAPCMAFSealer.open(
                    try #require(requests.first { $0.path == "/publish/session_1/\(track.name)/\(track.name).init" }).body,
                    contentKey: derivedKey
                ),
                segments: try track.segments.map { segment in
                    let path = "/publish/session_1/\(track.name)/segment_\(segment.sequence).m4s"
                    let request = try #require(requests.first { $0.path == path })
                    let opened = try HAPCMAFSealer.open(request.body, contentKey: derivedKey)
                    return HAPCMAFMediaSegment(sequence: segment.sequence, duration: segment.duration, data: opened)
                }
            ))
            #expect(reassembled.sampleCount > 0)
            #expect(reassembled.presentationTimesMonotonic)
        }

        // MARK: Buffer Upload Command: Start -> Stop(finalize)
        let sessionID: UInt64 = 42
        let startCommand = HKSVBufferUploadCommand(
            sessionID: sessionID,
            command: .start,
            start: HKSVFMP4.ntpTimestamp(from: base.addingTimeInterval(2.0))
        )
        let startResult = try await pipeline.handleBufferUploadCommand(startCommand, uploader: uploader)
        #expect(startResult == nil)
        #expect(server.requests().count == requests.count) // nothing uploaded on Start

        let stopCommand = HKSVBufferUploadCommand(
            sessionID: sessionID,
            command: .stop,
            stop: HKSVFMP4.ntpTimestamp(from: base.addingTimeInterval(4.0)),
            stopAction: .finalize
        )
        let finalized = try #require(try await pipeline.handleBufferUploadCommand(stopCommand, uploader: uploader))
        #expect(finalized.sessionFolder == 2)
        #expect(finalized.clip.sessionFolder == 2)
        // Window [2.0, 4.0): keyframe at 2.0 -> 60 frames (2 s), 100 audio packets.
        #expect(finalized.build.startDate == base.addingTimeInterval(2.0))
        #expect(finalized.build.videoSegmentDurations.count == 1)
        #expect(abs(finalized.build.videoSegmentDurations[0] - 2.0) < 0.05)
        #expect(abs(finalized.build.audioSegmentDurations[0] - 2.0) < 0.05)
        let finalizedValidation = try #require(finalized.build.validation)
        #expect(finalizedValidation.video?.sampleCount == 60)
        #expect(abs((finalizedValidation.video?.firstPresentationTime ?? -1)) < 0.002)
        #expect(abs((finalizedValidation.video?.endPresentationTime ?? 0) - 2.0) < 0.02)
        let session2Requests = server.requests().filter { $0.path.hasPrefix("/publish/session_2/") }
        #expect(session2Requests.count == 1 + 4 + 4)
        #expect(session2Requests.first?.path == "/publish/session_2/index.m3u8")
        // The video track has two segments? No: 2 s fits in one partial segment; audio one too.
        #expect(finalized.clip.tracks[0].segments.count == 1)
        #expect(finalized.clip.tracks[1].segments.count == 1)

        // Finalize ended the session: a further Stop for the same session has no start.
        let lateStop = HKSVBufferUploadCommand(
            sessionID: sessionID,
            command: .stop,
            stop: HKSVFMP4.ntpTimestamp(from: base.addingTimeInterval(5.0)),
            stopAction: .finalize
        )
        await #expect(throws: HKSVRecordingPipelineError.missingWindowStart) {
            _ = try await pipeline.handleBufferUploadCommand(lateStop, uploader: uploader)
        }

        // MARK: Start -> Stop(pause) -> Stop(finalize) reuses the registered start.
        let pauseSession: UInt64 = 43
        _ = try await pipeline.handleBufferUploadCommand(
            HKSVBufferUploadCommand(
                sessionID: pauseSession,
                command: .start,
                start: HKSVFMP4.ntpTimestamp(from: base.addingTimeInterval(1.0))
            ),
            uploader: uploader
        )
        let paused = try #require(try await pipeline.handleBufferUploadCommand(
            HKSVBufferUploadCommand(
                sessionID: pauseSession,
                command: .stop,
                stop: HKSVFMP4.ntpTimestamp(from: base.addingTimeInterval(3.0)),
                stopAction: .pause
            ),
            uploader: uploader
        ))
        #expect(paused.sessionFolder == 3)
        // Window [1.0, 3.0): keyframe at 0.0 -> 3 s of video, 2 s of audio.
        #expect(paused.build.startDate == base)
        #expect(abs(paused.build.videoSegmentDurations.reduce(0, +) - 3.0) < 0.05)
        #expect(abs(paused.build.audioSegmentDurations.reduce(0, +) - 2.0) < 0.05)

        let resumed = try #require(try await pipeline.handleBufferUploadCommand(
            HKSVBufferUploadCommand(
                sessionID: pauseSession,
                command: .stop,
                stop: HKSVFMP4.ntpTimestamp(from: base.addingTimeInterval(4.0)),
                stopAction: .finalize
            ),
            uploader: uploader
        ))
        #expect(resumed.sessionFolder == 4)
        // Window [1.0, 4.0): 4 s of video from keyframe 0.0, 3 s of audio.
        #expect(resumed.build.startDate == base)
        #expect(abs(resumed.build.videoSegmentDurations.reduce(0, +) - 4.0) < 0.05)
        #expect(abs(resumed.build.audioSegmentDurations.reduce(0, +) - 3.0) < 0.05)

        // The pause did not clear the session; finalize did.
        await #expect(throws: HKSVRecordingPipelineError.missingWindowStart) {
            _ = try await pipeline.resolveWindow(for: HKSVBufferUploadCommand(
                sessionID: pauseSession,
                command: .stop,
                stop: HKSVFMP4.ntpTimestamp(from: base.addingTimeInterval(5.0)),
                stopAction: .finalize
            ))
        }

        // MARK: StartAndStop one-shot command.
        let oneShot = try #require(try await pipeline.handleBufferUploadCommand(
            HKSVBufferUploadCommand(
                sessionID: 44,
                command: .startAndStop,
                start: HKSVFMP4.ntpTimestamp(from: base.addingTimeInterval(3.0)),
                stop: HKSVFMP4.ntpTimestamp(from: base.addingTimeInterval(5.0))
            ),
            uploader: uploader
        ))
        #expect(oneShot.sessionFolder == 5)
        // Keyframe at 2.0 precedes the requested start 3.0, so the clip starts at 2.0.
        #expect(oneShot.build.startDate == base.addingTimeInterval(2.0))
        #expect(abs(oneShot.build.videoSegmentDurations.reduce(0, +) - 3.0) < 0.05)
        #expect(abs(oneShot.build.audioSegmentDurations.reduce(0, +) - 2.0) < 0.05)
        let session5Requests = server.requests().filter { $0.path.hasPrefix("/publish/session_5/") }
        #expect(session5Requests.count == 1 + 4 + 4)

        // StartAndStop without Stop uses `now`.
        let now = base.addingTimeInterval(5.5)
        let window = try await pipeline.resolveWindow(
            for: HKSVBufferUploadCommand(
                sessionID: 45,
                command: .startAndStop,
                start: HKSVFMP4.ntpTimestamp(from: base.addingTimeInterval(4.5))
            ),
            now: now
        )
        #expect(abs(window.end.timeIntervalSince(now)) < 0.001)
        #expect(abs(window.start.timeIntervalSince(base.addingTimeInterval(4.5))) < 0.001)

        // Finalize without a Stop timestamp ends at `now`; Start alone has no stop window.
        _ = await pipeline.registerBufferUploadStart(sessionID: 46, start: base.addingTimeInterval(1.0))
        let finalizeNow = try await pipeline.resolveWindow(
            for: HKSVBufferUploadCommand(sessionID: 46, command: .stop, stopAction: .finalize),
            now: base.addingTimeInterval(4.0)
        )
        #expect(abs(finalizeNow.start.timeIntervalSince(base.addingTimeInterval(1.0))) < 0.001)
        #expect(abs(finalizeNow.end.timeIntervalSince(base.addingTimeInterval(4.0))) < 0.001)
        await #expect(throws: HKSVRecordingPipelineError.missingWindowStop) {
            _ = try await pipeline.resolveWindow(for: HKSVBufferUploadCommand(sessionID: 46, command: .start))
        }
        await #expect(throws: HKSVRecordingPipelineError.missingWindowStart) {
            _ = try await pipeline.resolveWindow(for: HKSVBufferUploadCommand(sessionID: 47, command: .stop, stopAction: .finalize))
        }
        // Start commands register the session when `handleBufferUploadCommand` is used.
        let registered = try await pipeline.handleBufferUploadCommand(
            HKSVBufferUploadCommand(
                sessionID: 48,
                command: .start,
                start: HKSVFMP4.ntpTimestamp(from: base.addingTimeInterval(0.5))
            ),
            uploader: uploader
        )
        #expect(registered == nil)
        let registeredWindow = try await pipeline.resolveWindow(for: HKSVBufferUploadCommand(
            sessionID: 48,
            command: .stop,
            stop: HKSVFMP4.ntpTimestamp(from: base.addingTimeInterval(1.5)),
            stopAction: .finalize
        ))
        #expect(abs(registeredWindow.start.timeIntervalSince(base.addingTimeInterval(0.5))) < 0.001)
        #expect(abs(registeredWindow.end.timeIntervalSince(base.addingTimeInterval(1.5))) < 0.001)
    }
}
