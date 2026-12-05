#!/bin/bash
# Journey 1: onboarding / argument & repo-init errors. Run inside container via stdin.
BIN=/workspace/dist-newstyle/build/aarch64-linux/ghc-9.12.2/foldback-0.1.11.0/x/foldback/build/foldback/foldback
W=/scratch/rerun/et1; rm -rf "$W"; mkdir -p "$W"; cd "$W"
run(){ echo "### $*"; "$@" >out.txt 2>err.txt; echo "rc=$?"; echo "--stdout--"; cat out.txt; echo "--stderr--"; cat err.txt; echo; }
echo "== help/version =="
run "$BIN" --help
run "$BIN" -h
run "$BIN" --version
run "$BIN"
run "$BIN" frobnicate
run "$BIN" --nope
echo "== missing --repo / bad flags =="
mkdir -p src; echo hi > src/f.txt
run "$BIN" list
run "$BIN" verify
run "$BIN" backup src
run "$BIN" restore snap tgt
run "$BIN" backup src --repo repo --name
run "$BIN" backup src --repo repo --bogus x
run "$BIN" backup src extra --repo repo
run "$BIN" list extra --repo repo
run "$BIN" list --repo repo --name x
run "$BIN" backup src --repo repo --name --repo other
run "$BIN" backup --repo r1 --repo r2 src
run "$BIN" backup src --repo repo --name -leading
run "$BIN" backup src --repo ""
echo "== bad source / repo paths =="
run "$BIN" backup ./does-not-exist --repo repo1
run "$BIN" backup src/f.txt --repo repo2
touch afile
run "$BIN" backup src --repo afile
run "$BIN" list --repo afile
run "$BIN" backup "" --repo repo3
echo "== repo auto-init + empty repo ops =="
run "$BIN" backup src --repo repo4 --name first
ls -R repo4; cat repo4/FORMAT
run "$BIN" list --repo repo4
run "$BIN" verify --repo repo4
mkdir -p emptyrepo; touch emptyrepo/FORMAT
run "$BIN" list --repo emptyrepo
run "$BIN" verify --repo emptyrepo
run "$BIN" restore ghost tgt --repo repo4
run "$BIN" restore first tgt --repo does-not-exist-repo
run "$BIN" list --repo does-not-exist-repo
run "$BIN" verify --repo does-not-exist-repo
plus=$(ls "$W"); echo "W contents: $plus"
