"""P02-07: текущий контракт согласия без IPC, Keychain и внешних служб."""

from dataclasses import replace

import pytest

from backend.plaintext_export_authorization import (
    BackendSink,
    PlaintextExportAuthorizer,
    PlaintextExportDenied,
    PolicyFingerprint,
    PolicySnapshot,
    PolicyState,
    unknown_snapshot,
)


@pytest.fixture
def consent(tmp_path):
    """Реальный authorizer получает управляемый типизированный снимок."""
    revision = "1" * 32
    fingerprint = PolicyFingerprint(
        profile_identity=str(tmp_path), st_dev=1, st_ino=1, st_size=1,
        st_mtime_ns=1, st_ctime_ns=1, content_sha256="a" * 64,
        internal_revision=revision,
    )
    current = [PolicySnapshot(
        state=PolicyState.KNOWN_ON, privacy_mode_enabled=False,
        internal_revision=revision, fingerprint=fingerprint, reason=None,
    )]
    authorizer = PlaintextExportAuthorizer(
        read_snapshot=lambda: current[0], profile_identity=str(tmp_path),
        epoch=b"\x01" * 32,
    )
    session = "00000000-0000-0000-0000-000000000001"
    grant = authorizer.issue_grant(session)
    assert grant.ok is True
    context = {
        "app_session_id": session, "epoch": grant.epoch.hex(),
        "capability": grant.capability,
        "expected_policy_generation": grant.policy_generation,
    }
    try:
        yield authorizer, current, context
    finally:
        authorizer.close()


@pytest.mark.parametrize("sink", [
    BackendSink.HISTORY, BackendSink.TIMELINE,
    BackendSink.OBSIDIAN, BackendSink.SHARING,
])
def test_backend_context_is_reusable_within_live_session(consent, sink):
    """Backend-контекст сессии переиспользуется; одноразовость здесь неверна."""
    authorizer, _, context = consent
    authorizer.precheck_backend_export(context, BackendSink.HISTORY)
    authorizer.precheck_backend_export(dict(context), sink)
    authorizer.precheck_backend_export(dict(context), sink)
    assert authorizer.active_grant_count == 1
    assert authorizer.active_receipt_count == 0


@pytest.mark.parametrize("field,value", [
    ("app_session_id", "00000000-0000-0000-0000-000000000002"),
    ("epoch", "02" * 32),
    ("expected_policy_generation", 1),
    ("capability", "synthetic-unknown-capability"),
])
def test_backend_context_rejects_foreign_binding(consent, field, value):
    """Чужая привязка запрещена даже внутри того же процесса."""
    authorizer, _, context = consent
    with pytest.raises(PlaintextExportDenied) as denied:
        authorizer.precheck_backend_export(
            {**context, field: value}, BackendSink.HISTORY,
        )
    assert denied.value.reason == "plaintext_session_expired"
    authorizer.precheck_backend_export(context, BackendSink.HISTORY)


@pytest.mark.parametrize("sink,reason", [
    (BackendSink.SCHEDULER, "plaintext_confirmation_required"),
    ("history", "plaintext_session_expired"),
])
def test_backend_sink_is_server_selected_and_scheduler_denies_on(consent, sink, reason):
    """Согласие не разрешает scheduler при ON или строковый выбор sink."""
    authorizer, _, context = consent
    with pytest.raises(PlaintextExportDenied) as denied:
        authorizer.precheck_backend_export(context, sink)
    assert denied.value.reason == reason


def test_revoke_denies_old_context_without_revoking_other_session(consent):
    """Отзыв действует сразу в том же процессе и только на свою сессию."""
    authorizer, _, context = consent
    other_session = "00000000-0000-0000-0000-000000000002"
    other = authorizer.issue_grant(other_session)
    assert other.ok is True
    assert authorizer.revoke(
        context["app_session_id"], bytes.fromhex(context["epoch"]),
        context["capability"],
    ) is True
    with pytest.raises(PlaintextExportDenied) as denied:
        authorizer.precheck_backend_export(context, BackendSink.HISTORY)
    assert denied.value.reason == "plaintext_session_expired"
    authorizer.precheck_backend_export({
        "app_session_id": other_session, "epoch": other.epoch.hex(),
        "capability": other.capability,
        "expected_policy_generation": other.policy_generation,
    }, BackendSink.HISTORY)


def test_revision_change_and_restore_do_not_revive_grant(consent):
    """Новая ревизия отзывает согласие; возврат прежнего снимка его не оживляет."""
    authorizer, current, context = consent
    original = current[0]
    current[0] = replace(
        original, internal_revision="2" * 32,
        fingerprint=replace(original.fingerprint, internal_revision="2" * 32),
    )
    for snapshot in (current[0], original):
        current[0] = snapshot
        with pytest.raises(PlaintextExportDenied) as denied:
            authorizer.precheck_backend_export(context, BackendSink.HISTORY)
        assert denied.value.reason == "plaintext_session_expired"
        assert authorizer.active_grant_count == 0


@pytest.mark.parametrize("blocked,reason", [
    ("unknown", "plaintext_policy_unavailable"),
    ("privacy", "privacy_mode_active"),
])
def test_blocked_policy_revokes_grant_even_after_recovery(consent, blocked, reason):
    """UNKNOWN/privacy отзывают прежнее согласие до восстановления политики."""
    authorizer, current, context = consent
    original = current[0]
    current[0] = (
        unknown_snapshot("unknown_unreadable") if blocked == "unknown"
        else replace(original, privacy_mode_enabled=True)
    )
    with pytest.raises(PlaintextExportDenied) as denied:
        authorizer.precheck_backend_export(context, BackendSink.HISTORY)
    assert denied.value.reason == reason
    assert authorizer.active_grant_count == 0
    current[0] = original
    with pytest.raises(PlaintextExportDenied) as recovered:
        authorizer.precheck_backend_export(context, BackendSink.HISTORY)
    assert recovered.value.reason == "plaintext_session_expired"
