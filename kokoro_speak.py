"""Speak text offline using a local Kokoro-82M TTS directory.

Called by text_to_speech.lua via hs.task.

Two runtime layouts are supported (picked by what KOKORO_TTS_DIR contains):
    ONNX (default; ./install.sh downloads it into ~/.hammerspoon/.kokoro):
        .venv/bin/python                    onnxruntime, numpy, phonemizer, espeakng-loader
        weights/Kokoro-82M-v1.0-ONNX/       config.json, tokenizer.json,
                                            onnx/model_quantized.onnx, voices/<voice>.bin
        Files come from huggingface.co/onnx-community/Kokoro-82M-v1.0-ONNX (q8 export).
        Pipeline (as kokoro-js does it): espeak-ng phonemes -> tokenizer.json vocab ->
        style row picked by token count -> {input_ids, style, speed} -> 24 kHz audio.
    MLX (custom; used when <dir>/engines.py exists):
        .venv/bin/python, engines.py, specs.py, weights/Kokoro-82M-bf16/

Configuration (via CLI flags, process environment, or ~/.hammerspoon/.env):
    KOKORO_TTS_DIR       Runtime directory (default: ~/.hammerspoon/.kokoro)
    KOKORO_TTS_MODEL_DIR Optional explicit path to Kokoro model weights directory
    KOKORO_TTS_VOICE     Voice ID (default: bm_george)
    KOKORO_TTS_SPEED     Playback speed multiplier (default: 1.0)

Usage:
    <venv>/bin/python kokoro_speak.py [--dir <path>] [--voice <name>] [--volume 0.0-1.0] < text
    <venv>/bin/python kokoro_speak.py [--dir <path>] --out <file.wav> < text   # write, do not play
    <venv>/bin/python kokoro_speak.py [--dir <path>] --check   # verify paths only

Offline only (HF_HUB_OFFLINE=1). Text is split by sentence; chunk N+1 is
synthesised while chunk N plays via afplay so audio starts quickly.

stdout markers read by Lua: "PLAYING" once the first chunk starts, "DONE" at the end.
Exit codes: 0 ok, 3 model/voice/venv files missing, 4 model load failed,
5 synth/playback failed, 143 stopped (SIGTERM from Lua: active afplay is killed too).
"""
from __future__ import annotations

import os

# Before any HF / transformers import: never touch the network.
os.environ.setdefault("HF_HUB_OFFLINE", "1")
os.environ.setdefault("TRANSFORMERS_OFFLINE", "1")
os.environ.setdefault("HF_HUB_DISABLE_TELEMETRY", "1")
os.environ.setdefault("TQDM_DISABLE", "1")

import re
import shutil
import signal
import subprocess
import sys
import tempfile
import wave
from pathlib import Path

AFPLAY = "/usr/bin/afplay"
VOLUME_FILE = Path("/tmp/hammerspoon_kokoro_volume")  # Lua writes it; read before each chunk
TMP_PREFIX = "hs-kokoro-tts-"  # Lua's stop pkills "afplay.*hs-kokoro-tts-" as a backstop

MAX_CHUNK = 300  # chars; short first chunk = fast time-to-first-audio
FIRST_CHUNK = 120

DEFAULT_DIR = Path.home() / ".hammerspoon" / ".kokoro"
MLX_MODEL_SUBDIR = "weights/Kokoro-82M-bf16"
ONNX_MODEL_SUBDIR = "weights/Kokoro-82M-v1.0-ONNX"
ONNX_MODEL_FILE = "onnx/model_quantized.onnx"
ONNX_SAMPLE_RATE = 24000
ONNX_STYLE_DIM = 256
ONNX_MAX_TOKENS = 510  # the model reads 512 ids: pad + 510 phoneme tokens + pad
# Voice prefix -> espeak-ng language (Japanese / Chinese voices need other phonemizers).
ESPEAK_LANGS = {"a": "en-us", "b": "en-gb", "e": "es", "f": "fr-fr", "h": "hi", "i": "it", "p": "pt-br"}

_player: subprocess.Popen | None = None
_tmpdir: str | None = None


def _parse_dotenv(env_path: Path, values: dict[str, str]) -> None:
    if not env_path.is_file():
        return
    try:
        for raw in env_path.read_text(encoding="utf-8", errors="ignore").splitlines():
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            if line.startswith("export "):
                line = line[len("export "):].strip()
            if "=" not in line:
                continue
            key, val = line.split("=", 1)
            key = key.strip()
            val = val.strip().strip("\"'")
            if key and val and key not in values:
                values[key] = val
    except OSError:
        pass


def _load_dotenv_values() -> dict[str, str]:
    """Read key=value pairs from ~/.hammerspoon/.env (and optional ENV_FILE)."""
    values: dict[str, str] = {}
    _parse_dotenv(Path.home() / ".hammerspoon" / ".env", values)
    extra = values.get("ENV_FILE") or os.environ.get("ENV_FILE")
    if extra:
        _parse_dotenv(Path(os.path.expanduser(extra)), values)
    return values


def _get_cfg(key: str, default: str = "", dotenv: dict[str, str] | None = None) -> str:
    val = os.environ.get(key)
    if val:
        return val
    if dotenv and key in dotenv:
        return dotenv[key]
    return default


def is_mlx_runtime(base_dir: Path | None) -> bool:
    """A custom MLX runtime ships engines.py; everything else is the ONNX layout."""
    return base_dir is not None and (base_dir / "engines.py").exists()


def resolve_config(args: list[str]) -> tuple[Path | None, Path | None, str, Path | None, float]:
    dotenv = _load_dotenv_values()

    dir_arg = None
    if "--dir" in args:
        idx = args.index("--dir")
        if idx + 1 < len(args):
            dir_arg = args[idx + 1]
    base_raw = dir_arg or _get_cfg("KOKORO_TTS_DIR", "", dotenv)
    base_dir = Path(os.path.expanduser(base_raw)) if base_raw else DEFAULT_DIR
    mlx = is_mlx_runtime(base_dir)

    model_raw = _get_cfg("KOKORO_TTS_MODEL_DIR", "", dotenv)
    if model_raw:
        model_dir = Path(os.path.expanduser(model_raw))
    else:
        model_dir = base_dir / (MLX_MODEL_SUBDIR if mlx else ONNX_MODEL_SUBDIR)

    voice_arg = None
    if "--voice" in args:
        idx = args.index("--voice")
        if idx + 1 < len(args):
            voice_arg = args[idx + 1]
    voice = voice_arg or _get_cfg("KOKORO_TTS_VOICE", "bm_george", dotenv)

    voice_file = model_dir / "voices" / (f"{voice}.safetensors" if mlx else f"{voice}.bin")

    speed_raw = _get_cfg("KOKORO_TTS_SPEED", "1.0", dotenv)
    try:
        speed = float(speed_raw)
    except ValueError:
        speed = 1.0

    return base_dir, model_dir, voice, voice_file, speed


def required_paths(base_dir: Path | None, model_dir: Path | None, voice_file: Path | None) -> list[Path]:
    if base_dir is None or model_dir is None or voice_file is None:
        return []
    if not is_mlx_runtime(base_dir):
        return [
            model_dir / "tokenizer.json",
            model_dir / ONNX_MODEL_FILE,
            voice_file,
            Path(AFPLAY),
        ]
    return [
        base_dir / "engines.py",
        base_dir / "specs.py",
        model_dir / "config.json",
        model_dir / "kokoro-v1_0.safetensors",
        voice_file,
        Path(AFPLAY),
    ]


def missing_paths(base_dir: Path | None, model_dir: Path | None, voice_file: Path | None) -> list[str]:
    if base_dir is None:
        return ["KOKORO_TTS_DIR not configured"]
    return [str(p) for p in required_paths(base_dir, model_dir, voice_file) if not p.exists()]


# ----------------------------------------------------------------------------- text
def _split_long(s: str, limit: int) -> list[str]:
    """Split a too-long sentence at the comma/semicolon (else space) nearest the limit."""
    out: list[str] = []
    while len(s) > limit:
        cut = max(s.rfind(", ", 0, limit), s.rfind("; ", 0, limit), s.rfind(": ", 0, limit))
        if cut < limit // 3:
            cut = s.rfind(" ", 0, limit)
        if cut <= 0:
            cut = limit
        out.append(s[: cut + 1].strip())
        s = s[cut + 1 :].strip()
    if s:
        out.append(s)
    return out


def chunk_text(text: str) -> list[str]:
    """Sentence chunks: the first is short (fast start), later ones packed up to MAX_CHUNK chars."""
    text = re.sub(r"[ \t]+", " ", text.replace("\r", "")).strip()
    sentences: list[str] = []
    for para in re.split(r"\n\s*\n|\n", text):
        para = para.strip()
        if not para:
            continue
        for s in re.split(r"(?<=[.!?…])[\"')\]]*\s+", para):
            s = s.strip()
            if s:
                sentences.extend(_split_long(s, MAX_CHUNK))
    chunks: list[str] = []
    for s in sentences:
        limit = FIRST_CHUNK if len(chunks) == 1 else MAX_CHUNK  # only the first chunk stays short
        if chunks and len(chunks[-1]) + 1 + len(s) <= limit:
            chunks[-1] = f"{chunks[-1]} {s}"
        else:
            chunks.append(s)
    return chunks


# ----------------------------------------------------------------------------- audio
def write_wav(path: str, audio, sr: int) -> None:
    import numpy as np

    pcm = (np.clip(audio, -1.0, 1.0) * 32767.0).astype("<i2")
    with wave.open(path, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(sr)
        w.writeframes(pcm.tobytes())


def read_volume(default: float) -> float:
    try:
        return max(0.0, min(1.0, float(VOLUME_FILE.read_text().strip())))
    except (OSError, ValueError):
        return default


def wait_player() -> int:
    global _player
    if _player is None:
        return 0
    rc = _player.wait()
    _player = None
    return rc


def cleanup() -> None:
    if _player is not None and _player.poll() is None:
        _player.kill()
    if _tmpdir:
        shutil.rmtree(_tmpdir, ignore_errors=True)


def on_term(signum, _frame) -> None:
    cleanup()
    os._exit(128 + signum)


# ----------------------------------------------------------------------------- ONNX engine
def normalize_english(text: str) -> str:
    """kokoro-js's English text normalization (titles, years, times, money, decimals)."""

    def split_num(m: re.Match) -> str:
        e = m.group(0)
        if "." in e:
            return e
        if ":" in e:
            a, t = (int(x) for x in e.split(":"))
            return f"{a} o'clock" if t == 0 else (f"{a} oh {t}" if t < 10 else f"{a} {t}")
        a = int(e[:4])
        if a < 1100 or a % 1000 < 10:
            return e
        t, r, n = e[:2], int(e[2:4]), ("s" if e.endswith("s") else "")
        if 100 <= a % 1000 <= 999:
            if r == 0:
                return f"{t} hundred{n}"
            if r < 10:
                return f"{t} oh {r}{n}"
        return f"{t} {r}{n}"

    def money(m: re.Match) -> str:
        e = m.group(0)
        unit = "dollar" if e[0] == "$" else "pound"
        try:
            float(e[1:])
        except ValueError:
            return f"{e[1:]} {unit}s"
        if "." not in e:
            return f"{e[1:]} {unit}{'' if e[1:] == '1' else 's'}"
        t, r = e[1:].split(".")
        n = int(r.ljust(2, "0"))
        small = ("cent" if n == 1 else "cents") if e[0] == "$" else ("penny" if n == 1 else "pence")
        return f"{t} {unit}{'' if t == '1' else 's'} and {n} {small}"

    def point_num(m: re.Match) -> str:
        a, t = m.group(0).split(".")
        return f"{a} point {' '.join(t)}"

    for old, new in (("‘", "'"), ("’", "'"), ("«", "“"), ("»", "”"), ("“", '"'), ("”", '"'),
                     ("(", "«"), (")", "»"), ("、", ", "), ("。", ". "), ("！", "! "),
                     ("，", ", "), ("：", ": "), ("；", "; "), ("？", "? ")):
        text = text.replace(old, new)
    text = re.sub(r"[^\S \n]", " ", text)
    text = re.sub(r"  +", " ", text)
    text = re.sub(r"(?<=\n) +(?=\n)", "", text)
    text = re.sub(r"\bD[Rr]\.(?= [A-Z])", "Doctor", text)
    text = re.sub(r"\b(?:Mr\.|MR\.(?= [A-Z]))", "Mister", text)
    text = re.sub(r"\b(?:Ms\.|MS\.(?= [A-Z]))", "Miss", text)
    text = re.sub(r"\b(?:Mrs\.|MRS\.(?= [A-Z]))", "Mrs", text)
    text = re.sub(r"\betc\.(?! [A-Z])", "etc", text, flags=re.IGNORECASE)
    text = re.sub(r"\b(y)eah?\b", r"\1e'a", text, flags=re.IGNORECASE)
    text = re.sub(r"\d*\.\d+|\b\d{4}s?\b|(?<!:)\b(?:[1-9]|1[0-2]):[0-5]\d\b(?!:)", split_num, text)
    text = re.sub(r"(?<=\d),(?=\d)", "", text)
    text = re.sub(r"[$£]\d+(?:\.\d+)?(?: hundred| thousand| (?:[bm]|tr)illion)*\b|[$£]\d+\.\d\d?\b",
                  money, text, flags=re.IGNORECASE)
    text = re.sub(r"\d*\.\d+", point_num, text)
    text = re.sub(r"(?<=\d)-(?=\d)", " to ", text)
    text = re.sub(r"(?<=\d)S", " S", text)
    text = re.sub(r"(?<=[BCDFGHJ-NP-TV-Z])'?s\b", "'S", text)
    text = re.sub(r"(?<=X')S\b", "s", text)
    text = re.sub(r"(?:[A-Za-z]\.){2,} [a-z]", lambda m: m.group(0).replace(".", "-"), text)
    text = re.sub(r"(?<=[A-Z])\.(?=[A-Z])", "-", text, flags=re.IGNORECASE)
    return text.strip()


def post_process_phonemes(ph: str, lang: str) -> str:
    """kokoro-js's fix-ups of espeak-ng output, so the phonemes match Kokoro's alphabet."""
    if not lang.startswith("en"):
        return re.sub(r"[-^]", "", ph).replace("ʲ", "j").strip()
    ph = (ph.replace("kəkˈoːɹoʊ", "kˈoʊkəɹoʊ").replace("kəkˈɔːɹəʊ", "kˈəʊkəɹəʊ")
            .replace("ʲ", "j").replace("r", "ɹ").replace("x", "k").replace("ɬ", "l"))
    ph = re.sub(r"(?<=[a-zɹː])(?=hˈʌndɹɪd)", " ", ph)
    ph = re.sub(r' z(?=[;:,.!?¡¿—…"«»“” ]|$)', "z", ph)
    if lang == "en-us":
        ph = re.sub(r"(?<=nˈaɪn)ti(?!ː)", "di", ph)
    return ph.strip()


def split_tokens(phonemes: str, vocab: dict[str, int], limit: int = ONNX_MAX_TOKENS) -> list[list[int]]:
    """Token ids for a phoneme string, cut at a space when longer than the model reads."""
    out: list[list[int]] = []
    rest = [c for c in phonemes if c in vocab]
    while len(rest) > limit:
        cut = limit
        for i in range(limit, limit // 2, -1):
            if rest[i - 1] == " ":
                cut = i
                break
        out.append([vocab[c] for c in rest[:cut]])
        rest = rest[cut:]
    if rest:
        out.append([vocab[c] for c in rest])
    return out


class OnnxKokoro:
    """Kokoro-82M (onnx-community q8 export) on onnxruntime's CPU provider."""

    def __init__(self, model_dir: Path, voice: str, voice_file: Path):
        import json

        import espeakng_loader
        import numpy as np
        import onnxruntime as ort
        from phonemizer.backend import EspeakBackend
        from phonemizer.backend.espeak.wrapper import EspeakWrapper

        self.np = np
        self.lang = ESPEAK_LANGS.get(voice[:1])
        if self.lang is None:
            raise ValueError(f"voice {voice}: no espeak-ng language for prefix '{voice[:1]}'")

        # espeak-ng library + data come from the espeakng-loader wheel (no Homebrew needed).
        EspeakWrapper.set_library(espeakng_loader.get_library_path())
        if hasattr(EspeakWrapper, "set_data_path"):
            EspeakWrapper.set_data_path(espeakng_loader.get_data_path())
        else:
            os.environ["ESPEAK_DATA_PATH"] = espeakng_loader.get_data_path()
        self.backend = EspeakBackend(self.lang, preserve_punctuation=True, with_stress=True)

        with open(model_dir / "tokenizer.json", encoding="utf-8") as fp:
            self.vocab: dict[str, int] = json.load(fp)["model"]["vocab"]

        table = np.fromfile(voice_file, dtype="<f4")
        if table.size < ONNX_STYLE_DIM or table.size % ONNX_STYLE_DIM != 0:
            raise ValueError(f"{voice_file.name} is not a Kokoro style table")
        self.styles = table.reshape(-1, ONNX_STYLE_DIM)  # 510 rows; the row is picked by token count

        opts = ort.SessionOptions()
        opts.log_severity_level = 3
        self.session = ort.InferenceSession(
            str(model_dir / ONNX_MODEL_FILE), sess_options=opts, providers=["CPUExecutionProvider"]
        )

    def phonemize(self, text: str) -> str:
        if self.lang.startswith("en"):
            text = normalize_english(text)
        ph = self.backend.phonemize([text], strip=True)[0]
        return post_process_phonemes(ph, self.lang)

    def synth(self, text: str, speed: float):
        np = self.np
        speed = min(2.0, max(0.25, speed))
        parts = []
        for tokens in split_tokens(self.phonemize(text), self.vocab):
            row = min(len(tokens), len(self.styles) - 1)
            out = self.session.run(None, {
                "input_ids": np.array([[0, *tokens, 0]], dtype=np.int64),
                "style": self.styles[row : row + 1].astype(np.float32),
                "speed": np.array([speed], dtype=np.float32),
            })
            parts.append(np.asarray(out[0], dtype=np.float32).ravel())
        if not parts:  # nothing speakable (e.g. only symbols): a short silence keeps playback going
            return np.zeros(ONNX_SAMPLE_RATE // 10, dtype=np.float32), ONNX_SAMPLE_RATE
        return np.concatenate(parts), ONNX_SAMPLE_RATE


# ----------------------------------------------------------------------------- MLX engine
def load_engine(base_dir: Path):
    if str(base_dir) not in sys.path:
        sys.path.append(str(base_dir))  # append: never shadow stdlib / this folder
    import specs  # noqa: E402
    import engines  # noqa: E402

    specs.configure_offline_env()
    eng = engines.KokoroEngine()
    eng.load()
    return eng, engines


def synth(eng, engines_mod, text: str, voice: str, voice_file: Path, speed: float):
    lang = "b" if voice.startswith("b") else "a"
    return engines_mod._collect(
        eng.model.generate(text=text, voice=str(voice_file), speed=speed, lang_code=lang)
    )


def main() -> int:
    global _player, _tmpdir
    signal.signal(signal.SIGTERM, on_term)
    signal.signal(signal.SIGINT, on_term)

    args = sys.argv[1:]
    base_dir, model_dir, voice, voice_file, speed = resolve_config(args)
    missing = missing_paths(base_dir, model_dir, voice_file)

    if "--check" in args:
        print("MISSING " + " | ".join(missing) if missing else "OK")
        return 3 if missing else 0
    if missing:
        print("Kokoro files missing: " + " | ".join(missing), file=sys.stderr)
        return 3

    volume = 1.0
    if "--volume" in args:
        try:
            volume = float(args[args.index("--volume") + 1])
        except (IndexError, ValueError):
            pass

    out_path = None
    if "--out" in args:
        idx = args.index("--out")
        if idx + 1 < len(args):
            out_path = args[idx + 1]

    chunks = chunk_text(sys.stdin.read())
    if not chunks:
        print("DONE", flush=True)
        return 0

    assert base_dir is not None and model_dir is not None and voice_file is not None
    try:
        if is_mlx_runtime(base_dir):
            eng, engines_mod = load_engine(base_dir)

            def synth_chunk(chunk: str):
                return synth(eng, engines_mod, chunk, voice, voice_file, speed)
        else:
            onnx_eng = OnnxKokoro(model_dir, voice, voice_file)

            def synth_chunk(chunk: str):
                return onnx_eng.synth(chunk, speed)
    except Exception as e:  # noqa: BLE001 - any load failure means "use the fallback engine"
        print(f"Kokoro load failed: {type(e).__name__}: {e}", file=sys.stderr)
        return 4

    if out_path:  # write one WAV instead of playing (self-test / scripting)
        try:
            import numpy as np

            parts = [synth_chunk(chunk) for chunk in chunks]
            write_wav(out_path, np.concatenate([a for a, _ in parts]), parts[0][1])
        except Exception as e:  # noqa: BLE001
            print(f"Kokoro synth failed: {type(e).__name__}: {e}", file=sys.stderr)
            return 5
        print("DONE", flush=True)
        return 0

    _tmpdir = tempfile.mkdtemp(prefix=TMP_PREFIX)
    try:
        for i, chunk in enumerate(chunks):
            audio, sr = synth_chunk(chunk)
            wav = os.path.join(_tmpdir, f"{i:04d}.wav")
            write_wav(wav, audio, sr)
            if wait_player() not in (0, None):
                raise RuntimeError("afplay failed")
            _player = subprocess.Popen([AFPLAY, "-v", f"{read_volume(volume):.2f}", wav])
            if i == 0:
                print("PLAYING", flush=True)
        if wait_player() != 0:
            raise RuntimeError("afplay failed")
    except Exception as e:  # noqa: BLE001
        print(f"Kokoro synth/playback failed: {type(e).__name__}: {e}", file=sys.stderr)
        return 5
    finally:
        cleanup()
    print("DONE", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
