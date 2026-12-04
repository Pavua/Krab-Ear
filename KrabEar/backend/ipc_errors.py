# -*- coding: utf-8 -*-
"""Exception types that shape IPC dispatch error classification."""
from __future__ import annotations


class IpcOperationalError(RuntimeError):
    """A GENUINE operational failure (remote service down, disk/IO error) — must
    stay loud (internal_error + Sentry), NOT be downgraded to invalid_request.

    Subclasses RuntimeError so any existing `except RuntimeError` callers keep
    working; the dispatch catches IpcOperationalError BEFORE the generic
    (ValueError, RuntimeError) validation branch.
    """


class IpcRefusal(ValueError):
    """Ожидаемый отказ со стабильным кодом ответа ``error.code``.

    Наследует ``ValueError``: это не сбой, и прежние обработчики ``ValueError`` работают.
    """

    code = "invalid_request"


class PrivacyPolicyUnknownRefusal(IpcRefusal):
    """Действие запрещено, пока политика приватности неизвестна; выход — её ремонт."""

    code = "privacy_policy_unknown"
