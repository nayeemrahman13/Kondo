"""Decision engine abstraction and Liquid AI d1-2B MLX implementation."""

from __future__ import annotations

import logging
import os
import time
from collections.abc import Callable
from typing import Any, Protocol

from PIL import Image

logger = logging.getLogger(__name__)


class DecisionEngine(Protocol):
    """Protocol for single-pass System-One decision backends."""

    def decide(
        self,
        state: str | None,
        questions: dict[str, Any],
        media: list[Image.Image] | None = None,
    ) -> dict[str, Any]:
        """Evaluate typed questions against state and optional media."""
        ...


class D1MlxEngine:
    """Lazy-loading Apple Silicon MLX backend for LiquidAI/d1-2B-MLX-8bit."""

    def __init__(self, model_id: str = "LiquidAI/d1-2B-MLX-8bit") -> None:
        self.model_id = model_id
        self._model: Any = None
        self._processor: Any = None
        self.load_seconds: float | None = None

    def ensure_loaded(self) -> None:
        """Load the MLX model on first use."""
        if self._model is not None:
            return
        if os.environ.get("HF_HUB_DISABLE_PROGRESS_BARS") != "0":
            os.environ.setdefault("HF_HUB_DISABLE_PROGRESS_BARS", "1")
            try:
                from huggingface_hub.utils import disable_progress_bars

                disable_progress_bars()
            except (ImportError, AttributeError) as exc:
                logger.debug("Could not disable huggingface_hub progress bars: %s", exc)
        from mlx_vlm import load

        t0 = time.perf_counter()
        self._model, self._processor = load(self.model_id)
        self.load_seconds = time.perf_counter() - t0

    def decide(
        self,
        state: str | None,
        questions: dict[str, Any],
        media: list[Image.Image] | None = None,
    ) -> dict[str, Any]:
        """Run a single-pass model.system_one decision call."""
        self.ensure_loaded()
        kwargs: dict[str, Any] = {}
        if media:
            kwargs["media"] = media
        t0 = time.perf_counter()
        result = self._model.system_one(state, questions, **kwargs)
        latency_ms = (time.perf_counter() - t0) * 1000.0
        result = dict(result)
        result["latency_ms"] = latency_ms
        return result


class FakeDecisionEngine:
    """Deterministic mock engine for unit testing without loading model weights."""

    def __init__(
        self,
        responder: Callable[
            [str | None, dict[str, Any], list[Image.Image] | None],
            dict[str, Any],
        ],
    ) -> None:
        self._responder = responder
        self.calls: list[tuple[str | None, dict[str, Any], list[Image.Image] | None]] = []

    def decide(
        self,
        state: str | None,
        questions: dict[str, Any],
        media: list[Image.Image] | None = None,
    ) -> dict[str, Any]:
        self.calls.append((state, questions, media))
        out = self._responder(state, questions, media)
        out.setdefault("usage", {"input_tokens": 0, "output_tokens": 0})
        out.setdefault("latency_ms", 1.0)
        return out
