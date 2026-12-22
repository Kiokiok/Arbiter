"""Builds the static documentation site from docs/*.md.

    python tools/docs_site/build_docs.py [--docs docs] [--out site] [--strict]

One HTML page per markdown file (PAGES), rendered with templates/page.html; static/ is copied
next to them. The output only depends on the sources: building twice gives identical files.
"""
import argparse
import hashlib
import html
import re
import shutil
import sys
import xml.etree.ElementTree as etree
from pathlib import Path

import jinja2
import markdown
from markdown.extensions import Extension
from markdown.preprocessors import Preprocessor
from markdown.treeprocessors import Treeprocessor
from pygments import highlight
from pygments.formatters import HtmlFormatter
from pygments.lexers import TextLexer

from writ_lexer import WritLexer, WoodSparkStyle

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent

# (source in docs/, output page, navigation label)
PAGES = [
    ("../README.md", "index.html", "Arbiter"),  # the README, from the repository root
    ("designer-guide.md", "designer-guide.html", "Designer guide"),
    ("dsl-reference.md", "dsl.html", "Writ reference"),
    ("integration-guide.md", "integration-guide.html", "Integration guide"),
    ("api-reference.md", "api.html", "API reference"),
    ("04-serialization-format.md", "serialization-format.html", "Serialization format"),
]

SITE_NAME = "Arbiter"

# The public repository. Each page links the directory of the code or content it documents;
# the header links the repository's README.
REPO_URL = "https://github.com/Kiokiok/Arbiter"
REPO_BRANCH = "main"
PAGE_DIRS = {
    "index.html": "",
    "designer-guide.html": "content",
    "dsl.html": "content",
    "integration-guide.html": "arbiter",
    "api.html": "arbiter",
    "serialization-format.html": "arbiter",
}


def repo_url(path: str, kind: str = "tree") -> str:
    """A file or directory of the repository on GitHub; "" is the repository itself."""
    return f"{REPO_URL}/{kind}/{REPO_BRANCH}/{path}" if path else REPO_URL
SITE_TAGLINE = "A rules solver for games"

warnings: list[str] = []

# Header buttons: (href, label, icon in icons/). The pages, then the homepage's benchmarks.
ICONS = ROOT / "icons"
NAV = [
    ("index.html", "Arbiter", "hand-solid-full"),
    ("designer-guide.html", "Designer guide", "book-solid-full"),
    ("dsl.html", "Writ reference", "feather-solid-full"),
    ("integration-guide.html", "Integration guide", "book-solid-full"),
    ("api.html", "API reference", "table-list-solid-full"),
    ("serialization-format.html", "Serialization format", "scroll-solid-full"),
    ("index.html#benchmarks", "Benchmarks", "table-cells-large-solid-full"),
]


def icon_svg(name: str) -> str:
    """An icon's SVG inline, without its comment, sized and colored by CSS (.nav-icon)."""
    svg = (ICONS / f"{name}.svg").read_text(encoding="utf-8")
    svg = re.sub(r"<!--.*?-->", "", svg, flags=re.S).strip()
    return svg.replace("<svg ", '<svg class="nav-icon" aria-hidden="true" focusable="false" ', 1)

# The homepage ends with the saved benchmark results (bench/baseline.txt), grouped by prefix.
BASELINE = ROOT / "bench" / "baseline.txt"
BENCH_GROUPS = [
    ("vm_", "Bytecode VM"),
    ("attr_", "Attributes"),
    ("effect_", "Effects"),
    ("clock_", "Time"),
    ("every_", "Time"),
    ("round_", "Time"),
    ("status_", "Statuses"),
    ("spawn_", "Entities"),
    ("damage_", "Events"),
    ("emit_", "Events"),
    ("dispatch_", "Events"),
    ("can_use", "Abilities"),
    ("use_ability", "Abilities"),
    ("query_", "Abilities"),
    ("reaction_", "Abilities"),
    ("check_", "Checks"),
    ("preview", "Previews"),
    ("native_", "Native procedures"),
    ("dsl_", "Native procedures"),
    ("serialize", "Save and load"),
    ("save_", "Save and load"),
    ("load_", "Save and load"),
    ("compile_", "Compiler"),
]

# What each benchmark does and what it measures: the homepage shows it on hover.
BENCH_INFO = {
    "vm_const_load": "Evaluates a formula that is a single constant. Measures the fixed cost of eval_formula: the call, the VM setup and one load.",
    "vm_arith_chain": "A long arithmetic expression on constants. Since constant folding, it compiles to one load: checks folding still works.",
    "vm_branchy": "Nested comparisons, && / || and ternaries on constants. Folded at compile time, like vm_arith_chain.",
    "vm_builtins": "clamp, max, min and abs on constants. Folded at compile time.",
    "vm_d20": "d20 + 5. Measures one die roll from the library's deterministic RNG, plus an add.",
    "vm_advantage": "max(d20, d20) + 5: two rolls and a max, the shape of an advantage roll.",
    "vm_range": "range(1, 100): one uniform draw in a range.",
    "vm_dice_pool_100": "roll(dice(100, 6)): a pool of 100 six-sided dice. Measures the cost per die of large pools.",
    "vm_attack": "A full attack formula: advantage roll against armor, then 2d6 damage. Constants, dice and a branch together.",
    "vm_arith_runtime": "The vm_arith_chain expression on a value only known at run time: the VM's real arithmetic speed.",
    "vm_branchy_runtime": "The vm_branchy expression on a run-time value: comparisons, short-circuits and branches in the VM.",
    "vm_builtins_runtime": "The vm_builtins expression on a run-time value: the builtin calls in the VM.",
    "attr_get_clean": "Reads one attribute whose cached value is up to date. The fast path of every attribute read.",
    "attr_get_4": "Reads four clean attributes of one entity with four get calls. Compare with attr_get_many_4.",
    "attr_get_many_4": "Reads the same four attributes with one get_many call: one handle check instead of four.",
    "attr_recompute_30mods": "Changes a base value, then reads the attribute: a recompute that folds 30 modifiers.",
    "attr_chain_3_dirty": "Changes dexterity, then reads armor: three dependent attributes (dexterity, its modifier, armor) recomputed by one read.",
    "attr_set_base": "Only the write of attr_chain_3_dirty: rounding, the log record and marking the dependents dirty.",
    "attr_recompute_0mods": "A base change and one recompute with no modifiers: the fixed cost of a recompute.",
    "attr_chain_3_0mods": "The three-attribute chain without modifiers: three times the recompute overhead.",
    "effect_empty": "Runs an empty DSL effect from Odin: argument checks and one VM run. The overhead of run_effect.",
    "vm_call_8": "An effect that calls another effect 8 times. (This minus effect_empty) / 8 is the cost of one call.",
    "effect_deal_damage": "A small damage effect: reads armor, computes, writes a resource (clamped and logged).",
    "spawn_destroy": "Spawns an entity from a template, then destroys it.",
    "round_64": "A whole round of a 64-combatant fight: 64 turns, 512 statuses ticking. The main gameplay figure.",
    "status_apply_remove": "Applies a status with tags and a modifier, then removes it.",
    "clock_step_1k": "Advances a clock with 1,000 timed statuses waiting and nothing due: the cost of time passing.",
    "clock_step_1k_10": "Advances a clock where 10 of the 1,000 timed statuses expire (applied again each step).",
    "every_dot_1k": "One clock step that runs 1,000 every blocks (damage over time on many entities).",
    "damage_event_2k": "Emits a damage event in a world with 4,000 listeners, 2 of them on the target: listener lookup stays local.",
    "emit_no_listeners": "The same effect on an event nobody listens to: the fixed cost of emitting.",
    "dispatch_64_listeners": "Emits an event to 64 global listeners that all run (empty bodies): the cost per listener.",
    "can_use_single": "Checks whether a single-target ability can be used: targets, range and sight callbacks, filter and cost.",
    "use_ability_single": "Uses a single-target ability: the checks, paying the cost, the Ability_Used event, resolve, log and cue.",
    "use_ability_area_8": "Uses an area ability: the area query finds 8, they are sorted and filtered, then resolve runs over the 8.",
    "check_attack_roll": "A d20 attack check with two before-listeners (a 1d4 bonus and advantage), logged.",
    "check_shot": "A percentile check with no listeners, logged.",
    "reaction_window": "Emits an event that asks for one reaction (the callback says yes); the changed field is logged.",
    "use_ability_interactive": "use_ability_single run on the worker thread, for interactive resolution: two semaphore handoffs.",
    "preview_mean": "Previews an attack with expected dice values (two before-listeners), then rolls everything back.",
    "query_abilities_8": "Lists an entity's 8 abilities, each with its caster requirements and costs checked, no targets.",
    "preview_tooltip_50": "50 expected-value previews of a d20 party's options: a UI tooltip pass (target 100 µs).",
    "preview_50": "An AI thinking job: 50 expected-value previews, then exact probabilities of the best 5 (target 10 ms).",
    "preview_probabilities_bolt": "Exact outcome probabilities of a fire bolt with a bonus status on a target: every leaf of the dice tree.",
    "native_loop_x100": "The 100-iteration loop alone: subtract it from the x100 benchmarks.",
    "native_nop_x100": "100 calls of a native Odin procedure with no arguments and no result: the cost of a native call.",
    "effect_nop_x100": "100 calls of an empty DSL effect, for comparison with native_nop_x100.",
    "native_add4_x100": "100 calls of a native procedure adding four numbers: native calls with arguments and a result.",
    "dsl_add4_x100": "The same sum written in DSL code, for comparison with native_add4_x100.",
    "native_touch": "A native procedure making two resource writes through the API (logged, with events).",
    "dsl_touch": "The same two writes with modify() in the DSL, for comparison with native_touch.",
    "native_pure_filter": "can_use with a filter that calls a pure native procedure (the system is locked while it runs).",
    "dsl_filter": "can_use with the same filter written in the DSL, for comparison with native_pure_filter.",
    "spawn_churn": "One frame of entity churn: many spawns and destroys, 4 passives each, in a populated world.",
    "serialize_round_trip": "Serializes an entity with 5 statuses, unloads it and reads it back, in a populated world.",
    "save_world_2k": "Saves a world of 2,000 entities (half of them burning, 8 in combat) to a buffer.",
    "load_world_2k": "Loads that save back: rebuilds the entities, statuses, listeners and caches.",
    "save_world_8": "Saves a small fight (8 entities, half of them burning) to a buffer.",
    "load_world_8": "Loads that save back: what trying a move and going back costs a search.",
    "compile_5k_formulas": "Compiles 5,000 generated formulas from source: the compiler's speed on expressions.",
    "compile_5k_mixed": "Compiles a generated content set of about 5,000 mixed definitions: the load-time figure (target 1 s).",
}


def format_ns(ns: float) -> str:
    for scale, unit in ((1e9, "s"), (1e6, "ms"), (1e3, "µs")):
        if ns >= scale:
            return f"{ns / scale:.1f} {unit}"
    return f"{ns:.1f} ns"


def benchmarks_html() -> tuple[str, dict] | None:
    """The benchmark section of the homepage and its contents entry, or None without a baseline."""
    if not BASELINE.exists():
        warn(f"{BASELINE.relative_to(ROOT)} not found: the homepage has no benchmarks")
        return None
    groups: dict[str, list[tuple[str, float]]] = {}
    machine: list[tuple[str, str]] = []
    for line in BASELINE.read_text(encoding="utf-8").splitlines():
        if line.startswith("# machine "):
            key, _, value = line[len("# machine "):].partition(":")
            machine.append((key.strip(), value.strip()))
            continue
        if not line.strip() or line.startswith("#"):
            continue
        name, ns = line.split()
        group = next((g for prefix, g in BENCH_GROUPS if name.startswith(prefix)), "Other")
        groups.setdefault(group, []).append((name, float(ns)))
    parts = [
        '<section class="card doc-section">',
        '<h2 id="benchmarks">Benchmarks</h2>',
        "<p>Time per operation, from <code>bench/baseline.txt</code> (<code>build bench --save</code>). "
        "Numbers are machine-specific: they compare builds on one machine, not machines.</p>",
    ]
    if machine:
        labels = {"cpu": "CPU", "cores": "Cores", "ram": "RAM", "build": "Build"}
        parts.append('<div class="table-wrap"><table><thead><tr><th colspan="2">Machine</th></tr></thead><tbody>')
        for key, value in machine:
            parts.append(f"<tr><td>{html.escape(labels.get(key, key))}</td><td>{html.escape(value)}</td></tr>")
        parts.append("</tbody></table></div>")
    else:
        warn(f"{BASELINE.relative_to(ROOT)} does not name its machine: save it again with `build bench --save`")
    for group, rows in groups.items():
        parts.append(f"<h3>{html.escape(group)}</h3>")
        parts.append('<div class="table-wrap"><table><thead><tr><th>Benchmark</th>'
                     '<th class="num">Time per op</th></tr></thead><tbody>')
        for name, ns in rows:
            info = BENCH_INFO.get(name)
            if info is None:
                warn(f"benchmark {name} has no description in BENCH_INFO")
            tip = f' data-tip="{html.escape(info)}" tabindex="0"' if info else ""
            parts.append(f'<tr{tip}><td><code>{html.escape(name)}</code></td>'
                         f'<td class="num">{format_ns(ns)}</td></tr>')
        parts.append("</tbody></table></div>")
    parts.append("</section>")
    toc = {"level": 2, "id": "benchmarks", "name": "Benchmarks", "children": []}
    return "\n".join(parts) + "\n", toc


def warn(msg: str) -> None:
    warnings.append(msg)
    print(f"warning: {msg}", file=sys.stderr)


# Every page's headings (lowercased text -> id), filled by a first pass so *Section names* can
# link to another page's heading.
SITE_HEADINGS: dict[str, dict[str, str]] = {}


def heading_keys(text: str) -> list[str]:
    """A heading answers to its text, and to the part before a colon ("Clocks: `N of Clock`...")."""
    key = text.lower().strip()
    keys = [key]
    if ":" in key:
        keys.append(key.split(":", 1)[0].strip())
    return keys


def cross_link(key: str, here: str) -> str | None:
    """A heading of this name on exactly one other page, or a page named so."""
    for _, out, label in PAGES:
        if label.lower() == key and out != here:
            return out
    found = [page for page, ids in SITE_HEADINGS.items() if page != here and key in ids]
    if len(found) > 1:  # in both references: the one this page goes with
        prefer = "api.html" if here in ("integration-guide.html", "serialization-format.html") else "dsl.html"
        found = [page for page in found if page == prefer] or found[:0]
    return f"{found[0]}#{SITE_HEADINGS[found[0]][key]}" if len(found) == 1 else None


def doc_targets() -> dict[str, str]:
    """`dsl-reference.md` and `dsl-reference` both name dsl.html."""
    targets = {}
    for src, out, _ in PAGES:
        targets[src] = out
        targets[Path(src).stem] = out
    return targets


# ---------------------------------------------------------------------------
# Code blocks
# ---------------------------------------------------------------------------

# The DSL's display name on code blocks (the language will be renamed).
DSL_LABEL = "dsl"

FORMATTER = HtmlFormatter(nowrap=True)
LEXERS = {"odin": WritLexer, "dsl": WritLexer}
LANG_LABELS = {"odin": "odin", "dsl": DSL_LABEL, "": "text"}
FENCE_RE = re.compile(r"^(?P<indent>[ ]*)(?P<fence>`{3,}|~{3,})[ ]*(?P<lang>[\w+-]*)[ ]*$")
# The docs fence DSL as ```odin too (for editor highlighting): real Odin uses the API or procs.
ODIN_MARKERS_RE = re.compile(r"\barb\.|\bproc\b")
# `Name :: kind`, `override X :: kind`, `extend X {` at the start of a line
DSL_DECL_RE = re.compile(r"^(?:(?:override|extend)\s+)?[\w:]+\s*::\s*[a-z_]+\b|^extend\s+[\w:]+\s*\{", re.M)


def render_code(code: str, lang: str) -> str:
    if lang == "odin" and not ODIN_MARKERS_RE.search(code):
        lang = "dsl"
    elif lang == "" and DSL_DECL_RE.search(code):
        lang = "dsl"  # an untagged block that declares something is DSL, not plain text
    lexer = LEXERS.get(lang, TextLexer)()
    body = highlight(code, lexer, FORMATTER) if code else ""
    label = LANG_LABELS.get(lang, lang or "text")
    return (f'<div class="codeblock" data-lang="{html.escape(label)}">'
            f'<span class="code-lang">{html.escape(label)}</span>'
            f'<pre class="highlight"><code>{body}</code></pre></div>')


# ---------------------------------------------------------------------------
# Markdown dialect fixes
# ---------------------------------------------------------------------------
# The docs are written GitHub-style; Python-Markdown differs in three ways, fixed here:
#  - nested lists are indented by 2 spaces (Python-Markdown wants 4): leading spaces are doubled;
#  - a list or a table may follow a paragraph line directly: a blank line is inserted;
#  - fenced code may sit inside a list item: every fence is rendered here and stashed.

LIST_ITEM_RE = re.compile(r"^[ ]*([-*+]|\d+[.)])[ ]+\S")
TABLE_ROW_RE = re.compile(r"^[ ]*\|")


class GithubDialect(Preprocessor):
    def run(self, lines: list[str]) -> list[str]:
        out: list[str] = []
        in_list = False  # a list item since the last blank line: its continuation lines follow
        after_table, dedent = False, 0
        i = 0
        while i < len(lines):
            line = lines[i].expandtabs(4)
            m = FENCE_RE.match(line)
            if m:
                indent, fence, lang = m["indent"], m["fence"], m["lang"].lower()
                body = []
                i += 1
                while i < len(lines):
                    inner = lines[i].expandtabs(4)
                    if inner.strip().startswith(fence[0] * len(fence)) and inner.strip().strip(fence[0]) == "":
                        break
                    body.append(inner[len(indent):] if inner.startswith(indent) else inner.lstrip(" "))
                    i += 1
                i += 1  # closing fence
                placeholder = self.md.htmlStash.store(render_code("\n".join(body) + "\n" if body else "", lang))
                out += ["", " " * (len(indent) * 2) + placeholder, ""]
                continue

            stripped = line.lstrip(" ")
            lead = len(line) - len(stripped)
            # A table ends the list it sat in; indented items that continue that list after the
            # table would become a code block, so they are moved out to the left margin.
            if stripped:
                if TABLE_ROW_RE.match(line):
                    after_table, dedent = True, 0
                elif after_table and not dedent and lead:
                    dedent = lead
                elif dedent and lead < dedent:
                    after_table, dedent = False, 0
                elif not lead:
                    after_table = False
                lead -= dedent
            line = " " * (lead * 2) + stripped

            prev = out[-1] if out else ""
            is_item = bool(LIST_ITEM_RE.match(line))
            if prev.strip() and (
                (is_item and not in_list)
                or (TABLE_ROW_RE.match(line) and not TABLE_ROW_RE.match(prev))
            ):
                out.append("")
            if not stripped:
                in_list = False
            elif is_item:
                in_list = True
            out.append(line)
            i += 1
        return out


# ---------------------------------------------------------------------------
# Tree post-processing
# ---------------------------------------------------------------------------

def text_of(el: etree.Element) -> str:
    return "".join(el.itertext()).replace("¶", "").strip()


class DocTree(Treeprocessor):
    """Runs after the toc extension (heading ids exist).

    - takes the page's h1 out (it goes in the page header);
    - links inline `dsl-reference.md` to its page and *Section names* to their heading;
    - un-escapes `\\|` in table code spans (GitHub shows `||`);
    - wraps tables for scrolling and each h2 section in a card.
    """

    def run(self, root: etree.Element) -> None:
        self.md.page_title = ""
        for h1 in root.findall("h1"):
            if not self.md.page_title:
                self.md.page_title = text_of(h1)
            root.remove(h1)

        headings = {}
        for el in root.iter():
            if el.tag in ("h2", "h3", "h4") and el.get("id"):
                for key in heading_keys(text_of(el)):
                    headings.setdefault(key, el.get("id"))
        here = getattr(self.md, "page_out", "")
        SITE_HEADINGS[here] = headings

        targets = doc_targets()
        parents = {child: parent for parent in root.iter() for child in parent}

        def inside_link(el):
            while el in parents:
                el = parents[el]
                if el.tag == "a":
                    return True
            return False

        for el in list(root.iter()):
            if el.tag == "code" and not inside_link(el) and el.text and not len(el):
                if el.text in targets:
                    self.wrap_link(parents[el], el, targets[el.text])
                if "\\|" in el.text and any(p.tag in ("td", "th") for p in self.ancestors(el, parents)):
                    el.text = el.text.replace("\\|", "|")
            elif el.tag == "em" and not inside_link(el) and el.text and not len(el):
                key = el.text.strip().lower()
                if key in headings:
                    self.wrap_link(parents[el], el, "#" + headings[key])
                elif (target := cross_link(key, here)) is not None:
                    self.wrap_link(parents[el], el, target)
            elif el.tag == "a":
                href = el.get("href", "")
                base, _, frag = href.partition("#")
                if base.endswith(".md"):
                    name = Path(base).name
                    if name in targets:
                        el.set("href", targets[name] + ("#" + frag if frag else ""))
                    else:
                        warn(f"link to unpublished doc {href!r}")

        for parent in list(root.iter()):
            for i, child in enumerate(list(parent)):
                if child.tag == "table":
                    # On phones each row stacks into a block, each cell labelled by its header.
                    heads = ["".join(th.itertext()).strip() for th in child.iter("th")]
                    for tr in child.iter("tr"):
                        for k, td in enumerate(tr.findall("td")):
                            if k < len(heads) and heads[k]:
                                td.set("data-label", heads[k])
                    wrap = etree.Element("div", {"class": "table-wrap stack"})
                    parent.remove(child)
                    parent.insert(i, wrap)
                    wrap.append(child)
                    wrap.tail, child.tail = child.tail, None

        children = list(root)
        for child in children:
            root.remove(child)
        section = None
        for child in children:
            if child.tag == "h2" or section is None:
                section = etree.SubElement(root, "section", {"class": "card doc-section"})
                if child.tag != "h2":
                    section.set("class", "card doc-section doc-intro")
            if child.tag == "h2":
                child.set("class", "card-title")
            section.append(child)

    @staticmethod
    def ancestors(el, parents):
        while el in parents:
            el = parents[el]
            yield el

    @staticmethod
    def wrap_link(parent, el, href):
        i = list(parent).index(el)
        a = etree.Element("a", {"href": href})
        a.tail, el.tail = el.tail, None
        parent.remove(el)
        a.append(el)
        parent.insert(i, a)


class ArbiterDocsExtension(Extension):
    def extendMarkdown(self, md):
        md.registerExtension(self)
        md.preprocessors.register(GithubDialect(md), "github_dialect", 29)
        md.treeprocessors.register(DocTree(md), "doc_tree", 1)


def make_markdown() -> markdown.Markdown:
    return markdown.Markdown(
        extensions=[
            "tables",
            "sane_lists",
            "toc",
            ArbiterDocsExtension(),
        ],
        extension_configs={
            "toc": {"permalink": "¶", "permalink_title": "Link to this section", "toc_depth": "2-3"},
        },
        output_format="html",
    )


# ---------------------------------------------------------------------------
# Site
# ---------------------------------------------------------------------------

def build(docs: Path, out: Path) -> None:
    env = jinja2.Environment(
        loader=jinja2.FileSystemLoader(HERE / "templates"),
        autoescape=jinja2.select_autoescape(["html"]),
        trim_blocks=True,
        lstrip_blocks=True,
        keep_trailing_newline=True,
    )
    template = env.get_template("page.html")

    # Only what the build writes is replaced: --out may point at a directory holding other files.
    out.mkdir(parents=True, exist_ok=True)
    if (out / "static").exists():
        shutil.rmtree(out / "static")
    shutil.copytree(HERE / "static", out / "static")
    (out / "static" / "pygments.css").write_text(
        HtmlFormatter(style=WoodSparkStyle).get_style_defs(".highlight"), encoding="utf-8", newline="\n")

    # Static files are linked with a hash of their content (static/style.css?v=...), so a browser
    # holding an older copy fetches the new one as soon as a page links it.
    def asset(path: str) -> str:
        digest = hashlib.sha256((out / path).read_bytes()).hexdigest()[:10]
        return f"{path}?v={digest}"
    env.globals["asset"] = asset

    nav = [{"href": href, "label": label, "icon": icon_svg(icon)} for href, label, icon in NAV]
    for src, dst, _ in PAGES:  # first pass: every page's headings, for links between pages
        md = make_markdown()
        md.page_out = dst
        md.convert((docs / src).read_text(encoding="utf-8"))
    for src, dst, label in PAGES:
        md = make_markdown()
        md.page_out = dst
        text = (docs / src).read_text(encoding="utf-8")
        content = md.convert(text)
        toc = md.toc_tokens
        if dst == "index.html" and (bench := benchmarks_html()):
            content += bench[0]
            toc = toc + [bench[1]]
        source = (docs / src).resolve().relative_to(ROOT).as_posix()
        page_dir = PAGE_DIRS.get(dst, "")
        page = template.render(
            site_name=SITE_NAME,
            site_tagline=SITE_TAGLINE,
            title=md.page_title or label,
            label=label,
            nav=nav,
            current=dst,
            toc=toc,
            content=content,
            source=source,
            source_url=repo_url(source, "blob"),
            repo_readme=f"{REPO_URL}#readme",
            repo_icon=icon_svg("github-brands-solid-full"),
            caret_down=icon_svg("caret-down-solid-full"),
            caret_up=icon_svg("caret-up-solid-full"),
            page_dir=page_dir,
            page_dir_url=repo_url(page_dir),
        )
        (out / dst).write_text(page, encoding="utf-8", newline="\n")
        print(f"{src} -> {out / dst}")


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--docs", type=Path, default=ROOT / "docs")
    ap.add_argument("--out", type=Path, default=ROOT / "site")
    ap.add_argument("--strict", action="store_true", help="fail on warnings")
    args = ap.parse_args()
    build(args.docs, args.out)
    return 1 if args.strict and warnings else 0


if __name__ == "__main__":
    sys.exit(main())
