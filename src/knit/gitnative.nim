## Facade for Knit's in-process Git reader (loose objects + pack v2).
##
## These reads never spawn git. Callers treat `ok = false` as "unsupported /
## unusual repository, use the Git CLI fallback".

import ./gitnative/[store, diffengine, ops]

export store, diffengine, ops
