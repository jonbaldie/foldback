# Revision history for foldback

## 0.1.11.0 -- 2026-11-29

* Refuse non-regular snapshot lock files before backup, so a planted symlink
  cannot truncate an external file.
* Reject symlinked repository metadata (format marker, snapshot manifests,
  and digest sidecars) before reading it.
* Reject snapshot names too long for digest sidecars before repository
  initialization.
* Reject snapshot manifests containing interior NUL bytes in entry paths or
  symlink targets.
* Derive staging-leftover detection from a single staging seam.

## 0.1.10.0 -- 2026-11-22

* Reduce memory use when listing and verifying repositories with many snapshots.
* Detect conflicting recorded sizes for the same object across snapshots.
* Reduce allocation when validating deeply nested snapshot paths.

## 0.1.9.0 -- 2026-11-05

* Report typed repository errors without the `user error` wrapper in CLI output.
  Library callers must catch `FoldbackError` for domain errors instead of `IOException`.
* Scan backup sources directly into manifest summaries without an intermediate tree.
  The exposed `Foldback.Algebra` module no longer exports `FsF`, `Fix`, `cata`, or
  `deriveManifest`.

## 0.1.8.0 -- 2026-10-28

* Validate backup arguments and source before opening the repository, so invalid
  input is reported even when the repository is missing or invalid.

## 0.1.7.0 -- 2026-10-02

* Reject repositories with missing or non-directory `snapshots/` or `objects/`
  directories before opening a repository handle.

## 0.1.6.0 -- 2026-09-30

* Open repositories behind an opaque `Repository` handle that owns the layout
  and format version, rejecting missing or unsupported format markers.
* Reject snapshot manifest paths with trailing separators in list, verify, and
  restore.
* Reject empty restore targets before repository and snapshot checks.

## 0.1.5.0 -- 2026-09-28

* Add a documented exploratory CLI run covering backup, restore, deduplication,
  symlink safety, and corruption detection.

## 0.1.4.0 -- 2026-09-25

* Reject empty backup source paths up front before initializing or modifying
  repositories.
* Reject option-like values for `--name` in CLI argument parsing.
* Validate snapshot names before repository initialization to avoid creating
  empty repository structures on invalid names.

## 0.1.3.0 -- 2026-09-22

* Add QuickCheck property coverage for manifest totals, snapshot
  serialization and digests, and coherent snapshot validation.

## 0.1.2.0 -- 2026-09-22

* Reduce memory use: stop per-entry re-hashing of deduplicated content, index
  object names once in verify, and load each committed snapshot once behind a
  read-side loader seam.
* Harden manifest validation: index manifest descent checks in validatePaths.

## 0.1.1.0 -- 2026-09-20

* Harden path, symlink, and restore safety: reject paths that descend through
  symlinks, refuse restore targets beneath symlinked ancestors or with a trailing
  separator on a symlink, reject dot-suffixed symlink source roots, and reject
  symlinked content objects in verify, restore, and backup.
* Fix CLI option handling: parse `--repo` values correctly, reject empty
  repository paths before filesystem access, and reject `--name` on non-backup
  commands.
* Strengthen integrity and atomicity: digest snapshot manifests, bound streaming
  memory to chunk size, stage digest sidecars atomically before the snapshot
  manifest, read snapshot metadata strictly, validate manifest directory-tree
  coherence, prevent concurrent backups from overwriting the same snapshot name,
  and ignore POSIX temp-file leftovers during discovery.
* Add GitHub Actions CI for package checks and testing.

## 0.1.0.0 -- 2026-09-11

* Initial release of Foldback content-addressed filesystem backup CLI.
* Content-addressed storage with SHA-256 deduplication.
* Snapshots support regular files, directory hierarchies, empty directories, and symbolic links.
* Atomic snapshot manifest installation and temporary staging.
* Public command interface: `backup`, `list`, `verify`, and `restore`.
* Algebraic manifest derivation based on initial algebra catamorphism over filesystem folds.
* Coverage-guided property testing harness (`foldback-cgpt`).
