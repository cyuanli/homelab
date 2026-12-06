"""Retry megolm decryption when the room key arrives after the event (hermes-agent #126392)."""
from __future__ import annotations

import asyncio
import logging
from typing import Any

logger = logging.getLogger("hermes_plugins.matrix_late_key_retry")

WAIT_S = 30
REQUEST_WAIT_S = 20


def _wire(native: Any, adapter: Any) -> None:
    from mautrix.client import DecryptionDispatcher
    from mautrix.errors import DecryptionError, SessionNotFound

    pending: set[asyncio.Task] = set()

    class LateKeyDecryptionDispatcher(DecryptionDispatcher):
        async def handle(self, evt) -> None:
            try:
                decrypted = await self.client.crypto.decrypt_megolm_event(evt)
            except SessionNotFound:
                task = asyncio.create_task(self._retry(evt))
                pending.add(task)
                task.add_done_callback(pending.discard)
                return
            except DecryptionError as e:
                logger.warning("Failed to decrypt %s: %s", evt.event_id, e)
                return
            self.client.dispatch_event(decrypted, evt.source)

        async def _retry(self, evt) -> None:
            crypto = self.client.crypto
            session_id = evt.content.session_id
            got = await crypto.wait_for_session(evt.room_id, session_id, timeout=WAIT_S)
            if not got:
                sender_key = evt.content._sender_key
                device_id = evt.content._device_id
                if sender_key and device_id:
                    logger.info("Key for %s still missing after %ss, requesting from %s/%s",
                                evt.event_id, WAIT_S, evt.sender, device_id)
                    got = await crypto.request_room_key(
                        evt.room_id, sender_key, session_id,
                        {evt.sender: {device_id: None}}, timeout=REQUEST_WAIT_S)
            try:
                decrypted = await crypto.decrypt_megolm_event(evt)
            except DecryptionError as e:
                logger.warning("Failed to decrypt %s after waiting for its key: %s", evt.event_id, e)
                return
            logger.info("Decrypted %s after its key arrived late", evt.event_id)
            self.client.dispatch_event(decrypted, evt.source)

    if getattr(native, "crypto", None) is None:
        logger.warning("Matrix client has no crypto; late-key retry not installed")
        return
    native.remove_dispatcher(DecryptionDispatcher)
    native.add_dispatcher(LateKeyDecryptionDispatcher)
    native._late_key_pending = pending
    logger.info("Late-key decryption retry installed (wait %ss, then key request %ss)",
                WAIT_S, REQUEST_WAIT_S)


def register(ctx: Any) -> None:
    ctx.register_platform_handler("matrix", _wire)
