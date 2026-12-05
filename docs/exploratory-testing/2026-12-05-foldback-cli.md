# Foldback CLI exploratory pass

Date: 2026-12-05. Tested Foldback 0.1.11.0 at commit `c8f48f5`
(`c8f48f5357ed7eae249a8a50e385a5fffffa49bf`) on Linux in the capped
development container defined by `dev.Dockerfile` (GHC 9.12.2, 2 CPUs,
2 GiB memory, 256-process limit, 512 MiB tmpfs mounts). The image was
built from this checkout (build log in the evidence directory); the
project has no dependency lockfile, so the documented `cabal update`
image build was used and the project build was not frozen — another
build can resolve different dependency versions. Build output lived
in the container tmpfs mounts. Fixtures were created inside the
designated scratch directory (created with
`mktemp -d "$TMPDIR/et.XXXXXX"`, mounted into the container as
`/scratch`) under `/scratch/rerun/et1`–`/scratch/rerun/et5`; the
driving scripts and transcripts are in
[evidence](evidence/2026-12-05-cli-transcript.txt) (original pass)
and [rerun transcript](evidence/2026-12-05-cli-rerun-transcript.txt)
(scratch-fixture rerun); the scripts were
run via stdin (`docker exec -i … bash -s`) so the script files
themselves stayed outside the checkout until this report was
published. Scripts 1, 2, 3, and 5 delete their own fixture
directories and replay independently from a known state; script 4
deliberately continues the state left by script 3 (its stale lock
file and symlink fixtures) and is only meaningful after script 3.
`cabal check` and `cabal test foldback-test` both passed in the
container (logs in the evidence directory).

## Scratch deviation and rerun

The first pass placed journey fixtures under `/tmp/et1`–`/tmp/et5`
inside the dev container instead of the designated scratch
directory; only the scripts and run logs were in the scratch
directory. The misplaced fixtures were removed when the dev
container was removed after the first pass (`docker rm -f`; no
`/tmp/et*` remains in the container or on the host for this run).
All five journey scripts were then rerun from a fresh container
with the scratch directory mounted at `/scratch` and fixtures at
`/scratch/rerun/et*` (scripts and transcript in the evidence
directory). The rerun differed from the original only in
non-outcome details — auto-generated snapshot timestamps,
`find` listing order, and a tmpfs directory-size figure — while
all 124 exit-code lines and all result messages were identical.
The deviation is also recorded in
[evidence/2026-12-05-scratch-deviation.md](evidence/2026-12-05-scratch-deviation.md).
While comparing the rerun against the original, four normalized
working files were briefly written to the host `/tmp`
(`/tmp/orig.txt`, `/tmp/rerun.txt`, `/tmp/n1.txt`, `/tmp/n2.txt`)
outside the scratch directory; all four were removed (verified
absent) and the comparison was rerun entirely inside the scratch
directory ([script](evidence/2026-12-05-compare-rerun.sh),
[log](evidence/2026-12-05-compare-rerun.log)), with the same
result: 124 identical exit-code lines, identical result
messages, and only ordering/tmpfs-size classes in the full
diff. A third deviation was a one-line scratch-path pointer file
(`/tmp/et_scratch_path`) written at the start of the run outside
the scratch directory; it held only the scratch path, no journey
check depended on it, it was removed in the first round
(verified absent), and it was never recreated.

Issue search (performed 2026-12-05, before any filing decision):
`gh issue list --state open` returned #33, #34, #35 (all
deepening/hardening work). `gh issue list --state closed` (default limit) returned
#18, #19, #20, #21, #22, #23, #30, #32, #36, #38, #39, #40, #41, #49,
#50, #51, #57, #58, #61, #62, #66, #67, #68, #72, #80, #81, #91, #92,
#93, #94. The bodies of #21, #30, #57, and #68 were
read, and #51/#93 were noted for the validate-before-init behavior.
The pass found no confirmed bugs, so no new issues were filed.

## Journeys and results

- **Onboarding and argument errors.** `--help`, `-h`, and
  `--version` behave as documented; no arguments, unknown commands,
  and unknown flags print usage on stderr with exit 1. Missing or
  duplicated `--repo`/`--name`, `--name` on non-backup commands,
  extra positionals, and values beginning with `-` are all rejected
  with specific messages. A backup with a missing source, a file as
  source, or an empty source does not create the repository
  directory, and neither do invalid snapshot names (Journey 2:
  `../evil`, `a/b`, `..`, `.`, empty, spaces, and punctuation are
  all rejected before the repository is created) — the #51/#93 fix
  holds. A backup (or `list`) with `--repo` pointing at a regular
  file fails with a raw operating-system error
  (`afile/objects: createDirectory: inappropriate type`,
  `afile/FORMAT: getSymbolicLinkStatus: inappropriate type`); per
  issue #57 genuine `IOException`s intentionally still print
  through `displayException`, so this is not a bug. The first
  backup auto-initializes the repository (`FORMAT`, `objects/`,
  `snapshots/`); a repository with an empty or garbage `FORMAT`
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
  name succeeded; an empty source directory backed up as
  `0 files, 0 bytes` and restored to an empty directory. A
  recursive `diff -r` of a restored tree was identical to its
  source, and restore reproduced symlink targets (recorded
  verbatim, not followed) and empty directories. Hard-linked
  files restored as separate files with identical content (link
  count 1 each), matching the README's "restored as separate
  directory entries". Restore accepted a nonexistent target, a
  pre-existing empty directory, and a deep target with missing
  parents; it refused a non-empty target (leaving its contents
  untouched), a regular-file target, and a target inside the
  repository. There is no source-tree protection for restore: with
  an empty source tree as the target, restore succeeded and wrote
  into it, which the README does not promise to refuse. Backup
  refused a repository inside the source tree and a source tree
  inside the repository, both with
  `repository must be outside the source tree`, and refused a
  FIFO (`unsupported filesystem entry: s3/pipe`) without hanging.
  Restored regular files were mode 0600 in every sampled case
  (sources 0750, 0755, and 0644), while directories followed the
  umask (0700 source → 0777 restored); the README does not promise
  mode preservation, so this is a usability observation, not a
  bug. Symlink source roots are rejected in every path form
  (`link`, `link/`, `link/.`, `link/./`) with
  `source is not a directory: link`, while real directories with
  `/.` or trailing slashes still back up — matching the desired
  behavior of issue #21.
- **Verify and corruption robustness.** `verify` reported the
  expected snapshot and object counts. Corrupting one object made
  `verify` fail with `corrupt object: <digest>`; replacing the
  object with the known original content made `verify` and a
  fresh restore pass again. Deleting one object made `verify` and
  restore fail with `missing object: <digest>` while `list` still
  worked. Truncated and garbage manifests made `list`, `verify`,
  and `restore` fail with `invalid snapshot: <path>`. A stray
  non-hash file in `objects/` made `verify` fail with
  `invalid object name: notahash` while `list` still worked; a
  stray hidden file in `snapshots/` was ignored by both. Tampered
  `FORMAT` files (unknown version, garbage) reported
  `unsupported repository format`. Missing `snapshots/` or
  `objects/` directories reported `not a foldback repository`
  (issue #68 holds); a repository with both directories present
  but no snapshots verified as `0 snapshots, 0 objects`. A backup
  aborted by the FIFO left a hidden lock file (`.f1.lock`) and one
  complete orphan object; `list` and `verify` ignored the lock,
  `verify` reported the orphan among its object count (its
  content is valid and the next backup deduplicated against the
  same digest), and retrying the same snapshot name succeeded —
  consistent with issue #30, which leaves garbage collection out
  of scope.

## Candidate outcomes

Each suspected failure was classified from the observations in
the script that produced it, with script 4 and 5 follow-ups noted:

| Candidate | Outcome | Evidence |
| --- | --- | --- |
| Raw OS error when `--repo` is a regular file (backup and list) | Rejected — genuine `IOException` by design per #57 | Journey 1 transcript |
| Restore drops source file modes (all sampled files → 0600) | Rejected as a bug — no documented promise; usability observation | Journeys 2 and 5 transcripts |
| Restore of `s1` succeeded while an object was corrupt | Rejected — fixture error; the corrupted object belonged only to `s2`, and `verify` caught the corruption | Journey 3 transcript |
| Orphan object counted by `verify` after a failed backup; lock files persist | Rejected — verify passes, same-name retry succeeds, GC out of scope per #30 (followed up in script 4) | Journeys 3–4 transcripts |
| Symlink source roots rejected | Rejected — desired behavior per #21 (all four path forms checked in scripts 3–4) | Journeys 3–4 transcripts |
| Restore writes into an empty former source tree | Rejected — no documented source-tree protection; behaves as any empty target | Journey 5 transcript |

## Limits and cleanup

The pass did not exercise concurrent backups, process
interruption mid-backup, permission-denied reads (the container
runs as root, uid 0, so an unreadable-file probe was blocked),
very large files, or non-Linux filesystems. It did not measure
performance. The container `foldback-dev-foldback` was removed
with `docker rm -f` after the pass, and the build directories it
mounted as tmpfs (`dist-newstyle`, `dist-cov`) left no output in
the checkout. No issues were filed.
