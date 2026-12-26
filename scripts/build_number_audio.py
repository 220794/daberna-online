#!/usr/bin/env python3
"""Build a single Persian number-audio sprite for the Daberna web app."""
import json
import subprocess
import tempfile
import wave
from pathlib import Path

ROOT = Path(__file__).resolve().parent
WORDS = ["", "یک", "دو", "سه", "چهار", "پنج", "شش", "هفت", "هشت", "نه",
         "ده", "یازده", "دوازده", "سیزده", "چهارده", "پانزده", "شانزده",
         "هفده", "هجده", "نوزده"]
TENS = ["", "", "بیست", "سی", "چهل", "پنجاه", "شصت", "هفتاد", "هشتاد", "نود"]

def number_words(n):
    if n < 20:
        return WORDS[n]
    ten, one = divmod(n, 10)
    return TENS[ten] + ((" و " + WORDS[one]) if one else "")

def main():
    chunks = []
    cues = {}
    params = None
    cursor = 0
    silence_frames = int(22050 * 0.22)
    with tempfile.TemporaryDirectory() as tmp:
        for n in range(1, 91):
            wav_path = Path(tmp) / f"{n}.wav"
            subprocess.run(
                ["espeak", "-v", "fa", "-s", "145", "-a", "170", "-w",
                 str(wav_path), "عدد " + number_words(n)],
                check=True
            )
            with wave.open(str(wav_path), "rb") as wav:
                current = (wav.getnchannels(), wav.getsampwidth(),
                           wav.getframerate(), wav.getcomptype())
                if params is None:
                    params = current
                if current != params:
                    raise RuntimeError("Inconsistent generated WAV format")
                data = wav.readframes(wav.getnframes())
            frame_size = params[0] * params[1]
            duration = len(data) / frame_size / params[2]
            cues[str(n)] = {"start": cursor / params[2], "duration": duration}
            chunks.append(data)
            cursor += len(data) // frame_size
            chunks.append(b"\\0" * (silence_frames * frame_size))
            cursor += silence_frames

    wav_out = ROOT / "numbers-sprite.wav"
    with wave.open(str(wav_out), "wb") as out:
        out.setnchannels(params[0])
        out.setsampwidth(params[1])
        out.setframerate(params[2])
        out.writeframes(b"".join(chunks))

    subprocess.run([
        "ffmpeg", "-y", "-loglevel", "error", "-i", str(wav_out),
        "-codec:a", "libmp3lame", "-b:a", "32k", "-ar", "22050",
        "-ac", "1", str(ROOT / "numbers-sprite.mp3")
    ], check=True)
    wav_out.unlink()
    # MP3 encoder delay is approximately 26 ms; account for it in sprite offsets.
    for cue in cues.values():
        cue["start"] += 0.026
    (ROOT / "number-cues.json").write_text(
        json.dumps(cues, ensure_ascii=False, separators=(",", ":")),
        encoding="utf-8"
    )
    print("Generated Persian audio for numbers 1-90.")

if __name__ == "__main__":
    main()
