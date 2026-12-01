#!/usr/bin/env sh
set -e
ROOT="$(cd "$(dirname "$0")" && pwd)"
FLAGS="-vet -strict-style -warnings-as-errors"
EXE=""
case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) EXE=".exe" ;; esac
cmd="$1"
[ $# -gt 0 ] && shift

case "$cmd" in
	test)
		mkdir -p "$ROOT/build"
		odin test "$ROOT/tests" $FLAGS -debug -out:"$ROOT/build/arbiter_tests$EXE" "$@"
		;;
	check)
		odin check "$ROOT/arbiter" -no-entry-point $FLAGS "$@"
		odin check "$ROOT/bench" $FLAGS "$@"
		odin check "$ROOT/tools/writ_check" $FLAGS "$@"
		odin check "$ROOT/tools/writ_gen" $FLAGS "$@"
		odin check "$ROOT/tools/writ_fuzz" $FLAGS "$@"
		"$0" docs_check
		;;
	docs)
		# The documentation site (tools/docs_site; needs Python with jinja2, markdown, pygments).
		python "$ROOT/tools/docs_site/build_docs.py" "$@"
		;;
	docs_check)
		# The docs against the code: public names documented, calls that exist, programs that
		# build and run (tools/docs_check). Runs from the repository root.
		mkdir -p "$ROOT/build"
		odin build "$ROOT/tools/docs_check" $FLAGS -out:"$ROOT/build/docs_check$EXE"
		(cd "$ROOT" && "$ROOT/build/docs_check$EXE")
		;;
	gen)
		mkdir -p "$ROOT/build"
		odin build "$ROOT/tools/writ_gen" $FLAGS -out:"$ROOT/build/writ_gen$EXE"
		"$ROOT/build/writ_gen$EXE" "$@"
		;;
	fuzz)
		mkdir -p "$ROOT/build"
		odin build "$ROOT/tools/writ_fuzz" $FLAGS -debug -out:"$ROOT/build/writ_fuzz$EXE"
		"$ROOT/build/writ_fuzz$EXE" "$ROOT/content" "$@"
		;;
	writ_check)
		mkdir -p "$ROOT/build"
		odin build "$ROOT/tools/writ_check" $FLAGS -out:"$ROOT/build/writ_check$EXE"
		"$ROOT/build/writ_check$EXE" "$@"
		;;
	bench)
		mkdir -p "$ROOT/build"
		odin build "$ROOT/bench" $FLAGS -o:speed -out:"$ROOT/build/arbiter_bench$EXE" $ARBITER_BENCH_FLAGS
		"$ROOT/build/arbiter_bench$EXE" "$@"
		;;
	ab)
		# A/B against a git ref. A build's code placement depends on its output file name (it is
		# embedded in symbol names), and on some x86 cores placement alone moves a hot loop by
		# up to 35% (perf-notes, experiment 24). So each side is built under the same set of
		# names (one layout each), every layout of both sides runs in each round, interleaved,
		# and the runs are pooled: a change that is only placement shows as noise.
		ref="HEAD"; rounds=3; filter=""; layouts=4
		while [ $# -gt 0 ]; do
			case "$1" in
				--rounds) rounds="$2"; shift 2 ;;
				--layouts) layouts="$2"; shift 2 ;;
				--filter) filter="--filter $2"; shift 2 ;;
				*) ref="$1"; shift ;;
			esac
		done
		names=""
		pad="x"
		k=1
		while [ $k -le "$layouts" ]; do
			names="$names ab_$pad"
			pad="${pad}xx"
			k=$((k + 1))
		done
		rm -rf "$ROOT/build/ab"
		mkdir -p "$ROOT/build/ab/base" "$ROOT/build/ab/now"
		base="$ROOT/build/ab_base"
		git -C "$ROOT" worktree remove --force "$base" 2>/dev/null || true
		git -C "$ROOT" worktree add --detach -q "$base" "$ref"
		for n in $names; do
			odin build "$base/bench" $FLAGS -o:speed -out:"$ROOT/build/ab/base/$n$EXE" $ARBITER_BENCH_FLAGS || { git -C "$ROOT" worktree remove --force "$base"; exit 1; }
		done
		git -C "$ROOT" worktree remove --force "$base"
		for n in $names; do
			odin build "$ROOT/bench" $FLAGS -o:speed -out:"$ROOT/build/ab/now/$n$EXE" $ARBITER_BENCH_FLAGS || exit 1
		done
		first="${names# }"
		first="${first%% *}"
		collector="$ROOT/build/ab/now/$first$EXE"
		i=1
		while [ $i -le "$rounds" ]; do
			for n in $names; do
				echo "round $i/$rounds, layout $n"
				# The base prints its usual table (its harness may predate --raw); no baseline is
				# found next to it, so it does not re-measure.
				"$ROOT/build/ab/base/$n$EXE" $filter | "$collector" --collect "$ROOT/build/ab/base.txt"
				"$ROOT/build/ab/now/$n$EXE" --raw "$ROOT/build/ab/now.txt" $filter
			done
			i=$((i + 1))
		done
		echo "A/B: $ref (base) vs the working tree (now), $layouts layouts x $rounds rounds"
		"$collector" --compare "$ROOT/build/ab/base.txt" "$ROOT/build/ab/now.txt"
		;;
	*)
		echo "usage: build.sh <test|check> [extra odin flags]"
		echo "       build.sh bench [--save] [--filter name] [--tolerance pct] [--repeat n]  (ARBITER_BENCH_FLAGS: extra odin flags)"
		echo "       build.sh ab [ref] [--rounds n] [--layouts n] [--filter name]"
		echo "       build.sh writ_check <content dir> <module>...   (build and run the content checker)"
		echo "       build.sh docs_check   (the docs against the code; also run by check)"
		echo "       build.sh docs [--strict]   (build the documentation site)"
		echo "       build.sh gen <seed> <count> <dir>   (generate content)"
		echo "       build.sh fuzz [--from seed] [--cases n] [--count defs] [--replay seed dir]"
		exit 1
		;;
esac
