## Single Source of Truth (SSOT) for Knit version, environment variable keys,
## sanitized git child-process environments, and default exclusion rules.

import std/[os, strtabs, strutils]

const
  KnitVersion* = "0.6.0"

  EnvKnitDataDir* = "KNIT_DATA_DIR"
  EnvNimiDataDir* = "NIMI_DATA_DIR"
  EnvKnitWeb* = "KNIT_WEB"
  EnvKnitDev* = "KNIT_DEV"
  EnvKnitSmokeOut* = "KNIT_SMOKE_OUT"
  EnvKnitGit* = "KNIT_GIT"

  BlockedGitEnv* = ["GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_PREFIX"]
  DefaultExcludeGlobs* = @["node_modules", "target", ".venv", "vendor", "dist", "build"]

proc detectGitBinary*(): string =
  ## Locate a usable `git` executable without spawning a subprocess.
  ## Honors `KNIT_GIT`, then `PATH`, then common Git for Windows install paths.
  let explicit = getEnv(EnvKnitGit).strip()
  if explicit.len > 0:
    if fileExists(explicit):
      return explicit
    return findExe(explicit)
  let inPath = findExe("git")
  if inPath.len > 0:
    return inPath
  when defined(windows):
    let candidates = [
      getEnv("ProgramFiles", r"C:\Program Files") / "Git" / "cmd" / "git.exe",
      getEnv("ProgramFiles(x86)", r"C:\Program Files (x86)") / "Git" / "cmd" / "git.exe",
      getEnv("LOCALAPPDATA") / "Programs" / "Git" / "cmd" / "git.exe",
      getEnv("USERPROFILE") / "scoop" / "shims" / "git.exe",
    ]
    for candidate in candidates:
      if candidate.len > 0 and fileExists(candidate):
        return candidate
  ""

proc buildSanitizedGitEnv*(extra: openArray[(string, string)] = []): StringTableRef =
  ## Build a child-process environment inheriting the user's environment minus
  ## `GIT_DIR` / `GIT_WORK_TREE` / `GIT_INDEX_FILE` / `GIT_PREFIX` (docs/04 §2),
  ## disabling optional read locks while keeping git credential helpers intact.
  result = when defined(windows): newStringTable(modeCaseInsensitive)
           else: newStringTable(modeCaseSensitive)
  for pair in envPairs():
    if pair.key.toUpperAscii() in BlockedGitEnv:
      continue
    result[pair.key] = pair.value
  result["GIT_OPTIONAL_LOCKS"] = "0"
  result["GIT_TERMINAL_PROMPT"] = "1"
  for (key, value) in extra:
    result[key] = value
