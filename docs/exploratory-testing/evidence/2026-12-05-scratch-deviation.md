# Scratch deviation (2026-12-05 exploratory run, round 2)

Designated scratch directory (mktemp -d "$TMPDIR/et.XXXXXX"):
/Users/jonathanbaldie/.fleet/events/scratch/c5d79a4a48f1d0cd6d0b1b552fe9ba617cb2092a590e1f3930716f3d8e9d0bfc/et.mCkfX6

Deviation: journey fixtures were created under /tmp/et1../tmp/et5 inside
the dev container (container-local tmpfs), NOT inside the designated
scratch directory. Scripts and run logs were correctly kept in the
scratch directory. The misplaced fixtures were removed when the dev
container was removed (docker rm -f) after the first pass; verified
absent (no foldback-dev-foldback container, no /tmp/et* on the host).

Remediation: rerun all five journey scripts with fixtures under
/scratch/rerun/et* (the designated scratch directory mounted into a
fresh dev container), compare outcomes against the original
transcripts, and record the deviation + rerun in the published report
before claiming completion.

## Second deviation (comparison temp files)

During the rerun comparison, normalized working files were written
to /tmp/orig.txt, /tmp/rerun.txt, /tmp/n1.txt, and /tmp/n2.txt on
the host, outside the designated scratch directory. All four files
were removed (verified absent), and the comparison was rerun
entirely inside the scratch directory
(scratch/rerun/compare/run-comparison.sh, outputs in
scratch/rerun/compare/). Rerun result: all 124 exit-code lines and
all result-message lines identical between original and rerun
transcripts; the full normalized diff shows only ordering and
tmpfs directory-size classes. The comparison script and log are
published with the report.

## Third deviation (scratch-path pointer file)

At the start of the run, a one-line pointer file recording the
scratch directory path was written to /tmp/et_scratch_path on the
host, outside the designated scratch directory. It contained only
the scratch path (no test data), no journey check depended on it
(every command re-derived or hardcoded the path), and it was
removed in the first round (verified absent). The file was never
recreated; subsequent rounds used the scratch path inline. No
check outcomes depended on it.
