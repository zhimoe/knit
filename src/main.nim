## knit — entry point (upgraded to Nimi v0.8.0).
##
##   nim c -r --path:../nimi/src src/main.nim
##   KNIT_DEV=1  …             # watch web/dist and reload the page
##   … --smoke                # quit as soon as the first paint reports in
##
## Only this file touches the window. Services registered in `services.nim`
## run in Nimi's GC-free `SharedQueue` background pool (`--mm:atomicArc`);
## `Shell.*` methods below run on the UI thread and stay short.

import std/[json, os, strutils, tables]
when defined(windows):
  import std/widestrs

import nimi
import nimi/[paths, shell]

import ./knit/[env, events, logger, services, store, terminal, types]

when defined(windows):
  proc winMessageBoxW(hwnd: pointer, text, caption: WideCString, flags: uint32): int32
    {.stdcall, dynlib: "user32.dll", importc: "MessageBoxW".}

type
  Shell = ref object

var
  window: Window
  quitWhenReady = false
  smokePassed = false
  repoWatchers: seq[FileWatcher]
  devWatcher: FileWatcher

proc hostEcho(msg: string) =
  when defined(windows) and defined(guiapp):
    if getEnv(EnvKnitDev) != "1":
      return
  safeEcho(msg)

proc showFatalError(stage, detail: string) =
  let logFile = writeKnitCrashLog(stage, detail)
  try:
    logError("fatal", stage & ": " & detail)
  except CatchableError:
    discard
  hostEcho("knit FATAL [" & stage & "]: " & detail)
  when defined(windows):
    if not quitWhenReady and getEnv("CI") != "true":
      let low = detail.toLowerAscii()
      let webviewHint =
        if "webview2" in low or "0x80070002" in low or "createcorewebview2" in low:
          "\n\n可能缺少 Microsoft Edge WebView2 Runtime，请前往安装：\nhttps://developer.microsoft.com/microsoft-edge/webview2/"
        else:
          ""
      let text = "Knit 启动或运行异常（" & stage & "）：\n\n" & detail & webviewHint &
                 (if logFile.len > 0: "\n\n日志已写入：\n" & logFile else: "")
      discard winMessageBoxW(nil, newWideCString(text),
                             newWideCString("Knit 启动失败"), 0x00000010'u32)

proc recordJsError(message: string) =
  ## Front-end diagnostics via `window.nimi.reportError` or `Shell.jsError`,
  ## redacted before writing to `knit.log` (AGENTS.md §2).
  if message.len == 0:
    return
  logError("web", message)
  if getEnv(EnvKnitDev) == "1":
    hostEcho("knit: js error: " & redact(message, [loadSettings().root]))

proc version(self: Shell): string =
  "knit " & KnitVersion

proc bootFailed(self: Shell) =
  hostEcho("knit: boot failed")
  logError("boot", "frontend startup failed")
  if quitWhenReady:
    discard postMain(proc() = app.quit())

proc ready(self: Shell, repos: int, ms: int) =
  ## Called by the page once the sidebar has painted (docs/07 M0 0.1).
  let summary = "repos=" & $repos & " ms=" & $ms
  hostEcho("knit: first paint " & summary)
  logInfo("app", "first paint " & summary)
  let smokeOut = getEnv(EnvKnitSmokeOut)
  if smokeOut.len > 0:
    try:
      writeFile(smokeOut, "first_paint " & summary & "\n")
    except CatchableError:
      discard
  smokePassed = true
  app.reportFirstPaint(summary)
  if quitWhenReady and not app.smokeQuitOnReady:
    discard postMain(proc() = app.quit())

when defined(macosx):
  {.compile: "knit/terminal_font.m".}
  {.passL: "-framework AppKit -framework Foundation -lobjc".}
  proc knitTerminalFont(buf: cstring, capacity: cint) {.importc.}

proc terminalFontFamily(): string =
  when defined(macosx):
    var buf: array[256, char]
    knitTerminalFont(cast[cstring](addr buf[0]), buf.len.cint)
    result = $cast[cstring](addr buf[0])
  else:
    result = ""

proc getState(self: Shell): string =
  logInfo("ipc", "Shell.getState")
  let settings = loadSettings()
  let detectedGit = detectGitBinary()
  result = $ %*{
    "smoke": quitWhenReady,
    "root": settings.root,
    "extraRoots": settings.extraRoots,
    "scanDepth": settings.scanDepth,
    "excludeGlobs": settings.excludeGlobs,
    "excludeRepos": settings.excludeRepos,
    "selectedRepoId": settings.selectedRepoId,
    "diffMode": settings.diffMode,
    "editor": {"command": settings.editorCommand, "args": settings.editorArgs},
    "terminal": {"shell": settings.terminalShell, "args": settings.terminalArgs,
                 "fontFamily": terminalFontFamily()},
    "protectedBranches": settings.protectedBranches,
    "confirmDangerous": settings.confirmDangerous,
    "allowNoVerify": settings.allowNoVerify,
    "gitAvailable": detectedGit.len > 0,
    "gitPath": detectedGit
  }

proc restartWatch(root: string, extraRoots: seq[string]) =
  ## Watch the primary root plus every manually added root. Added roots that
  ## are already inside a watched root are skipped to avoid duplicate events.
  for watcher in repoWatchers:
    close(watcher)
  repoWatchers = @[]
  var roots: seq[string]
  if root.len > 0 and dirExists(root):
    roots.add root
  for extra in extraRoots:
    if extra.len == 0 or not dirExists(extra):
      continue
    var covered = false
    for existing in roots:
      if types.pathKey(existing) == types.pathKey(extra) or
          types.isPathUnder(extra, existing):
        covered = true
        break
    if not covered:
      roots.add extra
  if roots.len == 0:
    return
  let dataNorm = types.normalizePath(dataDir())
  var ignores = @[".git/knit/", "/EBWebView/"]
  if dataNorm.len > 0:
    ignores.add dataNorm
  for watched in roots:
    try:
      let opts = defaultWatchOptions(minIntervalMs = 150, extraIgnores = ignores)
      repoWatchers.add watch(watched, opts, proc(e: FileEvent) =
        emitEvent("repo:changed", %*{"path": e.path.replace('\\', '/')}))
      hostEcho("knit: watching root#" & repoId(watched))
      logInfo("watch", "watching root#" & repoId(watched))
    except CatchableError as e:
      hostEcho("knit: watch 启动失败：" & e.msg)
      logWarn("watch", "watch failed: " & e.msg, [watched])

proc expandUserPath(path: string): string =
  let trimmed = path.strip()
  if trimmed == "~":
    return getHomeDir()
  if trimmed.startsWith("~/") or trimmed.startsWith("~\\"):
    return getHomeDir() / trimmed[2 .. ^1]
  trimmed

proc nativeOsPath(path: string): string =
  ## Convert Knit's normalized '/' paths into native OS paths for Win32 APIs
  ## such as `SHCreateItemFromParsingName` (which returns E_INVALIDARG /
  ## 0x80070057 when given forward slashes).
  if path.len == 0:
    return ""
  when defined(windows):
    result = normalizedPath(path.replace('/', '\\'))
    if result.len == 2 and result[1] == ':':
      result.add '\\'
  else:
    result = normalizedPath(path)

proc setRoot(self: Shell, path: string): string =
  var settings = loadSettings()
  settings.root = normalizePath(expandUserPath(path))
  settings.selectedRepoId = ""
  store.saveSettings(settings)
  clearIndex()
  restartWatch(settings.root, settings.extraRoots)
  result = $ %*{"ok": true, "root": settings.root}

proc setSelected(self: Shell, repoId: string): string =
  var settings = loadSettings()
  settings.selectedRepoId = repoId
  store.saveSettings(settings)
  result = $ %*{"ok": true}

proc setExclusions(self: Shell, argsJson: string): string =
  var settings = loadSettings()
  try:
    let node = parseJson(argsJson)
    if node.hasKey("globs") and node["globs"].kind == JArray:
      settings.excludeGlobs = @[]
      for item in node["globs"]:
        settings.excludeGlobs.add item.getStr("")
    if node.hasKey("repos") and node["repos"].kind == JArray:
      settings.excludeRepos = @[]
      for item in node["repos"]:
        settings.excludeRepos.add item.getStr("")
    store.saveSettings(settings)
    result = $ %*{"ok": true}
  except CatchableError as e:
    result = $ %*{"ok": false, "error": e.msg}

proc saveSettings(self: Shell, argsJson: string): string =
  var settings = loadSettings()
  let prevRoot = settings.root
  let prevExtraRoots = settings.extraRoots
  let prevScanDepth = settings.scanDepth
  try:
    let node = parseJson(argsJson)
    if node.hasKey("root") and node["root"].kind == JString:
      let nextRoot = normalizePath(expandUserPath(node["root"].getStr("")))
      if nextRoot.len > 0 and nextRoot != settings.root:
        settings.root = nextRoot
    if node.hasKey("extraRoots") and node["extraRoots"].kind == JArray:
      var roots: seq[string]
      var seen: Table[string, bool]
      for item in node["extraRoots"]:
        let path = normalizePath(expandUserPath(item.getStr("").strip()))
        if path.len == 0:
          continue
        let key = pathKey(path)
        if seen.hasKey(key):
          continue
        seen[key] = true
        roots.add path
      settings.extraRoots = roots
    if node.hasKey("scanDepth") and node["scanDepth"].kind == JInt:
      settings.scanDepth = max(1, min(8, node["scanDepth"].getInt(2)))
    if node.hasKey("excludeGlobs") and node["excludeGlobs"].kind == JArray:
      settings.excludeGlobs = @[]
      for item in node["excludeGlobs"]:
        let s = item.getStr("").strip()
        if s.len > 0:
          settings.excludeGlobs.add s
    if node.hasKey("diffMode") and node["diffMode"].kind == JString:
      let m = node["diffMode"].getStr("split")
      if m in ["split", "unified"]:
        settings.diffMode = m
    if node.hasKey("editor") and node["editor"].kind == JObject:
      settings.editorCommand = node["editor"]{"command"}.getStr("").strip()
      if node["editor"].hasKey("args") and node["editor"]["args"].kind == JArray:
        settings.editorArgs = @[]
        for item in node["editor"]["args"]:
          settings.editorArgs.add item.getStr("")
    if node.hasKey("terminal") and node["terminal"].kind == JObject:
      settings.terminalShell = node["terminal"]{"shell"}.getStr("").strip()
      if node["terminal"].hasKey("args") and node["terminal"]["args"].kind == JArray:
        settings.terminalArgs = @[]
        for item in node["terminal"]["args"]:
          settings.terminalArgs.add item.getStr("")
    if node.hasKey("protectedBranches") and node["protectedBranches"].kind == JArray:
      settings.protectedBranches = @[]
      for item in node["protectedBranches"]:
        let s = item.getStr("").strip()
        if s.len > 0:
          settings.protectedBranches.add s
    if node.hasKey("confirmDangerous") and node["confirmDangerous"].kind == JBool:
      settings.confirmDangerous = node["confirmDangerous"].getBool(true)
    if node.hasKey("allowNoVerify") and node["allowNoVerify"].kind == JBool:
      settings.allowNoVerify = node["allowNoVerify"].getBool(false)
    store.saveSettings(settings)
    if settings.root != prevRoot or settings.extraRoots != prevExtraRoots:
      clearIndex()
      restartWatch(settings.root, settings.extraRoots)
    elif settings.scanDepth != prevScanDepth:
      clearIndex()
    result = $ %*{"ok": true, "state": parseJson(self.getState())}
  except CatchableError as e:
    result = $ %*{"ok": false, "error": e.msg}

proc revealPath(self: Shell, path: string): string =
  if path.len == 0:
    return $ %*{"ok": false, "error": "路径为空"}
  if revealInFolder(nativeOsPath(path)):
    result = $ %*{"ok": true}
  else:
    result = $ %*{"ok": false, "error": "路径不存在或无法打开资源管理器"}

proc pickRoot(self: Shell): string =
  let current = loadSettings().root
  let startDir =
    if current.len > 0 and dirExists(current): nativeOsPath(current)
    else: nativeOsPath(getHomeDir())
  var picked: seq[string]
  try:
    picked = dialog.open("选择根目录（knit 会扫描其下所有 git 仓库）",
                         directory = true, defaultPath = startDir)
  except CatchableError as e:
    logWarn("dialog", "pickRoot with defaultPath failed, retrying without defaultPath: " & e.msg)
    picked = dialog.open("选择根目录（knit 会扫描其下所有 git 仓库）",
                         directory = true, defaultPath = "")
  if picked.len > 0:
    result = types.normalizePath(picked[0])
  else:
    result = ""

proc pickExtraRoot(self: Shell): string =
  ## Pick a local directory or repo to add on top of the main workspace root.
  let settings = loadSettings()
  let startDir =
    if settings.root.len > 0 and dirExists(settings.root): nativeOsPath(settings.root)
    else: nativeOsPath(getHomeDir())
  const title = "添加目录或仓库（选择仓库本身，或包含仓库的目录）"
  var picked: seq[string]
  try:
    picked = dialog.open(title, directory = true, defaultPath = startDir)
  except CatchableError as e:
    logWarn("dialog", "pickExtraRoot with defaultPath failed, retrying without defaultPath: " & e.msg)
    picked = dialog.open(title, directory = true, defaultPath = "")
  if picked.len > 0:
    result = types.normalizePath(picked[0])
  else:
    result = ""

proc pickPatch(self: Shell): string =
  let picked = dialog.open("选择 patch 文件", filters = @["patch", "diff"])
  if picked.len > 0:
    result = types.normalizePath(picked[0])
  else:
    result = ""

proc openFile(self: Shell, path: string, line: int): string =
  let settings = loadSettings()
  if openInEditor(nativeOsPath(path), line = max(1, line), col = 1,
                  editorCommand = settings.editorCommand,
                  editorArgs = settings.editorArgs):
    result = $ %*{"ok": true}
  else:
    result = $ %*{"ok": false, "error": "打开文件失败"}

proc jsError(self: Shell, message: string): string =
  recordJsError(message)
  result = $ %*{"ok": true}

proc setTheme(self: Shell, dark: bool): string =
  if window != nil:
    window.setDarkAppearance(dark)
  result = $ %*{"ok": true, "dark": dark}

when defined(knitEmbedWeb):
  const EmbeddedWebAssets = embedAssets("../web/dist")

when defined(windows) and defined(knitEmbedWebView2):
  const EmbeddedWebView2Loader =
    when defined(arm64):
      staticRead("../../nimi/src/nimi/platform/windows/webview2/sdk/arm64/WebView2Loader.dll")
    else:
      staticRead("../../nimi/src/nimi/platform/windows/webview2/sdk/x64/WebView2Loader.dll")

proc ensureWebView2Loader(): bool =
  result = true
  when defined(windows) and defined(knitEmbedWebView2):
    let dst = getAppDir() / "WebView2Loader.dll"
    if not fileExists(dst):
      try:
        writeFile(dst, EmbeddedWebView2Loader)
      except CatchableError as e:
        logWarn("boot", "cannot extract WebView2Loader.dll: " & e.msg)
        showFatalError("WebView2Loader",
          "无法在程序目录释放 WebView2Loader.dll（当前目录可能只读，或正从压缩包内直接运行）。\n\n" &
          "请先将压缩包完整解压到可写文件夹后再运行 knit.exe。\n\n详细信息：" & e.msg)
        return false

proc locateDiskFrontendRoot(): string =
  let override = getEnv(EnvKnitWeb)
  if override.len > 0:
    return override
  let located = resourceDir("web/dist", EnvKnitWeb)
  if fileExists(located / "index.html"):
    return located
  for candidate in [
    getAppDir() / "dist",
    getCurrentDir() / "web" / "dist",
    getCurrentDir() / "dist",
  ]:
    if fileExists(candidate / "index.html"):
      return candidate
  located

proc createFrontendServer(): FileServer =
  ## Prefer explicit `KNIT_WEB` / `KNIT_DEV=1` disk serving when requested;
  ## otherwise use Nimi v0.8.0's zero-extraction `newMemoryFileServer` when
  ## compiled with `-d:knitEmbedWeb`, and mount `/blobs` for chunked diffs.
  let override = getEnv(EnvKnitWeb)
  let devMode = getEnv(EnvKnitDev) == "1"
  when defined(knitEmbedWeb):
    if override.len == 0 and not devMode:
      result = newMemoryFileServer(EmbeddedWebAssets, "nimi")
      hostEcho("knit: web root = memory://embedded (" & $EmbeddedWebAssets.len & " files)")
    else:
      let diskRoot = locateDiskFrontendRoot()
      hostEcho("knit: web root = " & diskRoot)
      result = newFileServer(diskRoot, "nimi")
  else:
    let diskRoot = locateDiskFrontendRoot()
    if not fileExists(diskRoot / "index.html"):
      hostEcho("knit: 找不到前端产物：" & diskRoot & "（先 cd web && bun run build）")
    else:
      hostEcho("knit: web root = " & diskRoot)
    result = newFileServer(diskRoot, "nimi")
  try:
    let blobs = ensureDataDir() / "blobs"
    createDir(blobs)
    result.mount("/blobs", blobs)
  except CatchableError:
    discard

proc devReload() =
  let root = locateDiskFrontendRoot()
  if not dirExists(root):
    hostEcho("knit: 没有 web/dist，先 cd web && bun run build")
    return
  devWatcher = watch(root, defaultWatchOptions(minIntervalMs = 250), proc(e: FileEvent) =
    if window != nil:
      window.eval("location.reload()"))

proc cleanupRuntime() =
  enableHostEvents(false)
  discard terminal.stopAll()
  reapSpawnedProcs()
  for watcher in repoWatchers:
    close(watcher)
  repoWatchers = @[]
  if devWatcher != nil:
    close(devWatcher)
    devWatcher = nil

when isMainModule:
  try:
    for arg in commandLineParams():
      if arg in ["--smoke", "--nimi-smoke"]:
        quitWhenReady = true

    if getEnv("NIMI_SMOKE") == "quit": quitWhenReady = true
    logInfo("boot", "starting knit " & KnitVersion)
    enableHostEvents(true)
    registerKnitServices()
    let shell = Shell()
    bindService(shell, version, ready, bootFailed, getState, setRoot, setSelected,
                setExclusions, saveSettings, revealPath, pickRoot, pickExtraRoot,
                openFile, pickPatch, jsError, setTheme)

    app.setName("knit")
    app.setSlug("knit")
    app.setIdentifier("com.zhimoe.knit")
    app.setVersion(KnitVersion)
    app.fixGuiPathOnStart = true
    app.onBeforeQuit(proc(e: var QuitEvent) =
      cleanupRuntime())

    app.whenReady(proc() =
      try:
        when defined(windows):
          if not ensureWebView2Loader():
            app.quit()
            return
        let state = loadUiState()
        let settings = loadSettings()
        let files = createFrontendServer()
        let userDataDir =
          when defined(windows): ensureDataDir() / "webview"
          else: ""
        logInfo("boot", "creating window")
        window = newWindow(WindowOptions(
          title: "knit",
          width: state.windowWidth,
          height: state.windowHeight,
          autosaveName: "main",
          userDataDir: userDataDir,
          url: "nimi://app/index.html",
          files: files,
          onJsError: proc(msg: string) = recordJsError(msg)))
        window.setDarkAppearance(false)
        window.onClose(proc(e: var CloseEvent) =
          if window != nil:
            let size = window.getSize()
            if size.width > 0 and size.height > 0:
              try:
                saveUiState(UiState(windowWidth: size.width,
                                    windowHeight: size.height,
                                    drawerHeight: state.drawerHeight))
              except CatchableError:
                discard
          cleanupRuntime()
        )
        restartWatch(settings.root, settings.extraRoots)
        if getEnv(EnvKnitDev) == "1":
          devReload()
      except CatchableError as e:
        showFatalError("whenReady", $e.name & ": " & e.msg & "\n" & e.getStackTrace())
        app.quit()
      except Defect as e:
        showFatalError("whenReady(defect)", $e.name & ": " & e.msg & "\n" & e.getStackTrace())
        app.quit())

    app.run()
    if quitWhenReady and not smokePassed:
      quit(1)
  except CatchableError as e:
    showFatalError("main", $e.name & ": " & e.msg & "\n" & e.getStackTrace())
    quit(1)
  except Defect as e:
    showFatalError("main(defect)", $e.name & ": " & e.msg & "\n" & e.getStackTrace())
    quit(1)
