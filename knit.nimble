# Knit package metadata and pinned dependencies.
#
# Nimi is pinned to an exact Git commit (see also nimble.lock) and fetched by
# Nimble. Run `nimble install -d && nimble setup` after cloning; the build
# scripts and CI do this automatically.

version       = "0.6.0"
author        = "zhimoe"
description   = "Multi-repository Git desktop client"
license       = "Proprietary"
srcDir        = "src"
bin           = @[]
binDir        = "dist"

requires "nim >= 2.4.0", "https://github.com/zhimoe/nimi#057ecb84fac169be7448a44b6727de622a85a309"
