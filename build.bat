@echo off
setlocal
set ROOT=%~dp0
set FLAGS=-vet -strict-style -warnings-as-errors

rem Forward everything after the command verbatim (%%2.. would split -define:X=1 at "=").
set EXTRA=%*
if not "%~1"=="" call set EXTRA=%%EXTRA:*%1=%%

if /i "%~1"=="test"  goto test
if /i "%~1"=="check" goto check
if /i "%~1"=="bench" goto bench
if /i "%~1"=="ab"    goto ab
if /i "%~1"=="docs"  goto docs
if /i "%~1"=="writ_check" goto writ_check
if /i "%~1"=="docs_check" goto docs_check
if /i "%~1"=="gen"   goto gen
if /i "%~1"=="fuzz"  goto fuzz

echo usage: build ^<test^|check^> [extra odin flags]
echo        build writ_check ^<content dir^> ^<module^>...   (build and run the content checker)
echo        build gen ^<seed^> ^<count^> ^<dir^>   (generate content)
echo        build fuzz [--from seed] [--cases n] [--count defs] [--replay seed dir]
echo        build docs [--out dir] [--strict]   (HTML docs into site\, needs tools\docs_site\requirements.txt)
echo        build bench [--save] [--filter name] [--tolerance pct] [--repeat n]
echo        build ab [ref] [--rounds n] [--layouts n] [--filter name]
echo        (set ARBITER_BENCH_FLAGS for extra odin flags, e.g. -no-bounds-check)
exit /b 1

:test
if not exist "%ROOT%build" mkdir "%ROOT%build"
odin test "%ROOT%tests" %FLAGS% -debug -out:"%ROOT%build\arbiter_tests.exe" %EXTRA%
exit /b %errorlevel%

:bench
if not exist "%ROOT%build" mkdir "%ROOT%build"
odin build "%ROOT%bench" %FLAGS% -o:speed -out:"%ROOT%build\arbiter_bench.exe" %ARBITER_BENCH_FLAGS%
if errorlevel 1 exit /b %errorlevel%
"%ROOT%build\arbiter_bench.exe" %EXTRA%
exit /b %errorlevel%

:ab
rem A/B against a git ref. A build's code placement depends on its output file name, and on
rem some x86 cores placement alone moves a hot loop by up to 35% (perf-notes, experiment 24).
rem So each side is built under the same set of names (one layout each), every layout of both
rem sides runs in each round, and the runs are pooled: a change that is only placement is noise.
set AB_REF=HEAD
set AB_ROUNDS=3
set AB_LAYOUTS=4
set AB_FILTER=
shift
:ab_args
if "%~1"=="" goto ab_run
if /i "%~1"=="--rounds" (set AB_ROUNDS=%~2& shift & shift & goto ab_args)
if /i "%~1"=="--layouts" (set AB_LAYOUTS=%~2& shift & shift & goto ab_args)
if /i "%~1"=="--filter" (set AB_FILTER=--filter %~2& shift & shift & goto ab_args)
set AB_REF=%~1
shift
goto ab_args
:ab_run
setlocal EnableDelayedExpansion
set AB_NAMES=
set AB_PAD=x
for /l %%k in (1,1,%AB_LAYOUTS%) do (
	set AB_NAMES=!AB_NAMES! ab_!AB_PAD!
	set AB_PAD=!AB_PAD!xx
)
if exist "%ROOT%build\ab" rmdir /s /q "%ROOT%build\ab"
mkdir "%ROOT%build\ab\base" "%ROOT%build\ab\now"
set AB_BASE=%ROOT%build\ab_base
git -C "%ROOT%." worktree remove --force "%AB_BASE%" >nul 2>&1
git -C "%ROOT%." worktree add --detach -q "%AB_BASE%" %AB_REF%
if errorlevel 1 exit /b %errorlevel%
set AB_ERR=0
for %%n in (%AB_NAMES%) do (
	if "!AB_ERR!"=="0" (
		odin build "%AB_BASE%\bench" %FLAGS% -o:speed -out:"%ROOT%build\ab\base\%%n.exe" %ARBITER_BENCH_FLAGS%
		if errorlevel 1 set AB_ERR=1
	)
)
git -C "%ROOT%." worktree remove --force "%AB_BASE%"
if not "%AB_ERR%"=="0" exit /b 1
set AB_FIRST=
for %%n in (%AB_NAMES%) do (
	if not defined AB_FIRST set AB_FIRST=%%n
	odin build "%ROOT%bench" %FLAGS% -o:speed -out:"%ROOT%build\ab\now\%%n.exe" %ARBITER_BENCH_FLAGS%
	if errorlevel 1 exit /b 1
)
set AB_COLLECT=%ROOT%build\ab\now\%AB_FIRST%.exe
for /l %%i in (1,1,%AB_ROUNDS%) do (
	for %%n in (%AB_NAMES%) do (
		echo round %%i/%AB_ROUNDS%, layout %%n
		rem The base prints its usual table (its harness may predate --raw); no baseline is found
		rem next to it, so it does not re-measure.
		"%ROOT%build\ab\base\%%n.exe" %AB_FILTER% | "!AB_COLLECT!" --collect "%ROOT%build\ab\base.txt"
		"%ROOT%build\ab\now\%%n.exe" --raw "%ROOT%build\ab\now.txt" %AB_FILTER%
	)
)
echo A/B: %AB_REF% (base) vs the working tree (now), %AB_LAYOUTS% layouts x %AB_ROUNDS% rounds
"!AB_COLLECT!" --compare "%ROOT%build\ab\base.txt" "%ROOT%build\ab\now.txt"
exit /b %errorlevel%

:writ_check
if not exist "%ROOT%build" mkdir "%ROOT%build"
odin build "%ROOT%tools\writ_check" %FLAGS% -out:"%ROOT%build\writ_check.exe"
if errorlevel 1 exit /b %errorlevel%
"%ROOT%build\writ_check.exe" %EXTRA%
exit /b %errorlevel%

:gen
if not exist "%ROOT%build" mkdir "%ROOT%build"
odin build "%ROOT%tools\writ_gen" %FLAGS% -out:"%ROOT%build\writ_gen.exe"
if errorlevel 1 exit /b %errorlevel%
"%ROOT%build\writ_gen.exe" %EXTRA%
exit /b %errorlevel%

:fuzz
if not exist "%ROOT%build" mkdir "%ROOT%build"
odin build "%ROOT%tools\writ_fuzz" %FLAGS% -debug -out:"%ROOT%build\writ_fuzz.exe"
if errorlevel 1 exit /b %errorlevel%
"%ROOT%build\writ_fuzz.exe" "%ROOT%content" %EXTRA%
exit /b %errorlevel%

:docs
python "%ROOT%tools\docs_site\build_docs.py" %EXTRA%
exit /b %errorlevel%

:check
odin check "%ROOT%arbiter" -no-entry-point %FLAGS% %EXTRA%
if errorlevel 1 exit /b %errorlevel%
odin check "%ROOT%bench" %FLAGS% %EXTRA%
if errorlevel 1 exit /b %errorlevel%
odin check "%ROOT%tools\writ_check" %FLAGS% %EXTRA%
if errorlevel 1 exit /b %errorlevel%
odin check "%ROOT%tools\writ_gen" %FLAGS% %EXTRA%
if errorlevel 1 exit /b %errorlevel%
odin check "%ROOT%tools\writ_fuzz" %FLAGS% %EXTRA%
if errorlevel 1 exit /b %errorlevel%
goto docs_check

:docs_check
rem The docs against the code: public names documented, calls that exist, programs that build
rem and run (tools\docs_check). Runs from the repository root.
if not exist "%ROOT%build" mkdir "%ROOT%build"
odin build "%ROOT%tools\docs_check" %FLAGS% -out:"%ROOT%build\docs_check.exe"
if errorlevel 1 exit /b %errorlevel%
pushd "%ROOT%"
"%ROOT%build\docs_check.exe"
set DOCS_ERR=%errorlevel%
popd
exit /b %DOCS_ERR%
