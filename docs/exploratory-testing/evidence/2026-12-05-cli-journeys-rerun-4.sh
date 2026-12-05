#!/bin/bash
BIN=/workspace/dist-newstyle/build/aarch64-linux/ghc-9.12.2/foldback-0.1.11.0/x/foldback/build/foldback/foldback
cd /scratch/rerun/et3
run(){ echo "### $*"; "$@" >o.txt 2>e.txt; echo "rc=$?"; cat o.txt e.txt; echo; }
echo "== stale lock retry with SAME name f1 (lock .f1.lock remains in repoF) =="
ls -a repoF/snapshots/
run "$BIN" backup s3 --repo repoF --name f1
ls -a repoF/snapshots/
run "$BIN" list --repo repoF
run "$BIN" verify --repo repoF
echo "== valid dir with /. and trailing slash (must succeed per #21) =="
run "$BIN" backup ./real/. --repo repoR --name r1
run "$BIN" backup real/ --repo repoR --name r2
run "$BIN" restore r1 outR --repo repoR
cat outR/f.txt
mkdir -p real2; echo z > real2/f.txt; ln -s real2 link2
run "$BIN" backup link2/. --repo repoR --name bad1
run "$BIN" backup link2/./ --repo repoR --name bad2
run "$BIN" list --repo repoR
