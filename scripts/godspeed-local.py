#!/usr/bin/env python3
"""A final utterance selects a host-supplied command. No microphone, listening service or cloud."""
import argparse
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import unicodedata
import wave

DRIVER = Path("/Applications/GODSPEED.app/Contents/MacOS/OpenComputerUse")
MODELS = Path.home() / "bin/nanoattention"
MAX_AUDIO = 16
MAX_PACKET = 65536
FORBIDDEN = re.compile(
    r"(?i)\b(?:not|never|instead|don't|then|and|or|als|en|dan|of|niet|nooit|daarna|send|share|remove|"
    r"pay|buy|confirm|install|delete|allow|approve|verwijder|verzenden|verstuur|betaal|betalen|toestaan|"
    r"password|wachtwoord|auth|api.key|secret|token|otp|security|privacy|beveiliging)\b"
)
STOP = {"stop", "stop now", "cancel", "stop nu", "annuleer"}


def unique(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError
        result[key] = value
    return result


def normalized(phrase):
    if not isinstance(phrase, str) or not phrase.isprintable() or len(phrase) > 160:
        raise ValueError
    phrase = " ".join(unicodedata.normalize("NFC", phrase).casefold().split())
    if phrase[-1:] in (".", "?", "!"):
        phrase = phrase[:-1]
    if not phrase or any(ch not in " -'" and not ch.isalnum() for ch in phrase) or FORBIDDEN.search(phrase):
        raise ValueError
    return phrase


def choose(packet, heard):
    if not isinstance(packet, dict) or set(packet) != {"app", "window_id", "choices"}:
        raise ValueError
    target = packet["app"]
    window = packet["window_id"]
    if (not isinstance(target, str) or not target.strip() or not target.isprintable() or len(target) > 200
            or type(window) is not int or not 0 < window <= 2**32 - 1):
        raise ValueError
    choices = packet["choices"]
    if not isinstance(choices, list) or not 1 <= len(choices) <= 16:
        raise ValueError
    matches = {}
    for number, option in enumerate(choices, 1):
        if not isinstance(option,dict) or set(option) != {"goal", "done_when"}:
            raise ValueError
        key = normalized(option["goal"])
        if key in matches or key in STOP:
            raise ValueError
        check = option["done_when"]
        if not isinstance(check,dict) or not (
                set(check) == {"text"} and isinstance(check["text"],str) and 5 <= len(check["text"].strip()) <= 300
                or set(check) == {"control","state"} and check["state"] in ("checked","unchecked")
                and isinstance(check["control"],str) and 1 <= len(check["control"].strip()) <= 100):
            raise ValueError
        matches[key] = (number, {"app":target, "window_id":window, **option, "inference":"command", "max_steps":1, "time_budget_s":8, "strict_background":True})
    return matches.get(normalized(heard))


def transcribe(filename, lang):
    info = filename.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_size > 1024**2 or info.st_size < 45:
        raise ValueError
    # Re-encode just the PCM into a private, bounded WAV. No tags, symlinks or input path reach a recognizer.
    with tempfile.TemporaryDirectory(prefix="godspeed-command-") as root:
        clip = Path(root) / "utterance.wav"
        with wave.open(str(filename), "rb") as source:
            frames = source.getnframes()
            if (source.getnchannels(), source.getsampwidth(), source.getframerate()) != (1,2,16000) or not 1600 <= frames <= MAX_AUDIO*16000:
                raise ValueError
            pcm = source.readframes(frames)
            if len(pcm) != frames*2 or not any(pcm):
                raise ValueError
        with wave.open(str(clip), "wb") as output:
            output.setparams((1,2,16000,0,"NONE","not compressed"))
            output.writeframes(pcm)
        if lang == "en":
            runner = shutil.which("whisper-cli") or str(Path.home() / "homebrew/bin/whisper-cli")
            model = MODELS / "models/whisper/ggml-base.en.bin"
            command = [runner, "-m", str(model), "-f", str(clip), "-l", "en", "-ng", "-t", "2", "-np", "-nt", "-nf"]
        else:
            command = [str(MODELS / "nano"), "cohere", "transcribe", str(MODELS/"models/cohere-transcribe-2.0-nano-q8"),
                       str(clip), "--json", "--lang=nl", "--use-8x32", "--reference"]
        proc = subprocess.run(command, stdin=subprocess.DEVNULL, capture_output=True, timeout=35)
        if proc.returncode or len(proc.stdout) > 65536:
            raise ValueError
        text = proc.stdout.decode().strip()
        if lang == "nl":
            text = json.loads(text.splitlines()[-1], object_pairs_hook=unique)["text"]
        if not isinstance(text,str) or not text.strip():
            raise ValueError
        return text.strip()


def run(arguments, driver=DRIVER):
    spec = importlib.util.spec_from_file_location("receipt", Path(__file__).resolve().with_name("godspeed-receipt.py"))
    receipts = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(receipts)
    env = dict(os.environ, OPEN_COMPUTER_USE_BACKGROUND_ONLY="1", OPEN_COMPUTER_USE_MODEL_HELPERS="0",
               OPEN_COMPUTER_USE_FOCUS_BORROW="0", OPEN_COMPUTER_USE_ALLOW_GLOBAL_POINTER_FALLBACKS="0",
               OPEN_COMPUTER_USE_RECIPES="0", OPEN_COMPUTER_USE_LEARNING_LOG="0",
               OPEN_COMPUTER_USE_TRAJECTORY_LOG="0")
    with tempfile.NamedTemporaryFile(mode="w", suffix=".json") as data:
        json.dump(arguments, data, ensure_ascii=True)
        data.flush()
        try:
            child = subprocess.run([str(driver), "call", "handoff", "--args-file", data.name], env=env,
                                   stdin=subprocess.DEVNULL, capture_output=True, timeout=15)
            if len(child.stdout) > receipts.LIMIT:
                return "inspect_before_retry", None
            result = json.loads(child.stdout, object_pairs_hook=unique)
            receipt = receipts.parse(result)
            if receipt and receipt["tool"] == "handoff":
                if (child.returncode == 0 and receipt["terminal"] and
                        receipt["steps"]["total"] == int(receipt["delivered"])):
                    return receipt["status"], receipt["delivered"]
                if (not receipt["terminal"] and not receipt["delivered"] and receipt["steps"]["total"] == 0
                        and result["_meta"].get("godspeed/delivery_state") == "not_sent"):
                    return "unverified", False
        except OSError:
            return "unavailable", False
        except (subprocess.TimeoutExpired, ValueError, TypeError, RecursionError):
            pass
    return "inspect_before_retry", None


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--audio", type=Path, help="final 16 kHz 16-bit mono WAV instead of heard in stdin JSON")
    parser.add_argument("--lang", choices=("en","nl"), default="en")
    parser.add_argument("--run", action="store_true", help="dispatch only the exact matching choice to the installed driver")
    args = parser.parse_args()
    try:
        raw = sys.stdin.buffer.read(MAX_PACKET + 1)
        if len(raw) > MAX_PACKET:
            raise ValueError
        packet = json.loads(raw, object_pairs_hook=unique)
        if not isinstance(packet, dict) or bool(args.audio) == ("heard" in packet):
            raise ValueError
        heard = transcribe(args.audio, args.lang) if args.audio else packet.pop("heard")
        if normalized(heard) in STOP:
            print('{"status":"cancelled","dispatched":false}')
            return 2
        match = choose(packet, heard)
        if not match:
            raise ValueError
        number, request = match
        if not args.run:
            print(json.dumps({"status":"matched", "choice":number, "dispatched":False}))
            return 0
        status, delivered = run(request)
        print(json.dumps({"status":status, "choice":number, "dispatched":delivered}))
        return 0 if status in ("verified", "already_satisfied") else (2 if delivered is False else 1)
    except (OSError, ValueError, IndexError, KeyError, TypeError, RecursionError, EOFError, wave.Error, subprocess.TimeoutExpired):
        print('{"status":"no_match_or_invalid_input","dispatched":false}')
        return 2


if __name__ == "__main__":
    sys.exit(main())
