"""Mounted by Hermes under its existing dashboard authentication boundary."""
import asyncio
from contextlib import asynccontextmanager
import fcntl
import importlib.util
import json
import logging
import os
from pathlib import Path
import sys
import time
from typing import Literal, Optional
from uuid import UUID, uuid4

import httpx
from fastapi import APIRouter, HTTPException, Path as PathParam, Query, Request
from pydantic import BaseModel, ConfigDict, Field, ValidationError

# Dashboard APIs are loaded by filename, outside the CLI plugin's namespace.
_spec = importlib.util.spec_from_file_location("hermes_ios_push_service", Path(__file__).resolve().parent.parent / "push_service.py")
service = importlib.util.module_from_spec(_spec)
sys.modules[_spec.name] = service
_spec.loader.exec_module(service)
log = logging.getLogger("hermes_ios_push")


PLUGIN = Path(__file__).resolve().parent.parent
LOST_WORK_EVERY = 30      # seconds between two searches for work whose Hermes process is gone


def sender_command(settings, home) -> list[str]:
    """How the password manager starts push_sender.py with the key. Only names here, never a value."""
    vault = settings["vault"]
    fields = [f'{vault["credential"]}:{vault[name]}={variable}' for name, variable in service.SENDER_ENV.items()]
    return [vault["command"], "run", "--task", "Hermes PK push alerts", *fields, "--",
            sys.executable, "-I", "-B", str(PLUGIN / "push_sender.py"), str(home)]


class SenderProcess:
    """The child that holds the Apple key. Restarted when it stops, a little later each time."""

    def __init__(self, home):
        self.home, self.process, self.settings = home, None, None
        self.started, self.retry_at, self.pause = 0.0, 0.0, 5

    async def ensure(self, settings):
        if self.process and self.process.returncode is None:
            if settings == self.settings:
                return
            await self.stop()
        elif self.process:
            code, self.process = self.process.returncode, None
            self.pause = 5 if time.monotonic() - self.started > 120 else min(self.pause * 2, 300)
            self.retry_at = time.monotonic() + self.pause
            log.warning("Push sender stopped with code %s, next start in %s s (see sender.log)", code, self.pause)
        if time.monotonic() < self.retry_at:
            return
        keep = ("HOME", "PATH", "TMPDIR", "USER", "LOGNAME", "LANG")
        environment = {name: os.environ[name] for name in keep if name in os.environ}
        environment["HERMES_IOS_PUSH_PATH"] = json.dumps([p for p in sys.path if p])
        self.settings, self.started = settings, time.monotonic()
        # The child writes error types only, and the runner masks values: enough to see why a start failed.
        descriptor = os.open(self.home / "sender.log", os.O_CREAT | os.O_WRONLY | os.O_TRUNC, 0o600)
        try:
            self.process = await asyncio.create_subprocess_exec(
                *sender_command(settings, self.home), stdin=asyncio.subprocess.DEVNULL, stdout=descriptor,
                stderr=descriptor, env=environment)
        finally:
            os.close(descriptor)

    async def stop(self):
        process, self.process = self.process, None
        if process and process.returncode is None:
            process.terminate()
            try:
                await asyncio.wait_for(process.wait(), 10)
            except asyncio.TimeoutError:
                process.kill()
                await process.wait()


async def worker():
    store = service.Store()
    # Several native Hermes surfaces can host the same plugin. Only one delivers
    # each shared outbox; a replacement process takes over when its owner exits.
    with (store.home / "worker.lock").open("a") as lock:
        while True:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                await asyncio.sleep(5)
        child, searched = SenderProcess(store.home), 0.0
        try:
            async with httpx.AsyncClient(http2=True, timeout=20, follow_redirects=False) as client:
                config, sender = None, None
                while True:
                    from hermes_cli.config import load_config
                    config_state = await asyncio.to_thread(load_config)
                    plugins = config_state.get("plugins", {})
                    enabled = "hermes-ios-push" in plugins.get("enabled", []) and "hermes-ios-push" not in plugins.get("disabled", [])
                    settings = await asyncio.to_thread(service.load_settings) if enabled else None
                    if settings and time.monotonic() - searched > LOST_WORK_EVERY:
                        searched = time.monotonic()
                        await asyncio.to_thread(service.report_lost_work, store)
                    if settings and "vault" in settings:
                        await child.ensure(settings)
                    else:
                        await child.stop()
                        if settings:
                            if settings != config:
                                config, sender = settings, service.APNs(settings, client)
                            await service.deliver_all(store, sender, service.widgets_refresh_minutes(settings))
                    await asyncio.sleep(3)
        finally:
            await child.stop()


async def supervised_worker():
    while True:
        try:
            await worker()
        except asyncio.CancelledError:
            raise
        except Exception as error:
            # Do not log tokens, credentials, notification bodies or HTTP requests.
            log.warning("Push worker will retry after %s", type(error).__name__)
            await asyncio.sleep(5)


@asynccontextmanager
async def lifespan(app):
    task = asyncio.create_task(supervised_worker())
    try:
        yield
    finally:
        task.cancel()
        try:
            await task
        except asyncio.CancelledError:
            pass


router = APIRouter(lifespan=lifespan)


SAFE_NAME = r"^[A-Za-z0-9._@:-]{1,200}$"


class Registration(BaseModel):
    # hide_input_in_errors: a 422 must never echo the request body (it carries the key).
    model_config = ConfigDict(hide_input_in_errors=True)
    installation_id: UUID
    connection_id: UUID
    token: str = Field(min_length=32, max_length=512, pattern=r"^(?:[a-fA-F0-9]{2})+$")
    environment: Literal["sandbox", "production"]
    key: Optional[str] = None      # base64, 32 bytes; validated in the handler so errors never repeat it
    previews: bool = False         # show the chat's title and the first words of a reply in its alert
    routines: bool = True          # tell this phone when a routine reports


class Expected(BaseModel):
    """A message this phone is sending. Its reply is worth an alert."""
    model_config = ConfigDict(hide_input_in_errors=True)
    installation_id: UUID
    connection_id: UUID
    profile: str = Field(pattern=SAFE_NAME)
    session_id: str = Field(pattern=SAFE_NAME)
    submission_id: str = Field(pattern=SAFE_NAME)
    digest: str = Field(default="", pattern=r"^([0-9a-f]{64})?$")      # SHA-256 of the text, to match the right turn
    current: bool = False      # the message was handed to the run already going: tell how that one ends


class DeviceKey(BaseModel):
    model_config = ConfigDict(hide_input_in_errors=True)
    installation_id: UUID
    connection_id: UUID


class ActivityRegistration(BaseModel):
    # hide_input_in_errors: a 422 must never echo the request body (it carries the Live Activity push token).
    model_config = ConfigDict(hide_input_in_errors=True)
    installation_id: UUID
    connection_id: UUID
    profile: str = Field(pattern=SAFE_NAME)
    session_id: str = Field(pattern=SAFE_NAME)
    activity_id: str = Field(min_length=1, max_length=100, pattern=SAFE_NAME)
    token: str = Field(min_length=32, max_length=512, pattern=r"^(?:[a-fA-F0-9]{2})+$")
    environment: Literal["sandbox", "production"]
    kind: Literal["reply", "call"]
    started_at: float = Field(strict=True, gt=0, lt=4102444800, allow_inf_nan=False)      # seconds since 1970


class PresenceKey(BaseModel):
    model_config = ConfigDict(hide_input_in_errors=True)
    installation_id: UUID
    connection_id: UUID
    profile: str = Field(pattern=SAFE_NAME)
    session_id: str = Field(pattern=SAFE_NAME)


class Presence(PresenceKey):
    ttl: int = Field(strict=True)      # clamped to 5...120 seconds by the store


@router.get("/status")
def status():
    return service.status()


def _validated(model, raw):
    """Validate by hand: FastAPI's own 422 body repeats the request (and so the key) in `input`."""
    try:
        return model.model_validate(raw)
    except ValidationError as error:
        raise HTTPException(422, [{"loc": [str(p) for p in e["loc"]], "msg": e["msg"]} for e in error.errors(include_input=False, include_url=False)]) from None


async def _body(model, request: Request):
    try:
        raw = await request.json()
    except ValueError:
        raise HTTPException(422, "The request is not valid JSON.") from None
    return _validated(model, raw)


@router.put("/devices")
async def register(request: Request):
    body = await _body(Registration, request)
    key = None
    if body.key is not None:
        try:
            key = service.decode_key(body.key)
        except ValueError:
            raise HTTPException(422, "The encryption key must be 32 bytes in base64.") from None
    if await asyncio.to_thread(service.load_settings) is None:
        raise HTTPException(503, "Apple push isn’t set up on this Hermes server.")
    # No key (HTTP connection judged unsafe by the app, or older app): the previous key is cleared and the
    # generic v0.1 notification is used.
    await asyncio.to_thread(service.Store().register, str(body.installation_id).upper(), str(body.connection_id).upper(),
                            body.token.lower(), body.environment, key, body.previews, body.routines)
    return {"registered": True}


@router.delete("/devices/{installation}/{connection}")
def revoke(installation: UUID, connection: UUID):
    service.Store().revoke(str(installation).upper(), str(connection).upper())
    return {"revoked": True}


@router.post("/test")
async def test_alert(request: Request):
    """One alert to this phone, on its owner's request."""
    body = await _body(DeviceKey, request)
    target = (str(body.installation_id).upper(), str(body.connection_id).upper())
    count = await asyncio.to_thread(service.Store().enqueue, str(uuid4()), "default", "", "test", None, {target})
    if not count:
        raise HTTPException(404, "This iPhone isn’t registered for alerts.")
    return {"queued": True}


@router.put("/expected")
async def put_expected(request: Request):
    body = await _body(Expected, request)
    await asyncio.to_thread(service.Store().expect, str(body.installation_id).upper(), str(body.connection_id).upper(),
                            body.profile, body.session_id, body.submission_id, body.digest, body.current)
    return {"ok": True}


@router.delete("/expected/{installation}/{submission_id}")
def delete_expected(installation: UUID, submission_id: str = PathParam(pattern=SAFE_NAME)):
    service.Store().forget_expected(str(installation).upper(), submission_id)
    return {"ok": True}


@router.put("/activities")
async def register_activity(request: Request):
    body = await _body(ActivityRegistration, request)
    if await asyncio.to_thread(service.load_settings) is None:
        raise HTTPException(503, "Apple push isn’t set up on this Hermes server.")
    expires = await asyncio.to_thread(
        service.Store().put_activity, str(body.installation_id).upper(), str(body.connection_id).upper(), body.profile,
        body.session_id, body.activity_id, body.token.lower(), body.environment, body.kind, body.started_at)
    return {"registered": True, "expires_at": int(expires)}


@router.delete("/activities/{installation}/{activity_id}")
def delete_activity(installation: UUID, activity_id: str = PathParam(min_length=1, max_length=100, pattern=SAFE_NAME)):
    service.Store().delete_activity(str(installation).upper(), activity_id)
    return {"revoked": True}


@router.put("/presence")
def put_presence(body: Presence):
    service.Store().set_presence(str(body.installation_id).upper(), str(body.connection_id).upper(), body.profile, body.session_id, body.ttl)
    return {"ok": True}


@router.delete("/presence")
def delete_presence(body: Optional[PresenceKey] = None,
                    installation_id: Optional[UUID] = Query(None), connection_id: Optional[UUID] = Query(None),
                    profile: Optional[str] = Query(None, pattern=SAFE_NAME), session_id: Optional[str] = Query(None, pattern=SAFE_NAME)):
    """Same fields as PUT, in the JSON body or in the query string."""
    if body is None:
        if None in (installation_id, connection_id, profile, session_id):
            raise HTTPException(422, "installation_id, connection_id, profile and session_id are required.")
        body = PresenceKey(installation_id=installation_id, connection_id=connection_id, profile=profile, session_id=session_id)
    service.Store().clear_presence(str(body.installation_id).upper(), str(body.connection_id).upper(), body.profile, body.session_id)
    return {"ok": True}
