## Host → page real-time event channel (docs/03 §3.3).
##
## Built on top of Nimi v0.8.0's GC-free `queuePageEvent` (`core/pageevents.nim`):
## worker threads (`gitops`, `terminal`) and UI-thread file watchers push events
## directly into Nimi's `SharedQueue`, which wakes the main loop and delivers
## to `window.nimi.on(name, fn)` without `window.eval` hacks or 150 ms polling.

import std/[atomics, json, locks]

import nimi

type
  EventObserver* = proc(name, payload: string) {.nimcall, gcsafe.}

var
  hostEventsEnabled: Atomic[bool]
  observerLock: Lock
  observer: EventObserver

initLock(observerLock)

proc enableHostEvents*(active: bool = true) =
  ## Enabled by `src/main.nim` when running the GUI host; kept off in headless
  ## unit tests so background git commands don't queue undrained window frames.
  hostEventsEnabled.store(active)

proc setEventObserver*(fn: EventObserver) =
  ## Install or clear a thread-safe test observer for emitted host events.
  acquire(observerLock)
  observer = fn
  release(observerLock)

proc emitEvent*(name: string, payload: JsonNode) {.gcsafe.} =
  let encoded = $payload
  acquire(observerLock)
  let obs = observer
  release(observerLock)
  if obs != nil:
    try:
      obs(name, encoded)
    except CatchableError:
      discard
  if hostEventsEnabled.load():
    queuePageEvent(0, name, encoded)
