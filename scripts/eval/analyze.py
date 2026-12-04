#!/usr/bin/env python3
"""Analyze a MyMemory feedback export (the zip made in Settings > 改善用データ).

Reports, in Markdown:
  1. Voice labels vs. segment loudness, and the best "near voice" margin (dB below the
     recording's loud level) for telling the user's own voice apart, compared with the
     margin the app currently uses (manifest.json: near_voice_margin_db).
  2. Media leakage: segments the user marked as TV/video whose words show up in the summary.
  3. Every case flagged as a bad summary, with the note, summary and transcript head.

Standard library only. With --audio, segment loudness is re-measured from the exported
audio via macOS `afconvert`, to check the app's measurement.

Usage:
  python3 scripts/eval/analyze.py mymemory-feedback-XXXX.zip [--audio] [--out report.md]
"""
from __future__ import annotations

import argparse
import array
import atexit
import json
import math
import re
from collections import Counter
import shutil
import statistics
import subprocess
import sys
import tempfile
import wave
import zipfile
from dataclasses import dataclass, field
from pathlib import Path

# These must match Feedback.annotate in iOS/FeedbackModel.swift.
LOUD_QUANTILE = 0.9
QUIET_QUANTILE = 0.1
MIN_LEVELED = 3
MIN_SPREAD_DB = 6.0


@dataclass
class Segment:
    text: str
    start: float
    end: float
    rms_db: float | None
    voice: str | None = None
    rel_db: float | None = None  # rms_db minus the recording's loud level


@dataclass
class Case:
    id: str
    dir: Path
    segments: list[Segment] = field(default_factory=list)
    flagged: bool = False
    note: str = ""
    summary: str = ""
    summary_at_flag: str = ""
    transcript: str = ""


def loud_level(levels: list[float]) -> float | None:
    """The level the app treats as 'loud' for a recording (same rule as the app)."""
    if not levels:
        return None
    s = sorted(levels)
    return s[min(len(s) - 1, int(len(s) * LOUD_QUANTILE))]


def load_export(path: Path) -> tuple[dict, list[Case], Path]:
    """Open a zip or an unzipped folder. Returns (manifest, cases, root)."""
    if path.is_file() and zipfile.is_zipfile(path):
        tmp = Path(tempfile.mkdtemp(prefix="mymemory-feedback-"))
        atexit.register(shutil.rmtree, tmp, ignore_errors=True)  # contains conversations and audio
        with zipfile.ZipFile(path) as z:
            for member in z.namelist():  # refuse paths that escape the folder
                if not (tmp / member).resolve().is_relative_to(tmp.resolve()):
                    raise ValueError(f"unsafe path in zip: {member}")
            z.extractall(tmp)
        path = tmp
    roots = [p.parent for p in path.rglob("manifest.json")] or [path]
    root = roots[0]
    manifest = json.loads((root / "manifest.json").read_text()) if (root / "manifest.json").exists() else {}
    cases = []
    for d in sorted((root / "cases").glob("*")) if (root / "cases").exists() else []:
        if not d.is_dir():
            continue
        c = Case(id=d.name, dir=d)
        if (d / "segments.json").exists():
            for p in json.loads((d / "segments.json").read_text()):
                c.segments.append(Segment(p["text"], float(p["start"]), float(p["end"]), p.get("rmsDB")))
        if (d / "case.json").exists():
            meta = json.loads((d / "case.json").read_text())
            c.flagged = meta.get("flaggedAt") is not None
            c.note = meta.get("note", "")
            c.summary_at_flag = meta.get("summaryAtFlag") or ""
            for k, v in (meta.get("voices") or {}).items():
                i = int(k)
                if 0 <= i < len(c.segments):
                    c.segments[i].voice = v
        c.summary = (d / "summary.txt").read_text() if (d / "summary.txt").exists() else ""
        c.transcript = (d / "transcript.txt").read_text() if (d / "transcript.txt").exists() else ""
        set_relative(c)
        cases.append(c)
    return manifest, cases, root


def annotatable(levels: list[float]) -> bool:
    """Whether the app would mark this recording at all (enough levels and enough spread)."""
    if len(levels) < MIN_LEVELED:
        return False
    s = sorted(levels)
    return s[min(len(s) - 1, int(len(s) * LOUD_QUANTILE))] - s[int(len(s) * QUIET_QUANTILE)] >= MIN_SPREAD_DB


def set_relative(c: Case) -> None:
    levels = [s.rms_db for s in c.segments if s.rms_db is not None]
    # recordings the app leaves unmarked do not count toward the margin
    loud = loud_level(levels) if annotatable(levels) else None
    for s in c.segments:
        s.rel_db = None if loud is None or s.rms_db is None else s.rms_db - loud


def best_margin(points: list[tuple[float, bool]]) -> tuple[float, float, float] | None:
    """points: (relative dB, is_me). Near = rel >= -margin. Returns (margin, balanced acc, acc)."""
    me = [r for r, m in points if m]
    other = [r for r, m in points if not m]
    if not me or not other:
        return None
    best = None
    for tenth in range(0, 301, 5):  # 0.0 .. 30.0 dB in 0.5 dB steps
        margin = tenth / 10
        tpr = sum(r >= -margin for r in me) / len(me)
        tnr = sum(r < -margin for r in other) / len(other)
        acc = (tpr * len(me) + tnr * len(other)) / len(points)
        bal = (tpr + tnr) / 2
        if best is None or bal > best[1] + 1e-9:
            best = (margin, bal, acc)
    return best


def score_margin(points: list[tuple[float, bool]], margin: float) -> tuple[float, float] | None:
    me = [r for r, m in points if m]
    other = [r for r, m in points if not m]
    if not me or not other:
        return None
    tpr = sum(r >= -margin for r in me) / len(me)
    tnr = sum(r < -margin for r in other) / len(other)
    return (tpr + tnr) / 2, (tpr * len(me) + tnr * len(other)) / len(points)


def grams(text: str, n: int = 3) -> list[str]:
    chars = [ch for ch in text if not ch.isspace() and ch not in "、。,.!?！？「」"]
    return ["".join(chars[i:i + n]) for i in range(len(chars) - n + 1)]


def leakage(segment_text: str, summary: str) -> float:
    """Share of the segment's 3-grams that appear in the summary."""
    g = grams(segment_text)
    if not g:
        return 0.0
    return sum(x in summary for x in g) / len(g)


def remeasure(c: Case) -> list[float | None] | None:
    """Re-measure segment RMS (dBFS) from the exported audio with afconvert. None if unavailable."""
    audio = next(iter(sorted(c.dir.glob("audio.*"))), None)
    if audio is None or shutil.which("afconvert") is None:
        return None
    with tempfile.TemporaryDirectory() as tmp:
        wav = Path(tmp) / "a.wav"
        subprocess.run(["afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", str(audio), str(wav)],
                       check=True, capture_output=True)
        with wave.open(str(wav)) as w:
            rate = w.getframerate()
            data = array.array("h", w.readframes(w.getnframes()))
    out: list[float | None] = []
    for s in c.segments:
        a, b = max(0, int(s.start * rate)), min(len(data), int(s.end * rate))
        if b - a < 100:
            out.append(None)
            continue
        ms = sum((v / 32768.0) ** 2 for v in data[a:b]) / (b - a)
        out.append(20 * math.log10(math.sqrt(ms)) if ms > 0 else -120.0)
    return out


PEAK_RE = re.compile(r"最大音量 (-?\d+) dBFS")


def silent_section(root: Path) -> list[str]:
    """Recordings that ended up with no text: silent vs. unrecognized, and their peak levels."""
    path = root / "silent-recordings.json"
    if not path.exists():
        return []
    rows = json.loads(path.read_text())
    lines = ["## 4. 文字が残らなかった録音 (直近 30 日)"]
    if not rows:
        return lines + ["ありません。", ""]
    kinds = Counter("無音" if r["message"].startswith("無音") else "認識できない" if "認識" in r["message"] else "その他"
                    for r in rows)
    lines.append("- " + " / ".join(f"{k} {v}件" for k, v in kinds.most_common()))
    for kind in ["無音", "認識できない"]:
        peaks = [int(m.group(1)) for r in rows if (m := PEAK_RE.search(r["message"]))
                 and (r["message"].startswith("無音") == (kind == "無音"))]
        if len(peaks) >= 2:
            q = statistics.quantiles(peaks, n=4)
            lines.append(f"- {kind}の最大音量: 中央値 {statistics.median(peaks):.0f} dBFS / 四分位 {q[0]:.0f}〜{q[2]:.0f} ({len(peaks)}件)")
    lines.append("- 無音の最大音量が -30 dBFS より大きい録音が多いなら、無音の判定が厳しすぎる。-50 dBFS より小さいなら、マイクが覆われているか本当に静か。")
    return lines + [""]


def events_section(root: Path) -> list[str]:
    """How often the Watch recorder stopped, and why."""
    path = root / "recorder-events.json"
    if not path.exists():
        return []
    events = json.loads(path.read_text())
    lines = ["## 5. Watch の録音が止まった記録"]
    if not events:
        return lines + ["記録がありません (この機能が入る前の Watch アプリか、まだ止まっていない)。", ""]
    kinds = Counter(e["kind"] for e in events)
    label = {"started": "開始・再開", "paused": "一時停止", "stopped": "停止ボタン", "batteryStop": "電池不足",
             "terminated": "アプリの終了", "startFailed": "開始できず"}
    lines.append("- " + " / ".join(f"{label.get(k, k)} {v}回" for k, v in kinds.most_common()))
    reasons = Counter(e.get("reason") or "" for e in events if e["kind"] in ("paused", "startFailed"))
    for r, n in reasons.most_common(5):
        if r:
            lines.append(f"  - {r}: {n}回")
    if kinds.get("terminated", 0) > kinds.get("paused", 0):
        lines.append("- アプリの終了で止まるのがいちばん多い。watchOS が背景のアプリを終了している。録音を続けるには、ワークアウトの仕組みで動かし続ける案を検討する。")
    return lines + [""]


def report(manifest: dict, cases: list[Case], audio: bool, root: Path | None = None) -> str:
    lines = ["# MyMemory 改善用データの分析", ""]
    lines.append(f"- 書き出し: {manifest.get('exported_at', '?')} / build {manifest.get('build', '?')} / "
                 f"文字起こし {manifest.get('transcription_engine', '?')}")
    lines.append(f"- 記録のある録音: {len(cases)}件 (要約がおかしい: {sum(c.flagged for c in cases)}件)")
    lines.append("")

    labeled = [(c, s) for c in cases for s in c.segments if s.voice]
    lines.append("## 1. 声の種類と音量")
    if not labeled:
        lines.append("印の付いた区切りがありません。録音の詳細画面の「声の種類の印を付ける」で付けてください。")
    else:
        lines.append("| 種類 | 区切り | 音量 中央値 (dBFS) | 大きな声との差 中央値 (dB) |")
        lines.append("|---|---:|---:|---:|")
        for v in ["me", "other", "media", "noise"]:
            seg = [s for _, s in labeled if s.voice == v]
            if not seg:
                continue
            abs_db = [s.rms_db for s in seg if s.rms_db is not None]
            rel = [s.rel_db for s in seg if s.rel_db is not None]
            lines.append(f"| {v} | {len(seg)} | {statistics.median(abs_db):.1f} | {statistics.median(rel):.1f} |"
                         if abs_db and rel else f"| {v} | {len(seg)} | - | - |")
        floor = float(manifest.get("near_voice_floor_db", -35))
        # below the absolute floor the app never says near, so treat those as very far
        points = [(s.rel_db if (s.rms_db or -120) >= floor else -99.0, s.voice == "me")
                  for _, s in labeled if s.rel_db is not None and s.voice != "noise"]
        current = float(manifest.get("near_voice_margin_db", 8))
        cur = score_margin(points, current)
        best = best_margin(points)
        lines.append("")
        if cur and best:
            lines.append(f"- 今の目安 (大きな声から {current:g} dB 以内を [近]): 自分とそれ以外の判別 "
                         f"バランス正解率 {cur[0]:.0%} / 正解率 {cur[1]:.0%}")
            lines.append(f"- いちばん良い目安: {best[0]:g} dB 以内 → バランス正解率 {best[1]:.0%} / 正解率 {best[2]:.0%}"
                         f" (自分 {sum(m for _, m in points)} / それ以外 {sum(not m for _, m in points)} 区切り)")
            lines.append("- 区切りが少ないうちは目安が揺れる。各種類 30 区切り以上を目安に、件数が増えてから iOS/FeedbackModel.swift の nearMarginDB を直す。")
        else:
            lines.append("- 「自分」と「それ以外」の両方の印がそろうと、目安の当たり具合を出せます。")
    lines.append("")

    if audio:
        lines.append("## 1b. 音量の測り直し (音声ファイルから)")
        diffs = []
        for c in cases:
            m = remeasure(c)
            if m is None:
                continue
            diffs += [abs(a - s.rms_db) for a, s in zip(m, c.segments) if a is not None and s.rms_db is not None]
        if diffs:
            lines.append(f"- アプリの測定との差: 中央値 {statistics.median(diffs):.1f} dB / 最大 {max(diffs):.1f} dB ({len(diffs)} 区切り)")
        else:
            lines.append("- 測り直せる音声がありません (音声なしで書き出したか、afconvert が無い)。")
        lines.append("")

    lines.append("## 2. 動画・テレビの音声の漏れ")
    leaks = []
    for c in cases:
        for s in c.segments:
            if s.voice == "media" and len(grams(s.text)) >= 4:
                r = leakage(s.text, c.summary)
                if r >= 0.3:
                    leaks.append((c, s, r))
    if not any(s.voice == "media" for c in cases for s in c.segments):
        lines.append("「動画・テレビ」の印がありません。")
    elif not leaks:
        lines.append("「動画・テレビ」と印を付けた区切りの言葉は、今の要約にほぼ出ていません。")
    else:
        for c, s, r in leaks:
            lines.append(f"- {c.id[:8]} {s.start:.0f}s 重なり {r:.0%}: 「{s.text[:60]}」")
    lines.append("")

    lines.append("## 3. 要約がおかしいと記録した録音")
    flagged = [c for c in cases if c.flagged]
    if not flagged:
        lines.append("ありません。")
    for c in flagged:
        lines.append(f"### {c.id[:8]}")
        if c.note:
            lines.append(f"- メモ: {c.note}")
        lines.append(f"- 区切り {len(c.segments)} / 印 {sum(1 for s in c.segments if s.voice)}")
        lines.append("")
        lines.append("記録した時点の要約:")
        lines.append("```")
        lines.append((c.summary_at_flag or c.summary or "(なし)").strip())
        lines.append("```")
        lines.append("文字起こし (先頭 600 字):")
        lines.append("```")
        lines.append(c.transcript.strip()[:600] or "(なし)")
        lines.append("```")
        lines.append("")
    if root is not None:
        lines += silent_section(root)
        lines += events_section(root)
    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("export", type=Path, help="zip from the app, or its unzipped folder")
    ap.add_argument("--audio", action="store_true", help="re-measure loudness from exported audio (afconvert)")
    ap.add_argument("--out", type=Path, help="write the report here instead of stdout")
    args = ap.parse_args(argv)
    manifest, cases, root = load_export(args.export)
    text = report(manifest, cases, args.audio, root)
    if args.out:
        args.out.write_text(text)
    else:
        print(text)
    return 0


if __name__ == "__main__":
    sys.exit(main())
