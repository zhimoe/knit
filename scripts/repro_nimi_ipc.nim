## Regression & smoke verification for docs/03 §7.1 (Nimi background IPC under ARC).
##
##   nimble install -d && nimble setup
##   nim c -r --threads:on --mm:atomicArc scripts/repro_nimi_ipc.nim --smoke
##
## Fires 60 rapid background IPC calls + host->page push events under
## `--mm:atomicArc` and exits cleanly with code 0 when `--smoke` is passed.

import std/os

import nimi

type ReproShell = ref object

proc done(self: ReproShell, calls: int, events: int) =
  app.reportFirstPaint("calls=" & $calls & " events=" & $events)

proc pingWork(args: string, context: IpcCallContext): string =
  {.cast(gcsafe).}:
    context.emit("repro:pong", "{\"ok\":true}")
    result = "{\"ok\":true,\"data\":{\"n\":1}}"

when isMainModule:
  let shell = ReproShell()
  bindService(shell, done)
  bindBackgroundService("Repro", [
    backgroundMethod("ping", pingWork,
      params = [ParamDef(name: "args", typ: "string")],
      resultType = "string", timeoutMs = 5_000)])
  let smokeMode = "--smoke" in commandLineParams()
  app.setName("nimi-ipc-repro")
  app.whenReady(proc() =
    discard newWindow(WindowOptions(
      title: "nimi ipc repro",
      width: 520, height: 360,
      html: """<html><body><script>
        (async () => {
          let events = 0;
          window.nimi.on('repro:pong', () => { events += 1; });
          const target = """ & (if smokeMode: "60" else: "1000000") & """;
          for (let i = 0; i < target; i++) {
            await window.nimi.call('Repro.ping', '{}');
          }
          await window.nimi.call('ReproShell.done', target, events);
        })();
      </script></body></html>"""))
  )
  app.run()
