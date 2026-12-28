#!/usr/bin/env python3
"""Print fake ffprobe metadata for ETAF native-video contract tests.

Supports both default=nw=1 key=value output (used by etaf-video-source)
and -of json output (used by etaf-video-player-media async inspection).
"""

import json
import os
import sys


def main():
    log = os.environ.get("FAKE_FFPROBE_LOG")
    if log:
        with open(log, "a", encoding="utf-8") as sink:
            sink.write("\0".join(sys.argv[1:]) + "\n")
    width = os.environ.get("FAKE_FFPROBE_WIDTH", "640")
    height = os.environ.get("FAKE_FFPROBE_HEIGHT", "360")
    fps = os.environ.get("FAKE_FFPROBE_FPS", "25/1")
    duration = os.environ.get("FAKE_FFPROBE_DURATION", "2.0")
    audio_only = bool(os.environ.get("FAKE_FFPROBE_AUDIO_ONLY"))
    has_audio = audio_only or bool(os.environ.get("FAKE_FFPROBE_AUDIO"))

    if "json" in sys.argv:
        streams = []
        if not audio_only:
            streams.append(
                {
                    "codec_type": "video",
                    "codec_name": "h264",
                    "profile": "High",
                    "width": int(width),
                    "height": int(height),
                    "r_frame_rate": fps,
                    "avg_frame_rate": fps,
                    "pix_fmt": "yuv420p",
                    "color_space": "bt709",
                    "bit_rate": "4200000",
                }
            )
        if has_audio:
            streams.append(
                {
                    "codec_type": "audio",
                    "codec_name": "mp3" if audio_only else "aac",
                    "channels": 2,
                    "channel_layout": "stereo",
                    "sample_rate": "44100" if audio_only else "48000",
                    "bit_rate": "192000",
                }
            )
        chapters = []
        raw_chapters = os.environ.get("FAKE_FFPROBE_CHAPTERS")
        if raw_chapters:
            chapters = json.loads(raw_chapters)
        tags = {}
        if os.environ.get("FAKE_FFPROBE_TAG_TITLE"):
            tags["title"] = os.environ["FAKE_FFPROBE_TAG_TITLE"]
        if os.environ.get("FAKE_FFPROBE_TAG_ARTIST"):
            tags["artist"] = os.environ["FAKE_FFPROBE_TAG_ARTIST"]
        if os.environ.get("FAKE_FFPROBE_TAG_ALBUM"):
            tags["album"] = os.environ["FAKE_FFPROBE_TAG_ALBUM"]
        payload = {
            "format": {
                "format_name": "mp3" if audio_only else "mov,mp4",
                "duration": duration,
                "size": "12582912",
                "bit_rate": "192000" if audio_only else "4400000",
                "tags": tags,
            },
            "streams": streams,
            "chapters": chapters,
        }
        print(json.dumps(payload))
    else:
        if not audio_only:
            print("codec_type=video")
            print("width=%s" % width)
            print("height=%s" % height)
            print("r_frame_rate=%s" % fps)
        print("duration=%s" % duration)
        if has_audio:
            print("codec_type=audio")
            print("index=%s" % ("0" if audio_only else "1"))
    return int(os.environ.get("FAKE_FFPROBE_STATUS", "0"))


if __name__ == "__main__":
    sys.exit(main())
