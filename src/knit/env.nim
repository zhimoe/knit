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

proc buildSanitizedGitEnv*(extra: openArray[(string, string)] = []): StringTableRef =
  ## Build a child-process environment inheriting the user's environment minus
  ## `GIT_DIR` / `GIT_WORK_TREE` / `GIT_INDEX_FILE` / `GIT_PREFIX` (docs/04 §2),
  ## disabling optional read locks while keeping git credential helpers intact.
  result = newStringTable(modeCaseSensitive)
  for pair in envPairs():
    if pair.key.toUpperAscii() in BlockedGitEnv:
      continue
    result[pair.key] = pair.value
  result["GIT_OPTIONAL_LOCKS"] = "0"
  result["GIT_TERMINAL_PROMPT"] = "1"
  for (key, value) in extra:
    result[key] = value
