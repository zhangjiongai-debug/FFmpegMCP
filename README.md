# FFmpegMCP

**FFmpeg for Apple Silicon Macs, plus an MCP server so AI agents can use it.**
**原生 Apple 芯片 macOS 版 FFmpeg，并内置 MCP 服务，方便 AI Agent 调用。**

This is an independent project based on [FFmpeg](https://ffmpeg.org) ([source](https://github.com/FFmpeg/FFmpeg)). The FFmpeg source is included in this repository, but this is **not** a GitHub fork and does not keep the upstream commit history. The FFmpeg license files (`LICENSE.md`, `COPYING.LGPLv2.1` and related) are unchanged. On top of that source this repository adds:

| Path | What |
|---|---|
| [`macos/build.sh`](macos/build.sh) | One-command native **arm64** build that uses Apple frameworks: VideoToolbox (hardware H.264 / HEVC / ProRes encode and decode), AudioToolbox, AVFoundation capture, CoreImage, SecureTransport (https) |
| [`mcp/`](mcp) | **`ffmpeg-mcp`**: a small native Swift MCP server. It speaks JSON-RPC 2.0 over **stdin/stdout** (the MCP *stdio* transport), so there is **no network port** |
| [`.github/workflows/release.yml`](.github/workflows/release.yml) | GitHub Actions on an Apple Silicon runner. Pushing a `v*` tag builds the binaries and publishes a Release |

---

## 中文说明

本仓库基于 [FFmpeg](https://ffmpeg.org) 的源码，是独立的公开项目，不是 GitHub fork，也不保留上游的完整提交历史。FFmpeg 的许可证文件保持不变。

### 1. 编译

需要 Apple 芯片的 Mac 和 Xcode Command Line Tools（`xcode-select --install`）。除此之外不需要 Homebrew 或其他第三方库。

```bash
git clone https://github.com/zhangjiongai-debug/FFmpegMCP.git
cd FFmpegMCP
macos/build.sh            # 可选：--prefix 安装目录  --jobs N  --clean  --no-mcp
```

编译好的文件在 `macos/prefix/bin/`：

- `ffmpeg`、`ffprobe`：arm64 原生程序，FFmpeg 库静态链接进去，只依赖系统自带的框架。
- `ffmpeg-mcp`：MCP 服务程序。

想放进 PATH 的话：`sudo cp macos/prefix/bin/* /usr/local/bin/`，也可以直接用绝对路径。

也可以从 [Releases](https://github.com/zhangjiongai-debug/FFmpegMCP/releases) 下载已经编译好的包 `FFmpegMCP-v*-macos-arm64.tar.gz`，不必自己编译。因为应用没有经过苹果公证，用浏览器下载后，第一次运行前要去掉隔离属性：

```bash
tar -xzf FFmpegMCP-v1.0.0-macos-arm64.tar.gz
xattr -dr com.apple.quarantine FFmpegMCP-v1.0.0-macos-arm64
./FFmpegMCP-v1.0.0-macos-arm64/bin/ffmpeg -version
```

可以把里面的 `bin` 目录加到 PATH，或在 MCP 配置里写 `bin/ffmpeg-mcp` 的绝对路径。

### 2. 在 MCP 客户端里配置

`ffmpeg-mcp` 用标准输入输出通信，不会监听端口。客户端启动这个程序就能用，配置示例如下（Claude Desktop、Cursor、HarnessStudio 等的写法都类似）：

```json
{
  "mcpServers": {
    "ffmpeg": {
      "command": "/Users/you/FFmpegMCP/macos/prefix/bin/ffmpeg-mcp",
      "args": ["--workdir", "/Users/you/Movies"]
    }
  }
}
```

可选参数和环境变量：

| 参数 | 环境变量 | 作用 |
|---|---|---|
| `--ffmpeg PATH` | `FFMPEG_MCP_FFMPEG` | 指定 ffmpeg 的路径 |
| `--ffprobe PATH` | `FFMPEG_MCP_FFPROBE` | 指定 ffprobe 的路径 |
| `--workdir DIR` | `FFMPEG_MCP_WORKDIR` | 相对路径以这个目录为基准 |
| `--timeout SEC` | `FFMPEG_MCP_TIMEOUT` | 单次调用的默认超时时间，默认 600 秒 |

没指定路径时，按这个顺序找 ffmpeg/ffprobe：同目录 → 仓库里的 `macos/prefix/bin` → `/opt/homebrew/bin` → `/usr/local/bin` → `PATH`。

### 3. 提供的工具

| 工具 | 用途 |
|---|---|
| `ffmpeg_info` | 显示版本、编译配置、正在使用的程序路径，以及可用的 VideoToolbox/AudioToolbox 硬件编码器 |
| `probe_media` | 用 ffprobe 读取媒体信息，返回 JSON（格式、时长、码率、各条流） |
| `run_ffmpeg` | 按参数数组执行任意 ffmpeg 命令（不经过 shell），带超时，返回退出码和日志末尾 |
| `run_ffprobe` | 按参数数组执行任意 ffprobe 命令 |
| `convert_media` | 转码或转封装。mp4/mov/mkv 默认用硬件 H.264（`h264_videotoolbox`）加 AAC，可以设置分辨率、帧率、码率或质量 |
| `extract_audio` | 提取音轨，按扩展名选编码：m4a→AAC，wav→PCM，flac→FLAC，caf→ALAC |
| `trim_media` | 剪一段。默认直接复制流，速度快但切点会对齐到关键帧；`copy=false` 时重新编码，可以精确到帧 |
| `extract_frames` | 截一张封面图（`time`），或按帧率导出多帧（`fps` 加输出模板 `%04d`） |
| `concat_media` | 把多个文件首尾拼接，可以直接复制流，也可以重新编码 |
| `list_capabilities` | 列出 encoders、decoders、filters、formats 等，支持按关键字过滤 |

安全方面：所有命令都按参数数组直接执行，不经过 shell；每次都会加上 `-nostdin`；有超时，超时后先发 SIGINT，让 ffmpeg 有机会把文件写完整；除非传 `overwrite=true`，否则不会覆盖已有文件。

### 4. 许可证

默认编译配置是 **LGPL v2.1+**，没有启用任何 GPL 或 nonfree 组件，也没有用 x264、x265、lame 这类外部库，H.264/HEVC 编码用的是苹果的硬件编码器。所以这个版本**没有 MP3 编码，也没有 libx264**。要用的话可以自己装好依赖，再在 `build.sh` 里加上 `--enable-gpl --enable-libx264` 之类的选项，但这样编译出来的程序就要按 GPL 发布了。`mcp/` 目录下的代码同样以 LGPL v2.1 或更高版本发布。FFmpeg 本身的许可证说明见 [LICENSE.md](LICENSE.md)。

---

## English

### Build

You need an Apple Silicon Mac and the Xcode Command Line Tools. No Homebrew packages are needed.

```bash
macos/build.sh      # options: --prefix DIR --jobs N --clean --no-mcp
```

The output goes to `macos/prefix/bin/`: `ffmpeg`, `ffprobe` (native arm64, FFmpeg libs linked statically, only system frameworks) and `ffmpeg-mcp`.

You can also download a pre-built archive `FFmpegMCP-v*-macos-arm64.tar.gz` from [Releases](https://github.com/zhangjiongai-debug/FFmpegMCP/releases). The binaries are not notarized, so after a browser download clear the quarantine flag before the first run:

```bash
tar -xzf FFmpegMCP-v1.0.0-macos-arm64.tar.gz
xattr -dr com.apple.quarantine FFmpegMCP-v1.0.0-macos-arm64
./FFmpegMCP-v1.0.0-macos-arm64/bin/ffmpeg -version
```

### MCP client configuration

```json
{ "mcpServers": { "ffmpeg": { "command": "/path/to/macos/prefix/bin/ffmpeg-mcp", "args": ["--workdir", "/path/to/media"] } } }
```

The transport is stdio only, newline-delimited JSON-RPC 2.0, and no port is opened. It supports protocol versions `2025-06-18`, `2025-03-26` and `2024-11-05`, and these methods: `initialize`, `ping`, `tools/list` and `tools/call`.

Tools: `ffmpeg_info`, `probe_media`, `run_ffmpeg`, `run_ffprobe`, `convert_media`, `extract_audio`, `trim_media`, `extract_frames`, `concat_media`, `list_capabilities`. Each tool's JSON schema is returned by `tools/list`.

Test it end to end with `mcp/tests/smoke_test.sh`. The script pipes real JSON-RPC requests into the server and runs real encodes.

### License

The default build is LGPL v2.1+: no `--enable-gpl` and no `--enable-nonfree`. Hardware encoding goes through Apple VideoToolbox. That means MP3 encoding and libx264 are not included. If you enable GPL libraries yourself, the resulting binaries are covered by the GPL. The `mcp/` code is also LGPL v2.1 or later.

---

<details>
<summary>Original FFmpeg README</summary>

# FFmpeg README

FFmpeg is a collection of libraries and tools to process multimedia content
such as audio, video, subtitles and related metadata.

## Libraries

* `libavcodec` provides implementation of a wider range of codecs.
* `libavformat` implements streaming protocols, container formats and basic I/O access.
* `libavutil` includes hashers, decompressors and miscellaneous utility functions.
* `libavfilter` provides means to alter decoded audio and video through a directed graph of connected filters.
* `libavdevice` provides an abstraction to access capture and playback devices.
* `libswresample` implements audio mixing and resampling routines.
* `libswscale` implements color conversion and scaling routines.

## Tools

* [ffmpeg](https://ffmpeg.org/ffmpeg.html) is a command line toolbox to
  manipulate, convert and stream multimedia content.
* [ffplay](https://ffmpeg.org/ffplay.html) is a minimalistic multimedia player.
* [ffprobe](https://ffmpeg.org/ffprobe.html) is a simple analysis tool to inspect
  multimedia content.
* Additional small tools such as `aviocat`, `ismindex` and `qt-faststart`.

## Documentation

The offline documentation is available in the **doc/** directory.

The online documentation is available in the main [website](https://ffmpeg.org)
and in the [wiki](https://trac.ffmpeg.org).

### Examples

Coding examples are available in the **doc/examples** directory.

## License

FFmpeg codebase is mainly LGPL-licensed with optional components licensed under
GPL. Please refer to the LICENSE file for detailed information.

## Contributing

Patches should be submitted to [Forgejo](https://code.ffmpeg.org/FFmpeg/FFmpeg/pulls) or the [ffmpeg-devel mailing list](https://lists.ffmpeg.org/mailman3/lists/ffmpeg-devel.ffmpeg.org/) using `git format-patch` or `git send-email`. Github pull requests should be avoided because they are not part of our review process and **will be ignored**.

See [https://ffmpeg.org/developer.html](https://ffmpeg.org/developer.html) for more information.

</details>
