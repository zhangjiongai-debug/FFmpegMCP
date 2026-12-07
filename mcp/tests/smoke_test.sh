#!/bin/bash
# End-to-end smoke test: pipes real JSON-RPC requests into ffmpeg-mcp over stdio.
# Usage: mcp/tests/smoke_test.sh [path/to/ffmpeg-mcp]
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SERVER="${1:-$ROOT/macos/prefix/bin/ffmpeg-mcp}"
WORK="$(mktemp -d /tmp/ffmpeg-mcp-test.XXXXXX)"
echo "workdir: $WORK" >&2

"$SERVER" --workdir "$WORK" <<'JSONL'
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"smoke","version":"1"}}}
{"jsonrpc":"2.0","method":"notifications/initialized"}
{"jsonrpc":"2.0","id":2,"method":"tools/list"}
{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"run_ffmpeg","arguments":{"args":["-f","lavfi","-i","testsrc2=size=1280x720:rate=30:duration=4","-f","lavfi","-i","sine=frequency=440:duration=4","-c:v","h264_videotoolbox","-q:v","60","-pix_fmt","yuv420p","-c:a","aac","-shortest","src.mp4"],"outputs":["src.mp4"]}}}
{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"probe_media","arguments":{"path":"src.mp4"}}}
{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"convert_media","arguments":{"input":"src.mp4","output":"out/hevc_640.mp4","video_codec":"hevc_videotoolbox","width":640}}}
{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"extract_audio","arguments":{"input":"src.mp4","output":"audio.wav"}}}
{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"trim_media","arguments":{"input":"src.mp4","output":"cut.mp4","start":1,"duration":2,"copy":false}}}
{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"extract_frames","arguments":{"input":"src.mp4","output":"thumb.jpg","time":"00:00:02","width":320}}}
{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"extract_frames","arguments":{"input":"src.mp4","output":"frames/f_%03d.png","fps":1,"max_frames":3}}}
{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"concat_media","arguments":{"inputs":["src.mp4","cut.mp4"],"output":"joined.mp4","reencode":true}}}
{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"list_capabilities","arguments":{"kind":"encoders","filter":"videotoolbox"}}}
{"jsonrpc":"2.0","id":12,"method":"tools/call","params":{"name":"convert_media","arguments":{"input":"src.mp4","output":"src.mp4"}}}
{"jsonrpc":"2.0","id":13,"method":"tools/call","params":{"name":"ffmpeg_info","arguments":{}}}
{"jsonrpc":"2.0","id":14,"method":"nope"}
JSONL
