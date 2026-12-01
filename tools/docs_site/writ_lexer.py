"""Pygments lexer and style for the docs' code blocks: Odin, and the Arbiter DSL (which reads like Odin).

Pygments' own `odin` lexer is for openEHR ODIN, not the Odin language, so this one is used for
every ```odin block.
"""
from pygments.lexer import RegexLexer, bygroups, words
from pygments.style import Style
from pygments.token import (Comment, Keyword, Name, Number, Operator, Punctuation, String,
                            Text, Whitespace, Error, Generic)

ODIN_KEYWORDS = (
    "package", "import", "foreign", "proc", "struct", "enum", "union", "bit_set", "bit_field",
    "map", "dynamic", "distinct", "using", "if", "else", "for", "in", "not_in", "switch", "case",
    "return", "defer", "when", "break", "continue", "fallthrough", "do", "cast", "transmute",
    "auto_cast", "or_return", "or_else", "or_break", "or_continue", "context", "matrix",
)
DSL_KEYWORDS = ("on", "react", "before", "after", "decided", "emit", "out", "when", "override", "extend", "depends", "every", "per", "of")
DSL_DECLS = (
    "area",
    "const", "formula", "pipeline", "attribute", "resource", "tag", "template", "effect",
    "status", "passive", "event", "check", "ability", "cue", "clock", "module",
)
DSL_SECTIONS = (
    "resolve", "cost", "tags", "modifiers", "live_modifiers", "abilities", "statuses",
    "attributes", "resources", "ai",
)
PSEUDO = ("self", "owner", "source", "caster", "target", "targets", "ev", "index", "stacks",
          "base", "nil", "true", "false")
TYPES = (
    "int", "uint", "i8", "i16", "i32", "i64", "u8", "u16", "u32", "u64", "f32", "f64", "bool",
    "string", "cstring", "rawptr", "any", "typeid", "byte", "rune", "uintptr",
)
BUILTINS = (
    # DSL
    "min", "max", "clamp", "abs", "floor", "chance", "pick", "roll", "dice", "range",
    "distance", "sees", "has", "has_tag", "has_status", "has_ability", "stacks", "apply_status",
    "remove_status", "modify", "set", "set_base", "add_tag", "remove_tag", "end_self", "destroy",
    "cue", "grant_ability", "revoke_ability", "single", "multi", "sphere",
    "cone", "line", "retry",
    # Odin
    "len", "cap", "make", "new", "free", "delete", "append", "size_of", "align_of", "type_of",
)


class WritLexer(RegexLexer):
    name = "Odin + Writ"
    aliases = ["arbiter", "odin-lang"]

    tokens = {
        "root": [
            (r"\s+", Whitespace),
            (r"//.*?$", Comment.Single),
            (r"/\*", Comment.Multiline, "comment"),
            (r'"(\\\\|\\[^\\]|[^"\\])*"', String),
            (r"`[^`]*`", String.Backtick),
            (r"'(\\.|[^'\\])'", String.Char),
            # check outcomes: #Crit, #Hit
            (r"#[A-Z]\w*", Name.Label),
            # Odin directives: #+vet, #config, #partial
            (r"#\+?[a-z_]\w*", Comment.Preproc),
            # natives and Odin attributes: @wild_surge, @(private)
            (r"@\w+", Name.Decorator),
            (r"@", Name.Decorator),
            # $hp: the owner's / caster's value
            (r"\$\w+(\[\d+\])?", Name.Variable.Magic),
            # enum values: .Turn_End, {.Pure}
            (r"(?<![\w)\]])\.[A-Z]\w*", Name.Constant),
            # declarations: Name :: kind
            (r"\b([A-Za-z_]\w*)(\s*)(::)(\s*)(" + "|".join(DSL_DECLS + ("proc", "struct", "enum", "union")) + r")\b",
             bygroups(Name.Function, Whitespace, Operator, Whitespace, Keyword.Declaration)),
            (r"\b([A-Za-z_]\w*)(\s*)(::)", bygroups(Name.Function, Whitespace, Operator)),
            (words(DSL_SECTIONS, prefix=r"\b", suffix=r"(?=\s*\{)"), Keyword.Reserved),
            (words(ODIN_KEYWORDS + DSL_KEYWORDS, prefix=r"\b", suffix=r"\b"), Keyword),
            (words(PSEUDO, prefix=r"\b", suffix=r"\b"), Name.Builtin.Pseudo),
            (words(TYPES, prefix=r"\b", suffix=r"\b"), Keyword.Type),
            (words(BUILTINS, prefix=r"\b", suffix=r"(?=\s*\()"), Name.Builtin),
            # dice: d20, 2d6
            (r"\b\d*d\d+\b", Number.Other),
            (r"\b0x[0-9a-fA-F_]+\b", Number.Hex),
            (r"\b\d[\d_]*(\.\d+)?%?", Number),
            (r"\b[A-Z]\w*", Name.Class),
            (r"[A-Za-z_]\w*", Name),
            (r"\.\.[=<]|::|:=|->|[-+*/%=!<>&|^~?:]=?", Operator),
            (r"[{}()\[\],.;]", Punctuation),
            (r".", Text),
        ],
        "comment": [
            (r"/\*", Comment.Multiline, "#push"),
            (r"\*/", Comment.Multiline, "#pop"),
            (r"[^/*]+", Comment.Multiline),
            (r"[/*]", Comment.Multiline),
        ],
    }


# The site's palette, darkened where needed to stay readable on the beige code background.
PLUM = "#452b3f"
DIM = "#7e6870"
NAVY = "#17566a"   # keywords: the site's dark blue (#1f6f86), darker for contrast
BLUE = "#1d6478"   # types, builtins
RUST = "#8b4a32"
MAGENTA = "#7a3d6b"


class WoodSparkStyle(Style):
    name = "woodspark"
    background_color = "#e3d1bf"
    highlight_color = "#d0baa9"
    styles = {
        Text: PLUM,
        Error: PLUM,
        Comment: f"italic {DIM}",
        Comment.Preproc: f"noitalic {DIM}",
        Keyword: f"bold {NAVY}",
        Keyword.Declaration: f"bold {NAVY}",
        Keyword.Reserved: f"bold {NAVY}",
        Keyword.Type: BLUE,
        Name: PLUM,
        Name.Function: f"bold {PLUM}",
        Name.Class: BLUE,
        Name.Builtin: BLUE,
        Name.Builtin.Pseudo: f"italic {PLUM}",
        Name.Constant: MAGENTA,
        Name.Label: f"bold {MAGENTA}",
        Name.Decorator: f"bold {RUST}",
        Name.Variable.Magic: f"bold {BLUE}",
        String: RUST,
        Number: MAGENTA,
        Operator: PLUM,
        Punctuation: PLUM,
        Generic.Emph: "italic",
        Generic.Strong: "bold",
    }
