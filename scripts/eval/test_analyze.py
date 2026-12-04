"""Tests for scripts/eval/analyze.py using a synthetic export folder."""
import json
import sys
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import analyze  # noqa: E402


def make_export(root: Path) -> Path:
    d = root / "mymemory-feedback-test"
    (d / "cases" / "A").mkdir(parents=True)
    (d / "manifest.json").write_text(json.dumps({"near_voice_margin_db": 8, "build": "1"}))
    segs = [
        {"text": "明日の資料を作ります", "start": 0, "end": 2, "rmsDB": -18},
        {"text": "本日の天気予報です関東は晴れ", "start": 2, "end": 4, "rmsDB": -40},
        {"text": "金曜までにお願い", "start": 4, "end": 6, "rmsDB": -21},
        {"text": "続いてスポーツです", "start": 6, "end": 8, "rmsDB": -38},
    ]
    (d / "cases" / "A" / "segments.json").write_text(json.dumps(segs, ensure_ascii=False))
    case = {"flaggedAt": "2026-11-29T10:00:00Z", "note": "天気予報が要点に入っている",
            "voices": {"0": "me", "1": "media", "2": "other", "3": "media"}}
    (d / "cases" / "A" / "case.json").write_text(json.dumps(case, ensure_ascii=False))
    (d / "cases" / "A" / "summary.txt").write_text("【要点】\n- 本日の天気予報では関東は晴れ")
    (d / "cases" / "A" / "transcript.txt").write_text("明日の資料を作ります")
    return d


def test_loads_labels_relative_levels_and_flags(tmp_path):
    manifest, cases, _ = analyze.load_export(make_export(tmp_path))
    assert manifest["near_voice_margin_db"] == 8
    c = cases[0]
    assert c.flagged and c.note.startswith("天気予報")
    assert [s.voice for s in c.segments] == ["me", "media", "other", "media"]
    # loud level is the 90th percentile of segment levels (-18 here), so the user's line is 0 dB below it
    assert c.segments[0].rel_db == 0
    assert c.segments[1].rel_db == -22


def test_best_margin_separates_me_from_others():
    points = [(0, True), (-2, True), (-12, False), (-20, False)]
    margin, bal, acc = analyze.best_margin(points)
    assert bal == 1.0 and acc == 1.0
    assert 2 <= margin < 12
    assert analyze.best_margin([(0, True)]) is None


def test_reports_media_leak_and_reads_zip(tmp_path):
    d = make_export(tmp_path)
    z = tmp_path / "export.zip"
    with zipfile.ZipFile(z, "w") as f:
        for p in d.rglob("*"):
            f.write(p, p.relative_to(tmp_path))
    manifest, cases, _ = analyze.load_export(z)
    text = analyze.report(manifest, cases, audio=False)
    assert "天気予報" in text  # the media segment leaked into the summary
    assert "要約がおかしいと記録した録音" in text


def test_rejects_zip_with_escaping_path(tmp_path):
    z = tmp_path / "evil.zip"
    with zipfile.ZipFile(z, "w") as f:
        f.writestr("../escape.txt", "x")
    try:
        analyze.load_export(z)
    except ValueError:
        return
    raise AssertionError("expected ValueError")


def test_silent_and_event_sections(tmp_path):
    d = make_export(tmp_path)
    (d / "silent-recordings.json").write_text(json.dumps([
        {"id": "1", "startedAt": "", "duration": 600, "message": "無音と判定したため文字起こししていません (最大音量 -52 dBFS)"},
        {"id": "2", "startedAt": "", "duration": 600, "message": "無音と判定したため文字起こししていません (最大音量 -48 dBFS)"},
        {"id": "3", "startedAt": "", "duration": 600, "message": "音声を言葉として認識できませんでした (最大音量 -20 dBFS)"},
    ], ensure_ascii=False))
    (d / "recorder-events.json").write_text(json.dumps([
        {"kind": "started", "at": 1}, {"kind": "terminated", "at": 2}, {"kind": "terminated", "at": 3},
        {"kind": "paused", "at": 4, "reason": "通話などで録音が中断されました"},
    ], ensure_ascii=False))
    manifest, cases, root = analyze.load_export(d)
    text = analyze.report(manifest, cases, audio=False, root=root)
    assert "無音 2件" in text and "認識できない 1件" in text
    assert "中央値 -50 dBFS" in text
    assert "アプリの終了 2回" in text and "ワークアウト" in text
