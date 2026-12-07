// ffmpeg-mcp — a Model Context Protocol (MCP) server for FFmpeg over stdio.
//
// Transport: newline-delimited JSON-RPC 2.0 on stdin/stdout (MCP "stdio" transport).
// No network port is opened. Logs go to stderr only.
//
// The server never invokes a shell: every ffmpeg/ffprobe call is an argv array
// executed directly with Foundation.Process, with a timeout and captured output.

import Foundation

let serverName = "ffmpeg-mcp"
let serverVersion = "0.1.0"
let supportedProtocolVersions = ["2025-06-18", "2025-03-26", "2024-11-05"]

// MARK: - Logging / output

func logErr(_ s: String) {
    FileHandle.standardError.write(Data(("[ffmpeg-mcp] " + s + "\n").utf8))
}

func send(_ obj: Any) {
    guard JSONSerialization.isValidJSONObject(obj),
          var data = try? JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes])
    else { logErr("failed to encode response"); return }
    data.append(0x0A)
    FileHandle.standardOutput.write(data)
}

func prettyJSON(_ obj: Any) -> String {
    guard JSONSerialization.isValidJSONObject(obj),
          let d = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    else { return "\(obj)" }
    return String(decoding: d, as: UTF8.self)
}

// MARK: - Configuration

struct Config {
    var ffmpegOverride: String?
    var ffprobeOverride: String?
    var workdir: String
    var defaultTimeout: Double = 600
    var maxTimeout: Double = 6 * 3600
}

func usage() -> String {
    """
    ffmpeg-mcp \(serverVersion) — MCP (stdio) server exposing FFmpeg to AI agents.

    Usage: ffmpeg-mcp [--ffmpeg PATH] [--ffprobe PATH] [--workdir DIR] [--timeout SECONDS]
                      [--version] [--help]

    Environment overrides: FFMPEG_MCP_FFMPEG, FFMPEG_MCP_FFPROBE, FFMPEG_MCP_WORKDIR,
                           FFMPEG_MCP_TIMEOUT
    Binary lookup order: flag > env > same directory as ffmpeg-mcp > <repo>/macos/prefix/bin
                         > /opt/homebrew/bin > /usr/local/bin > $PATH
    Relative paths in tool arguments are resolved against the working directory
    (--workdir, or the per-call "cwd" argument).
    """
}

var config = Config(workdir: FileManager.default.currentDirectoryPath)
do {
    let env = ProcessInfo.processInfo.environment
    config.ffmpegOverride = env["FFMPEG_MCP_FFMPEG"]
    config.ffprobeOverride = env["FFMPEG_MCP_FFPROBE"]
    if let w = env["FFMPEG_MCP_WORKDIR"], !w.isEmpty { config.workdir = w }
    if let t = env["FFMPEG_MCP_TIMEOUT"], let v = Double(t), v > 0 { config.defaultTimeout = v }
    var it = CommandLine.arguments.dropFirst().makeIterator()
    while let a = it.next() {
        switch a {
        case "--ffmpeg": config.ffmpegOverride = it.next()
        case "--ffprobe": config.ffprobeOverride = it.next()
        case "--workdir": if let w = it.next() { config.workdir = w }
        case "--timeout": if let t = it.next(), let v = Double(t), v > 0 { config.defaultTimeout = v }
        case "--version": print("\(serverName) \(serverVersion)"); exit(0)
        case "-h", "--help": print(usage()); exit(0)
        default: FileHandle.standardError.write(Data("unknown argument: \(a)\n\n\(usage())\n".utf8)); exit(2)
        }
    }
    config.workdir = (config.workdir as NSString).expandingTildeInPath
}

func isExecutable(_ p: String) -> Bool {
    var isDir: ObjCBool = false
    return FileManager.default.fileExists(atPath: p, isDirectory: &isDir) && !isDir.boolValue
        && FileManager.default.isExecutableFile(atPath: p)
}

func resolveBinary(_ name: String, override: String?) -> String? {
    var candidates: [String] = []
    if let o = override, !o.isEmpty { return isExecutable((o as NSString).expandingTildeInPath) ? (o as NSString).expandingTildeInPath : nil }
    let exeURL = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath()
    var dir = exeURL.deletingLastPathComponent()
    candidates.append(dir.appendingPathComponent(name).path)
    // When running from a source checkout (mcp/.build/.../release), find <repo>/macos/prefix/bin.
    for _ in 0..<6 {
        candidates.append(dir.appendingPathComponent("macos/prefix/bin/\(name)").path)
        candidates.append(dir.appendingPathComponent("prefix/bin/\(name)").path)
        dir = dir.deletingLastPathComponent()
    }
    candidates += ["/opt/homebrew/bin/\(name)", "/usr/local/bin/\(name)"]
    for p in (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":") {
        candidates.append("\(p)/\(name)")
    }
    return candidates.first(where: isExecutable)
}

let ffmpegPath = resolveBinary("ffmpeg", override: config.ffmpegOverride)
let ffprobePath = resolveBinary("ffprobe", override: config.ffprobeOverride)

// MARK: - Process runner

struct RunResult {
    var exitCode: Int32
    var stdout: Data
    var stderr: Data
    var timedOut: Bool
    var seconds: Double
}

struct ToolError: Error { let message: String }

func runProcess(_ exe: String, _ args: [String], cwd: String, timeout: Double) throws -> RunResult {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: exe)
    p.arguments = args
    p.currentDirectoryURL = URL(fileURLWithPath: cwd, isDirectory: true)
    p.standardInput = FileHandle.nullDevice
    let outPipe = Pipe(), errPipe = Pipe()
    p.standardOutput = outPipe
    p.standardError = errPipe

    final class Box { var data = Data() }
    let outBox = Box(), errBox = Box()
    let readers = DispatchGroup()
    let exited = DispatchGroup()
    exited.enter()
    p.terminationHandler = { _ in exited.leave() }

    let start = Date()
    try p.run()
    readers.enter()
    DispatchQueue.global().async { outBox.data = outPipe.fileHandleForReading.readDataToEndOfFile(); readers.leave() }
    readers.enter()
    DispatchQueue.global().async { errBox.data = errPipe.fileHandleForReading.readDataToEndOfFile(); readers.leave() }

    var timedOut = false
    if exited.wait(timeout: .now() + timeout) == .timedOut {
        timedOut = true
        p.interrupt()                       // SIGINT: lets ffmpeg finalize the file
        if exited.wait(timeout: .now() + 5) == .timedOut {
            p.terminate()
            if exited.wait(timeout: .now() + 3) == .timedOut {
                kill(p.processIdentifier, SIGKILL)
                exited.wait()
            }
        }
    }
    _ = readers.wait(timeout: .now() + 10)
    return RunResult(exitCode: p.terminationStatus, stdout: outBox.data, stderr: errBox.data,
                     timedOut: timedOut, seconds: Date().timeIntervalSince(start))
}

func tail(_ d: Data, maxChars: Int) -> String {
    let s = String(decoding: d, as: UTF8.self)
    if s.count <= maxChars { return s }
    return "…(truncated)…\n" + String(s.suffix(maxChars))
}

// MARK: - Argument helpers

typealias JSON = [String: Any]

func str(_ a: JSON, _ k: String) -> String? {
    if let s = a[k] as? String { return s.isEmpty ? nil : s }
    if let n = a[k] as? NSNumber, !(a[k] is Bool) { return n.stringValue }
    return nil
}
func reqStr(_ a: JSON, _ k: String) throws -> String {
    guard let s = str(a, k) else { throw ToolError(message: "missing required argument '\(k)'") }
    return s
}
func num(_ a: JSON, _ k: String) -> Double? {
    if let n = a[k] as? NSNumber { return n.doubleValue }
    if let s = a[k] as? String { return Double(s) }
    return nil
}
func int(_ a: JSON, _ k: String) -> Int? { num(a, k).map { Int($0) } }
func bool(_ a: JSON, _ k: String, _ def: Bool) -> Bool {
    if let b = a[k] as? Bool { return b }
    if let n = a[k] as? NSNumber { return n.boolValue }
    if let s = a[k] as? String { return ["1", "true", "yes"].contains(s.lowercased()) }
    return def
}
func strArray(_ a: JSON, _ k: String) -> [String]? {
    guard let arr = a[k] as? [Any] else { return nil }
    return arr.map { ($0 as? String) ?? "\($0)" }
}

/// ffmpeg treats an argument starting with '-' as an option; protect file names.
func safePath(_ p: String) -> String { p.hasPrefix("-") ? "./" + p : p }

func absPath(_ p: String, cwd: String) -> String {
    let e = (p as NSString).expandingTildeInPath
    if e.hasPrefix("/") { return e }
    return URL(fileURLWithPath: cwd, isDirectory: true).appendingPathComponent(e).standardized.path
}

func callCwd(_ a: JSON) -> String {
    if let c = str(a, "cwd") { return absPath(c, cwd: config.workdir) }
    return config.workdir
}

func callTimeout(_ a: JSON) -> Double {
    min(max(num(a, "timeout_seconds") ?? config.defaultTimeout, 1), config.maxTimeout)
}

func ext(_ p: String) -> String { (p as NSString).pathExtension.lowercased() }

// MARK: - Tool execution core

struct ToolOutput { var text: String; var isError: Bool }

func needFFmpeg() throws -> String {
    guard let p = ffmpegPath else { throw ToolError(message: "ffmpeg binary not found. Build it with macos/build.sh or set FFMPEG_MCP_FFMPEG / --ffmpeg.") }
    return p
}
func needFFprobe() throws -> String {
    guard let p = ffprobePath else { throw ToolError(message: "ffprobe binary not found. Build it with macos/build.sh or set FFMPEG_MCP_FFPROBE / --ffprobe.") }
    return p
}

/// Runs ffmpeg with standard safety flags and returns a JSON report.
func ffmpegReport(_ args: [String], a: JSON, outputs: [String] = [], overwrite: Bool? = nil) throws -> ToolOutput {
    let exe = try needFFmpeg()
    let cwd = callCwd(a)
    var full = ["-hide_banner", "-nostdin"]
    if let o = overwrite { full.append(o ? "-y" : "-n") }
    full += args
    for o in outputs {
        let dir = (absPath(o, cwd: cwd) as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    }
    let r = try runProcess(exe, full, cwd: cwd, timeout: callTimeout(a))
    var report: JSON = [
        "exit_code": Int(r.exitCode),
        "seconds": (r.seconds * 100).rounded() / 100,
        "command": [exe] + full,
        "cwd": cwd,
    ]
    if r.timedOut { report["timed_out"] = true }
    var outInfo: [JSON] = []
    for o in outputs {
        let p = absPath(o, cwd: cwd)
        if let attrs = try? FileManager.default.attributesOfItem(atPath: p) {
            outInfo.append(["path": p, "size_bytes": (attrs[.size] as? NSNumber)?.intValue ?? 0])
        } else if o.contains("%") {
            let dir = (p as NSString).deletingLastPathComponent
            let prefix = String((p as NSString).lastPathComponent.split(separator: "%").first ?? "")
            let files = ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [])
                .filter { $0.hasPrefix(prefix) }.sorted()
            outInfo.append(["pattern": p, "files_matching": files.count, "first_files": Array(files.prefix(10))])
        }
    }
    if !outInfo.isEmpty { report["outputs"] = outInfo }
    if !r.stdout.isEmpty { report["stdout"] = tail(r.stdout, maxChars: 20000) }
    let ok = r.exitCode == 0 && !r.timedOut
    report["stderr_tail"] = tail(r.stderr, maxChars: ok ? 2000 : 8000)
    return ToolOutput(text: prettyJSON(report), isError: !ok)
}

func defaultVideoCodec(forOutput out: String, hardware: Bool) -> String? {
    switch ext(out) {
    case "mp4", "mov", "m4v", "mkv", "ts", "m2ts", "flv": return hardware ? "h264_videotoolbox" : "mpeg4"
    case "webm": return nil // let ffmpeg choose (vp8/vp9 not available in LGPL build without libvpx)
    case "gif": return "gif"
    default: return nil
    }
}
func defaultAudioCodec(forOutput out: String) -> String? {
    switch ext(out) {
    case "mp4", "mov", "m4v", "m4a", "aac", "mkv", "ts", "flv": return "aac"
    case "wav": return "pcm_s16le"
    case "flac": return "flac"
    case "opus", "ogg", "webm": return "libopus_unavailable"
    default: return nil
    }
}

func scaleFilter(_ a: JSON) -> String? {
    let w = int(a, "width"), h = int(a, "height")
    if w == nil && h == nil { return nil }
    return "scale=\(w ?? -2):\(h ?? -2)"
}

// MARK: - Tools

struct Tool {
    let name: String
    let description: String
    let schema: JSON
    let run: (JSON) throws -> ToolOutput
}

func obj(_ props: JSON, required: [String] = []) -> JSON {
    var s: JSON = ["type": "object", "properties": props, "additionalProperties": false]
    if !required.isEmpty { s["required"] = required }
    return s
}
let pCwd: JSON = ["type": "string", "description": "Working directory for relative paths (default: server workdir)."]
let pTimeout: JSON = ["type": "number", "description": "Kill the process after this many seconds (default 600)."]
let pOverwrite: JSON = ["type": "boolean", "description": "Overwrite existing output files (default false).", "default": false]
let pTime: JSON = ["type": ["string", "number"], "description": "Time position: seconds (e.g. 12.5) or [HH:]MM:SS[.ms]."]

let tools: [Tool] = [
    Tool(name: "ffmpeg_info",
         description: "Report the ffmpeg/ffprobe binaries in use, version, build configuration and the Apple hardware (VideoToolbox/AudioToolbox) codecs available.",
         schema: obj([:]),
         run: { _ in
             let exe = try needFFmpeg()
             let v = try runProcess(exe, ["-hide_banner", "-version"], cwd: config.workdir, timeout: 30)
             let e = try runProcess(exe, ["-hide_banner", "-encoders"], cwd: config.workdir, timeout: 30)
             let hw = String(decoding: e.stdout, as: UTF8.self).split(separator: "\n")
                 .filter { $0.lowercased().contains("toolbox") }
                 .map { $0.trimmingCharacters(in: .whitespaces) }
             let info: JSON = [
                 "server": "\(serverName) \(serverVersion)",
                 "ffmpeg": exe, "ffprobe": ffprobePath ?? NSNull(),
                 "workdir": config.workdir,
                 "version": String(decoding: v.stdout, as: UTF8.self),
                 "hardware_encoders": hw,
             ]
             return ToolOutput(text: prettyJSON(info), isError: false)
         }),

    Tool(name: "probe_media",
         description: "Inspect a media file with ffprobe and return JSON (format, duration, bitrate, streams with codec, resolution, frame rate, sample rate, channels, tags; optionally chapters).",
         schema: obj(["path": ["type": "string", "description": "Media file path or URL."],
                      "show_chapters": ["type": "boolean", "default": false],
                      "cwd": pCwd, "timeout_seconds": pTimeout], required: ["path"]),
         run: { a in
             let exe = try needFFprobe()
             var args = ["-v", "error", "-hide_banner", "-print_format", "json", "-show_format", "-show_streams"]
             if bool(a, "show_chapters", false) { args.append("-show_chapters") }
             args.append(safePath(try reqStr(a, "path")))
             let r = try runProcess(exe, args, cwd: callCwd(a), timeout: callTimeout(a))
             if r.exitCode != 0 || r.timedOut {
                 return ToolOutput(text: "ffprobe failed (exit \(r.exitCode)\(r.timedOut ? ", timed out" : "")):\n" + tail(r.stderr, maxChars: 4000), isError: true)
             }
             return ToolOutput(text: tail(r.stdout, maxChars: 200_000), isError: false)
         }),

    Tool(name: "run_ffmpeg",
         description: "Run ffmpeg with an explicit argument list (no shell; do not include 'ffmpeg' itself). '-hide_banner -nostdin' are added automatically. Use for anything the specialised tools don't cover (filters, mapping, subtitles, streaming to files...). Returns exit code, timing and the tail of ffmpeg's log.",
         schema: obj(["args": ["type": "array", "items": ["type": "string"], "description": "Arguments, e.g. [\"-i\",\"in.mov\",\"-c:v\",\"hevc_videotoolbox\",\"-tag:v\",\"hvc1\",\"out.mp4\"]"],
                      "outputs": ["type": "array", "items": ["type": "string"], "description": "Optional output paths to report sizes for."],
                      "cwd": pCwd, "timeout_seconds": pTimeout], required: ["args"]),
         run: { a in
             guard let args = strArray(a, "args"), !args.isEmpty else { throw ToolError(message: "'args' must be a non-empty array of strings") }
             return try ffmpegReport(args, a: a, outputs: strArray(a, "outputs") ?? [])
         }),

    Tool(name: "run_ffprobe",
         description: "Run ffprobe with an explicit argument list (no shell; do not include 'ffprobe' itself). Returns exit code, stdout and stderr tail.",
         schema: obj(["args": ["type": "array", "items": ["type": "string"]], "cwd": pCwd, "timeout_seconds": pTimeout], required: ["args"]),
         run: { a in
             guard let args = strArray(a, "args"), !args.isEmpty else { throw ToolError(message: "'args' must be a non-empty array of strings") }
             let exe = try needFFprobe()
             let r = try runProcess(exe, ["-hide_banner"] + args, cwd: callCwd(a), timeout: callTimeout(a))
             let ok = r.exitCode == 0 && !r.timedOut
             let rep: JSON = ["exit_code": Int(r.exitCode), "timed_out": r.timedOut,
                              "stdout": tail(r.stdout, maxChars: 200_000), "stderr_tail": tail(r.stderr, maxChars: 4000)]
             return ToolOutput(text: prettyJSON(rep), isError: !ok)
         }),

    Tool(name: "convert_media",
         description: "Transcode/convert a media file. Container is chosen from the output extension. By default video uses Apple hardware H.264 (h264_videotoolbox) and audio uses AAC for mp4/mov/mkv. Optional resize, fps, bitrate/quality.",
         schema: obj(["input": ["type": "string"], "output": ["type": "string"],
                      "video_codec": ["type": "string", "description": "e.g. h264_videotoolbox, hevc_videotoolbox, prores_videotoolbox, copy, none"],
                      "audio_codec": ["type": "string", "description": "e.g. aac, aac_at, alac, flac, pcm_s16le, copy, none"],
                      "hardware": ["type": "boolean", "default": true, "description": "Prefer VideoToolbox hardware encoders when video_codec is not given."],
                      "video_bitrate": ["type": "string", "description": "e.g. 4M"],
                      "quality": ["type": "integer", "description": "VideoToolbox constant quality 1-100 (default 65) when no bitrate given."],
                      "audio_bitrate": ["type": "string", "description": "e.g. 192k"],
                      "width": ["type": "integer"], "height": ["type": "integer"], "fps": ["type": "number"],
                      "extra_args": ["type": "array", "items": ["type": "string"], "description": "Extra output options inserted before the output path."],
                      "overwrite": pOverwrite, "cwd": pCwd, "timeout_seconds": pTimeout], required: ["input", "output"]),
         run: { a in
             let input = try reqStr(a, "input"), output = try reqStr(a, "output")
             var args = ["-i", safePath(input)]
             let vc = str(a, "video_codec") ?? defaultVideoCodec(forOutput: output, hardware: bool(a, "hardware", true))
             if let vc = vc {
                 if vc == "none" { args.append("-vn") } else {
                     args += ["-c:v", vc]
                     if vc != "copy" {
                         if let b = str(a, "video_bitrate") { args += ["-b:v", b] }
                         else if vc.hasSuffix("_videotoolbox") && vc != "prores_videotoolbox" { args += ["-q:v", String(int(a, "quality") ?? 65)] }
                         if vc == "hevc_videotoolbox" && ["mp4", "mov", "m4v"].contains(ext(output)) { args += ["-tag:v", "hvc1"] }
                         if vc.hasSuffix("_videotoolbox") && vc != "prores_videotoolbox" { args += ["-pix_fmt", "yuv420p"] }
                     }
                 }
             }
             if vc != "copy" {
                 var filters: [String] = []
                 if let s = scaleFilter(a) { filters.append(s) }
                 if let f = num(a, "fps") { filters.append("fps=\(f)") }
                 if !filters.isEmpty { args += ["-vf", filters.joined(separator: ",")] }
             }
             var ac = str(a, "audio_codec") ?? defaultAudioCodec(forOutput: output)
             if ac == "libopus_unavailable" { ac = nil }
             if let ac = ac {
                 if ac == "none" { args.append("-an") } else {
                     args += ["-c:a", ac]
                     if ac != "copy", let b = str(a, "audio_bitrate") { args += ["-b:a", b] }
                 }
             }
             if ["mp4", "mov", "m4v", "m4a"].contains(ext(output)) { args += ["-movflags", "+faststart"] }
             args += strArray(a, "extra_args") ?? []
             args.append(safePath(output))
             return try ffmpegReport(args, a: a, outputs: [output], overwrite: bool(a, "overwrite", false))
         }),

    Tool(name: "extract_audio",
         description: "Extract the audio track of a media file into an audio file. Codec is picked from the extension (.m4a/.aac → AAC, .wav → PCM, .flac → FLAC, .caf/.alac → ALAC) unless given. Optional sample rate / channels / bitrate. Note: MP3 encoding is not included in this LGPL build.",
         schema: obj(["input": ["type": "string"], "output": ["type": "string"],
                      "codec": ["type": "string", "description": "e.g. aac, aac_at, alac, flac, pcm_s16le, copy"],
                      "bitrate": ["type": "string"], "sample_rate": ["type": "integer"], "channels": ["type": "integer"],
                      "stream_index": ["type": "integer", "description": "Which audio stream (0-based among audio streams), default 0."],
                      "overwrite": pOverwrite, "cwd": pCwd, "timeout_seconds": pTimeout], required: ["input", "output"]),
         run: { a in
             let input = try reqStr(a, "input"), output = try reqStr(a, "output")
             var args = ["-i", safePath(input), "-map", "0:a:\(int(a, "stream_index") ?? 0)", "-vn", "-sn", "-dn"]
             var codec = str(a, "codec")
             if codec == nil {
                 switch ext(output) {
                 case "m4a", "aac", "mp4": codec = "aac"
                 case "wav": codec = "pcm_s16le"
                 case "aiff", "aif": codec = "pcm_s16be"
                 case "flac": codec = "flac"
                 case "caf", "alac": codec = "alac"
                 default: codec = nil
                 }
             }
             if let c = codec { args += ["-c:a", c] }
             if codec != "copy" {
                 if let b = str(a, "bitrate") { args += ["-b:a", b] }
                 if let sr = int(a, "sample_rate") { args += ["-ar", String(sr)] }
                 if let ch = int(a, "channels") { args += ["-ac", String(ch)] }
             }
             var out = output
             if ext(output) == "alac" { out = (output as NSString).deletingPathExtension + ".m4a" }
             args.append(safePath(out))
             return try ffmpegReport(args, a: a, outputs: [out], overwrite: bool(a, "overwrite", false))
         }),

    Tool(name: "trim_media",
         description: "Cut a segment from a media file. With copy=true (default) streams are copied without re-encoding (fast, cuts snap to keyframes). With copy=false the segment is re-encoded (frame accurate, VideoToolbox H.264 + AAC by default).",
         schema: obj(["input": ["type": "string"], "output": ["type": "string"],
                      "start": pTime, "end": pTime, "duration": pTime,
                      "copy": ["type": "boolean", "default": true],
                      "overwrite": pOverwrite, "cwd": pCwd, "timeout_seconds": pTimeout], required: ["input", "output"]),
         run: { a in
             let input = try reqStr(a, "input"), output = try reqStr(a, "output")
             var args: [String] = []
             if let s = str(a, "start") { args += ["-ss", s] }
             if let e = str(a, "end") { args += ["-to", e] }
             args += ["-i", safePath(input)]
             if let d = str(a, "duration") { args += ["-t", d] }
             if str(a, "start") == nil && str(a, "end") == nil && str(a, "duration") == nil {
                 throw ToolError(message: "give at least one of start, end, duration")
             }
             args += ["-map", "0:v?", "-map", "0:a?", "-map", "0:s?"]
             if bool(a, "copy", true) {
                 args += ["-c", "copy", "-avoid_negative_ts", "make_zero"]
             } else {
                 if let vc = defaultVideoCodec(forOutput: output, hardware: true) { args += ["-c:v", vc] }
                 if (defaultVideoCodec(forOutput: output, hardware: true) ?? "").hasSuffix("_videotoolbox") { args += ["-q:v", "65", "-pix_fmt", "yuv420p"] }
                 if let ac = defaultAudioCodec(forOutput: output), ac != "libopus_unavailable" { args += ["-c:a", ac] }
                 args += ["-c:s", "copy"]
             }
             args.append(safePath(output))
             return try ffmpegReport(args, a: a, outputs: [output], overwrite: bool(a, "overwrite", false))
         }),

    Tool(name: "extract_frames",
         description: "Grab still images from a video. Single thumbnail: give 'time' and an output like thumb.jpg. Multiple frames: give 'fps' (e.g. 1 = one per second) and an output pattern like frames/img_%04d.png; 'max_frames' limits the count.",
         schema: obj(["input": ["type": "string"], "output": ["type": "string"],
                      "time": pTime, "fps": ["type": "number"], "max_frames": ["type": "integer"],
                      "width": ["type": "integer"], "height": ["type": "integer"],
                      "overwrite": pOverwrite, "cwd": pCwd, "timeout_seconds": pTimeout], required: ["input", "output"]),
         run: { a in
             let input = try reqStr(a, "input"), output = try reqStr(a, "output")
             var args: [String] = []
             if let t = str(a, "time") { args += ["-ss", t] }
             args += ["-i", safePath(input)]
             var filters: [String] = []
             let fps = num(a, "fps")
             if let f = fps { filters.append("fps=\(f)") }
             if let s = scaleFilter(a) { filters.append(s) }
             if !filters.isEmpty { args += ["-vf", filters.joined(separator: ",")] }
             if fps == nil && !output.contains("%") {
                 args += ["-frames:v", "1", "-update", "1"]
             } else if let m = int(a, "max_frames") {
                 args += ["-frames:v", String(m)]
             }
             if ["jpg", "jpeg"].contains(ext(output)) { args += ["-q:v", "2"] }
             args += ["-an", safePath(output)]
             return try ffmpegReport(args, a: a, outputs: [output], overwrite: bool(a, "overwrite", false))
         }),

    Tool(name: "concat_media",
         description: "Join several media files end to end. reencode=false (default) uses the concat demuxer with stream copy — inputs must share codecs/parameters. reencode=true uses the concat filter and re-encodes (VideoToolbox H.264 + AAC); set has_audio=false if inputs have no audio.",
         schema: obj(["inputs": ["type": "array", "items": ["type": "string"], "minItems": 2], "output": ["type": "string"],
                      "reencode": ["type": "boolean", "default": false], "has_audio": ["type": "boolean", "default": true],
                      "overwrite": pOverwrite, "cwd": pCwd, "timeout_seconds": pTimeout], required: ["inputs", "output"]),
         run: { a in
             guard let inputs = strArray(a, "inputs"), inputs.count >= 2 else { throw ToolError(message: "'inputs' needs at least 2 files") }
             let output = try reqStr(a, "output")
             let cwd = callCwd(a)
             if !bool(a, "reencode", false) {
                 let list = inputs.map { "file '" + absPath($0, cwd: cwd).replacingOccurrences(of: "'", with: "'\\''") + "'" }
                     .joined(separator: "\n") + "\n"
                 let listURL = FileManager.default.temporaryDirectory.appendingPathComponent("ffmpeg-mcp-concat-\(UUID().uuidString).txt")
                 try list.write(to: listURL, atomically: true, encoding: .utf8)
                 defer { try? FileManager.default.removeItem(at: listURL) }
                 return try ffmpegReport(["-f", "concat", "-safe", "0", "-i", listURL.path, "-c", "copy", safePath(output)],
                                         a: a, outputs: [output], overwrite: bool(a, "overwrite", false))
             }
             let audio = bool(a, "has_audio", true)
             var args: [String] = []
             for i in inputs { args += ["-i", safePath(i)] }
             let pads = (0..<inputs.count).map { audio ? "[\($0):v:0][\($0):a:0]" : "[\($0):v:0]" }.joined()
             args += ["-filter_complex", "\(pads)concat=n=\(inputs.count):v=1:a=\(audio ? 1 : 0)[v]\(audio ? "[a]" : "")",
                      "-map", "[v]"]
             if audio { args += ["-map", "[a]", "-c:a", "aac"] }
             args += ["-c:v", "h264_videotoolbox", "-q:v", "65", "-pix_fmt", "yuv420p", safePath(output)]
             return try ffmpegReport(args, a: a, outputs: [output], overwrite: bool(a, "overwrite", false))
         }),

    Tool(name: "list_capabilities",
         description: "List what this ffmpeg build supports: encoders, decoders, filters, formats, muxers, demuxers, hwaccels, pix_fmts, codecs, protocols. Optional substring filter.",
         schema: obj(["kind": ["type": "string", "enum": ["encoders", "decoders", "filters", "formats", "muxers", "demuxers", "hwaccels", "pix_fmts", "codecs", "protocols", "bsfs"]],
                      "filter": ["type": "string", "description": "Case-insensitive substring to keep matching lines only."]], required: ["kind"]),
         run: { a in
             let exe = try needFFmpeg()
             let kind = try reqStr(a, "kind")
             let allowed = ["encoders", "decoders", "filters", "formats", "muxers", "demuxers", "hwaccels", "pix_fmts", "codecs", "protocols", "bsfs"]
             guard allowed.contains(kind) else { throw ToolError(message: "kind must be one of \(allowed)") }
             let r = try runProcess(exe, ["-hide_banner", "-\(kind)"], cwd: config.workdir, timeout: 30)
             var lines = String(decoding: r.stdout, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
             if let f = str(a, "filter")?.lowercased() { lines = lines.filter { $0.lowercased().contains(f) } }
             return ToolOutput(text: lines.isEmpty ? "(no matches)" : tail(Data(lines.joined(separator: "\n").utf8), maxChars: 60000), isError: r.exitCode != 0)
         }),
]

let toolsByName = Dictionary(uniqueKeysWithValues: tools.map { ($0.name, $0) })

// MARK: - JSON-RPC dispatch

func errorResponse(_ id: Any?, _ code: Int, _ message: String) -> JSON {
    ["jsonrpc": "2.0", "id": id ?? NSNull(), "error": ["code": code, "message": message]]
}

func handle(_ msg: Any) -> JSON? {
    guard let m = msg as? JSON else { return errorResponse(nil, -32600, "Invalid Request") }
    let id = m["id"]
    let isNotification = id == nil
    guard let method = m["method"] as? String else {
        // A response from the client (we never send requests) or garbage.
        return isNotification ? nil : errorResponse(id, -32600, "Invalid Request")
    }
    let params = m["params"] as? JSON ?? [:]

    func result(_ r: JSON) -> JSON? { isNotification ? nil : ["jsonrpc": "2.0", "id": id!, "result": r] }

    switch method {
    case "initialize":
        let requested = params["protocolVersion"] as? String ?? supportedProtocolVersions[0]
        let version = supportedProtocolVersions.contains(requested) ? requested : supportedProtocolVersions[0]
        return result([
            "protocolVersion": version,
            "capabilities": ["tools": ["listChanged": false]],
            "serverInfo": ["name": serverName, "title": "FFmpeg MCP (macOS arm64)", "version": serverVersion],
            "instructions": "Tools wrap a native Apple Silicon FFmpeg build. Prefer the specific tools (probe_media, convert_media, extract_audio, trim_media, extract_frames, concat_media); use run_ffmpeg for anything else. Hardware encoders: h264_videotoolbox, hevc_videotoolbox, prores_videotoolbox. Outputs are never overwritten unless overwrite=true. Relative paths resolve against the server workdir: \(config.workdir)",
        ])
    case "notifications/initialized", "notifications/cancelled", "notifications/roots/list_changed":
        return nil
    case "ping":
        return result([:])
    case "tools/list":
        return result(["tools": tools.map { ["name": $0.name, "description": $0.description, "inputSchema": $0.schema] as JSON }])
    case "tools/call":
        guard let name = params["name"] as? String else { return errorResponse(id, -32602, "Missing tool name") }
        guard let tool = toolsByName[name] else { return errorResponse(id, -32602, "Unknown tool: \(name)") }
        let args = params["arguments"] as? JSON ?? [:]
        var out: ToolOutput
        do { out = try tool.run(args) }
        catch let e as ToolError { out = ToolOutput(text: e.message, isError: true) }
        catch { out = ToolOutput(text: "error: \(error.localizedDescription)", isError: true) }
        return result(["content": [["type": "text", "text": out.text]], "isError": out.isError])
    case "resources/list":
        return result(["resources": []])
    case "prompts/list":
        return result(["prompts": []])
    default:
        return isNotification ? nil : errorResponse(id, -32601, "Method not found: \(method)")
    }
}

// MARK: - Main loop (stdio)

signal(SIGPIPE, SIG_IGN)
logErr("\(serverName) \(serverVersion) ready; ffmpeg=\(ffmpegPath ?? "NOT FOUND") ffprobe=\(ffprobePath ?? "NOT FOUND") workdir=\(config.workdir)")

while let line = readLine(strippingNewline: true) {
    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { continue }
    guard let data = trimmed.data(using: .utf8),
          let msg = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
        send(errorResponse(nil, -32700, "Parse error"))
        continue
    }
    if let batch = msg as? [Any] {
        let responses = batch.compactMap { handle($0) }
        if !responses.isEmpty { send(responses) }
    } else if let r = handle(msg) {
        send(r)
    }
}
