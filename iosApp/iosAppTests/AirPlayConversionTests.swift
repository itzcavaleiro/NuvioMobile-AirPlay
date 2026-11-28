import AVFoundation
import XCTest
@testable import Nuvio_Enhanced

/// The MP4 → HLS conversion that carries add-on subtitles to an AirPlay TV.
final class AirPlayConversionTests: XCTestCase {
    private var video: URL!
    private var captions: URL!

    override func setUpWithError() throws {
        let bundle = Bundle(for: Self.self)
        video = try XCTUnwrap(bundle.url(forResource: "video", withExtension: "mp4"))
        captions = try XCTUnwrap(bundle.url(forResource: "captions", withExtension: "srt"))
    }

    func testConverterWritesPlaylistsSegmentsAndWebVtt() throws {
        let converter = AirPlayHlsConverter(
            source: video,
            headers: [:],
            subtitle: AirPlaySubtitle(url: captions, language: "en", name: "English")
        )
        defer { converter.close() }

        let master = String(decoding: converter.response(for: "master.m3u8").body, as: UTF8.self)
        XCTAssertTrue(master.contains("TYPE=SUBTITLES"), master)
        XCTAssertTrue(master.contains("SUBTITLES=\"subs\""), master)
        XCTAssertTrue(master.contains("avc1."), master)

        let media = String(decoding: converter.response(for: "video.m3u8").body, as: UTF8.self)
        XCTAssertTrue(media.contains("seg/0.ts"), media)
        XCTAssertTrue(media.contains("#EXT-X-ENDLIST"), media)

        let segment = converter.response(for: "seg/0.ts")
        XCTAssertEqual(segment.status, 200)
        XCTAssertGreaterThan(segment.body.count, 188)
        XCTAssertEqual(segment.body.count % 188, 0, "MPEG-TS packets are 188 bytes")
        XCTAssertEqual(segment.body.first, 0x47, "MPEG-TS sync byte")

        let vtt = String(decoding: converter.response(for: "sub/0.vtt").body, as: UTF8.self)
        XCTAssertTrue(vtt.hasPrefix("WEBVTT\nX-TIMESTAMP-MAP=MPEGTS:126000"), vtt)
        XCTAssertTrue(vtt.contains("00:00:02.000 --> 00:00:05.000\nFirst caption"), vtt)
        XCTAssertTrue(vtt.contains("café"), vtt)

        XCTAssertEqual(converter.response(for: "seg/999.ts").status, 404)
    }

    /// What the TV does: AVPlayer opens the converted stream through the relay, finds the subtitle and plays.
    func testAVPlayerPlaysConvertedStreamWithSubtitleThroughRelay() async throws {
        let converter = AirPlayHlsConverter(
            source: video,
            headers: [:],
            subtitle: AirPlaySubtitle(url: captions, language: "en", name: "English")
        )
        let relay = AirPlayRelay(source: video, headers: [:], converter: converter)
        defer { relay.stop() }
        let started = expectation(description: "relay started")
        var entry: URL?
        relay.start { url in
            entry = url
            started.fulfill()
        }
        await fulfillment(of: [started], timeout: 10)
        let url = try XCTUnwrap(entry, "relay needs a Wi-Fi address")
        XCTAssertTrue(url.absoluteString.hasSuffix("/hls/master.m3u8"), url.absoluteString)

        let item = AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.play()

        let deadline = Date().addingTimeInterval(30)
        while item.status == .unknown, Date() < deadline {
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        XCTAssertEqual(item.status, .readyToPlay, String(describing: item.error))

        let legible = try await item.asset.loadMediaSelectionGroup(for: .legible)
        XCTAssertEqual(legible?.options.count, 1)
        XCTAssertEqual(legible?.options.first?.extendedLanguageTag, "en")

        while player.currentTime().seconds < 1.0, Date() < deadline {
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        XCTAssertGreaterThanOrEqual(player.currentTime().seconds, 1.0, "the converted segments should play")
        player.pause()
    }
}
