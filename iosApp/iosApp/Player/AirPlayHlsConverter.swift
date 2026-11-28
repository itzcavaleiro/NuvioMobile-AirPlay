import ComposeApp
import Foundation
import Libavcodec
import Libavformat
import Libavutil

/// A subtitle file an add-on provided, to show on the AirPlay TV.
struct AirPlaySubtitle: Equatable {
    let url: URL
    let language: String
    let name: String
}

/// Turns a progressive MP4 (H.264 video, AAC/AC-3/E-AC-3 audio) into an HLS stream the AirPlay TV can play,
/// with an add-on subtitle as a WebVTT rendition. AirPlay TVs only take subtitles that are part of an HLS
/// stream, and a plain MP4 cannot be listed in an HLS playlist, so the file is cut into MPEG-TS segments.
///
/// Nothing is re-encoded: the segments carry the original packets, cut at video keyframes, so the work is
/// reading and repackaging. Segments are made when the TV asks for them, one at a time, by seeking in the
/// source over HTTP.
final class AirPlayHlsConverter {
    struct Response {
        let status: Int
        let contentType: String
        let body: Data
    }

    private struct Segment {
        let startTs: Int64
        /// Exclusive; nil for the last segment, which runs to the end of the file.
        let endTs: Int64?
        let startSeconds: Double
        let duration: Double
    }

    private struct Cue {
        let start: Double
        let end: Double
        let text: String
    }

    private let source: URL
    private let headers: [String: String]
    private let subtitle: AirPlaySubtitle?
    private let lock = NSLock()
    private let abortFlag = ConverterAbortFlag()

    private var input: UnsafeMutablePointer<AVFormatContext>?
    private var videoIndex: Int32 = -1
    private var audioIndex: Int32 = -1
    private var segments: [Segment] = []
    private var cues: [Cue] = []
    private var masterPlaylist = ""
    private var didPrepare = false
    private var isPrepared = false

    private static let targetSegmentSeconds = 6.0
    /// Added to every timestamp so none is negative; the WebVTT files map their time zero to it.
    private static let timestampOffset90k: Int64 = 126_000
    private static let noPts = Int64.min
    private static let ioTimeoutMicroseconds = "15000000"

    /// Whether mpv's view of the stream is one this converter handles.
    static func canConvert(fileFormat: String, videoCodec: String, audioCodec: String) -> Bool {
        let format = fileFormat.lowercased()
        guard format.contains("mp4") || format.contains("mov") else { return false }
        guard videoCodec.lowercased() == "h264" else { return false }
        return audioCodec.isEmpty || ["aac", "ac3", "eac3"].contains(audioCodec.lowercased())
    }

    init(source: URL, headers: [String: String], subtitle: AirPlaySubtitle?) {
        self.source = source
        self.headers = headers
        self.subtitle = subtitle
    }

    deinit {
        closeInput()
    }

    func close() {
        abortFlag.set()
        lock.lock()
        closeInput()
        lock.unlock()
    }

    /// Answers a relay path below `hls/`: `master.m3u8`, `video.m3u8`, `seg/<n>.ts`, `sub.m3u8`, `sub/<n>.vtt`.
    /// Blocks while it reads the source; call it off the relay's queue.
    func response(for path: String) -> Response {
        lock.lock()
        defer { lock.unlock() }
        guard prepareIfNeeded() else { return Response(status: 502, contentType: "text/plain", body: Data()) }

        let playlistType = "application/vnd.apple.mpegurl"
        switch path {
        case "master.m3u8":
            return Response(status: 200, contentType: playlistType, body: Data(masterPlaylist.utf8))
        case "video.m3u8":
            return Response(status: 200, contentType: playlistType, body: Data(mediaPlaylist(uri: { "seg/\($0).ts" }).utf8))
        case "sub.m3u8" where subtitle != nil:
            return Response(status: 200, contentType: playlistType, body: Data(mediaPlaylist(uri: { "sub/\($0).vtt" }).utf8))
        default:
            break
        }
        if let index = Self.index(in: path, prefix: "seg/", suffix: ".ts"), segments.indices.contains(index) {
            guard let data = makeSegment(index) else { return Response(status: 502, contentType: "text/plain", body: Data()) }
            return Response(status: 200, contentType: "video/mp2t", body: data)
        }
        if subtitle != nil, let index = Self.index(in: path, prefix: "sub/", suffix: ".vtt"), segments.indices.contains(index) {
            return Response(status: 200, contentType: "text/vtt", body: Data(webVtt(forSegment: index).utf8))
        }
        return Response(status: 404, contentType: "text/plain", body: Data())
    }

    // MARK: Preparing

    private func prepareIfNeeded() -> Bool {
        if didPrepare { return isPrepared }
        didPrepare = true
        isPrepared = prepare()
        return isPrepared
    }

    private func prepare() -> Bool {
        guard let context = openInput() else { return false }
        input = context
        if avformat_find_stream_info(context, nil) < 0 {
            log("could not read the stream's tracks")
            return false
        }
        videoIndex = av_find_best_stream(context, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        guard videoIndex >= 0, let video = context.pointee.streams[Int(videoIndex)],
              video.pointee.codecpar.pointee.codec_id == AV_CODEC_ID_H264 else {
            log("no H.264 video track")
            return false
        }
        let audio = av_find_best_stream(context, AVMEDIA_TYPE_AUDIO, -1, videoIndex, nil, 0)
        if audio >= 0, let stream = context.pointee.streams[Int(audio)] {
            let codec = stream.pointee.codecpar.pointee.codec_id
            if codec == AV_CODEC_ID_AAC || codec == AV_CODEC_ID_AC3 || codec == AV_CODEC_ID_EAC3 {
                audioIndex = audio
            }
        }
        for index in 0..<Int(context.pointee.nb_streams) where Int32(index) != videoIndex && Int32(index) != audioIndex {
            context.pointee.streams[index]?.pointee.discard = AVDISCARD_ALL
        }

        segments = buildSegments(video: video, context: context)
        guard !segments.isEmpty else {
            log("the video has no keyframe index to cut segments at")
            return false
        }
        if let subtitle { cues = Self.loadCues(from: subtitle.url) }
        masterPlaylist = makeMasterPlaylist(video: video, context: context)
        log("ready: \(segments.count) segments, audio=\(audioIndex >= 0), subtitle cues=\(cues.count)")
        return true
    }

    private func openInput() -> UnsafeMutablePointer<AVFormatContext>? {
        guard let context = avformat_alloc_context() else { return nil }
        context.pointee.interrupt_callback.callback = { opaque in
            guard let opaque else { return 0 }
            return Unmanaged<ConverterAbortFlag>.fromOpaque(opaque).takeUnretainedValue().isSet ? 1 : 0
        }
        context.pointee.interrupt_callback.opaque = Unmanaged.passUnretained(abortFlag).toOpaque()

        var options: OpaquePointer?
        defer { av_dict_free(&options) }
        _ = av_dict_set(&options, "rw_timeout", Self.ioTimeoutMicroseconds, 0)
        _ = av_dict_set(&options, "reconnect", "1", 0)
        _ = av_dict_set(&options, "reconnect_delay_max", "4", 0)
        var headerLines = ""
        for (name, value) in headers {
            if name.caseInsensitiveCompare("User-Agent") == .orderedSame {
                _ = av_dict_set(&options, "user_agent", value, 0)
            } else {
                headerLines += "\(name): \(value)\r\n"
            }
        }
        if !headerLines.isEmpty { _ = av_dict_set(&options, "headers", headerLines, 0) }

        var pointer: UnsafeMutablePointer<AVFormatContext>? = context
        let path = source.isFileURL ? source.path : source.absoluteString
        let result = avformat_open_input(&pointer, path, nil, &options)
        guard result >= 0 else {
            log("could not open the stream: \(Self.describe(result))")
            return nil
        }
        return pointer
    }

    private func closeInput() {
        if input != nil { avformat_close_input(&input) }
    }

    /// Segments of about six seconds, each starting on a video keyframe from the file's index.
    private func buildSegments(video: UnsafeMutablePointer<AVStream>, context: UnsafeMutablePointer<AVFormatContext>) -> [Segment] {
        let timeBase = video.pointee.time_base
        var keyframes: [Int64] = []
        let count = avformat_index_get_entries_count(video)
        keyframes.reserveCapacity(Int(count) / 24)
        for index in 0..<count {
            guard let entry = avformat_index_get_entry(video, index) else { continue }
            if entry.pointee.flags & AVINDEX_KEYFRAME != 0 { keyframes.append(entry.pointee.timestamp) }
        }
        guard let first = keyframes.first else { return [] }

        let total: Double = {
            if video.pointee.duration > 0 { return Self.seconds(video.pointee.duration, timeBase) }
            return context.pointee.duration > 0 ? Double(context.pointee.duration) / Double(AV_TIME_BASE) : 0
        }()
        var result: [Segment] = []
        var start = first
        for keyframe in keyframes.dropFirst() {
            let length = Self.seconds(keyframe - start, timeBase)
            guard length >= Self.targetSegmentSeconds else { continue }
            result.append(Segment(startTs: start, endTs: keyframe, startSeconds: Self.seconds(start, timeBase), duration: length))
            start = keyframe
        }
        let startSeconds = Self.seconds(start, timeBase)
        result.append(Segment(startTs: start, endTs: nil, startSeconds: startSeconds, duration: max(total - startSeconds, 0.5)))
        return result
    }

    // MARK: Playlists

    private func makeMasterPlaylist(video: UnsafeMutablePointer<AVStream>, context: UnsafeMutablePointer<AVFormatContext>) -> String {
        let parameters = video.pointee.codecpar.pointee
        var codecs = [Self.avcCodecString(video.pointee.codecpar)]
        if audioIndex >= 0, let audio = context.pointee.streams[Int(audioIndex)] {
            switch audio.pointee.codecpar.pointee.codec_id {
            case AV_CODEC_ID_AC3: codecs.append("ac-3")
            case AV_CODEC_ID_EAC3: codecs.append("ec-3")
            default: codecs.append("mp4a.40.2")
            }
        }
        let bitRate = context.pointee.bit_rate > 0 ? context.pointee.bit_rate : 8_000_000
        var lines = ["#EXTM3U", "#EXT-X-VERSION:6", "#EXT-X-INDEPENDENT-SEGMENTS"]
        var streamInfo = "#EXT-X-STREAM-INF:BANDWIDTH=\(bitRate),CODECS=\"\(codecs.joined(separator: ","))\""
        if parameters.width > 0, parameters.height > 0 {
            streamInfo += ",RESOLUTION=\(parameters.width)x\(parameters.height)"
        }
        if let subtitle {
            let language = subtitle.language.isEmpty ? "und" : subtitle.language
            lines.append(
                "#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"subs\",NAME=\"\(Self.quoted(subtitle.name))\"," +
                    "LANGUAGE=\"\(Self.quoted(language))\",DEFAULT=YES,AUTOSELECT=YES,FORCED=NO,URI=\"sub.m3u8\""
            )
            streamInfo += ",SUBTITLES=\"subs\""
        }
        lines.append(streamInfo)
        lines.append("video.m3u8")
        return lines.joined(separator: "\n") + "\n"
    }

    /// The video and the subtitle playlists share the segment list, so the WebVTT files line up with the video.
    private func mediaPlaylist(uri: (Int) -> String) -> String {
        let target = Int((segments.map(\.duration).max() ?? Self.targetSegmentSeconds).rounded(.up))
        var lines = [
            "#EXTM3U", "#EXT-X-VERSION:6", "#EXT-X-TARGETDURATION:\(target)",
            "#EXT-X-MEDIA-SEQUENCE:0", "#EXT-X-PLAYLIST-TYPE:VOD",
        ]
        for (index, segment) in segments.enumerated() {
            lines.append(String(format: "#EXTINF:%.3f,", segment.duration))
            lines.append(uri(index))
        }
        lines.append("#EXT-X-ENDLIST")
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: Segments

    /// One MPEG-TS segment: the packets between two keyframes, with the audio in the same time span.
    private func makeSegment(_ index: Int) -> Data? {
        guard let input, let video = input.pointee.streams[Int(videoIndex)] else { return nil }
        let segment = segments[index]
        let endSeconds = segment.endTs.map { Self.seconds($0, video.pointee.time_base) } ?? .infinity

        let seekResult = av_seek_frame(input, videoIndex, segment.startTs, AVSEEK_FLAG_BACKWARD)
        guard seekResult >= 0 else {
            log("seek to segment \(index) failed: \(Self.describe(seekResult))")
            return nil
        }

        var outputPointer: UnsafeMutablePointer<AVFormatContext>?
        guard avformat_alloc_output_context2(&outputPointer, nil, "mpegts", nil) >= 0, let output = outputPointer else { return nil }
        defer {
            if output.pointee.pb != nil {
                var buffer: UnsafeMutablePointer<UInt8>?
                _ = avio_close_dyn_buf(output.pointee.pb, &buffer)
                av_free(buffer)
                output.pointee.pb = nil
            }
            avformat_free_context(output)
        }

        var outputIndex: [Int32: Int32] = [:]
        for inputIndex in [videoIndex, audioIndex] where inputIndex >= 0 {
            guard let inputStream = input.pointee.streams[Int(inputIndex)],
                  let outputStream = avformat_new_stream(output, nil),
                  avcodec_parameters_copy(outputStream.pointee.codecpar, inputStream.pointee.codecpar) >= 0 else { return nil }
            outputStream.pointee.codecpar.pointee.codec_tag = 0
            outputStream.pointee.time_base = AVRational(num: 1, den: 90_000)
            outputIndex[inputIndex] = outputStream.pointee.index
        }
        guard avio_open_dyn_buf(&output.pointee.pb) >= 0 else { return nil }
        var options: OpaquePointer?
        defer { av_dict_free(&options) }
        // Keep the source timestamps (plus a fixed offset), so consecutive segments join up.
        _ = av_dict_set(&options, "mpegts_copyts", "1", 0)
        let headerResult = avformat_write_header(output, &options)
        guard headerResult >= 0 else {
            log("segment \(index): header failed: \(Self.describe(headerResult))")
            return nil
        }

        guard let packet = av_packet_alloc() else { return nil }
        var packetPointer: UnsafeMutablePointer<AVPacket>? = packet
        defer { av_packet_free(&packetPointer) }
        var videoDone = false
        var audioDone = audioIndex < 0
        var packetsAfterVideo = 0
        while !(videoDone && audioDone) {
            guard av_read_frame(input, packet) >= 0 else { break }
            defer { av_packet_unref(packet) }
            let streamIndex = packet.pointee.stream_index
            guard let target = outputIndex[streamIndex], let stream = input.pointee.streams[Int(streamIndex)] else { continue }
            if videoDone {
                packetsAfterVideo += 1
                if packetsAfterVideo > 4000 { break }
            }
            let timeBase = stream.pointee.time_base
            if streamIndex == videoIndex {
                let decodeTs = packet.pointee.dts != Self.noPts ? packet.pointee.dts : packet.pointee.pts
                if let endTs = segment.endTs, decodeTs >= endTs {
                    videoDone = true
                    continue
                }
                if decodeTs < segment.startTs { continue }
            } else {
                let presentation = packet.pointee.pts != Self.noPts ? packet.pointee.pts : packet.pointee.dts
                let seconds = Self.seconds(presentation, timeBase)
                if seconds >= endSeconds {
                    audioDone = true
                    continue
                }
                if seconds < segment.startSeconds - 0.0005 { continue }
            }

            let outputTimeBase = output.pointee.streams[Int(target)]!.pointee.time_base
            packet.pointee.pts = Self.shifted(packet.pointee.pts, from: timeBase, to: outputTimeBase)
            packet.pointee.dts = Self.shifted(packet.pointee.dts, from: timeBase, to: outputTimeBase)
            packet.pointee.duration = av_rescale_q(packet.pointee.duration, timeBase, outputTimeBase)
            packet.pointee.stream_index = target
            packet.pointee.pos = -1
            let writeResult = av_interleaved_write_frame(output, packet)
            guard writeResult >= 0 else {
                log("segment \(index): write failed: \(Self.describe(writeResult))")
                return nil
            }
        }
        _ = av_write_trailer(output)

        var buffer: UnsafeMutablePointer<UInt8>?
        let size = avio_close_dyn_buf(output.pointee.pb, &buffer)
        output.pointee.pb = nil
        defer { av_free(buffer) }
        guard size > 0, let buffer else { return nil }
        return Data(bytes: buffer, count: Int(size))
    }

    private static func shifted(_ value: Int64, from source: AVRational, to target: AVRational) -> Int64 {
        guard value != noPts else { return noPts }
        let offset = av_rescale_q(timestampOffset90k, AVRational(num: 1, den: 90_000), target)
        return av_rescale_q(value, source, target) + offset
    }

    // MARK: Subtitles

    private func webVtt(forSegment index: Int) -> String {
        let segment = segments[index]
        let end = segment.startSeconds + segment.duration
        var text = "WEBVTT\nX-TIMESTAMP-MAP=MPEGTS:\(Self.timestampOffset90k),LOCAL:00:00:00.000\n\n"
        for cue in cues where cue.end > segment.startSeconds && cue.start < end {
            text += "\(Self.vttTime(cue.start)) --> \(Self.vttTime(cue.end))\n\(cue.text)\n\n"
        }
        return text
    }

    /// Reads an SRT or WebVTT file into cues. ASS and other formats give no cues.
    private static func loadCues(from url: URL) -> [Cue] {
        var data: Data?
        if url.isFileURL {
            data = try? Data(contentsOf: url)
        } else {
            let semaphore = DispatchSemaphore(value: 0)
            var request = URLRequest(url: url, timeoutInterval: 20)
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            URLSession.shared.dataTask(with: request) { body, _, _ in
                data = body
                semaphore.signal()
            }.resume()
            _ = semaphore.wait(timeout: .now() + 25)
        }
        guard let data, !data.isEmpty else {
            InAppLogBridge.shared.warn(tag: "AirPlay", message: "conversion: the subtitle file could not be downloaded")
            return []
        }
        let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1252) ?? ""
        let cues = parseCues(text)
        if cues.isEmpty {
            InAppLogBridge.shared.warn(tag: "AirPlay", message: "conversion: the subtitle file is not SRT or WebVTT")
        }
        return cues
    }

    private static let cueTiming = try! NSRegularExpression(
        pattern: "^\\s*((?:\\d+:)?\\d{1,2}:\\d{2}[,.]\\d{1,3})\\s*-->\\s*((?:\\d+:)?\\d{1,2}:\\d{2}[,.]\\d{1,3})"
    )
    private static let markup = try! NSRegularExpression(pattern: "\\{\\\\[^}]*\\}|</?font[^>]*>", options: .caseInsensitive)

    private static func parseCues(_ text: String) -> [Cue] {
        let lines = text.replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
        var cues: [Cue] = []
        var index = 0
        while index < lines.count {
            let line = lines[index]
            let range = NSRange(line.startIndex..., in: line)
            guard let match = cueTiming.firstMatch(in: line, range: range),
                  let startRange = Range(match.range(at: 1), in: line), let endRange = Range(match.range(at: 2), in: line),
                  let start = parseTime(String(line[startRange])), let end = parseTime(String(line[endRange])) else {
                index += 1
                continue
            }
            index += 1
            var body: [String] = []
            while index < lines.count, !lines[index].trimmingCharacters(in: .whitespaces).isEmpty {
                body.append(lines[index])
                index += 1
            }
            var cueText = body.joined(separator: "\n")
            cueText = markup.stringByReplacingMatches(in: cueText, range: NSRange(cueText.startIndex..., in: cueText), withTemplate: "")
            cueText = cueText.replacingOccurrences(of: "-->", with: "->")
            if end > start, !cueText.isEmpty { cues.append(Cue(start: start, end: end, text: cueText)) }
        }
        return cues
    }

    private static func parseTime(_ value: String) -> Double? {
        let parts = value.replacingOccurrences(of: ",", with: ".").split(separator: ":").compactMap { Double($0) }
        switch parts.count {
        case 3: return parts[0] * 3600 + parts[1] * 60 + parts[2]
        case 2: return parts[0] * 60 + parts[1]
        default: return nil
        }
    }

    private static func vttTime(_ seconds: Double) -> String {
        let totalMs = Int((max(seconds, 0) * 1000).rounded())
        return String(format: "%02d:%02d:%02d.%03d", totalMs / 3_600_000, totalMs / 60_000 % 60, totalMs / 1000 % 60, totalMs % 1000)
    }

    // MARK: Helpers

    /// `avc1.PPCCLL` from the avcC box, which HLS players use to check they can decode the stream.
    private static func avcCodecString(_ parameters: UnsafeMutablePointer<AVCodecParameters>) -> String {
        let extradata = parameters.pointee.extradata
        if let extradata, parameters.pointee.extradata_size >= 4, extradata[0] == 1 {
            return String(format: "avc1.%02X%02X%02X", extradata[1], extradata[2], extradata[3])
        }
        let profile = parameters.pointee.profile > 0 ? parameters.pointee.profile : 100
        let level = parameters.pointee.level > 0 ? parameters.pointee.level : 40
        return String(format: "avc1.%02X00%02X", profile, level)
    }

    private static func index(in path: String, prefix: String, suffix: String) -> Int? {
        guard path.hasPrefix(prefix), path.hasSuffix(suffix) else { return nil }
        return Int(path.dropFirst(prefix.count).dropLast(suffix.count))
    }

    private static func quoted(_ value: String) -> String {
        value.replacingOccurrences(of: "\"", with: "'")
    }

    private static func seconds(_ value: Int64, _ timeBase: AVRational) -> Double {
        Double(value) * Double(timeBase.num) / Double(timeBase.den)
    }

    private static func describe(_ code: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: 128)
        _ = av_strerror(code, &buffer, buffer.count)
        return "\(String(cString: buffer)) (\(code))"
    }

    private func log(_ message: String) {
        InAppLogBridge.shared.info(tag: "AirPlay", message: "conversion: \(message)")
    }
}

private final class ConverterAbortFlag {
    private let lock = NSLock()
    private var value = false

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }
}
