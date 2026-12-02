"""K15-B (P2-c): ENC1-строки не «невалидный JSON»; нестроковые id не роняют проверку.

Все данные синтетические, во tmp; Keychain и реальный профиль не затрагиваются.
Ключ шифрования не нужен: проверка ENC1 только по префиксу, расшифровки нет.
"""

import json

import pytest

from backend.integrity_checker import IntegrityChecker

GOOD = {"id": "one", "ts": "2026-11-18T00:00:00", "text": "sample"}


def _write(tmp_path, *lines):
    (tmp_path / "history.ndjson").write_bytes(
        b"".join(
            (line if isinstance(line, bytes) else line.encode("utf-8")) + b"\n"
            for line in lines
        )
    )


def _check(report, name):
    return next(c for c in report.checks if c.name == name)


def test_enc1_lines_are_not_reported_as_invalid_json(tmp_path):
    _write(tmp_path, "ENC1:AAAA", "ENC1:BBBB")

    report = IntegrityChecker().check_integrity(tmp_path)

    assert report.invalid_json_lines == 0
    ndjson = _check(report, "valid_ndjson")
    assert ndjson.status != "error"
    assert ndjson.auto_fixable is False
    assert "2" in ndjson.message
    assert "шифр" in ndjson.message
    assert report.status != "errors"


def test_enc1_with_leading_whitespace_is_encrypted_not_bad(tmp_path):
    _write(tmp_path, "   ENC1:AAAA")

    report = IntegrityChecker().check_integrity(tmp_path)

    assert report.invalid_json_lines == 0
    assert _check(report, "valid_ndjson").status != "error"


def test_mixed_enc1_and_plain_garbage_counts_only_garbage(tmp_path):
    _write(tmp_path, "ENC1:AAAA", json.dumps(GOOD), "not json at all")

    report = IntegrityChecker().check_integrity(tmp_path)

    assert report.invalid_json_lines == 1
    assert report.total_items == 1
    ndjson = _check(report, "valid_ndjson")
    assert ndjson.status == "error"
    # Ремонт всё равно возможен (и откажется отдельным гейтом при ENC1).
    assert ndjson.auto_fixable is True
    assert "1 строк" in ndjson.message


def test_enc1_only_history_repair_is_noop(tmp_path):
    original = b"ENC1:AAAA\nENC1:BBBB\n"
    (tmp_path / "history.ndjson").write_bytes(original)

    result = IntegrityChecker().handle_repair_data({"data_dir": str(tmp_path)})

    assert result["fixed"] == 0
    assert result["backup_paths"] == result["quarantine_paths"] == []
    assert (tmp_path / "history.ndjson").read_bytes() == original
    assert not list(tmp_path.glob("*.corrupt-backup-*"))
    assert not list(tmp_path.glob("*.quarantine-*"))


@pytest.mark.parametrize(
    "bad_id",
    [["x"], {"k": "v"}, 5, 0, 1.5, True, [], {}],
    ids=["list", "dict", "int", "zero", "float", "bool", "empty-list", "empty-dict"],
)
def test_unhashable_or_nonstring_id_does_not_crash(tmp_path, bad_id):
    _write(tmp_path, json.dumps({**GOOD, "id": bad_id}))

    report = IntegrityChecker().check_integrity(tmp_path)

    assert report.total_items == 1
    id_check = _check(report, "id_types")
    assert id_check.status == "warning"
    assert id_check.auto_fixable is False
    assert "1" in id_check.message
    assert report.status in {"warnings", "errors"}


def test_duplicate_nonstring_ids_do_not_crash_and_are_flagged(tmp_path):
    _write(
        tmp_path,
        json.dumps({**GOOD, "id": 5}),
        json.dumps({**GOOD, "id": 5}),
    )

    report = IntegrityChecker().check_integrity(tmp_path)

    assert _check(report, "id_types").status == "warning"
    assert "2" in _check(report, "id_types").message


def test_string_duplicates_still_reported_as_before(tmp_path):
    _write(tmp_path, json.dumps(GOOD), json.dumps(GOOD))

    report = IntegrityChecker().check_integrity(tmp_path)

    dup = _check(report, "duplicate_ids")
    assert dup.status == "warning"
    assert "1 дублирующихся ID" in dup.message
    assert not any(c.name == "id_types" for c in report.checks)


def test_clean_history_has_no_id_types_check_and_ok_status(tmp_path):
    _write(tmp_path, json.dumps(GOOD))

    report = IntegrityChecker().check_integrity(tmp_path)

    assert report.invalid_json_lines == 0
    assert _check(report, "valid_ndjson").status == "ok"
    assert not any(c.name == "id_types" for c in report.checks)
