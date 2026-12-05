#!/bin/bash
# Journey 3: verify & corruption robustness
BIN=/workspace/dist-newstyle/build/aarch64-linux/ghc-9.12.2/foldback-0.1.11.0/x/foldback/build/foldback/foldback
W=/scratch/rerun/et3; rm -rf "$W"; mkdir -p "$W"; cd "$W"
run(){ echo "### $*"; "$@" >o.txt 2>e.txt; echo "rc=$?"; echo "--out--"; cat o.txt; echo "--err--"; cat e.txt; echo; }
mkdir -p src; echo "AAA" > src/a.txt; echo "BBB" > src/b.txt
run "$BIN" backup src --repo repo --name s1
echo "shared" > src/a.txt; echo "shared" > src/b.txt
run "$BIN" backup src --repo repo --name s2
run "$BIN" verify --repo repo
ls repo/objects; echo "--- manifest s1 head ---"; head -c 400 repo/snapshots/s1; echo; wc -c repo/snapshots/s1
echo "== corrupt one shared object (both snapshots) =="
SHARED=$(grep -l shared src/a.txt >/dev/null; cat src/a.txt | sha256sum 2>/dev/null | cut -d' ' -f1)
# find object whose content is 'shared'
for o in repo/objects/*; do if grep -q '^shared' "$o" 2>/dev/null; then echo "shared obj: $o"; echo CORRUPT > "$o"; fi; done
run "$BIN" verify --repo repo
run "$BIN" restore s1 out1 --repo repo
run "$BIN" list --repo repo
echo "== repair =="
for o in repo/objects/*; do if grep -q '^CORRUPT' "$o" 2>/dev/null; then printf 'shared\n' > "$o"; echo "repaired $o"; fi; done
run "$BIN" verify --repo repo
run "$BIN" restore s2 out2 --repo repo
cat out2/a.txt
echo "== missing object =="
cp -r repo repo-missing
DEL=$(ls repo-missing/objects | head -1); rm "repo-missing/objects/$DEL"; echo "deleted $DEL"
run "$BIN" verify --repo repo-missing
run "$BIN" list --repo repo-missing
run "$BIN" restore s1 outm --repo repo-missing
echo "== truncated manifest =="
cp -r repo repo-trunc
head -c 10 repo/snapshots/s1 > repo-trunc/snapshots/s1
run "$BIN" verify --repo repo-trunc
run "$BIN" list --repo repo-trunc
run "$BIN" restore s1 outt --repo repo-trunc
echo "== garbage manifest =="
cp -r repo repo-garbage
echo "total garbage not a manifest" > repo-garbage/snapshots/s1
run "$BIN" verify --repo repo-garbage
run "$BIN" list --repo repo-garbage
echo "== stray files in repo =="
cp -r repo repo-stray
echo junk > repo-stray/objects/notahash
echo junk > repo-stray/snapshots/.hidden-temp
echo junk > repo-stray/stray.txt
run "$BIN" verify --repo repo-stray
run "$BIN" list --repo repo-stray
echo "== tampered FORMAT =="
cp -r repo repo-fmt
echo "foldback 999" > repo-fmt/FORMAT
run "$BIN" verify --repo repo-fmt
run "$BIN" list --repo repo-fmt
cp -r repo repo-fmt2
echo garbage > repo-fmt2/FORMAT
run "$BIN" verify --repo repo-fmt2
echo "== empty objects dir / missing subdirs =="
mkdir -p r-e1; cp repo/FORMAT r-e1/; mkdir r-e1/objects r-e1/snapshots
run "$BIN" list --repo r-e1
run "$BIN" verify --repo r-e1
mkdir -p r-e2; cp repo/FORMAT r-e2/; mkdir r-e2/snapshots
run "$BIN" list --repo r-e2
run "$BIN" verify --repo r-e2
mkdir -p r-e3; cp repo/FORMAT r-e3/
run "$BIN" list --repo r-e3
run "$BIN" verify --repo r-e3
echo "== failed-backup leftover state (FIFO) =="
mkdir -p s3; echo hi > s3/f.txt; mkfifo s3/pipe
run "$BIN" backup s3 --repo repoF --name f1
echo "repoF tree:"; find repoF 2>/dev/null
run "$BIN" list --repo repoF
run "$BIN" verify --repo repoF
rm s3/pipe
run "$BIN" backup s3 --repo repoF --name f2
run "$BIN" verify --repo repoF
run "$BIN" list --repo repoF
echo "== symlink source root with trailing slash (replay of #21) =="
mkdir -p real; echo data > real/f.txt; ln -s real linkroot
run "$BIN" backup linkroot/ --repo repoL --name l1
run "$BIN" restore l1 outL --repo repoL
cat outL/f.txt 2>/dev/null || echo "outL/f.txt MISSING"
run "$BIN" backup linkroot --repo repoL --name l2
run "$BIN" restore l2 outL2 --repo repoL
cat outL2/f.txt 2>/dev/null || echo "outL2/f.txt MISSING"
