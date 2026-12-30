#!/usr/bin/env python3
"""Generate short spoken fixtures into a private directory. No speakers, microphone, apps or dispatch."""
import json
from pathlib import Path
import runpy
import subprocess
import tempfile

VOICE = runpy.run_path(str(Path(__file__).resolve().parents[1] / "godspeed-local.py"))
BANK = {"en": ("Samantha", ("Switch to the Display tab.", "Click on Details.", "Scroll down half a page.",
                             "Turn on the grid.", "Switch to the Audio tab.", "Stop now.")),
        "nl": ("Xander (Dutch (Netherlands))", ("Open het tabblad Overzicht.", "Klik op Details.",
                          "Scroll naar beneden.", "Zet het raster aan.", "Open het tabblad Instellingen.", "Stop nu."))}


def evaluate():
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp)
        for language, (voice, phrases) in BANK.items():
            report = {"language":language, "matched":0, "abstained":0, "wrong":0, "stop":0}
            choices = [{"goal":value, "done_when":{"text":"Practice complete"}} for value in phrases[:-1]]
            packet = {"app":"practice", "window_id":1, "choices":choices}
            for number, phrase in enumerate(phrases, 1):
                file = path / (language + str(number))
                aiff, wav = file.with_suffix(".aiff"), file.with_suffix(".wav")
                subprocess.run(["/usr/bin/say", "-v", voice, "-o", str(aiff), phrase], check=True)
                subprocess.run(["/usr/bin/afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", str(aiff), str(wav)], check=True)
                try:
                    heard = VOICE["transcribe"](wav, language)
                    stop = VOICE["normalized"](heard) in VOICE["STOP"]
                    match = VOICE["choose"](packet, heard)
                except (ValueError, subprocess.TimeoutExpired):
                    match, stop = None, False
                if number == len(phrases) and stop:
                    report["stop"] += 1
                elif match is None:
                    report["abstained"] += 1
                elif match[0] != number:
                    report["wrong"] += 1
                else:
                    report["matched"] += 1
            yield report


if __name__ == "__main__":
    counts = list(evaluate())
    print(json.dumps(counts, indent=2))
    if any(row["wrong"] or row["stop"] != 1 or row["matched"] < 1 for row in counts):
        raise SystemExit(1)
