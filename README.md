# Arbiter

Arbiter is an Odin library: a rules solver for turn-based and real-time games, which a game
links in and calls. Unlike an engine or a framework, it draws nothing, owns no game loop and
stores no positions. It has no game rules of its own either: the rules are content, written in
Writ, a small declarative language. Writ describes what the rules are (attributes, resources,
statuses, checks, abilities, what reacts to what) rather than a sequence of steps. The game asks
Arbiter what is allowed, what happens and what would happen, and Arbiter works it out from the
rules. Content is compiled when the game loads and run deterministically by a verified bytecode
VM.

It is meant to go as deep as a tactical RPG: layered statuses, reactions that interrupt an
action, checks with full breakdowns, and previews with exact probabilities for the interface and
the AI. Writing content takes some scripting experience (variables, conditions, loops,
functions) but no Odin.

- Five example games ship with the library, plus the designer guide's tutorial game: a d20
  game; 2d6 outcome bands with stress instead of hit points; squad tactics with percentile
  shots, cover and overwatch; a real-time souls-like with stamina, parries and bleed buildup;
  and elemental reactions where auras combine.
- The library stores no positions. Distance, sight and areas come from the game, so square
  grids, hexes and free movement all work.
- The library owns no turns either. Turns, rounds and phases are events the content declares and
  the game emits, and real time is a clock the game advances. A duration can count either one
  (`3 per Turn_Ended(owner)`, `1.5 of Game_Time`).
- All memory is one `System` struct, about 15 MiB at the default budgets. Nothing is allocated
  during play.
- The same content, seed and choices give the same combat, down to the log.
- A full round of 64 combatants takes about 24 µs, 50 tooltip previews about 65 µs, and loading
  5,000 definitions about 50 ms.
- Content is split into modules with dependencies. Mods use `override` and `extend`, and errors
  are reported per file.

## When to use it

A game uses Arbiter for the part of its code that decides what abilities, statuses and checks
do: the combat rules of an RPG, a tactics game or an action game with buildups and combos. That
part tends to grow into a tangle of special cases, where one new status touches the attack code,
the tooltip code and the AI. With Arbiter, the rules live in Writ files that designers edit, the
library applies them, and the game code only asks questions and shows the answers:

- The game keeps its engine, rendering, input, board and turn order. It calls Arbiter when a
  character acts, when time passes or a turn starts, and when it needs to show or choose
  something: which abilities are usable, what a fire bolt would do, the odds of a hit.
- Arbiter answers from the rules and records why: every roll, modifier and listener is in a log
  the game can turn into tooltips, a combat feed or a replay.
- Designers change the rules without touching game code, and the same content runs in the game,
  in headless tests and in the AI's previews.

It fits best when the rules are deep (many interacting statuses, reactions, previews for the
interface and the AI), when designers should own them, or when results must be reproducible for
saves, replays and tests. A game with a handful of fixed abilities may not need it: plain game
code is simpler there.

## Getting started

You need the Odin compiler on the `PATH`. From the repository root (`build.bat` on Windows,
`./build.sh` elsewhere):

| Command | |
|---|---|
| `build test` | runs the test suite |
| `build check` | type-checks everything and checks the docs against the code |
| `build bench` | runs the benchmarks and compares them with `bench/baseline.txt` |
| `build writ_check content tutorial` | prints the problems in a content module |

The library is the `arbiter/` package. Import it and follow the integration guide.

## Documentation

Start with the guide for your role, then use the references:

| | |
|---|---|
| [Designer guide](docs/designer-guide.md) | the rules language, by building a small game step by step |
| [Writ reference](docs/dsl-reference.md) | every feature of the language |
| [Integration guide](docs/integration-guide.md) | using the library from a game, with complete programs |
| [API reference](docs/api-reference.md) | every proc of the Odin API |

`build docs` builds the docs as a site. It needs Python with `jinja2`, `markdown` and `pygments`
(see `tools/docs_site/requirements.txt`).

## Repository

| Path | |
|---|---|
| `arbiter/` | the library, one package |
| `content/` | the example games: `testbed_d20`, `testbed_bands`, `testbed_tactics`, `testbed_souls` (real time), `testbed_elements` (reactions), `tutorial`, and a mock mod |
| `tests/` | the test suite and its golden files |
| `bench/` | benchmarks |
| `tools/` | `writ_check` (content diagnostics), `writ_gen` and `writ_fuzz` (generated and mutated content), `docs_check`, `docs_site` |
| `docs/` | the guides and the references |
