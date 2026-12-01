#+vet unused shadowing style explicit-allocators
package arbiter

import "core:strings"

Token_Kind :: enum u8 {
	Invalid,
	EOF,

	Ident,
	Number, // `1`, `1.5`, `50%`
	Dice,   // `d20`, `2d6`
	String, // `"potion_of_healing"`: value is its place in the literal pool (see `intern_literal`)

	// keywords
	Module,
	Const,
	Formula,
	Pipeline,
	Attribute,
	Resource,
	Template,
	Tag,
	Self,
	True,
	False,
	Effect,
	Status,
	Passive,
	Event,
	Ability,
	If,
	Else,
	Switch,
	Case,
	For,
	In,
	Return,

	// punctuation and operators
	Colon_Colon,
	Colon,
	Comma,
	Open_Paren,
	Close_Paren,
	Open_Brace,
	Close_Brace,
	Dollar,     // `$hp`: the owner's hp
	Hash,       // `#Crit`: an outcome of a check
	At,         // `@wild_surge(...)`: a native procedure
	Open_Bracket,
	Close_Bracket,
	Dot,
	Dot_Dot,
	Range_Incl, // ..=
	Range_Excl, // ..<
	Eq,
	Colon_Eq,   // :=
	Plus_Eq,    // +=
	Minus_Eq,   // -=
	Arrow,      // -> (a check's results)
	Question,
	Plus,
	Minus,
	Star,
	Slash,
	Eq_Eq,
	Not_Eq,
	Lt,
	Lt_Eq,
	Gt,
	Gt_Eq,
	And_And,
	Or_Or,
	Not,
}

@(rodata)
TOKEN_TEXT := [Token_Kind]string {
	.Invalid     = "invalid token",
	.EOF         = "end of file",
	.Ident       = "identifier",
	.Number      = "number",
	.Dice        = "dice",
	.String      = "string",
	.Module      = "'module'",
	.Const       = "'const'",
	.Formula     = "'formula'",
	.Pipeline    = "'pipeline'",
	.Attribute   = "'attribute'",
	.Resource    = "'resource'",
	.Template    = "'template'",
	.Tag         = "'tag'",
	.Self        = "'self'",
	.Effect      = "'effect'",
	.Status      = "'status'",
	.Passive     = "'passive'",
	.Event       = "'event'",
	.Ability     = "'ability'",
	.If          = "'if'",
	.Else        = "'else'",
	.Switch      = "'switch'",
	.Case        = "'case'",
	.For         = "'for'",
	.In          = "'in'",
	.Return      = "'return'",
	.True        = "'true'",
	.False       = "'false'",
	.Colon_Colon = "'::'",
	.Colon       = "':'",
	.Comma       = "','",
	.Open_Paren  = "'('",
	.Close_Paren = "')'",
	.Open_Brace    = "'{'",
	.Dollar        = "'$'",
	.Hash          = "'#'",
	.At            = "'@'",
	.Close_Brace   = "'}'",
	.Open_Bracket  = "'['",
	.Close_Bracket = "']'",
	.Dot           = "'.'",
	.Dot_Dot       = "'..'",
	.Range_Incl    = "'..='",
	.Range_Excl    = "'..<'",
	.Eq            = "'='",
	.Colon_Eq      = "':='",
	.Plus_Eq       = "'+='",
	.Minus_Eq      = "'-='",
	.Arrow         = "'->'",
	.Question    = "'?'",
	.Plus        = "'+'",
	.Minus       = "'-'",
	.Star        = "'*'",
	.Slash       = "'/'",
	.Eq_Eq       = "'=='",
	.Not_Eq      = "'!='",
	.Lt          = "'<'",
	.Lt_Eq       = "'<='",
	.Gt          = "'>'",
	.Gt_Eq       = "'>='",
	.And_And     = "'&&'",
	.Or_Or       = "'||'",
	.Not         = "'!'",
}

@(private="file")
keyword :: proc "contextless" (text: string) -> (Token_Kind, bool) {
	switch text {
	case "module":  return .Module, true
	case "const":   return .Const, true
	case "formula": return .Formula, true
	case "pipeline":  return .Pipeline, true
	case "attribute": return .Attribute, true
	case "resource":  return .Resource, true
	case "template":  return .Template, true
	case "tag":       return .Tag, true
	case "self":      return .Self, true
	case "effect":    return .Effect, true
	case "status":    return .Status, true
	case "passive":   return .Passive, true
	case "event":     return .Event, true
	case "ability":   return .Ability, true
	case "if":        return .If, true
	case "else":      return .Else, true
	case "switch":    return .Switch, true
	case "case":      return .Case, true
	case "for":       return .For, true
	case "in":        return .In, true
	case "return":    return .Return, true
	case "true":    return .True, true
	case "false":   return .False, true
	}
	return .Invalid, false
}

Span :: struct {
	file:   u16,
	offset: u32,
	len:    u32,
}

Token :: struct {
	kind:           Token_Kind,
	newline_before: bool, // a line break separates this token from the previous one
	span:           Span,
	value:          Value, // Number and Dice literals
}

@(private="file")
MAX_DECIMAL_DIGITS :: 18

// Bytes of one string literal, after escapes.
MAX_STRING_BYTES :: 1024

// Tokenizes `src` into `c.tokens`, always ending with an EOF token. Errors are reported
// to the compiler and lexing continues.
@(private="package")
lex_file :: proc(c: ^Compiler, file: u16, src: string) -> []Token {
	// One buffer for every file, in its own region (it grows in place to the largest file):
	// a file's tokens are done with once it is parsed.
	if c.tokens.allocator.procedure == nil {
		c.tokens = make([dynamic]Token, 0, 1024, scratch_allocator(c.scratch, .Tokens))
	}
	clear(&c.tokens)
	tokens := &c.tokens
	pos := 0
	newline := true

	for {
		// Whitespace and comments.
		for pos < len(src) {
			ch := src[pos]
			if ch == '\n' {
				newline = true
				pos += 1
			} else if ch == ' ' || ch == '\t' || ch == '\r' {
				pos += 1
			} else if ch == '/' && pos + 1 < len(src) && src[pos + 1] == '/' {
				for pos < len(src) && src[pos] != '\n' {
					pos += 1
				}
			} else if ch == '/' && pos + 1 < len(src) && src[pos + 1] == '*' {
				start := pos
				depth := 0
				for pos < len(src) {
					if src[pos] == '/' && pos + 1 < len(src) && src[pos + 1] == '*' {
						depth += 1
						pos += 2
					} else if src[pos] == '*' && pos + 1 < len(src) && src[pos + 1] == '/' {
						depth -= 1
						pos += 2
						if depth == 0 {
							break
						}
					} else {
						if src[pos] == '\n' {
							newline = true
						}
						pos += 1
					}
				}
				if depth != 0 {
					report(c, .Unterminated_Comment, Span{file, u32(start), 2}, "unterminated block comment")
				}
			} else {
				break
			}
		}

		tok := Token{newline_before = newline}
		newline = false
		start := pos

		if pos >= len(src) {
			tok.kind = .EOF
			tok.span = Span{file, u32(pos), 0}
			region_append(tokens, tok)
			return c.tokens[:]
		}

		ch := src[pos]
		switch {
		case is_ident_start(ch):
			for pos < len(src) && is_ident_char(src[pos]) {
				pos += 1
			}
			text := src[start:pos]
			if kw, is_kw := keyword(text); is_kw {
				tok.kind = kw
			} else if sides, is_dice := parse_dice_suffix(text); is_dice {
				tok.kind = .Dice
				tok.value = check_dice_literal(c, Span{file, u32(start), u32(pos - start)}, 1, sides)
			} else {
				tok.kind = .Ident
			}

		case is_digit(ch):
			pos = lex_number(c, file, src, pos, &tok)

		case ch == '"':
			pos = lex_string(c, file, src, pos, &tok)

		case:
			pos += 1
			two := pos < len(src) ? src[pos] : 0
			switch ch {
			case ':':
				tok.kind = .Colon
				if two == ':' {
					tok.kind = .Colon_Colon
					pos += 1
				} else if two == '=' {
					tok.kind = .Colon_Eq
					pos += 1
				}
			case ',': tok.kind = .Comma
			case '(': tok.kind = .Open_Paren
			case ')': tok.kind = .Close_Paren
			case '{': tok.kind = .Open_Brace
			case '$': tok.kind = .Dollar
			case '#': tok.kind = .Hash
			case '@': tok.kind = .At
			case '}': tok.kind = .Close_Brace
			case '[': tok.kind = .Open_Bracket
			case ']': tok.kind = .Close_Bracket
			case '.':
				tok.kind = .Dot
				if two == '.' {
					tok.kind = .Dot_Dot
					pos += 1
					if pos < len(src) && src[pos] == '=' {
						tok.kind = .Range_Incl
						pos += 1
					} else if pos < len(src) && src[pos] == '<' {
						tok.kind = .Range_Excl
						pos += 1
					}
				}
			case '?': tok.kind = .Question
			case '+':
				tok.kind = .Plus
				if two == '=' {
					tok.kind = .Plus_Eq
					pos += 1
				}
			case '-':
				tok.kind = .Minus
				if two == '=' {
					tok.kind = .Minus_Eq
					pos += 1
				} else if two == '>' {
					tok.kind = .Arrow
					pos += 1
				}
			case '*': tok.kind = .Star
			case '/': tok.kind = .Slash
			case '<':
				tok.kind = .Lt
				if two == '=' {
					tok.kind = .Lt_Eq
					pos += 1
				}
			case '>':
				tok.kind = .Gt
				if two == '=' {
					tok.kind = .Gt_Eq
					pos += 1
				}
			case '=':
				tok.kind = .Eq
				if two == '=' {
					tok.kind = .Eq_Eq
					pos += 1
				}
			case '!':
				tok.kind = .Not
				if two == '=' {
					tok.kind = .Not_Eq
					pos += 1
				}
			case '&':
				if two == '&' {
					tok.kind = .And_And
					pos += 1
				}
			case '|':
				if two == '|' {
					tok.kind = .Or_Or
					pos += 1
				}
			}
			if tok.kind == .Invalid {
				// Skip a whole UTF-8 sequence so the message shows one character.
				for pos < len(src) && src[pos] & 0xC0 == 0x80 {
					pos += 1
				}
				report(c, .Unexpected_Character, Span{file, u32(start), u32(pos - start)},
					"unexpected character '%s'", src[start:pos])
				// Kept as an Invalid token so the parser fails silently on it.
			}
		}

		tok.span = Span{file, u32(start), u32(pos - start)}
		region_append(tokens, tok)
	}
}

// Lexes `123`, `1.5`, `50%`, `12.5%` and dice like `2d6`. Returns the new position.
@(private="file")
lex_string :: proc(c: ^Compiler, file: u16, src: string, start: int, tok: ^Token) -> int {
	tok.kind = .String
	if c.string_buf.allocator.procedure == nil {
		c.string_buf = make([dynamic]u8, 0, 256, c.alloc)
	}
	clear(&c.string_buf)
	text := &c.string_buf
	pos := start + 1
	for {
		if pos >= len(src) || src[pos] == '\n' || src[pos] == '\r' {
			report(c, .Unterminated_String, Span{file, u32(start), 1}, "%s", "unterminated string: it ends on the same line, with '\"'")
			break
		}
		ch := src[pos]
		pos += 1
		if ch == '"' {
			break
		}
		if ch == '\\' {
			esc := pos < len(src) ? src[pos] : 0
			switch esc {
			case '"':  append(text, '"')
			case '\\': append(text, '\\')
			case 'n':  append(text, '\n')
			case 't':  append(text, '\t')
			case:
				report(c, .Invalid_String, Span{file, u32(pos - 1), 2}, "%s", "unknown escape in a string (escapes: \\\", \\\\, \\n, \\t)")
			}
			if esc != 0 && esc != '\n' {
				pos += 1
			}
			continue
		}
		append(text, ch)
	}
	if len(text) > MAX_STRING_BYTES {
		report(c, .Invalid_String, Span{file, u32(start), u32(pos - start)}, "a string is at most %d bytes (this one: %d)", MAX_STRING_BYTES, len(text))
		clear(text)
	}
	tok.value = intern_literal(c, string(c.string_buf[:]))
	return pos
}

// A string literal's value: its offset and length in the literal pool (`c.literals`), which is
// the start of the loaded content's string pool. Each distinct text is stored once.
@(private="package")
intern_literal :: proc(c: ^Compiler, text: string) -> Value {
	offset, found := c.literal_index[text]
	if !found {
		offset = u32(len(c.literals))
		append(&c.literals, text)
		c.literal_index[strings.clone(text, c.alloc)] = offset
	}
	return string_value_of(offset, u32(len(text)))
}

@(private="file")
lex_number :: proc(c: ^Compiler, file: u16, src: string, start: int, tok: ^Token) -> int {
	pos := start
	numerator: i128
	digits := 0
	overflow := false
	for pos < len(src) && is_digit(src[pos]) {
		numerator = numerator * 10 + i128(src[pos] - '0')
		digits += 1
		pos += 1
	}

	// `2d6`: a dice literal.
	if pos < len(src) && src[pos] == 'd' && pos + 1 < len(src) && is_digit(src[pos + 1]) {
		pos += 1
		sides_start := pos
		for pos < len(src) && is_ident_char(src[pos]) {
			pos += 1
		}
		span := Span{file, u32(start), u32(pos - start)}
		sides, ok := parse_int(src[sides_start:pos])
		tok.kind = .Dice
		if !ok || digits > MAX_DECIMAL_DIGITS {
			report(c, .Invalid_Dice, span, "invalid dice literal '%s'", src[start:pos])
			return pos
		}
		tok.value = check_dice_literal(c, span, i64(numerator), sides)
		return pos
	}

	denominator: i128 = 1
	if pos + 1 < len(src) && src[pos] == '.' && is_digit(src[pos + 1]) {
		pos += 1
		for pos < len(src) && is_digit(src[pos]) {
			numerator = numerator * 10 + i128(src[pos] - '0')
			denominator *= 10
			digits += 1
			pos += 1
			if digits > MAX_DECIMAL_DIGITS {
				overflow = true
				break
			}
		}
	}
	if pos < len(src) && src[pos] == '%' {
		denominator *= 100
		pos += 1
	}

	// A number directly followed by letters (`5x`, `1.5d6`) is a typo, not two tokens.
	end := pos
	for end < len(src) && is_ident_char(src[end]) {
		end += 1
	}
	span := Span{file, u32(start), u32(end - start)}
	tok.kind = .Number
	if end != pos {
		report(c, .Invalid_Number, span, "invalid number literal '%s'", src[start:end])
		return end
	}
	if overflow || digits > MAX_DECIMAL_DIGITS {
		report(c, .Invalid_Number, span, "number literal '%s' has too many digits (at most %d)", src[start:end], MAX_DECIMAL_DIGITS)
		return end
	}
	n, ok := number_from_ratio(numerator, denominator)
	if !ok || numerator / denominator > i128(max(i64) >> NUMBER_FRACTION_BITS) {
		report(c, .Invalid_Number, span, "number literal '%s' is too large", src[start:end])
		return end
	}
	tok.value = Value{num = n}
	return end
}

@(private="file")
check_dice_literal :: proc(c: ^Compiler, span: Span, count, sides: i64) -> Value {
	if count < 1 || count > MAX_DICE_COUNT || sides < 1 || sides > MAX_DICE_SIDES {
		report(c, .Invalid_Dice, span, "dice must have 1 to %d dice of 1 to %d sides", MAX_DICE_COUNT, MAX_DICE_SIDES)
		return {}
	}
	return Value{dice = {i32(count), i32(sides)}}
}

// `d20` → 20. Identifiers of the form `d<digits>` are dice, not names.
@(private="file")
parse_dice_suffix :: proc(text: string) -> (sides: i64, ok: bool) {
	if len(text) < 2 || text[0] != 'd' {
		return 0, false
	}
	return parse_int(text[1:])
}

@(private="file")
parse_int :: proc(text: string) -> (value: i64, ok: bool) {
	if len(text) == 0 || len(text) > MAX_DECIMAL_DIGITS {
		return 0, false
	}
	for ch in transmute([]u8)text {
		if !is_digit(ch) {
			return 0, false
		}
		value = value * 10 + i64(ch - '0')
	}
	return value, true
}

@(private="file") is_digit       :: proc "contextless" (ch: u8) -> bool { return ch >= '0' && ch <= '9' }
@(private="file") is_ident_start :: proc "contextless" (ch: u8) -> bool { return ch == '_' || (ch | 0x20 >= 'a' && ch | 0x20 <= 'z') }
@(private="file") is_ident_char  :: proc "contextless" (ch: u8) -> bool { return is_ident_start(ch) || is_digit(ch) }
