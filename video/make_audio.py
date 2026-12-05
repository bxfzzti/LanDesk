#!/usr/bin/env python3
"""
Generate LanDesk 9:16 promo voiceover (zh-CN-YunxiNeural via uvx edge-tts),
synthesized minimalist ambient background music, mixed master audio (M4A),
and deterministic timeline.json for video/render.mjs.
"""

import json
import math
import os
import re
import struct
import subprocess
import sys
import wave

ROOT_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BUILD_DIR = os.path.join(ROOT_DIR, "build", "video")
os.makedirs(BUILD_DIR, exist_ok=True)

FPS = 30
SAMPLE_RATE = 48000
VOICE = "zh-CN-YunxiNeural"
RATE = "+6%"

SCENES = [
    {
        "id": "hook",
        "text": "家里有两台 Mac，远程桌面却又卡又糊，还要登录账号、开会员？",
        "pad_pre": 0.25,
        "pad_post": 0.45,
    },
    {
        "id": "brand",
        "text": "试试开源免费的 LanDesk，一款专为 macOS 打造的局域网原生远程桌面。",
        "pad_pre": 0.25,
        "pad_post": 0.45,
    },
    {
        "id": "perf",
        "text": "全链路苹果原生硬编硬解，六十帧零缓冲直出，延迟不到五毫秒。连十年前的老款英特尔 Mac，也能满帧清凉运行。",
        "pad_pre": 0.25,
        "pad_post": 0.45,
    },
    {
        "id": "features",
        "text": "自带自适应 Retina 虚拟屏，无黑边不发虚。完整支持苹果触摸板手势、系统声音同步、双向剪贴板和拖拽传文件。",
        "pad_pre": 0.25,
        "pad_post": 0.45,
    },
    {
        "id": "security",
        "text": "全程局域网 TLS 加密直连，像隔空投送一样弹窗确认信任，三步就能上手，不经过任何第三方服务器。",
        "pad_pre": 0.25,
        "pad_post": 0.45,
    },
    {
        "id": "cta",
        "text": "打开官网 desk.dayai.vip，三点六兆一键免费下载，欢迎分享给身边的 Mac 朋友。",
        "pad_pre": 0.25,
        "pad_post": 1.30,
    },
]


def run(cmd):
    res = subprocess.run(cmd, capture_output=True, text=True)
    if res.returncode != 0:
        print("Command failed:", " ".join(cmd), file=sys.stderr)
        print(res.stdout, file=sys.stderr)
        print(res.stderr, file=sys.stderr)
        sys.exit(res.returncode)
    return res


def probe_duration(path):
    res = run([
        "ffprobe", "-v", "error",
        "-show_entries", "format=duration",
        "-of", "default=noprint_wrappers=1:nokey=1",
        path,
    ])
    return float(res.stdout.strip())


def split_subtitle_chunks(text, max_units=16):
    """Split Chinese+ASCII text into short balanced chunks without breaking ASCII words."""
    # First split on sentence/clause punctuation
    raw_clauses = [c.strip() for c in re.split(r"[，。？！、；]+", text) if c.strip()]

    def visual_len(s):
        # Count CJK as 1.0, ASCII token chars as 0.55
        total = 0.0
        for ch in s:
            total += 0.55 if ord(ch) < 128 else 1.0
        return total

    def tokenize(s):
        return re.findall(r"[A-Za-z0-9._:/+-]+|\s+|.", s)

    chunks = []
    for clause in raw_clauses:
        if visual_len(clause) <= max_units:
            chunks.append(clause)
            continue
        # Balanced split on token boundary
        tokens = tokenize(clause)
        half = visual_len(clause) / 2.0
        best_idx = 1
        best_diff = 1e9
        acc = 0.0
        for i in range(1, len(tokens)):
            acc += visual_len(tokens[i - 1])
            diff = abs(acc - half)
            if diff < best_diff:
                best_diff = diff
                best_idx = i
        left = "".join(tokens[:best_idx]).strip()
        right = "".join(tokens[best_idx:]).strip()
        for part in (left, right):
            if part:
                if visual_len(part) <= max_units + 2:
                    chunks.append(part)
                else:
                    # Fallback greedy split on tokens
                    cur = ""
                    for tk in tokenize(part):
                        if cur and visual_len(cur + tk) > max_units:
                            chunks.append(cur.strip())
                            cur = tk
                        else:
                            cur += tk
                    if cur.strip():
                        chunks.append(cur.strip())
    return chunks


def generate_bgm_wav(out_path, duration):
    """Synthesize warm minimalist Apple-keynote ambient chord bed (Cmaj9 -> Am9 -> Fmaj9 -> G6)."""
    total_samples = int(math.ceil(duration * SAMPLE_RATE))

    # Chord frequencies (Hz): warm Rhodes-style voicings
    chords = [
        [261.63, 329.63, 392.00, 493.88, 587.33],  # Cmaj9
        [220.00, 261.63, 329.63, 392.00, 493.88],  # Am9
        [174.61, 220.00, 261.63, 329.63, 392.00],  # Fmaj9
        [196.00, 246.94, 293.66, 329.63, 440.00],  # G6/9
    ]
    chord_len = 4.0  # seconds per chord

    # Gentle arpeggio bell pattern (index into active chord)
    arp_notes = [0, 2, 4, 3, 1, 2, 4, 2]
    beat_len = 0.5  # seconds (120 BPM eighth pulse feel)

    fade_in = 1.5
    fade_out = 2.2

    with wave.open(out_path, "wb") as wf:
        wf.setnchannels(2)
        wf.setsampwidth(2)
        wf.setframerate(SAMPLE_RATE)

        chunk_size = 4096
        two_pi = 2.0 * math.pi
        for start in range(0, total_samples, chunk_size):
            end = min(total_samples, start + chunk_size)
            buf = bytearray((end - start) * 4)
            offset = 0
            for idx in range(start, end):
                t = idx / SAMPLE_RATE
                c_pos = t / chord_len
                c_idx = int(c_pos) % len(chords)
                next_idx = (c_idx + 1) % len(chords)
                c_frac = c_pos - int(c_pos)

                # Smooth crossfade in last 0.6s of each chord
                xfade = 0.0
                if c_frac > 0.85:
                    xfade = (c_frac - 0.85) / 0.15

                cur_chord = chords[c_idx]
                nxt_chord = chords[next_idx]

                pad_l = 0.0
                pad_r = 0.0
                for n_i in range(len(cur_chord)):
                    f1 = cur_chord[n_i]
                    f2 = nxt_chord[n_i]
                    # Subtle stereo detune & gentle LFO breath
                    detune = 1.0018 if (n_i % 2 == 0) else 0.9982
                    w1 = (1.0 - xfade) * (
                        math.sin(two_pi * f1 * t)
                        + 0.18 * math.sin(two_pi * f1 * 2.0 * t)
                    )
                    w2 = xfade * (
                        math.sin(two_pi * f2 * t)
                        + 0.18 * math.sin(two_pi * f2 * 2.0 * t)
                    )
                    w_r = (1.0 - xfade) * math.sin(two_pi * f1 * detune * t) + xfade * math.sin(two_pi * f2 * detune * t)
                    amp = 0.14 if n_i == 0 else 0.085
                    pad_l += (w1 + w2) * amp
                    pad_r += (w_r + 0.15 * w1) * amp

                # Soft plucked electric-piano pulse
                b_pos = t / beat_len
                b_idx = int(b_pos)
                b_frac = (b_pos - b_idx) * beat_len
                note_freq = cur_chord[arp_notes[b_idx % len(arp_notes)]] * 2.0
                env = math.exp(-b_frac * 5.5) * (1.0 - math.exp(-b_frac * 80.0))
                bell = (math.sin(two_pi * note_freq * t) + 0.12 * math.sin(two_pi * note_freq * 3.0 * t)) * env * 0.11
                pan = 0.45 if (b_idx % 2 == 0) else 0.55

                left = pad_l + bell * (1.0 - pan * 0.4)
                right = pad_r + bell * (0.6 + pan * 0.4)

                # Master envelope (fade-in & fade-out)
                master = 1.0
                if t < fade_in:
                    master *= t / fade_in
                if t > duration - fade_out:
                    master *= max(0.0, (duration - t) / fade_out)

                s_l = max(-32767, min(32767, int(left * master * 26000)))
                s_r = max(-32767, min(32767, int(right * master * 26000)))
                struct.pack_into("<hh", buf, offset, s_l, s_r)
                offset += 4
            wf.writeframes(buf)


def main():
    print("1. Generating voice clips with uvx edge-tts...")
    cursor = 0.0
    scenes_meta = []

    for i, sc in enumerate(SCENES):
        mp3_path = os.path.join(BUILD_DIR, f"scene_{i + 1}_{sc['id']}.mp3")
        vtt_path = os.path.join(BUILD_DIR, f"scene_{i + 1}_{sc['id']}.vtt")
        run([
            "uvx", "edge-tts",
            "--voice", VOICE,
            "--rate", RATE,
            "--text", sc["text"],
            "--write-media", mp3_path,
            "--write-subtitles", vtt_path,
        ])
        dur = probe_duration(mp3_path)
        start = round(cursor, 3)
        voice_start = round(cursor + sc["pad_pre"], 3)
        voice_end = round(voice_start + dur, 3)
        end = round(voice_end + sc["pad_post"], 3)
        cursor = end

        chunks = split_subtitle_chunks(sc["text"])
        total_weight = sum(max(1.0, sum(0.55 if ord(c) < 128 else 1.0 for c in ch)) for ch in chunks)
        sub_cursor = voice_start
        subtitles = []
        for idx, ch in enumerate(chunks):
            w = max(1.0, sum(0.55 if ord(c) < 128 else 1.0 for c in ch))
            if idx == len(chunks) - 1:
                sub_end = round(voice_end + 0.15, 3)
            else:
                sub_end = round(sub_cursor + dur * (w / total_weight), 3)
            subtitles.append({
                "text": ch,
                "start": round(sub_cursor, 3),
                "end": sub_end,
            })
            sub_cursor = sub_end

        scenes_meta.append({
            "id": sc["id"],
            "index": i,
            "mp3": mp3_path,
            "start": start,
            "end": end,
            "voiceStart": voice_start,
            "voiceEnd": voice_end,
            "voiceDuration": round(dur, 3),
            "subtitles": subtitles,
        })
        print(f"   Scene {i + 1} ({sc['id']}): {start:.2f}s -> {end:.2f}s (voice {dur:.2f}s, {len(subtitles)} subs)")

    total_duration = round(cursor, 3)
    total_frames = int(math.ceil(total_duration * FPS))
    print(f"Total duration: {total_duration:.2f}s ({total_frames} frames @ {FPS}fps)")

    print("2. Mixing voiceover track...")
    voice_wav = os.path.join(BUILD_DIR, "voice_full.wav")
    ffmpeg_inputs = ["-f", "lavfi", "-t", f"{total_duration:.3f}", "-i", f"anullsrc=r={SAMPLE_RATE}:cl=stereo"]
    filter_parts = ["[0:a]aformat=sample_rates=48000:channel_layouts=stereo[base]"]
    mix_labels = ["[base]"]
    for idx, sc in enumerate(scenes_meta):
        ffmpeg_inputs.extend(["-i", sc["mp3"]])
        delay_ms = int(round(sc["voiceStart"] * 1000))
        lbl = f"[v{idx}]"
        filter_parts.append(
            f"[{idx + 1}:a]aformat=sample_rates=48000:channel_layouts=stereo,adelay={delay_ms}|{delay_ms}{lbl}"
        )
        mix_labels.append(lbl)

    filter_parts.append(
        f"{''.join(mix_labels)}amix=inputs={len(mix_labels)}:duration=first:normalize=0,"
        f"loudnorm=I=-16:TP=-1.5:LRA=9[vout]"
    )
    run([
        "ffmpeg", "-y", *ffmpeg_inputs,
        "-filter_complex", ";".join(filter_parts),
        "-map", "[vout]",
        "-c:a", "pcm_s16le", "-ar", str(SAMPLE_RATE), "-ac", "2",
        voice_wav,
    ])

    print("3. Synthesizing minimalist ambient BGM...")
    bgm_wav = os.path.join(BUILD_DIR, "bgm.wav")
    generate_bgm_wav(bgm_wav, total_duration)

    print("4. Mixing voice + BGM into master_audio.m4a...")
    master_m4a = os.path.join(BUILD_DIR, "master_audio.m4a")
    run([
        "ffmpeg", "-y",
        "-i", voice_wav,
        "-i", bgm_wav,
        "-filter_complex",
        "[0:a]volume=1.0[voice];[1:a]volume=0.14[bgm];[voice][bgm]amix=inputs=2:duration=first:normalize=0[out]",
        "-map", "[out]",
        "-c:a", "aac", "-b:a", "128k", "-ar", str(SAMPLE_RATE), "-ac", "2",
        master_m4a,
    ])

    timeline = {
        "fps": FPS,
        "width": 1080,
        "height": 1920,
        "totalDuration": total_duration,
        "totalFrames": total_frames,
        "audioFile": master_m4a,
        "scenes": [
            {k: v for k, v in sc.items() if k != "mp3"}
            for sc in scenes_meta
        ],
    }
    timeline_path = os.path.join(BUILD_DIR, "timeline.json")
    with open(timeline_path, "w", encoding="utf-8") as f:
        json.dump(timeline, f, ensure_ascii=False, indent=2)
    print(f"5. Wrote timeline to {timeline_path} and audio to {master_m4a}")


if __name__ == "__main__":
    main()
