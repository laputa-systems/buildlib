# Mutation dispositions

The whole-change mutation gate selects changed production modules and critical modules affected by tests or configuration. It accepts the survivors below only when both the module source hash and generated mutant hash match `.mutants-gate.toml`.

To re-qualify a changed module or mutant, inspect each surviving mutation with `mutmut show`, establish its observable behavior, update its reason and hashes, and run the affected gate shard. Add tests for meaningful behavioral differences instead of accepting them.

Run the gate from the project root with a locally reachable comparison commit:

```sh
mkdir -p .work/tmp
TMPDIR="$PWD/.work/tmp" make mutants-diff BASE=<base-commit> SHARD=release
```

Run all five shards (`elf`, `macho`, `locks`, `release`, and `other`) to cover the selected union. The gate fails for unclassified paths, missing identities, invalid metadata, unsupported results, exhausted budgets, and unqualified survivors. It retries timeouts with longer limits; confirmed hangs fail.

The private ELF `_read_at` negative-range guard is unreachable through public readers: offsets and sizes come from unsigned fields or guarded nonnegative differences.

For checksum assets, undecodable POSIX names fail UTF-8 encoding regardless of ordering, although the error text can differ. Valid names have the same Unicode and UTF-8 byte order.

## elf

| Identity | Reason |
| --- | --- |
| `buildlib.elf.x__read_at__mutmut_1` | Equivalent for public callers: offsets and sizes cannot be negative. |
| `buildlib.elf.x__read_at__mutmut_6` | Diagnostic only: changes error text or its path or description, not rejection. |
| `buildlib.elf.x__read_at__mutmut_11` | Diagnostic only: changes error text or its path or description, not rejection. |
| `buildlib.elf.x__read_header__mutmut_14` | Diagnostic only: changes error text or its path or description, not rejection. |
| `buildlib.elf.x__read_header__mutmut_24` | Diagnostic only: changes error text or its path or description, not rejection. |
| `buildlib.elf.x__read_header__mutmut_27` | Diagnostic only: changes error text or its path or description, not rejection. |
| `buildlib.elf.x__read_header__mutmut_40` | Diagnostic only: changes error text or its path or description, not rejection. |
| `buildlib.elf.x__read_header__mutmut_45` | Diagnostic only: changes error text or its path or description, not rejection. |
| `buildlib.elf.x__read_header__mutmut_48` | Diagnostic only: changes error text or its path or description, not rejection. |
| `buildlib.elf.x__read_header__mutmut_55` | Diagnostic only: changes error text or its path or description, not rejection. |
| `buildlib.elf.x__read_header__mutmut_56` | Diagnostic only: changes error text or its path or description, not rejection. |
| `buildlib.elf.x__segment_bytes__mutmut_6` | Diagnostic only: changes error text or its path or description, not rejection. |
| `buildlib.elf.x__segment_bytes__mutmut_9` | Diagnostic only: changes error text or its path or description, not rejection. |
| `buildlib.elf.x__segment_bytes__mutmut_16` | Diagnostic only: changes error text or its path or description, not rejection. |
| `buildlib.elf.x__segment_bytes__mutmut_17` | Diagnostic only: changes error text or its path or description, not rejection. |
| `buildlib.elf.x__read_dynamic_entries__mutmut_12` | Diagnostic only: changes error text or its path or description, not rejection. |
| `buildlib.elf.x__read_dynamic_entries__mutmut_15` | Diagnostic only: changes error text or its path or description, not rejection. |
| `buildlib.elf.x__read_dynamic_entries__mutmut_21` | Diagnostic only: changes error text or its path or description, not rejection. |
| `buildlib.elf.x__read_dynamic_entries__mutmut_22` | Diagnostic only: changes error text or its path or description, not rejection. |
| `buildlib.elf.x__read_dynamic_entries__mutmut_43` | Equivalent: high-bit unknown tags are ignored by public consumers under either signedness. |
| `buildlib.elf.x__dynamic_entries__mutmut_15` | Equivalent: None and zero are both false in the following missing-table check. |
| `buildlib.elf.x__dynamic_entries__mutmut_22` | Equivalent: None and zero are both false in the following missing-table check. |
| `buildlib.elf.x__dynamic_entries__mutmut_41` | Diagnostic only: changes error text or its path or description, not rejection. |
| `buildlib.elf.x__dynamic_entries__mutmut_44` | Diagnostic only: changes error text or its path or description, not rejection. |
| `buildlib.elf.x__dynamic_entries__mutmut_51` | Diagnostic only: changes error text or its path or description, not rejection. |
| `buildlib.elf.x__dynamic_entries__mutmut_52` | Diagnostic only: changes error text or its path or description, not rejection. |
| `buildlib.elf.x__dyn_string__mutmut_5` | Diagnostic only: changes error text or its path or description, not rejection. |
| `buildlib.elf.x__dyn_string__mutmut_24` | Equivalent: UTF-8 and utf-8 name the same Python codec. |
| `buildlib.elf.x_build_id_ranges__mutmut_13` | Diagnostic only: changes error text or its path or description, not rejection. |
| `buildlib.elf.x_build_id_ranges__mutmut_16` | Diagnostic only: changes error text or its path or description, not rejection. |
| `buildlib.elf.x_build_id_ranges__mutmut_22` | Diagnostic only: changes error text or its path or description, not rejection. |
| `buildlib.elf.x_build_id_ranges__mutmut_23` | Diagnostic only: changes error text or its path or description, not rejection. |
| `buildlib.elf.x_build_id_ranges__mutmut_27` | Equivalent: with exactly 12 bytes left, no GNU name remains to produce a range. |
| `buildlib.elf.x_build_id_ranges__mutmut_28` | Equivalent: with exactly 12 bytes left, no GNU name remains to produce a range. |
| `buildlib.elf.x_hardening_violations__mutmut_40` | Diagnostic only: changes lazy-binding wording, not its condition or list entry. |
| `buildlib.elf.x_hardening_violations__mutmut_41` | Diagnostic only: changes lazy-binding wording, not its condition or list entry. |
| `buildlib.elf.x_interpreter__mutmut_15` | Equivalent: UTF-8 and utf-8 name the same Python codec. |
| `buildlib.elf.x_normalized_bytes__mutmut_6` | Equivalent: build-ID descriptors cannot start at offset zero. |
| `buildlib.elf.x_normalized_bytes__mutmut_7` | Equivalent: build-ID descriptors cannot start at offset zero. |
| `buildlib.elf.x_normalized_bytes__mutmut_8` | Equivalent: a range at EOF has zero size and empty slice assignment changes no bytes. |

## macho

| Identity | Reason |
| --- | --- |
| `buildlib.macho.x__magic_of__mutmut_8` | Diagnostic only: read error message becomes None; error and cause remain. |
| `buildlib.macho.x__load_commands__mutmut_27` | Diagnostic only: short-table error message becomes None. |
| `buildlib.macho.x__string_at__mutmut_26` | Equivalent: UTF-8 and utf-8 name the same Python codec. |
| `buildlib.macho.x__fields__mutmut_11` | Equivalent: omitted unpack offset defaults to zero. |
| `buildlib.macho.x_build_version__mutmut_5` | Diagnostic only: path is used only in _fields error text. |
| `buildlib.macho.x_build_version__mutmut_21` | Diagnostic only: path is used only in _fields error text. |
| `buildlib.macho.x_dependencies__mutmut_6` | Diagnostic only: path is used only in _fields error text. |
| `buildlib.macho.x_dylib_id__mutmut_5` | Diagnostic only: path is used only in _fields error text. |
| `buildlib.macho.x_rpaths__mutmut_6` | Diagnostic only: path is used only in _fields error text. |
| `buildlib.macho.x_signature_status__mutmut_6` | Equivalent: subprocess treats check=None and check=False as false. |
| `buildlib.macho.x_signature_metadata_ranges__mutmut_12` | Equivalent: the initially false flag is only tested for truth before being set to true. |
| `buildlib.macho.x_signature_metadata_ranges__mutmut_18` | Diagnostic only: rejection message becomes None. |
| `buildlib.macho.x_signature_metadata_ranges__mutmut_27` | Diagnostic only: rejection message becomes None. |
| `buildlib.macho.x_signature_metadata_ranges__mutmut_36` | Equivalent: omitted unpack offset defaults to zero. |
| `buildlib.macho.x_signature_metadata_ranges__mutmut_44` | Diagnostic only: rejection message becomes None. |
| `buildlib.macho.x_normalized_bytes__mutmut_6` | Equivalent: resolved ranges start after a positive-size header, including during file changes. |
| `buildlib.macho.x_normalized_bytes__mutmut_7` | Equivalent: resolved ranges start after a positive-size header, including during file changes. |
| `buildlib.macho.x_normalized_bytes__mutmut_10` | Diagnostic only: out-of-snapshot rejection message becomes None. |

## locks

| Identity | Reason |
| --- | --- |
| `buildlib.locks.x__read_object__mutmut_7` | Equivalent: UTF-8 and utf-8 name the same Python codec. |
| `buildlib.locks.x__download__mutmut_7` | Equivalent: urllib normalizes lowercase `user-agent` to the same request header key as `User-Agent`. |
| `buildlib.locks.x__download__mutmut_8` | Equivalent: urllib normalizes uppercase `USER-AGENT` to the same request header key as `User-Agent`. |

## release

| Identity | Reason |
| --- | --- |
| `buildlib.release.x_write_manifest__mutmut_60` | Equivalent: UTF-8 codec-name case aliases. |
| `buildlib.release.x_write_sha256sums__mutmut_20` | Equivalent: UTF-8 codec-name case aliases. |
| `buildlib.release.x_verify_sha256sums__mutmut_8` | Equivalent: UTF-8 codec-name case aliases. |
| `buildlib.release.x_verify_sha256sums__mutmut_45` | Equivalent: names decoded from UTF-8 have the same Unicode and UTF-8 byte order. |
| `buildlib.release.x_verify_sha256sums__mutmut_47` | Equivalent: names decoded from UTF-8 have the same Unicode and UTF-8 byte order. |
| `buildlib.release.x_create_archive__mutmut_68` | Equivalent: passing None selects the LZMA default preset, level six. |
| `buildlib.release.x_create_archive__mutmut_72` | Equivalent: omitting the preset passes None to LZMA, selecting default level six. |

## dag

| Identity | Reason |
| --- | --- |
| `buildlib.dag.xǁGraphǁ_priority__mutmut_7` | Leaf-to-root priority is transformed from depth to twice that depth plus one, preserving order and ties. |
| `buildlib.dag.xǁGraphǁ_priority__mutmut_13` | Adds two to every priority, preserving order and ties. |
| `buildlib.dag.xǁGraphǁ_priority__mutmut_14` | Subtracts one from every priority, preserving order and ties. |
| `buildlib.dag.xǁGraphǁrun__mutmut_2` | None and False both skip the inline execution branch. |
| `buildlib.dag.xǁGraphǁ_run__mutmut_95` | None is falsy like the original False progress sentinel. |
| `buildlib.dag.xǁGraphǁ_run__mutmut_96` | The initial sentinel is never used: the iteration either starts or waits on work, or processes at least one blocked task and sets progress to True. |
| `buildlib.dag.xǁGraphǁ_run__mutmut_122` | Text sorting after blocking cannot change the dispatch snapshot; if workers remain, completion re-sorts, and otherwise all remaining tasks only propagate failures. |
| `buildlib.dag.xǁGraphǁ_run__mutmut_124` | Reversing the priority after blocking cannot change the dispatch snapshot. A running task causes a fresh priority sort, while no running tasks leaves only blocked descendants. |
| `buildlib.dag.xǁGraphǁ_run__mutmut_139` | The changed sentinel is not read after submitting work because the running branch is taken. |
| `buildlib.dag.xǁGraphǁ_run__mutmut_140` | False after submitting work has no effect: the running branch is taken instead of reading progress. |
| `buildlib.dag.xǁGraphǁ_run__mutmut_157` | The stalled-scheduler raise cannot occur for a valid DAG: without running tasks a ready task either starts or is marked blocked. |
| `buildlib.dag.xǁGraphǁ_run__mutmut_158` | The decorated stalled-scheduler diagnostic is unreachable because ready tasks cannot be resource-blocked without a running task. |
| `buildlib.dag.xǁGraphǁ_run__mutmut_159` | The uppercase diagnostic is unreachable because processing a blocked task makes progress, and submitting any task takes the running branch. |

## _readiness

| Identity | Reason |
| --- | --- |
| `buildlib._readiness.x_run_parallel__mutmut_18` | Replaces the prior completed count with None. The count is only compared when no worker runs and ready tasks remain. In that case at least one task was blocked and added to the finished set; otherwise a ready task would have started. Both comparisons are false. |
| `buildlib._readiness.x_run_parallel__mutmut_81` | The stalled-scheduler error cannot occur for a valid DAG: with no running worker, a ready task either starts or is blocked and advances the completed count. |
| `buildlib._readiness.x_run_parallel__mutmut_82` | The decorated stall message is unreachable: without running workers there are no held resources, and each ready task either starts or advances the completed count. |
| `buildlib._readiness.x_run_parallel__mutmut_83` | The uppercase stall message is unreachable: if no worker was started and ready tasks remain, blocked tasks must have advanced the completed count. |

## project

| Identity | Reason |
| --- | --- |
| `buildlib.project.x_check__mutmut_67` | Failed native evidence sets the code to an empty string instead of None. Both compare unequal to zero, yielding the same failed probe and stored evidence. |
| `buildlib.project.x_check__mutmut_77` | Sets the probe detail to None; the report's detail comes from the already populated evidence map, not the graph result's detail. |
| `buildlib.project.x_check__mutmut_79` | Uses detail as the current flag. On failure the conflict flag still wins; on success the detail is nonempty (`passed` or `<level> passed`), so the graph still returns current. Public report detail still comes from the evidence map. |
| `buildlib.project.x_check__mutmut_80` | Uses the probe's default empty detail; state still uses the exit code and displayed details still come from the evidence map. |
| `buildlib.project.x_check__mutmut_90` | Replaces the no-op apply callback with None. Without reconciliation the probe either conflicts or is already current, so apply is never called. |
| `buildlib.project.x_check__mutmut_91` | Replaces the success verification callback with None. Conflicts and current probes both return before the verification call. |
| `buildlib.project.x_check__mutmut_101` | Makes the apply callback return zero rather than None. No apply stage is reached: conflict and current cover all probe results. |
| `buildlib.project.x_check__mutmut_102` | Makes the verification callback return None instead of a successful probe. Execution ends on conflict or current before verification. |
| `buildlib.project.x_check__mutmut_103` | Changes the verification probe's current field to None. It cannot affect readiness because the initial probe always exits before verification. |
| `buildlib.project.x_check__mutmut_104` | Makes the verification probe non-current. Verification is unreachable with reconciliation off and the initial probe always current or conflicting. |
| `buildlib.project.x_load__mutmut_56` | Passes None instead of False for the profile list's `empty` flag; both are falsy and reject an empty profile list. |
| `buildlib.project.x_load__mutmut_179` | Passes None instead of False for the command list's `empty` flag; both reject an empty command list. |
| `buildlib.project.x_load__mutmut_215` | Passes None to a redundant project type guard's error. The first project guard already rejects every non-dict project before this point. |
| `buildlib.project.x_load__mutmut_216` | Replaces the redundant project guard's message with a decorated string. The earlier project type check makes the changed raise unreachable. |
| `buildlib.project.x_load__mutmut_217` | Uppercases the redundant project guard's message. Non-dict project values have already failed the first check, so the message is never emitted. |
| `buildlib.project.x_load__mutmut_218` | Replaces the type argument to `typing.cast` with None; the runtime return value is still the original project dict. |
| `buildlib.project.x_strings__mutmut_14` | Replaces the type argument to `typing.cast` with None; the same validated list is passed to `tuple`. |

## archive

| Identity | Reason |
| --- | --- |
| `buildlib.archive.x__below_link__mutmut_10` | Equivalent: depth 0 joins to the empty string, and normalized member names are never empty, so it is never a recorded symlink. |
| `buildlib.archive.x__tar_entries__mutmut_4` | Equivalent. With an open file object, tarfile reads that object and detects compression from its bytes. The optional name only labels tarfile's internal archive object. buildlib uses its own path for diagnostics. |
| `buildlib.archive.x__tar_entries__mutmut_6` | Equivalent. Omitting the optional tarfile name defaults to `None`, as in mutant 4. |
| `buildlib.archive.x__write__mutmut_22` | Equivalent. A containment lookup failure stores a falsy value and the guard immediately rejects it for both `False` and `None`. |

## _dirpath

| Identity | Reason |
| --- | --- |
| `buildlib._dirpath.x__stat_without_links__mutmut_7` | Equivalent. CPython treats `follow_symlinks=None` as false. |
| `buildlib._dirpath.xǁDirectoryPathǁresolve__mutmut_30` | Equivalent. CPython treats `follow_symlinks=None` as false. |
| `buildlib._dirpath.xǁDirectoryPathǁis_symlink__mutmut_2` | Equivalent. The internal helper chooses the no-follow branch for both `None` and `False`. |

## tools

| Identity | Reason |
| --- | --- |
| `buildlib.tools.x__check_cache_directory__mutmut_7` | Equivalent. A vanished cache pathname produces a falsy sentinel and is rejected for both `False` and `None`. |
| `buildlib.tools.x__remove_stage_tree__mutmut_25` | Equivalent. CPython treats `follow_symlinks=None` as false. |
| `buildlib.tools.x__stage_hostname__mutmut_8` | Equivalent. UTF-8 and utf-8 name the same Python codec. |
| `buildlib.tools.x__reap_stages__mutmut_26` | Equivalent. CPython treats `follow_symlinks=None` as false. |
| `buildlib.tools.x__manifest_lines__mutmut_15` | Equivalent. CPython treats `follow_symlinks=None` as false. |
| `buildlib.tools.x__write_manifest__mutmut_19` | Equivalent. The variant differs only for entries without read permission, which cannot be opened, and otherwise makes a no-op chmod. |
| `buildlib.tools.x__write_manifest__mutmut_20` | Equivalent. The extra bit 0o001 only makes a redundant, restored chmod on an already writable entry. |
| `buildlib.tools.x__write_manifest__mutmut_22` | Equivalent. The comparison is always true, so a writable entry is chmodded to its own mode and restored. |
| `buildlib.tools.x__write_manifest__mutmut_28` | Equivalent. The extra other-execute bit exists only while the manifest is written and is restored afterwards. |
| `buildlib.tools.x__write_manifest__mutmut_36` | Equivalent. The creation mode is replaced by `fchmod` to 0o644 on the same descriptor before the file is published. |
| `buildlib.tools.x__write_manifest__mutmut_41` | Equivalent. The creation mode is replaced by `fchmod` to 0o644 on the same descriptor before the file is published. |
| `buildlib.tools.x__write_manifest__mutmut_54` | Equivalent. The variant differs only for entries without read permission, which cannot be opened, and otherwise restores a mode that is already set. |
| `buildlib.tools.x__write_manifest__mutmut_55` | Equivalent. The extra bit 0o001 only makes a redundant restore of an already writable entry. |
| `buildlib.tools.x__write_manifest__mutmut_57` | Equivalent. The comparison is always true, so a writable entry is restored to its own mode. |
| `buildlib.tools.x__read_manifest__mutmut_5` | Equivalent. CPython treats `follow_symlinks=None` as false. |
| `buildlib.tools.x__read_manifest__mutmut_27` | Equivalent. An unbounded read returns the same bytes and the length check rejects the same oversize manifests. |
| `buildlib.tools.x__read_manifest__mutmut_29` | Equivalent. Reading one more byte than the limit plus one is rejected exactly as before. |
| `buildlib.tools.x__record_problem__mutmut_4` | Equivalent. CPython treats `follow_symlinks=None` as false. |
| `buildlib.tools.x_install__mutmut_5` | Equivalent. `repair=None` and `repair=False` are both falsy in the install path. |
| `buildlib.tools.x__install__mutmut_78` | Equivalent. The location passed to the verification is not part of the status that decides the branch. |

## XSH native mutation check

`make mutate-xsh` disables each refusal in the shipped `src/buildlib/xsh/*.xsh` modules one at a time on scratch copies and runs the native tests. `make mutate-xsh BASE=<rev>` checks only the modules changed since `<rev>`, and `JOBS=<n>` bounds parallelism (default 4). A refusal is a `return Err(...) when COND`, an `if COND {` whose next line returns an error, or a one-line `if COND { return Err(...) }`.

Survivors print as `module:line condition`. Exit status is 0 when every survivor is listed in `scripts/mutate-xsh-accepted.txt`, 1 for an unlisted survivor or a stale accepted entry, and 2 for a usage, setup, compile, or baseline failure. Each accepted line is tab-separated: module, the exact condition text, and why no input can reach the check. Matching ignores line numbers.
