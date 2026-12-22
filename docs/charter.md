# Buildlib Charter

**Own the inputs. Make the build boring.**

Buildlib turns pinned tools, source inputs, and task dependencies into reproducible build and release machinery. It serves the fleet by making a clean CI runner, an offline rebuild, and a local agent use the same declared inputs rather than discovering different environments.

- **Authenticate before use.** Check the locked bytes before extracting into private staging; publish only complete outputs. A cache is transport, not authority. Separate runner setup, image construction, and the consumer build so a receipt identifies what actually ran.
- **Put shared build policy in one place.** Keep tasks inspectable as a graph and leave thin Make shims where callers need them. Reuse existing mechanisms and generalize after a second real consumer. Builds may be described here as typed graphs; don't parse Makefiles, and don't become a package manager or a collection of runner tricks.
- **Earn the cutover.** Move live behavior to XSH without changing the contract or stranding bootstrap. Preserve the rollback until real consumers match outputs, failures, and offline behavior on the targets they use. Report cache benefits only from matched builds.

Buildlib's part of the [north star](https://github.com/laputa-systems/stuff/blob/main/docs/north-star.md): own how artifacts are built from verified inputs, for Laputa and the rest of the fleet, without depending on Laputa.

The [Fleet Creed](https://github.com/laputa-systems/stuff/blob/main/docs/charter.md) sets the direction; the [build repository contract](https://github.com/laputa-systems/stuff/blob/main/docs/build-repos.md) and [roadmap](roadmap.md) own the details.
