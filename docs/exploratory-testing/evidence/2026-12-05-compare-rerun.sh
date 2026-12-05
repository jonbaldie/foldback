#!/bin/bash
# Rerun the original-vs-rerun transcript comparison entirely inside
# the designated scratch directory. No temp file outside $SCRATCH.
SCRATCH=/Users/jonathanbaldie/.fleet/events/scratch/c5d79a4a48f1d0cd6d0b1b552fe9ba617cb2092a590e1f3930716f3d8e9d0bfc/et.mCkfX6
C="$SCRATCH/rerun/compare"
norm(){ sed -E -e 's|/scratch/rerun/et[0-9]|/tmp/etX|g' -e 's|[0-9]{8}T[0-9]{9}Z|TS|g' -e 's|snapshotCreatedAt = [0-9]+|snapshotCreatedAt = N|g' -e 's|Dec  5 [0-9:]+|DATE|g' -e 's|snapshot [0-9]+T[0-9]+Z|snapshot TS|g' -e 's|^[0-9]+T[0-9]+Z|TS|g' "$1"; }
cat "$SCRATCH/j1.log" "$SCRATCH/j2.log" "$SCRATCH/j3.log" "$SCRATCH/j4.log" "$SCRATCH/j5.log" | norm /dev/stdin > "$C/orig.txt"
norm "$SCRATCH/rerun/transcript.txt" > "$C/rerun.txt"
echo "== full normalized diff (benign ordering/timestamp classes only) =="
diff "$C/orig.txt" "$C/rerun.txt" > "$C/normalized.diff" || true
cat "$C/normalized.diff"
echo "== exit-code sequence comparison =="
grep '^rc=' "$C/orig.txt" > "$C/orig.rc"; grep '^rc=' "$C/rerun.txt" > "$C/rerun.rc"
wc -l "$C/orig.rc" "$C/rerun.rc"
diff "$C/orig.rc" "$C/rerun.rc" && echo "RC SEQUENCES IDENTICAL"
echo "== result-message sequence comparison =="
grep -E '^(snapshot|restored|verified|invalid|corrupt|missing|unsupported|not a|source|repository|restore|snapshot names|--)' "$C/orig.txt" > "$C/orig.msg"
grep -E '^(snapshot|restored|verified|invalid|corrupt|missing|unsupported|not a|source|repository|restore|snapshot names|--)' "$C/rerun.txt" > "$C/rerun.msg"
diff "$C/orig.msg" "$C/rerun.msg" && echo "MESSAGE SEQUENCES IDENTICAL"
echo "== comparison temp files live only in scratch: =="
ls -la "$C"
