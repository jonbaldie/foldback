#!/bin/bash
# Journey 2: backup semantics & restore fidelity
BIN=/workspace/dist-newstyle/build/aarch64-linux/ghc-9.12.2/foldback-0.1.11.0/x/foldback/build/foldback/foldback
W=/scratch/rerun/et2; rm -rf "$W"; mkdir -p "$W"; cd "$W"
run(){ echo "### $*"; "$@" >o.txt 2>e.txt; echo "rc=$?"; echo "--out--"; cat o.txt; echo "--err--"; cat e.txt; echo; }
echo "== rich tree =="
mkdir -p src/sub/deep "src/dir with spaces" src/empty-dir src/.hidden-dir
echo "hello world" > src/a.txt
echo "hello world" > src/sub/dup.txt
printf '' > src/empty.txt
echo "x" > "src/dir with spaces/sp ace.txt"
echo "hidden" > src/.hidden
echo "uni" > "src/ünïcode.txt"
ln -s a.txt src/link-file
ln -s sub src/link-dir
ln -s /nonexistent src/dangling
echo "orig" > src/hard1.txt; ln src/hard1.txt src/sub/hard2.txt
printf 'bin\000ary' > src/bin.dat
chmod 750 src/a.txt; chmod 640 src/sub/dup.txt
run "$BIN" backup src --repo repo --name rich
run "$BIN" list --repo repo
run "$BIN" verify --repo repo
echo "objects: $(ls repo/objects | wc -l)"; ls repo/objects
echo "== incremental: change one, add one, dedup =="
echo "CHANGED" > src/a.txt
echo "new" > src/sub/new.txt
run "$BIN" backup src --repo repo --name rich2
run "$BIN" list --repo repo
run "$BIN" verify --repo repo
echo "objects: $(ls repo/objects | wc -l)"
run "$BIN" backup src --repo repo --name rich
echo "== auto-name =="
run "$BIN" backup src --repo repo
run "$BIN" list --repo repo
echo "== restore rich + fidelity checks =="
run "$BIN" restore rich out --repo repo
find out | sort
echo "-- content checks --"
diff src/a.txt out/a.txt && echo "a.txt SAME (unexpected: rich is pre-change)" || echo "a.txt differs from current src (expected: pre-change snapshot)"
cat out/sub/dup.txt; wc -c out/empty.txt out/bin.dat
ls -la out | grep -E 'link|dangling'
readlink out/link-file out/link-dir out/dangling
ls -ld out/empty-dir
echo "hard2 content: $(cat out/sub/hard2.txt)"; stat -c '%h %n' out/hard1.txt out/sub/hard2.txt 2>/dev/null || stat -f '%l %N' out/hard1.txt out/sub/hard2.txt
echo "mode a.txt: $(stat -c '%a' out/a.txt) (source 750; restored mode?)" 
echo "unicode file: $(cat 'out/ünïcode.txt')"; cat 'out/dir with spaces/sp ace.txt'
echo "== restore target variations =="
mkdir -p nonempty; echo keep > nonempty/keep.txt
run "$BIN" restore rich nonempty --repo repo
cat nonempty/keep.txt; ls nonempty
touch afile
run "$BIN" restore rich afile --repo repo
run "$BIN" restore rich deep/nested/tgt --repo repo
find deep 2>/dev/null
run "$BIN" restore rich repo/inside --repo repo
ls repo/inside 2>/dev/null || echo "no repo/inside created"
run "$BIN" restore rich ./src --repo repo
echo "== overlap: repo inside source / source inside repo =="
mkdir -p s2; echo data > s2/f.txt
run "$BIN" backup s2 --repo s2/repo --name inner
run "$BIN" list --repo s2/repo
run "$BIN" backup . --repo outer --name dotbackup
run "$BIN" list --repo outer
echo "== unreadable file + special files =="
mkdir -p s3; echo secret > s3/secret.txt; chmod 000 s3/secret.txt
mkfifo s3/pipe 2>/dev/null || true
# as root, chmod 000 still readable via root; note identity:
id -u
timeout 10 "$BIN" backup s3 --repo repo3 --name special >o.txt 2>e.txt; echo "rc=$?"; cat o.txt e.txt
chmod 644 s3/secret.txt
run "$BIN" backup s3 --repo repo3b --name nospecial
ls s3
echo "== snapshot name validation =="
for n in "../evil" "a/b" ".." "." "" "with space" "semi;colon" "quote'x"; do
  echo "--- name: [$n]"
  "$BIN" backup src --repo repoN --name "$n" >o.txt 2>e.txt; echo "rc=$?"; cat o.txt e.txt
done
ls repoN/snapshots 2>/dev/null
run "$BIN" list --repo repoN
