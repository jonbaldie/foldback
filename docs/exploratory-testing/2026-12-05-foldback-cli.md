# Foldback CLI exploratory pass

Date: 2026-12-05. Tested Foldback 0.1.11.0 at commit `c8f48f5`
(`c8f48f5357ed7eae249a8a50e385a5fffffa49bf`) on Linux in the capped
development container defined by `dev.Dockerfile` (GHC 9.12.2, 2 CPUs,
2 GiB memory, 256-process limit, 512 MiB tmpfs mounts). The image was
built from this checkout (`sha256:a82f438da9067de480ffbd5bf56bcbb16234914c8e8eb2b6f4c593269e5e8323`);
the project has no dependency lockfile, so the documented
`cabal update` image build was used and the project build was not
frozen — another build can resolve different dependency versions.
Build output lived in the container tmpfs mounts. Fixtures were
created inside the container under `/tmp/et1`, `/tmp/et2`, and
`/tmp/et3` and were removed with the container. The driving scripts
and transcripts are in
[evidence](evidence/2026-12-05-cli-transcript.txt); the scripts were
run via stdin (`docker exec -i … bash -s`) so the script files
themselves stayed outside the checkout until this report was
published, and each script starts by deleting its own fixture
directory.

The pass searched open issues (#33–#35, all hardening/deepening
work) and closed issues (including #21, #30, #57, #68, #91–#94)
before filing, and found no confirmed bugs, so no new issues were
filed. `cabal check` and `cabal test foldback-test` both passed in
the container.

## Journeys and results

- **Onboarding and argument errors.** `--help`, `-h`, and
  `--version` behave as documented; no arguments, unknown commands,
  and unknown flags print usage on stderr with exit 1. Missing or
  duplicated `--repo`/`--name`, `--name` on non-backup commands,
  extra positionals, and values beginning with `-` are all rejected
  with specific messages and no filesystem side effects: a backup
  with a missing source, a file as source, an empty source, or an
  invalid snapshot name does not create the repository directory
  (the #51/#93 fix holds). A backup to a path that is a regular
  file fails with a raw operating-system error
  (`afile/objects: createDirectory: inappropriate type`); per
  issue #57 genuine `IOException`s intentionally still print
  through `displayException`, so this is not a bug. The first
  backup auto-initializes the repository (`FORMAT`, `objects/`,
  `snapshots/`); `list` on a repository with an empty `FORMAT`
  file reports `unsupported repository format`, and `list`,
  `verify`, and `restore` against a nonexistent repository report
  `not a foldback repository: <path>`.
- **Backup semantics and restore fidelity.** A representative
  tree (hidden files, an empty file, nested empty directories,
  names with spaces and non-ASCII characters, binary content,
  hard-linked files, and file, directory, and dangling symlinks)
  backed up as 9 files / 54 bytes with 7 objects — deduplication
  across identical and hard-linked files holds. A second snapshot
  after changing one file and adding one added exactly the two new
  objects; reusing a name failed with
  `snapshot already exists: rich`; an auto-generated timestamp
  name succeeded. Restore reproduced every entry, including
  symlink targets (recorded verbatim, not followed), empty
  directories, and the pre-change content. Restore refused a
  non-empty target, a regular-file target, a target inside the
  repository, and the source tree itself; it created missing
  parent directories for a deep target. Backup refused a
  repository inside the source tree and vice versa, and refused a
  FIFO (`unsupported filesystem entry: s3/pipe`) without hanging.
  Restored regular files are created mode 0600 regardless of
  source mode (0750 → 0600 observed); the README does not promise
  mode preservation, so this is recorded as a usability
  observation, not a bug. Symlink source roots are rejected in
  every path form (`link`, `link/`, `link/.`, `link/./`) with
  `source is not a directory: link`, while real directories with
  `/.` or trailing slashes still back up — matching the desired
  behavior of issue #21.
- **Verify and corruption robustness.** `verify` reported the
  expected snapshot and object counts. Corrupting one object made
  `verify` fail with `corrupt object: <digest>`; replacing the
  object with the known original content made `verify` and a
  fresh restore pass again. Deleting one object made `verify` and
  restore fail with `missing object: <digest>` while `list`
  still worked. Truncated and garbage manifests made `list`,
  `verify`, and `restore` fail with `invalid snapshot: <path>`.
  A stray non-hash file in `objects/` made `verify` fail with
  `invalid object name: notahash` while `list` still worked.
  Tampered `FORMAT` files (unknown version, garbage) reported
  `unsupported repository format`. Missing `snapshots/` or
  `objects/` directories reported `not a foldback repository`
  (issue #68 holds); a repository with both directories present
  but no snapshots verified as `0 snapshots, 0 objects`. A backup
  aborted by the FIFO left a hidden lock file (`.f1.lock`) and one
  complete orphan object; `list` and `verify` ignored the lock,
  `verify` reported the orphan among its object count (its
  content is valid and was deduplicated into the next backup),
  and retrying the same snapshot name succeeded — consistent with
  issue #30, which leaves garbage collection out of scope.

## Candidate outcomes

Every suspected failure was replayed from a known starting state
(script 4 in the evidence) and classified:

| Candidate | Outcome | Evidence |
| --- | --- | --- |
| Raw OS error when `--repo` is a regular file | Rejected — genuine `IOException` by design per #57 | Journey 1 transcript |
| Restore drops source file modes (0750 → 0600) | Rejected as a bug — no documented promise; usability observation | Journey 2 transcript |
| Restore of `s1` succeeded while an object was corrupt | Rejected — fixture error; the corrupted object belonged only to `s2`, and `verify` caught the corruption | Journey 3 transcript |
| Orphan object counted by `verify` after a failed backup; lock files persist | Rejected — verify passes, retry succeeds, GC out of scope per #30 | Journeys 3–4 transcripts |
| Symlink source roots rejected | Rejected — desired behavior per #21 | Journeys 3–4 transcripts |

## Limits and cleanup

The pass did not exercise concurrent backups, process
interruption mid-backup, permission-denied reads (the container
runs as root, uid 0, so an unreadable-file probe was blocked),
very large files, or non-Linux filesystems. It did not measure
performance. The container `foldback-dev-foldback` was removed
with `docker rm -f` after the pass, and the build directories it
mounted as tmpfs (`dist-newstyle`, `dist-cov`) left no output in
the checkout. No issues were filed; no reusable harness was kept
because the four driving scripts in the evidence directory replay
every journey.
