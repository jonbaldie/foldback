#!/bin/bash
# Journey 5: reviewer-requested missing cases, fresh known state
BIN=/workspace/dist-newstyle/build/aarch64-linux/ghc-9.12.2/foldback-0.1.11.0/x/foldback/build/foldback/foldback
W=/scratch/rerun/et5; rm -rf "$W"; mkdir -p "$W"; cd "$W"
run(){ echo "### $*"; "$@" >o.txt 2>e.txt; echo "rc=$?"; echo "--out--"; cat o.txt; echo "--err--"; cat e.txt; echo; }
echo "== setup: repo + snapshot =="
mkdir -p src; echo alpha > src/a.txt; echo beta > src/b.txt
run "$BIN" backup src --repo repo --name s1
echo "== source-inside-repo backup (source dir lives inside the repo dir) =="
mkdir -p repo/inner-src; echo data > repo/inner-src/f.txt
run "$BIN" backup repo/inner-src --repo repo --name inner
run "$BIN" list --repo repo
run "$BIN" verify --repo repo
echo "== restore into pre-existing EMPTY directory =="
mkdir -p preempty
run "$BIN" restore s1 preempty --repo repo
ls preempty; cat preempty/a.txt
echo "== backup of an empty source directory =="
mkdir -p emptysrc
run "$BIN" backup emptysrc --repo repo --name empty-snap
run "$BIN" list --repo repo
run "$BIN" restore empty-snap out-empty --repo repo
find out-empty | sort
echo "== restore targeting the (empty) source tree itself =="
run "$BIN" restore s1 emptysrc --repo repo
ls emptysrc
echo "== garbage manifest restore =="
cp -r repo repo-garbage
echo "total garbage" > repo-garbage/snapshots/s1
run "$BIN" restore s1 out-g --repo repo-garbage
run "$BIN" verify --repo repo-garbage
echo "== recursive restore fidelity (diff -r) + modes =="
mkdir -p rsrc/sub; echo one > rsrc/a.txt; echo two > rsrc/sub/b.txt; chmod 755 rsrc/a.txt; chmod 644 rsrc/sub/b.txt; chmod 700 rsrc/sub
ln -s a.txt rsrc/link
run "$BIN" backup rsrc --repo repoR --name r1
run "$BIN" restore r1 outR --repo repoR
diff -r rsrc outR && echo "diff -r: IDENTICAL"
for f in a.txt sub/b.txt; do echo "$f src=$(stat -c %a rsrc/$f) restored=$(stat -c %a outR/$f)"; done
echo "dirs: sub src=$(stat -c %a rsrc/sub) restored=$(stat -c %a outR/sub); root src=$(stat -c %a rsrc) restored=$(stat -c %a outR)"
echo "== hard link identity after restore =="
mkdir -p hsrc; echo orig > hsrc/h1.txt; ln hsrc/h1.txt hsrc/h2.txt
run "$BIN" backup hsrc --repo repoH --name h1
run "$BIN" restore h1 outH --repo repoH
stat -c '%h linkcount %n' outH/h1.txt outH/h2.txt; cmp outH/h1.txt outH/h2.txt && echo "contents identical"
