"""Talks to Apple with a key that exists only in this process's memory.

Started by the dashboard worker through a password manager's runner, which puts the key into this process's
environment (`vault` in apns.json). It reads the same notifications.sqlite, takes the key out of its environment at
once, and stops when the Hermes process that started it is gone.

Exit codes: 3 no usable key or settings, 4 Hermes is gone, 5 another sender is running.
"""
from __future__ import annotations

import asyncio
import fcntl
import importlib.util
import json
import logging
import os
from pathlib import Path
import sys

INTERVAL, BEAT = 3, 5      # seconds between two passes, and between two signs of life
NO_KEY, NO_OWNER, NOT_ALONE = 3, 4, 5


def load_service():
    spec = importlib.util.spec_from_file_location("hermes_ios_push_service", Path(__file__).resolve().parent / "push_service.py")
    module = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


def owner_alive(home: Path) -> bool:
    """The worker that started this process holds `worker.lock` for as long as Hermes runs."""
    with (home / "worker.lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return False
        except BlockingIOError:
            return True


async def run(service, home: Path, config: dict) -> int:
    import httpx
    store = service.Store(home)

    starter = os.getppid()

    async def watch():
        # Both must be there: Hermes, and the runner that started this process (it goes when Hermes stops alerts).
        while os.getppid() == starter and await asyncio.to_thread(owner_alive, home):
            await asyncio.to_thread(store.beat)
            await asyncio.sleep(BEAT)

    async def deliver():
        async with httpx.AsyncClient(http2=True, timeout=20, follow_redirects=False) as client:
            sender = service.APNs(config, client)
            while True:
                minutes = service.widgets_refresh_minutes(service.read_config(home))
                await service.deliver_all(store, sender, minutes)
                await asyncio.sleep(INTERVAL)

    work = asyncio.create_task(deliver())
    guard = asyncio.create_task(watch())
    done, _ = await asyncio.wait({work, guard}, return_when=asyncio.FIRST_COMPLETED)
    for task in (work, guard):
        task.cancel()
    await asyncio.gather(work, guard, return_exceptions=True)
    for task in done:
        task.result()      # an unexpected error is reported instead of looking like a normal stop
    return NO_OWNER


def main(arguments) -> int:
    logging.basicConfig(level=logging.WARNING, format="%(asctime)s %(message)s")
    logging.getLogger("httpx").setLevel(logging.ERROR)
    home = Path(arguments[0])
    sys.path.extend(p for p in json.loads(os.environ.pop("HERMES_IOS_PUSH_PATH", "[]")) if p not in sys.path)
    service = load_service()
    secret = {name: os.environ.pop(variable, "").strip() for name, variable in service.SENDER_ENV.items()}
    config = service.load_settings(home)
    if config is None or not all(secret.values()):
        logging.warning("The settings are not usable or the key is missing")
        return NO_KEY
    config = {**config, **secret, "key": service.pem_from(secret["key"])}
    try:
        service.APNs(config, None).bearer()
    except Exception as error:
        logging.warning("The key is not a valid Apple push key (%s)", type(error).__name__)
        return NO_KEY
    with (home / "sender.lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return NOT_ALONE
        return asyncio.run(run(service, home, config))


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
