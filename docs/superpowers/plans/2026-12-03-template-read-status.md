# Template read status Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: use superpowers:executing-plans. Steps use checkbox syntax.

**Goal:** Keep the existing readable templates available while distinguishing an incomplete list from a normal empty user list.

**Architecture:** Keep `templates` unchanged as a list and add one optional boolean `templates_incomplete: true` only when the user-file read was degraded. Compute it from the very same locked read as the list; do not infer it from list length or reread the file to classify it. Do not change Swift UI in this card.

**Tech Stack:** existing Python backend and pytest; no dependencies.

**Spec:** EAR-TEMPLATE-READ-STATUS-NEMO-1203 and the existing [independent review](https://chatgpt.com/c/6b1199aa-8868-83ed-85a0-654f29ca5c0e?messageId=6fe47fb0-5459-4fb6-926f-b456edddeae2).

**База:** local tracking `origin/codex/krab-ear-v2` at `59c3f772a53b95daf2990dc94957a62ea330c619` plus exact local prerequisite `f40e0378d80685202b36d5490eed35167a6466bb`; existing named isolated branch `codex/ear-template-read-guard-1203` only. If branch, HEAD, or ownership changed, stop and report exact state.

## Global constraints

All bans in §1 of `docs/EXECUTOR_PLAYBOOK.md` apply. Stricter here: no commit, git add, fetch, push, merge, CI launch, live app/backend, restart, real files, network, unrelated worktree, Swift visual patch, or design work. Do not change writes, purge, locking across owners, or backup inventory. No path, filesystem error details, or template data in the status. The result is a local candidate only.

## Review focus

True absence and valid empty data are healthy. Read error, invalid whole file and a partially supported mixed file indicate incomplete results. Existing valid entries, built-ins and all source bytes stay unchanged. Legacy readers must still consume the original list; this card does not provide a visual warning or prove device compatibility.

### Task 1: Add a non-breaking IPC read status

Modify `KrabEar/backend/template_manager.py`, symbols `TemplateManager._load` / `handle_get_templates`; test in `KrabEar/tests/test_template_read_guard.py`.

- [ ] **Step 1: Add an isolated failing contract test.**

```python
@pytest.mark.parametrize("data, incomplete", [
    (None, False), ("[]", False),
    ('[{"name":"sample","text":"fixture"}]', False),
    ("{broken", True),
    ('[{"name":"sample","text":"fixture"},42]', True),
])
def test_get_templates_reports_incomplete_without_mutation(tmp_path, data, incomplete):
    manager = TemplateManager(tmp_path)
    source = tmp_path / "templates.json"
    if data is not None:
        source.write_text(data, encoding="utf-8")
    response = manager.handle_get_templates({})
    assert isinstance(response["templates"], list)
    assert any(item.get("builtin") is True for item in response["templates"])
    if data and "sample" in data:
        assert any(item["name"] == "sample" for item in response["templates"])
    if incomplete:
        assert response["templates_incomplete"] is True
    else:
        assert "templates_incomplete" not in response
    if data is None:
        assert not source.exists()
    else:
        assert source.read_bytes() == data.encode("utf-8")
```

- [ ] **Step 2: Run the test on the exact starting state.** `PYTHONPATH="$PWD/KrabEar" python3 -m pytest -q KrabEar/tests/test_template_read_guard.py -k reports_incomplete_without_mutation`. Expected: healthy cases pass, degraded cases fail because the optional key is missing.

- [ ] **Step 3: Implement only the single-read backend contract.** Preserve `get_templates() -> list[dict[str, Any]]` and full output of all write callers. Use one internal read returning list and degradation flag, or an equivalent local result, and strip the flag for legacy list-only callers. Set the flag for the existing degraded read fallback and partial mixed-list read, not true absence. IPC adds the key only if incomplete. No double-read and no mutable shared status. Add isolated `OSError` coverage using the existing `patch.object(Path, 'read_text', ...)` fixture pattern, and verify input bytes afterward.

- [ ] **Step 4: Verify.** Run the same focused command, then `PYTHONPATH="$PWD/KrabEar" python3 -m pytest -q KrabEar/tests/test_template_read_guard.py KrabEar/tests/test_template_manager.py KrabEar/tests/test_template_atomic_write_w24.py`. Check the existing Swift consumer of `get_templates` accepts the unchanged list in the presence of the optional key; run applicable offline tests from the playbook if available, otherwise mark Swift/device HOLD. Verify `git diff --check` and report exact files, RED/GREEN and any gaps. No publication or release.
