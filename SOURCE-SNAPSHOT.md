# DI public source snapshot

This repository is a clean source snapshot prepared for public development. It contains no private Git history and is not a mirror of the internal development repository.

DI native code is GPL-3.0-only. The vendored Folia lyric stage remains AGPL-3.0 with its upstream notices and license context under `Folia/`. This repository and the current DI distribution are intended for non-commercial open-source use, consistent with the upstream non-profit wording preserved in `Folia/UPSTREAM-NOTICES.md`. This file does not claim commercial rights or a special upstream exception.

Build the development flavor first:

```bash
./build-dev.sh
./scripts/check-development.sh
```

The `Website/` repository is maintained separately and is intentionally not part of this tree.
