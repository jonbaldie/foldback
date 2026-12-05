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
