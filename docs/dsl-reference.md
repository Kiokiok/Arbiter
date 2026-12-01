# Writ reference

Game rules are written in Writ, the declarative language this reference describes: what an
entity is made of (attributes, resources, tags), how values combine, what statuses, checks and
abilities do, and what time means. Content states the rules; Arbiter, the rules solver, works out
what follows whenever the game asks. Content is compiled when the game loads it, and problems
are reported with file and line.

This reference is for designers writing content. Programmers integrating the library into the
game want `api-reference.md`.

## At a glance

The whole language on one screen: every kind of declaration you can write and every type of
value. Each row points to the section that explains it.

### Declarations

Every top-level declaration is `Name :: kind ...`. Declarations can appear in any order and in
any file of their module.

| Kind | Form | Declares | Section |
|---|---|---|---|
| `const` | `Name :: const expr` | a value computed once, at load | *Constants and formulas* |
| `formula` | `Name :: formula expr`, or a `{ ... }` body | a named expression, evaluated at each use | *Constants and formulas* |
| `pipeline` | `Name :: pipeline { buckets, result }` | how modifiers combine into an attribute's value | *The world* |
| `attribute` | `name :: attribute { pipeline, base, ... }` | a numeric value every entity has | *The world* |
| `resource` | `name :: resource { max, min }`, `resource[1..9]` | a pool that is spent and refilled (hp, spell slots) | *The world* |
| `tag` | `name :: tag { children }` | hierarchical flags (`state.prone`) | *The world* |
| `template` | `name :: template { sections }` | what an entity starts with | *The world* |
| `effect` | `Name :: effect(params) { statements }` | a procedure that changes the world | *Effects* |
| `status`, `passive` | `Name :: status { fields, sections, listeners }` | a lasting state on an entity: modifiers, tags, abilities, listeners | *Statuses and passives* |
| `event` | `Name :: event(given) [adjustable]` | something that happens, which listeners hear and may change | *Events and listeners* |
| `check` | `Name :: check<a, b?>(given) [adjustable] -> (results) { body }` | an interceptable decision with named outcomes | *Checks* |
| `ability` | `Name :: ability { target, cost, filter, resolve }` | something an entity can use | *Abilities* |
| `area` | `Cone :: area(length, angle)` | a name for an ability's area target; the game says what is inside | *Abilities* |
| `cue` | `fx :: cue { names }` | names of presentation cues for the game | *Cues* |
| `clock` | `Game_Time :: clock` | continuous time the game advances (seconds, ticks) | *Time* |

Modules build on each other with `depends` in their manifest, write a dependency's names in
full (`testbed_d20::Burning`), and change its declarations with `override module::Name :: kind`
or `extend module::Name { }` (*Files and modules*).

Inside statuses and passives: listeners (`on Event { }`), reactions (`react Event { }`),
periodic effects (`every 1 of Game_Time { }`) and the hook `on source_lost { }`. Inside DSL code:
calls to the game's native procedures (`@name(...)`).

### Types

| Type | Written | Notes |
|---|---|---|
| Number | `10`, `1.5`, `50%`, `12.5%` | Fixed point with 16 fractional bits, so values are exact for integers and binary fractions. The range is ±1.4·10¹⁴; designers never need to think about representation. |
| Bool | `true`, `false` | |
| Dice | `d20`, `2d6`, `dice(n, sides)` | Rolled automatically wherever a Number is expected, or explicitly with `roll(...)`. |
| Entity | no literal: `caster`, `owner`, `target`, parameters, `ev.target` | A handle. It may be stale (destroyed): reads give 0 and writes do nothing. |
| Tag | `state.prone` | A tag path. |
| Status | `Burning` | A status or passive name. |
| Resource | `hp` | A resource name, e.g. to compare with `ev.resource`. |
| Ability | `Fire_Bolt` | An ability name, e.g. to compare with `ev.ability`. |
| List | `targets` | Entities: `for t in targets { }`, `len(targets)`. |
| Place | no literal: `place`, `place_of(e)`, parameters, natives | A place on the game's board (a cell, a hex, a slot, a point). Compared with `==` and `!=`; no arithmetic (see *Areas, places and boards*). |
| Cue | `fx.fire.hit` | A cue name. Not a tag. |
| Outcome | `#Hit` | An outcome of one check; outcomes of different checks cannot be compared. |
| String | `"potion_of_healing"` | Text for native procedures only, such as the id of something the rules do not model (see *Strings*). |

Effect and ability parameters can be Entity, Number, Bool, Dice, Tag, Place or List. Event fields
can be Number, Entity, Bool, Tag, Status, Resource, Ability or Place.

## Files and modules

Content lives in modules: folders of `.writ` files that the game loads by name. A module is one
body of content, such as the base game, an expansion or a mod.

```
content/<module>/module.writ        manifest: `module <module>`, then its dependencies
content/<module>/**/*.writ          any other files, in any sub-directory
```
- The game loads modules by name (`testbed_d20`).
- Every declaration in a module is visible from every file of that module, in any order.
- Outside its module, a declaration's full name is `module::Name` (`testbed_d20::Attack_Roll`):
  that is how the game finds it (*Finding things by name* in `api-reference.md`), and how other
  modules write it.
- The same name can be declared in two modules that do not depend on each other.

### Dependencies

A module that builds on another declares it in its manifest, one `depends` line each:

```
module testbed_mod
depends testbed_d20
```
- Dependencies load first, whatever order the game gives; then the modules in the game's order.
- A module can name the declarations of its dependencies, and only theirs: a dependency's own
  dependencies are not visible through it.
- A module that depends on itself, directly or through others, is an error (E0302). A dependency
  that does not exist is E0201.

### Writing another module's names

A dependency's names are always written in full, even when nothing else has that name:

```
Ember :: status {
    duration = 2 per testbed_d20::Turn_Ended(owner)
    tags { testbed_d20::state.burning }
    on after testbed_d20::Turn_Started when [ev.entity == owner] {
        testbed_d20::deal_typed_damage(owner, source, 1, testbed_d20::damage.fire)
    }
}
```
- The qualifier goes before the first part of a name: `testbed_d20::damage.fire`,
  `testbed_d20::fx.fire.hit`, `testbed_d20::Attack_Roll<caster, target>(...)`,
  `emit testbed_d20::Damaged(...)`, `on after testbed_d20::Damaged { }`.
- **Attributes and resources** after `.` and `$`, and in sections that list them (`modifiers`,
  `cost`, a template's `attributes`), can be written plain: `target.hp`, `$level`,
  `armor.flat = 2`. When two dependencies declare the same name, write the one meant in full
  (`target.testbed_d20::hp`).
- The library's own names (builtins, lifecycle events such as `Status_Applied`) are always plain.
- Writing a full name keeps a mod readable, and a dependency that adds a name later never
  changes what a mod's names mean.

### Override: replacing a declaration

`override` replaces a dependency's declaration with a new version:

```
// Fire Bolt hits harder: d12s instead of d10s.
override testbed_d20::Fire_Bolt :: ability {
    cost    { action = 1 }
    target  = single(range = 18)
    resolve { ... }
}
```
- The new version keeps the old one's name and stable id: saves, serialized entities and the
  game's lookups still find it, and every use, in any module, now means the new version.
- It is the same kind of declaration (an ability stays an ability, a status stays a status, a
  passive stays a passive). Effects, checks, abilities and events also keep their interface:
  the same parameter types; for events and checks, the same field names and types and the same
  participants.
- The new version is written in full; nothing of the old one is kept. Its code uses the
  overriding module's names.
- Declaring a dependency's name without `override` is an error (E0205): a mod never replaces
  something by accident.
- When two modules override the same declaration, the one loaded later wins, with warning W0502.

### Extend: adding to a declaration

`extend` adds to a dependency's status, passive, template, ability, tag or cue, keeping
everything else:

```
// Burning lasts a turn longer and scorches: -1 armor while it lasts.
extend testbed_d20::Burning {
    duration  = 4 per testbed_d20::Turn_Ended(owner)
    tags      { mod_state.scorched }
    modifiers { armor.penalty = -1 }
}

// Goblins are tougher, and cunning.
extend testbed_d20::goblin {
    attributes { max_hp = 9 }
    statuses   { Goblin_Cunning }
}
```
- **A field** named again replaces the old value (`duration`, `stacking`, an ability's `target`
  or `resolve`).
- **A section** named again gets the new items: lists (`tags`, `modifiers`, `abilities`,
  `statuses`, a tag's or cue's children) are added to; an item that names an existing entry
  (`max_hp = 9` in a template's `attributes`, an AI hint) replaces it.
- **Listeners and reactions** are added.
- What an extension adds uses the extending module's names: `mod_state.scorched` above is the
  mod's tag, and the base game's are written in full.
- Extensions apply in load order, then the result is checked like any declaration. Other kinds
  (consts, formulas, effects, checks, events...) change through `override`.

### Checking content

`writ_check <content dir> <module>...` compiles content the way the game does and prints every
problem, `path:line:col: error E0301: message`, with the line and a caret. It exits with 0 when
the content loads (warnings allowed), 1 on errors. Run it on a mod with its dependencies:
`writ_check content testbed_d20 testbed_mod`. The game's native procedures are not known to it.

## Syntax

How a file is written: comments, where a line may break, and the block form most declarations
use. Every declaration looks like `Name :: kind ...`.

Comments are `// line` and `/* block */`. Block comments can be nested.

### Strings

```odin
Potion_Id :: const "potion_of_healing"
Drink :: ability {
    target   = self
    requires = @has_item_in_inventory(caster, Potion_Id)
    resolve  { @remove_item(caster, Potion_Id) }
}
```

Strings are for **native procedures**: ids of things the rules do not model but the game does,
like inventory items, quest flags or dialogue lines. Things the rules do model are tags or names
declared in the content, so a typo is an error at load; a string is only checked by the game,
when the native runs (an unknown item is not in the inventory).

- **Literals** are written `"..."` on one line, at most 1,024 bytes. Escapes: `\"`, `\\`, `\n`,
  `\t`.
- **Where:** as arguments to natives, in `const`s, and in locals on the way there. A choice between
  literals works (`cond ? "elixir" : "potion"`): both are constants.
- **Nothing else:** no operators, no comparisons (`==`), no strings as effect or ability
  parameters or as event fields. Text is never built while the game runs.

### Line breaks

A declaration or a statement ends at the end of its line. To continue an expression on the next
line, break it **after** an operator or inside parentheses:
```odin
Total :: formula Base +
    Bonus                          // continues: the line ends with '+'
Other :: formula max(1,
    7)                             // continues: inside parentheses
```

### Blocks

Bodies are blocks of items, separated by line breaks or commas:

| Item | Example | Used by |
|---|---|---|
| `name = value` | `base = 10` | fields of every block declaration; template values |
| `name[index] = value` | `spell_slot[1] = 2` | template values for a resource family member |
| `name: kind` | `flat: sum` | pipeline buckets |
| `name { ... }` | `attributes { ... }` | template sections, tag children |
| `a.b.c` | `creature.goblinoid` | tag children, template tag lists |

Field names may be keywords (`pipeline = Stat`). A dotted path ends at a line break.

## Numbers and dice

All rules math uses exact fixed-point numbers, so the same fight gives the same result on every
machine. Dice are values like any other: a pool can be named, passed around and rolled later.

### Number rules
- `+ - * /` saturate at the range limits instead of wrapping.
- `*` and `/` round toward −∞. Division by zero gives `0`.
- Decimal literals that are not exact in binary (`0.1`) are rounded toward −∞.
- At most 18 digits per literal.

### Dice rules
- A literal must have 1 to 1000 dice (`ARBITER_MAX_DICE_COUNT`) of 1 to 1,000,000 sides.
- `dice(count, sides)` with computed values: the count is clamped to [0, 1000] and both values
  are rounded down. A pool with fewer than 1 die or fewer than 1 side rolls `0`.
- Every roll uses the system's deterministic RNG. The same seed and the same calls give the same
  results.

## Operators

Arithmetic, comparisons and logic in expressions, with the usual precedence.

From lowest to highest precedence:

| Operators | Operands → result |
|---|---|
| `c ? a : b` | `c` Bool, `a` and `b` of the same type. Right-associative; only the chosen branch is evaluated. |
| `\|\|` | Bool → Bool, short-circuit |
| `&&` | Bool → Bool, short-circuit |
| `==` `!=` | two Numbers or two Bools → Bool |
| `<` `<=` `>` `>=` | Numbers → Bool |
| `+` `-` | Numbers |
| `*` `/` | Numbers |
| unary `-`, `!` | Number, Bool |

This is the usual C-family convention: `*` and `/` before `+` and `-`, arithmetic before
comparisons, relational (`<` …) before equality (`==` …), `&&` before `||`. Binary operators
of the same level group left to right (`10 - 2 - 3` is `5`).
- **Parentheses** override the order: `2 + 2 * 3` is `8`, `(2 + 2) * 3` is `12`.
- **Comparisons cannot be chained.** Write `a < b && b < c`, not `a < b < c`.
- **Evaluation order is left to right**, for operands and for call arguments. Random values
  are therefore drawn in source order: in `range(1, 6) * 10 + range(1, 6)` the left `range`
  rolls first, which keeps replays exact.

Dice operands of arithmetic and comparison operators are rolled, so `d20 + 5` is a Number.
There is no `%` (modulo) operator: `%` only marks a percentage literal.

## Builtins

Functions available in any expression. Builtins that work on something specific (statuses,
tags, abilities, checks) are listed with it.

| Call | Result |
|---|---|
| `min(a, b, ...)`, `max(a, b, ...)` | Number; two or more arguments |
| `clamp(x, lo, hi)` | `min(max(x, lo), hi)`; if `lo > hi`, the result is `hi` |
| `abs(x)` | Number |
| `floor(x)` | Number rounded down to a whole number (`floor(-1.5)` is `-2`) |
| `chance(p)` | Bool: true with probability p (0 to 1) |
| `pick(w1, ..., wn)` | weighted choice, 1 to n (0 if every weight is 0) |
| `roll(d)` | rolls Dice `d` → Number |
| `dice(count, sides)` | Dice built from Numbers |
| `range(lo, hi)` | random whole Number in `[lo, hi]`, **both ends inclusive**, uniform. Fractional bounds are rounded down; bounds in either order work (`range(6, 1)` is `range(1, 6)`). Random: not allowed in a `const`. |
| `distance(a, b [, measure])` | Number: the distance the game reports between two entities or places (`distance(caster, place)`), by `measure`, a tag the game understands (`measure.walk`; omitted: the game's default). |
| `sees(a, b [, kind])` | Bool: whether the game reports a line of sight between two entities or places, of `kind` (a tag: `vision.effect`; omitted: the default). |
| `place_of(e)` | Place: where the game says `e` is (0 if the game says nothing). Same restriction as `distance`. |

A game that reports no distance gives 0 (everyone is next to everyone), and a destroyed entity
gives 0. A game that reports no line of sight makes `sees` true, and a destroyed entity makes it
false. Neither is allowed in attribute, resource or pipeline expressions: those would not be
recomputed when positions change.

## Constants and formulas

Named values shared by the rules. A `const` is fixed when content loads (a crit threshold, a
base DC); a `formula` is computed again at each use (an attack bonus, a damage roll). They keep
each number in one place, so a balance change is one edit.

```odin
Name :: const   <expression>
Name :: formula <expression>
```
| Kind | Meaning |
|---|---|
| `const` | Evaluated once, at load. It must not be random (no rolled dice, no `range`), but it may *hold* dice: `Hit_Die :: const 1d8` has type Dice. |
| `formula` | A named expression, evaluated every time it is used. Dice in it roll again on **each** use: two references to the same random formula give two independent rolls. To roll once and reuse the value, use a block formula with a local (see *Block formulas*). |

```odin
Check :: formula 2d6 // PBTA-style check
```

### Block formulas

```odin
Attack_Outcome :: formula {
    natural := roll(d20)
    if natural == Crit_Threshold {
        return 2
    }
    return natural + Attack_Bonus >= Base_Armor ? 1 : 0
}
```
- **Locals:** a formula with a block body can use locals, so **a random value can be rolled
  once and reused**.
- **Returns:** every path must end with `return value` (E0317), and all returns must have the
  same type.
- **No parameters,** and no world changes. Block formulas can be used anywhere a formula can,
  and calls to them are real calls (expression formulas are inlined).

## The world

What entities are made of. Attributes are their numbers (strength, armor), resources the pools
they spend and refill (hp, spell slots), tags their flags (undead, prone), and templates what a
new entity starts with. Pipelines decide how the modifiers on an attribute add up. This is the
vocabulary of a rule set: nothing here does anything by itself.

```odin
Name :: attribute { ... }
Name :: pipeline  { ... }
Name :: resource  { ... }          Name :: resource[1..9] { ... }    (a family)
Name :: tag                        Name :: tag { child, other { grandchild } }
Name :: template  { ... }
```

**Which one to use:**

| The thing | Use | Because |
|---|---|---|
| strength, armor, speed, a save DC | attribute | a number that buffs and debuffs change, read by rules |
| how bonuses to it add up | pipeline | one formula, shared by many attributes |
| hp, actions per turn, spell slots, ammunition | resource | spent and refilled; the current value is what matters |
| undead, large, prone, a faction, "is a spell" | tag | yes or no, for rules to test |
| a goblin, a fighter | template | the starting point of every entity of that kind |
| poisoned for 3 turns, blessed, concentrating | status (*Statuses and passives*) | something that lasts and brings modifiers, tags and behaviour with it |

### Attributes

An attribute is a number every entity has: strength, armor, speed, level, max hp, a spell save
DC. It is what rules read when they ask "how good is this entity at X". An entity stores only
its **base** (from its template, or set by rules); the value everyone reads is computed from that
base, the **modifiers** statuses and the game put on it, and the attribute's **pipeline**:

```
base 16 (template)  +  flat +2 (Enlarge), +1 (a ring)  ->  pipeline: base + flat  ->  19, clamped to [1, 30]
```

So a buff never edits strength itself: it adds a modifier, which disappears with the buff, and
the game can show where every point comes from (a breakdown). Use an attribute for any number
that modifiers may change and that is read rather than spent. A value that goes up and down as
it is used (hp, ammunition) is a resource; a yes-or-no property is a tag.

An attribute can also be **derived**: computed from other attributes instead of stored, like a
5e ability modifier from its score. Derived attributes cannot be set, only modified.

```odin
strength :: attribute { pipeline = Stat, base = 10, min = 1, max = 30 }
dex_mod  :: attribute { pipeline = Stat, derived = (self.dexterity - 10) / 2 }
speed    :: attribute { pipeline = Stat, base = 9, precision = .Fractional }
```
| Field | Meaning |
|---|---|
| `pipeline` | **Required.** There is no default pipeline: an attribute without one is error E0310. |
| `base` | Default stored base, a fixed number (default 0). Templates and `set_base` change it per entity. |
| `derived` | Computes the base from other attributes instead of storing it. Cannot be combined with `base`; such an attribute cannot be set. |
| `min`, `max` | Clamp the final value. They may read `self.<attribute>`. |
| `precision` | `.Integral` (whole numbers) or `.Fractional` (Q16.16). By default an attribute is fractional if `base`, `min` or `max` uses a decimal literal, otherwise integral. |
| `rounding` | `.Floor` (default), `.Ceil` or `.Nearest`. Applies to integral attributes when a value is stored. |

- **Reading other attributes:** `derived`, `min` and `max` read the same entity's attributes as
  `self.<name>`. They must not be random; they are recomputed whenever a dependency changes.
- **No cycles:** circular dependencies are error E0302, with the full path (`a -> b -> c -> a`).
- **Recompute is lazy:** the final value is computed when read, after something it depends on
  changed (base, modifiers, or an attribute it reads).

### Pipelines: how modifiers combine

A pipeline is the formula that turns an attribute's base and its modifiers into the value rules
read. It has two parts:
- **Buckets**, named slots that modifiers go into. Each bucket combines its own modifiers in one
  way: adds them, multiplies them, keeps the largest, keeps the smallest, or keeps the latest.
- **`result`**, an expression that puts the base and the combined buckets together.

Every modifier names an attribute and one bucket of that attribute's pipeline: `armor.flat = 2`
is "2 into the `flat` bucket of armor". Many attributes share one pipeline (strength, armor and
speed can all use `Stat`), and each attribute has its own buckets' contents.

This is where a rule set decides **how bonuses stack**. The kernel has no opinion: whether two
+2 bonuses make +4 or +2 depends only on the bucket they go into.

#### From modifiers to a value

```odin
Stat :: pipeline {
    flat:    sum      // flat bonuses add up
    percent: sum      // percentages add up with each other
    set:     last     // an override: the latest one wins
    result = has(set) ? set : (base + flat) * (100 + percent) / 100
}
armor :: attribute { pipeline = Stat, base = 12 }
```

A fighter with armor 12 gets three modifiers:

| Modifier | From | Goes into |
|---|---|---|
| `armor.flat = 2` | Shield of Faith | `flat` |
| `armor.flat = 1` | a ring (added by the game) | `flat` |
| `armor.percent = 10` | Haste | `percent` |

The buckets combine: `flat` is 2 + 1 = 3, `percent` is 10, `set` is empty. Then `result`:
`(12 + 3) * (100 + 10) / 100` = 16.5, stored as 16 because armor holds whole numbers (rounded
down by default, see `rounding`).

When Shield of Faith ends, its modifier goes with it and armor is `(12 + 1) * 110 / 100` = 14.3,
so 14. Nothing ever edits the base: every change is a modifier that comes and goes with its
source.

Now a Stone Skin effect puts `armor.set = 20`. `has(set)` is true, so `result` is 20 whatever
the other buckets hold. When it ends, the value goes back to 14.

#### Bucket kinds

The same three modifiers, 2, 3 and -1 (added in that order), in each kind of bucket:

| Kind | Combines | Result | Empty | Typical use |
|---|---|---|---|---|
| `sum` | adds | 4 | 0 | flat bonuses, percentages that add |
| `product` | multiplies | -6 | 1 | multipliers that compound: two "half damage" make a quarter |
| `max` | keeps the largest | 3 | 0 | bonuses that don't stack: only the best counts |
| `min` | keeps the smallest | -1 | 0 | penalties that don't stack: only the worst counts |
| `last` | keeps the most recently added | -1 | 0 | overrides: set to a value, the newest wins |

The **empty** value is what `result` sees when no modifier is in the bucket, chosen so that an
empty bucket changes nothing in the usual formulas (`base + flat`, `base * factor`).

#### `has(bucket)`: empty or zero?

An empty `max`, `min` or `last` bucket reads 0, which cannot be told apart from a modifier of 0.
`has(bucket)` is true when the bucket holds at least one modifier. It matters for overrides: a
petrifying effect setting `speed.set = 0` must win, while an empty `set` must not:

```odin
result = has(set) ? set : base + flat        // speed.set = 0 gives 0; no `set` modifier gives base + flat
```

#### Stacking rules, three ways

```odin
// d20, 5e-style: bonuses of one kind don't add up. Two armor bonuses of +2 and +1 give +2;
// penalties of -1 and -3 give -3.
Best_Bonus :: pipeline {
    bonus:   max
    penalty: min
    result = base + bonus + penalty
}

// Bands: separate buckets for what helps and what hurts, both adding up.
Rating :: pipeline {
    bonus: sum
    harm:  sum
    result = base + bonus - harm
}

// Bands: protection multiplies, so two halving effects (factor 0.5 each) quarter the stress.
Protection :: pipeline {
    factor: product
    result = base * factor
}
```

An attribute picks one pipeline, so a rule set can mix them: armor bonuses that don't stack
(`Best_Bonus`) next to speed percentages that do (`Stat`).

#### Where modifiers come from

- **Statuses and passives:** `modifiers { armor.flat = 2 }` (evaluated once, when applied) and
  `live_modifiers { speed.percent = $level * 10 }` (evaluated on every read). See *Statuses and
  passives*.
- **The game:** `add_modifier(sys, e, attribute, bucket, value)` for equipment and anything else
  it manages itself (see `api-reference.md`).

A bucket the attribute's pipeline doesn't have is an error at load: `pipeline 'Stat' of 'armor'
has no bucket 'bonus'`. The game can show every modifier of an attribute with its bucket and
where it came from (a breakdown), so a tooltip can read "armor 16: base 12, +2 Shield of Faith,
+1 ring, +10% Haste".

#### Rules

- **Buckets:** at most 16 per pipeline. `base` and `result` are reserved names.
- **`result`** (required) reads `base`, the buckets, `has(...)` and consts. It must not be
  random: an attribute's value must be the same every time it is read.
- **Order** only matters for `last` buckets: modifiers are kept in the order they were added.
- **After `result`**, the attribute's `min` and `max` clamp the value, and integral attributes
  round it.

### Resources

A resource is a pool an entity spends and refills: hp, an action per turn, spell slots, rage
charges, stress, ammunition. It holds a **current value** between a **min** and a **max**, and
that value is what was last written: unlike an attribute, a resource has no base, no
modifiers and no breakdown. Use one whenever something is used up and comes back; use an
attribute for a number that is read, and buffed or debuffed.

```odin
hp           :: resource { max = self.max_hp }     // follows an attribute
action       :: resource { max = 1 }               // the action economy
bonus_action :: resource { max = 1 }
momentum     :: resource { min = -6, max = 10 }    // can go negative
spell_slot   :: resource[1..9] { max = self.level >= index * 2 - 1 ? 2 : 0 }   // a family
```
| Field | Meaning |
|---|---|
| `max` | Expression over `self.<attribute>` (and `index` in a family). Default: unbounded. |
| `min` | A fixed number. Default 0. |

#### A resource's life

- **It starts full:** a new entity has every resource at its max, unless its template says
  otherwise (`resources { spell_slot[1] = 0 }`).
- **Spending:** an ability lists its costs, `cost { action = 1, spell_slot[1] = 1 }`. It can only
  be used when every one can be paid, and using it pays them; reactions have costs the same
  way. Rules also spend directly: `modify(target.hp, -damage)`.
- **Refilling** is a rule like any other, usually a passive listening for the right moment:

  ```odin
  Action_Economy :: passive {
      on after Turn_Started when [ev.entity == owner] {   // the game's turn event (*Time*)
          set($action, 1)
          set($bonus_action, 1)
      }
  }
  second_wind :: resource { max = 1 }
  Short_Rest :: event(who: Entity)                  // a rest, emitted by the game
  Second_Wind_Refill :: passive {
      on Short_Rest when [ev.who == owner] { set($second_wind, 1) }
  }
  ```
- **Bounds:** every write is rounded down to a whole number and clamped to `[min, max]`:
  healing past the max stops at the max, damage stops at the min (0 by default).
- **A max that follows an attribute:** when the attribute changes, the max changes with it.
  If the max drops below the current value, the value is clamped **at once** (a Toughness buff
  ending takes its extra hp with it); if the max rises again, the value does **not** refill: the
  hp lost stays lost.
- **Reacting to changes:** every change raises `Resource_Changed` (entity, resource, old, new),
  so listeners can react to damage taken or a pool running dry.

#### Families

Some resources come as a numbered set that follows one rule: spell slots by level, charges per
ability rank, ammunition per kind. A **family** declares them all at once, with one `max` that
reads the member's number as `index`:

```odin
spell_slot :: resource[1..9] { max = self.level >= index * 2 - 1 ? 2 : 0 }
```

This declares nine resources, `spell_slot[1]` to `spell_slot[9]`. For a level 5 caster their
maxima are:

| Member | `index * 2 - 1` | Max at level 5 |
|---|---|---|
| `spell_slot[1]` | 1 | 2 |
| `spell_slot[2]` | 3 | 2 |
| `spell_slot[3]` | 5 | 2 |
| `spell_slot[4]` to `[9]` | 7 to 17 | 0 |

When the caster reaches level 7, `spell_slot[4]` gets a max of 2 (and starts empty: a rising max
does not refill).

- **Members are ordinary resources:** each has its own value, is spent, refilled and listened to
  on its own. They are named with a fixed index everywhere: `$spell_slot[3]`,
  `modify(target.spell_slot[1], -1)`, `cost { spell_slot[2] = 1 }`, `resources { spell_slot[1] = 0 }`
  in a template. The index must be a fixed number, not a computed one: an upcast that spends a
  slot of a chosen level needs one ability (or one branch) per level.
- **Limits:** at most 64 members; a family takes one resource per member from the budget.
- **From the game**, a member's full name is `module::spell_slot[3]`.

### Tags

A tag is a flag an entity has or doesn't: what it is (`creature.undead`, `size.large`), which
side it is on (`faction.party`), what state it is in (`state.prone`), what it resists. Rules test
them with `has_tag` to decide what applies: resistances, immunities, targeting filters ("only
undead"), ability requirements. Abilities carry tags too (`spell.evocation`) so rules can react to
kinds of abilities (a counterspell reacting to any `spell`).

Tags are **hierarchical**: an entity tagged `creature.undead.skeleton` also counts as
`creature.undead` and `creature`, so a rule can be as broad ("any undead") or as narrow ("only
skeletons") as it needs. Tags are **counted**: two statuses granting `state.burning`
need both to end before it goes. Most tags come from templates and statuses; effects can add and
remove them too. A tag carries no value: for "how much", use an attribute.

```odin
creature  :: tag { humanoid, goblinoid, undead }
condition :: tag { shaken, wounded { badly } }
undead    :: tag
```
- **Ancestors count too:** a tag also counts for its ancestors, so an entity with
  `condition.wounded.badly` also has `condition.wounded` and `condition`.
- **Names:** qualified names are `module::condition.wounded.badly`.

### Templates

A template is what a new entity starts as: a goblin, a fighter, a fire elemental, a barrel.
It sets attribute bases and starting resources, gives the entity its tags, its passives
(statuses that last forever: darkvision, regeneration, the action economy that refills actions
each turn) and its abilities. The game spawns entities from templates; everything that happens
afterwards (damage, buffs, new abilities) changes that entity only.

```odin
goblin :: template {
    tags       { creature.goblinoid, size.small }
    attributes { strength = 8, dexterity = 14, max_hp = 7 }
    resources  { spell_slot[1] = 0 }
    statuses   { Action_Economy }
    abilities  { Attack }
}
```
- **Sections:** `tags`, `attributes`, `resources`, `statuses` (passives applied at spawn) and
  `abilities` (what the entity can do, see *Abilities on entities*), each optional and at most
  once.
- **Values** are fixed numbers.
- **Defaults:** attributes left out use their default `base`; resources left out start at
  their max.
- **Restrictions:** derived attributes cannot be set. There is no template inheritance.
- **Blank template:** an entity spawned without a template has default bases and no tags.

### Reading and changing the world from DSL code

What effects, abilities, listeners and checks can do with each element. "Effects" means any
code that may change the world: effects, ability `resolve`, listeners and hooks. Reading works
there and in conditions (`filter`, `requires`, costs, listener `when [...]`), check bodies and
status values, but not in attribute, resource and pipeline expressions (which may only read
the entity's own attributes, as `self.<attribute>`).

**Attributes**

| Code | Where | Does |
|---|---|---|
| `e.strength` | reads | the final value (base, modifiers, pipeline, clamps) |
| `$strength` | reads, in a status or ability | the owner's (status) or caster's (ability) |
| `set_base(e.strength, 16)` | effects | sets the stored base; not for derived attributes |
| `modify(e.strength, 2)` | effects | adds to the stored base (a permanent change, e.g. a level up) |
| `modifiers { strength.flat = 2 }`, `live_modifiers { ... }` | statuses and passives | modifiers that last as long as the status: the way to buff and debuff |

There is no statement that adds a modifier directly: apply a status that carries it, so it ends
when the status does (the game can add its own with `add_modifier`).

**Resources**

| Code | Where | Does |
|---|---|---|
| `e.hp`, `$hp`, `e.spell_slot[2]` | reads | the current value |
| `modify(e.hp, -5)` | effects | adds (negative: spends), rounded down and clamped |
| `set(e.hp, 0)` | effects | sets, clamped |
| `cost { action = 1, spell_slot[1] = 1 }` | abilities, reactions | checked before use, spent on use |
| `resources { mana = 0 }` | templates | the starting value (otherwise the max) |
| `on Resource_Changed` | listeners | hears every change, with old and new values |

**Tags**

| Code | Where | Does |
|---|---|---|
| `has_tag(e, state.prone)` | reads | true for the tag or any tag below it |
| `has_tag(ev.ability, spell)` | reads | an ability's own tags |
| `add_tag(e, state.prone)`, `remove_tag(e, state.prone)` | effects | counted: two adds need two removes |
| `tags { state.burning }` | statuses, templates | held while the status lasts; from spawn |

**Statuses**

| Code | Where | Does |
|---|---|---|
| `has_status(e, Burning)`, `stacks(e, Burning)` | reads | any instance; stacks summed over instances |
| `apply_status(target, Burning)`, `apply_status(target, Burning, source)` | effects | applies it, or applies it again by its `stacking` |
| `remove_status(target, Burning)` | effects | every instance |
| `remove_status(target, Burning, source)` | effects | the instance that `source` applied |
| `end_self()` | listeners and hooks | ends the instance whose listener is running |
| `statuses { Darkvision }` | templates | passives applied at spawn |

**Abilities**

| Code | Where | Does |
|---|---|---|
| `has_ability(e, Fire_Bolt)` | reads | whether `e` has it (template, statuses, grants) |
| `grant_ability(e, Fire_Bolt)`, `revoke_ability(e, Fire_Bolt)` | effects | counted, like tags |
| `abilities { Dash }` | statuses, templates | had while the status lasts; from spawn |
| `Fire_Bolt<caster, target>()` | effects | uses it: the same checks and costs as when the game uses it |

**Entities and the world around them**

| Code | Where | Does |
|---|---|---|
| `distance(a, b)`, `sees(a, b)` | reads, not in attribute expressions | what the game reports |
| `destroy(e)` | effects | destroys `e` when the current action ends |
| `emit Damaged(target, kind) [amount] { ... }` | effects | raises an event (*Events and listeners*) |
| `Attack_Roll<caster, target>(bonus) { ... }` | effects | runs a check (*Checks*) |
| `cue(e, fx.fire.hit)` | effects | a presentation cue for the game (*Cues*) |

Spawning entities, running turns and advancing clocks belong to the game, not to DSL code.

### Where names are available

| Name | Available in |
|---|---|
| consts, formulas | everywhere |
| `self.<attribute>` | attribute `derived`, `min`, `max`; resource `max` |
| `base`, bucket names, `has(...)` | a pipeline's `result` |
| `index` | the `max` of a resource family |
| `e.attribute`, `e.resource` (any entity value) | effects |
| parameters and locals | the effect or block formula that declares them |
| `has_tag(e, tag)` | effects and formulas (not attribute, resource or pipeline expressions) |

## Effects

Effects are the verbs of a rule set: reusable procedures that change the world, such as dealing
typed damage or healing. Abilities, statuses and listeners call them, so a rule like resistances
is written once, in one effect.

### Formulas, effects and abilities

| | Gives | Changes the world | Called by |
|---|---|---|---|
| formula | a value (`Attack_Bonus`, `Crit_Threshold`) | never | anything |
| effect | nothing | yes | abilities, listeners, other effects, the game |
| ability | nothing | yes, through effects | the game (the player, the AI), DSL code |

An ability is what an entity **chooses** to do, with targets and costs; an effect is **what
happens**, wherever it comes from. Fire Bolt, a Burning tick, a trap and a thorns aura all deal
fire damage through one `deal_typed_damage`, so when fire damage gains a new rule (resistances,
a damage number, falling unconscious at 0 hp), it is written once and every source follows.

### An example

```odin
deal_damage :: effect(target: Entity, amount: Number) {
    if amount <= 0 {
        return
    }
    final := max(amount - target.armor / 5, 1)
    modify(target.hp, -final)
    if target.hp == 0 && !has_tag(target, state.prone) {
        add_tag(target, state.prone)
    }
}
```
### Building effects from effects

Small effects compose into bigger ones. Since an effect gives no value back, an effect that
needs to know what another did reads the world before and after: a write is visible to the very
next read.

```odin
heal :: effect(target: Entity, amount: Number) {
    modify(target.hp, amount)                   // clamped at the max
    cue(target, fx.heal, amount)
}

// Drain Life: half of the damage that actually landed (after resistances) heals the caster.
drain_life :: effect(caster: Entity, target: Entity, amount: Number) {
    before := target.hp
    deal_typed_damage(target, amount, damage.necrotic)
    heal(caster, (before - target.hp) / 2)
}

// Every target of an area, each on its own.
damage_all :: effect(targets: List, amount: Number, kind: Tag) {
    for t in targets {
        deal_typed_damage(t, amount, kind)
    }
}
```

**Dice in effects** are rolled where they are used: `roll(2d6)` passed as an argument is rolled
once, at the call; written twice, it rolls twice. To use one roll in two places (the same damage
to two targets), keep it in a local first: `dmg := roll(2d6)`.

### Rules

- **Parameters:** `Entity`, `Number`, `Bool`, `Dice`, `Tag` or `List`, at most 32.
- **No return value.** `return` alone ends the effect early.
- **Reading the world:** `target.armor` (an attribute) and `target.hp` (a resource) read the
  current value. A write made earlier in the same effect is visible to the next read.
- **Calling effects:** effects call other effects as statements (`deal_damage(t, 5)`). Effects
  cannot be recursive (E0314): call chains are checked at load and limited to 64 levels.
- **The game can run an effect** directly, e.g. a trap going off (*Effects and events* in `api-reference.md`).
  Changes to a destroyed entity do nothing.

### Statements

The bodies of effects, block formulas, checks, listeners and `resolve` are statements.

| Statement | Notes |
|---|---|
| `x := expr` | declares a local, visible until the end of its block. A name can't be redeclared while it is visible. |
| `x = expr`, `x += expr`, `x -= expr` | `+=` / `-=` need a number |
| `if cond { ... } else if cond { ... } else { ... }` | |
| `switch value { case 1, 2: ... case: ... }` | on a Number, Bool or Tag. Case values are fixed. `case:` is the default. There is no fallthrough. |
| `for i in lo ..= hi { ... }`, `for i in lo ..< hi { ... }` | `i` steps by 1 and is read-only. `hi` is evaluated once. Every iteration counts against the instruction budget. |
| `return`, `return value` | `return` alone in effects; `return value` in block formulas |
| a call | an effect or one of the statements above. Any other expression as a statement is E0316. |

One statement per line. Blocks are `{ ... }`; `else` and the `case` lines follow the usual
Odin layout.

### Statements that change the world (effects only)

| Statement | Meaning |
|---|---|
| `set_base(e.attribute, value)` | sets an attribute's stored base (not for derived attributes) |
| `modify(e.attribute, delta)` | adds to an attribute's base |
| `modify(e.resource, delta)` | adds to a resource (clamped to `[min, max]`, rounded down) |
| `set(e.resource, value)` | sets a resource |
| `add_tag(e, tag)`, `remove_tag(e, tag)` | counted: two adds need two removes |

They behave exactly as when the game makes the same change: the same rounding, clamping and
log records. Statuses, abilities, events, checks and cues have their own statements; all of them
are listed by element in *Reading and changing the world from DSL code*. Resource family members use a fixed index:
`modify(e.spell_slot[1], -1)`. A variable index is not supported.

Tag paths such as `state.prone` are values of type Tag. `has_tag(e, tag)` is a Bool; it is not
allowed in attribute, resource or pipeline expressions, which would not be recomputed when tags
change.

## Statuses and passives

Anything that lasts on an entity: buffs, conditions, damage over time, concentration, racial
traits. While it lasts, a status grants modifiers, tags and abilities, and its listeners react
to events. A passive is a permanent status, usually given by a template.

```odin
Burning :: status {
    duration = 3 per Turn_Ended(owner)  // or 6 of Game_Time; leave out: until removed
    stacking = .Refresh                 // see below
    instances = .Per_Source             // or .Shared
    tags      { state.burning }
    modifiers { armor.flat = -1 * stacks }
    live_modifiers { speed.percent = $level * 10 }
    on after Turn_Started when [ev.entity == owner] {
        deal_damage(owner, roll(1d4) + 2)
    }
}
```

| Item | Meaning |
|---|---|
| `duration` | `N per Event` (counted) or `N of Clock` (timed), see *Time*; left out: until removed |
| `stacking`, `max_stacks` | what applying it again does (table below) |
| `instances` | `.Per_Source` (default) or `.Shared` |
| `power` | strength, compared by `.Replace_If_Stronger` |
| `ends_with` | the status this one depends on (concentration) |
| `cue` | a presentation cue for as long as it lasts (see *Cues*) |
| `tags { }`, `abilities { }` | granted while it lasts |
| `modifiers { }`, `live_modifiers { }` | attribute modifiers, evaluated once or on every read |
| `ai { }` | hints for the game's AI (see *Abilities*) |
| `on ...`, `react ...` | listeners, the `on source_lost` hook and reactions |
| `every N of Clock { }` | a periodic effect while it lasts (see *Time*) |

### A status's life

1. **Applied** by an ability, an effect, a listener or the game: `apply_status(target, Burning,
   caster)`. The caster is its **source**; the target is its **owner**.
2. If it depends on another status (`ends_with`) that is missing, nothing happens (*Dependencies*
   below). If the owner already has an instance it belongs to, `stacking` decides what applying
   again does (*Applying again* below).
3. Otherwise a new **instance** starts: its duration, power and `modifiers` values are computed
   now; its tags, abilities, modifiers and listeners are given to the owner; `Status_Applied` is
   raised, and a `cue` starts playing.
4. **While it lasts**, the owner has everything it granted, and its listeners react to events
   (`on after Turn_Started`: burn; `on after Damaged`: a concentration check).
5. **Its duration** counts down with the events it counts (the owner's turns, each round's end)
   or with its clock (*Time*). Time the game does not emit or advance does not count.
6. **It ends** when its duration runs out, when it is removed (`remove_status`, `end_self`, the
   game), replaced by a new application, when the status it depends on ends, or when its owner
   is destroyed. Everything it granted goes with it, at once, and `Status_Removed` is raised.

Rules never undo a status's effects by hand: armor that Shield of Faith raised comes back down
because the modifier was the status's, not because something subtracts 2.

- **Implicit parameters:** `owner` (Entity), `source` (Entity, possibly none or stale) and
  `stacks` (Number). They are available in `duration`, `power`, `modifiers`, listeners and
  `every` blocks.
- **Apply-time values:** `duration`, `power` and `modifiers { attribute.bucket = value }` are
  evaluated when the status is applied (or re-applied). They may read anything and may be
  random; a random modifier is rolled once per application.
- **`live_modifiers { ... }`** are re-evaluated whenever the target attribute is read. They may
  only read the owner's attributes, as `owner.<attribute>` (or `self.<attribute>`, the same thing
  here), and must not be random. What they read becomes a dependency of the target attribute,
  so the value follows it; cycles are E0302.

  ```odin
  Inspired :: status {
      modifiers      { strength.flat = source.level / 2 }   // the caster's level when cast: fixed
      live_modifiers { armor.flat = owner.dex_mod }        // follows the owner's dexterity
  }
  ```
- **`owner` everywhere else** (durations, `modifiers`, listeners) is an Entity read at that
  moment: it can read resources, tags and statuses too, but a `modifiers` value does not follow
  later changes.
- **`$name` is `owner.name`**, anywhere in a status or passive: `$hp`, `$con_mod`,
  `modify($stress, -1)`, `$spell_slot[2]`. The name follows the `$` directly.
- **Listeners:** `on [before|after] Event ... { }` (see *Events and listeners*), and reactions,
  `react ...` (see *Reactions*). What happens on the owner's turn is a listener on the game's
  turn event: `on after Turn_Started when [ev.entity == owner] { ... }`.
- **When the source is gone:** if the entity that applied the status is destroyed, or leaves the
  world (unloaded by the game), the status keeps running with a stale `source`: reading it
  gives 0. Its `on source_lost { ... }` hook runs once, for this instance only, e.g. a summoned
  creature's bond ending, or a curse lingering:

  ```odin
  Bound_Spirit :: status {
      on source_lost { end_self() }            // the summoner is gone: so is the bond
  }
  ```

  Statuses linked with `ends_with` end with their anchor instead (concentration).
- **Tags** are granted while the status exists.
### Instances: one per source, or one in all

An **instance** is one application of a status on one entity, with its own duration, stacks,
source and modifiers. `instances` decides how many an entity can hold:
- **`.Per_Source`** (the default): one instance per source. Two clerics casting Bless on the
  fighter give two instances, each with its own duration, both applying: the fighter rolls both
  bonuses. Use it when each caster's effect is separate.
- **`.Shared`** (the default for passives): one instance per entity, whoever applied it. A second
  poisoner refreshes the same Poisoned and becomes its source. Use it for conditions: an entity is
  poisoned or not.

To keep two sources from adding up while keeping them separate (each with its own duration),
give their modifiers a `max` bucket: only the best counts.

### Applying again: stacking

When a status is applied to an entity that already has the instance it belongs to (the same
source's with `.Per_Source`, the one instance with `.Shared`), `stacking` decides what happens:

| Stacking | Applying again | Example |
|---|---|---|
| `.Refresh` (default) | restarts the duration; the new source takes over; modifiers re-evaluated | Burning with 1 turn left is set back to 3 |
| `.Extend` | adds the new duration to what is left | Haste with 2 rounds left, cast again for 3: 5 rounds |
| `.Stack` | one more stack, up to `max_stacks`; restarts the duration; modifiers re-evaluated | Bleeding at 2 stacks goes to 3, and `armor.flat = -1 * stacks` gives -3 |
| `.Replace` | ends the old instance (and everything linked to it), starts a new one | concentrating on a new spell ends the previous one |
| `.Replace_If_Stronger` | replaces it only if the new `power` is at least the old one (`power` is required) | a weaker ward does not overwrite a stronger one |
| `.Ignore` | keeps the existing instance as it is (the default for passives) | a second Darkvision changes nothing |

```odin
Bleeding :: status {
    duration   = 2 per Turn_Ended(owner)
    stacking   = .Stack
    max_stacks = 5
    modifiers  { armor.flat = -1 * stacks }
    on after Turn_Ended when [ev.entity == owner] { modify($hp, -stacks) }
}
Ward :: status {
    instances = .Shared
    stacking  = .Replace_If_Stronger
    power     = source.level
    modifiers { armor.flat = source.level }
}
```

### Dependencies and passives

- **Dependencies:** `ends_with = source.Concentrating` names whose status this one depends on.
  - `source.X` is the entity applying it (concentration: the caster); `owner.X`, or `$X`, is the
    entity it is applied to (a stance and what it grants).
  - **Required:** without an instance of `X` on that entity, the status is not applied. Nothing
    changes, and the log records `status refused`. This includes a missing source.
  - **Ends with it:** when that instance of `X` ends for any reason (removed, replaced, expired,
    its entity destroyed), every status depending on it ends too, on every entity. With
    `Concentrating :: status { stacking = .Replace }`, concentrating on something new ends the
    old concentration and everything that depended on it.
  - A `.Shared` status taken over by a new source switches to that source's `X`, or the takeover
    is refused if the new source has none.
  - Chains must not loop (E0302) and are at most 16 long.

  ```odin
  Shielded_By_Faith :: status {
      duration  = 10 per Round_Ended
      ends_with = source.Concentrating     // the caster's concentration
      modifiers { armor.bonus = 2 }
  }
  ```
- **Passives:** `Name :: passive { ... }` is a status without a duration that stacks as
  `.Ignore`. Templates apply statuses at spawn with `statuses { Regeneration, Darkvision }`.
  These are applied before resources are filled, so a passive that raises a max still starts
  full.

### Status builtins

| Call | Where | Meaning |
|---|---|---|
| `apply_status(target, Status)`, `apply_status(target, Status, source)` | effects | applies it, or applies it again following its `stacking` |
| `remove_status(target, Status)` | effects | every instance |
| `remove_status(target, Status, source)` | effects | the instance `source` applied |
| `has_status(e, Status)` → Bool | effects and formulas | any instance |
| `stacks(e, Status)` → Number | effects and formulas | summed over instances; 0 if absent |

Status names are values of type `Status`, and resource names (`hp`) of type `Resource`, e.g. to
compare with `ev.resource`. Like `has_tag`, `has_status` and `stacks` are not allowed in
attribute, resource or pipeline expressions.

| Call | Where | Meaning |
|---|---|---|
| `end_self()` | listeners and hooks | ends the instance that granted the listener |
| `destroy(e)` | effects | destroys `e` when the current action ends; until then its listeners no longer run |

A status (or passive) can also grant abilities while it lasts, `abilities { Dash }`, and carry
AI hints, `ai { harmful = 1 }` (see *Abilities on entities*).

## Time

The library has no turns and no clock of its own. The game decides who acts and when, and tells
the rules that time passed; the content says what time means to it. Two kinds, which a game may
mix (turns in combat, seconds outside):

- **Discrete time** (turns, rounds, phases): events the content declares and the game emits.
- **Continuous time** (seconds, ticks): clocks the content declares and the game advances.

### Who does what

- **The game** picks who acts and when: by initiative, a whole side then the other, the same
  creature twice in a row, or in real time. It emits the content's time events, advances its
  clocks, and sets the order in which equal listeners run (*Listener order* below).
- **The content** declares its time events and clocks, and decides what they do: a turn's start
  refills an action, a round's end counts Bless down, a second of fire deals damage.
- **The library** counts durations, runs listeners and `every` blocks, and ends statuses.

A turn does not limit what an entity may do by itself: one action per turn is a resource,
`action :: resource { max = 1 }`, refilled by a passive and spent by abilities' costs. Another
rule set can give three actions, or action points, by writing other content.

### Turns are events

```odin
Turn_Started :: event(entity: Entity)
Turn_Ended   :: event(entity: Entity)
Round_Ended  :: event()

Action_Economy :: passive {
    on after Turn_Started when [ev.entity == owner] {
        set($action, 1)
        set($reaction, 1)
    }
}
```

These are ordinary events with names the content chose (a game with phases declares
`Phase_Started`). The game emits them with `emit_event` (the integration guide's turn loop); a
rule that runs "on the owner's turn" is a listener on them, written in full.

A fighter (initiative 17), a goblin (12) and a wizard (8). The goblin is Burning
(`3 per Turn_Ended(owner)`, with a turn-start listener), the fighter is Blessed
(`3 per Round_Ended`), and everyone has Action_Economy:

| The game | What happens |
|---|---|
| orders the turns (here by initiative, *Example: initiative*) | fighter, goblin, wizard; sets their order keys |
| emits `Turn_Started(fighter)` | Action_Economy refills the fighter's action. The player acts: Attack. |
| emits `Turn_Ended(fighter)` | the fighter's statuses counting its turns count down |
| emits `Turn_Started(goblin)` | Burning deals fire damage, Action_Economy refills. The AI acts. |
| emits `Turn_Ended(goblin)` | Burning 3 → 2 |
| the wizard's turn | started, acted, ended |
| emits `Round_Ended()` | statuses counting rounds count down: Bless 3 → 2 |

### Example: initiative

The library assumes no turn order. A game that orders its turns by initiative can write the
roll as a check, roll it from Odin (`roll_check`) and order the combatants by the result. That
is one choice among others: sides taking turns, a fixed order, the player always first, or no
turns at all are just as valid, and need nothing from the content.

```odin
Initiative :: check<creature>() -> (total) {
    total := d20 + creature.dex_mod
    #Rolled
}
Order :: check<hero>() -> (total) {             // bands: edge first, then a tiebreak
    total := hero.edge * 10 + range(0, 9)
    #Rolled
}
```

Being a check, its listeners can change it (an Alert feat adding 5). Ties, surprise and joining
mid-combat are the game's to decide. Both testbeds and the tutorial happen to use initiative.

### Counted durations: `N per Event`

| Duration | Counts | Example |
|---|---|---|
| `3 per Turn_Ended(owner)` | the event, when its entity field is the owner | Burning: 3 of the goblin's turns, whatever the others do |
| `3 per Round_Ended` | every occurrence of the event | Bless: 3 rounds |
| `2 per Hit(target = owner)` | an event with several entity fields names the one | a ward absorbing two hits |
| `1 per Attack_Roll(attacker = owner)` | a check counts too (it is an event) | an advantage until the next attack |
| none | nothing: until removed | passives, conditions removed by rules |

- **`(owner)`** compares the event's first entity field with the owner; `(field = owner)`
  names the field. Without it, every occurrence counts, whoever it is about.
- **`N`** is an expression of the status's values (`stacks`, `power`, `source.level`...), read
  when it is applied; at least 1.
- **After the others:** a duration counts after the event's other listeners, so a burning
  status's damage on its last turn still lands before it ends. A cancelled event does not
  count. A status applied by a listener of the event does not count that occurrence.
- **Stacking:** `.Refresh` and `.Stack` restore the count, `.Extend` adds to it.
- **When `1 per Turn_Ended(owner)` ends:** applied on someone else's turn, it lasts until the
  end of the owner's next turn; applied during the owner's own turn, it ends at the end of that
  turn. Counting `Turn_Started` instead makes the last turn free of the effect.
- **Expiry** ends the status like any removal: `Status_Removed`, its grants gone.
- **Only what happens counts:** when the game emits no turns (exploration, a cutscene), nothing
  counting turns counts down.

### Clocks: `N of Clock` and `every`

```odin
Game_Time :: clock

Stunned :: status { duration = 1.5 of Game_Time }

// 6 seconds of embers, 1d4 fire each second: at 1, 2, ... 6.
Smouldering :: status {
    duration = 6 of Game_Time
    every 1 of Game_Time {
        deal_typed_damage(owner, source, roll(1d4), damage.fire)
    }
}
```

- **A clock** is time the game advances, in its own unit (seconds, ticks): `advance_clock(sys,
  clock, dt)` each frame or each fixed step. Clocks start at 0. Several may coexist (game time,
  unscaled time, a slowed bubble); each timed status names one.
- **`N of Clock`** ends the status when that much time has passed on the clock since it was
  applied. `.Refresh` restarts it from now, `.Extend` adds `N`.
- **`every P of Clock { ... }`** runs its body each time `P` has passed since the status was
  applied, for as long as it lasts. It has a listener's names (`owner`, `source`, `stacks`,
  `end_self()`); `P` is read when it is applied and after each run. A period of 0 or less does
  nothing.
- **`every P of Clock when [condition] { ... }`** runs the body only when the condition holds
  (any Bool: `&&`, `||`, `!`, `has_tag(owner, state.wet)`...); the period goes on either way, so
  the next run is still one period later:

  ```odin
  Embers :: status {
      every 1 of Game_Time when [$hp > 0 && !has_tag(owner, state.wet)] {
          modify($hp, -2)
      }
  }
  ```
- **At the same time,** `every` blocks run before the expiry: a 6 second burn ticking each second
  ticks 6 times.
- **Long steps:** everything due in one step runs in time order, each at its own time, so one
  step of 10 and ten steps of 1 give the same world. Time is a fixed-point number (steps of
  1/65,536): binary fractions (1/2, 1/64) are exact, and a fixed timestep replays exactly.

### Listener order

Listeners of one event and one priority run in ascending **order key** (`set_order`, set by the
game, saved with the entity), then in the order their statuses were applied. The game sets the keys from whatever order it
uses (with initiative, the faster creature's Counterspell answers first).

Keys left unset are all 0: the order is then application order. That is deterministic, but it
can surprise designers: whose Counterspell cancels the spell, or whose aura applies first, then
depends on who received their status first. A rule set where it matters should either use
priorities or have the game set the keys.

The game's side: *Time* in `api-reference.md`, and the turn loop in the integration guide.

## Events and listeners

How rules react to each other without being edited. An event is something that happens (damage
dealt, a turn starting). Listeners on statuses hear it, and may change it before it lands
(resistance halves the damage) or respond afterwards (a thorns aura hits back).

### What events are for

Without events, `deal_damage` would have to know every rule that touches damage: check for fire
resistance, for Parry, for a shield spell, for concentration, and change every time a rule is
added. With an event, `deal_damage` only says "damage is about to land, here are the facts", and
each of those rules is a listener on its own status that steps in when it applies. Adding a new
resistance is adding a passive; nothing else changes.

An event is a **named moment with its facts** (who, what kind, how much). Rule sets declare
their own (`Damaged`, `Healed`, `Downed`, `Short_Rest`); the library raises its own lifecycle
events (turns, statuses, resources, abilities: see *Lifecycle events*).

### Declaring and emitting events

```odin
Damaged :: event(target: Entity, kind: Tag) [amount]   // [ ]: before-listeners may change it

deal_typed_damage :: effect(target: Entity, amount: Number, kind: Tag) {
    emit Damaged(target, kind) [max(amount - target.armor / 5, 1)] {
        modify(target.hp, -ev.amount)       // the amount after the before-listeners
    }
}
```
- **Fields:** `(given) [adjustable]`.
  - Parentheses hold the values the emitter gives; brackets hold the ones before-listeners may
    change.
  - Each is `name` or `name: Type`. Types are Number (the default), Entity, Bool, Tag, Status,
    Resource and Ability, and line breaks are allowed inside.
  - At most 24 fields. Every event also has `cancelled`. An event with no fields is just
    `Noise :: event`.
- **`emit Event(given) [adjustable] { body }`** (effects only). The call has the shape of the
  declaration, so it is clear what listeners may change: `emit Damaged(target, kind) [amount]`.
  In each list, values are in field order or named, with positional ones first:
  `emit Damaged(target, kind = damage.fire) [amount = 3]`. Every field must be given exactly
  once, in its own list. Then:
  1. the before-listeners run, and may change the adjustable fields or set `ev.cancelled`
  2. unless cancelled, the body runs, reading the final payload as `ev.<field>`
  3. unless cancelled, the after-listeners run

  The body is optional. `return` is not allowed in it, since the after-listeners must run; use
  `if`. Inside a body, a nested `emit` has its own `ev`.
- **Why the body belongs to each emit:** it is the change itself, between the two phases.
  - One event serves every source: every kind of damage emits `Damaged`, so resistances, Parry
    and thorns are each written once. Each emitter still decides what landing means: hp for a
    weapon, a temporary-hp pool first for another effect.
  - A cancelled event skips its body, with nothing to check by hand.
  - After-listeners see the world after the change ("after damage, if hp is 0, fall prone").
- The game can emit events too, e.g. a trap being sprung (*Effects and events* in `api-reference.md`).

### Designing an event

- **Given or adjustable?** Facts that no rule should change go in parentheses: who is hit, the
  kind of damage. What other rules may change goes in brackets: the amount, a chance, a range.
  Keep the brackets short: every adjustable field is one more thing listeners may disagree on
  (see *Priority*).
- **Include who caused it.** A field for the source (`attacker: Entity`) costs nothing and is
  what responses need: thorns hit back at `ev.attacker`, a "when an ally is hurt by an enemy"
  rule reads it.
- **One event per kind of moment, not per source.** Fire Bolt and a fall both emit `Damaged`;
  the difference is in the fields (`kind`), so every damage rule hears both.
- **Notifications are events too.** An event with no adjustable field and no body just tells
  listeners something happened. A before-listener can still cancel it, which skips its body and
  its after-listeners.

```odin
Damaged :: event(target: Entity, attacker: Entity, kind: Tag) [amount]
Downed  :: event(target: Entity)

deal_damage :: effect(target: Entity, attacker: Entity, amount: Number, kind: Tag) {
    emit Damaged(target, attacker, kind) [amount] {
        modify(target.hp, -ev.amount)
        if target.hp == 0 {
            emit Downed(target) {                    // a nested emit: its own ev
                apply_status(target, Unconscious)
            }
        }
    }
}

Thorns :: passive {
    on after Damaged when [ev.target == owner && ev.kind == damage.physical] {
        deal_damage(ev.attacker, owner, 2, damage.piercing)   // not physical: two Thorns do not loop
    }
}

// Death Ward: the first time its owner would go down, it stays at 1 hp instead.
Death_Ward :: status {
    on before Downed when [ev.target == owner] {
        set($hp, 1)
        ev.cancelled = true                          // no Unconscious, no after-listeners
        end_self()
    }
}
```

### When listeners hear it

- **Your events** are dispatched at the `emit`, on the spot: before-listeners, body,
  after-listeners, then the statement after the `emit` runs.
- **Lifecycle events** (a status applied, a resource changed, an entity spawned) are delivered
  just after the statement or call that caused them has finished, in the order they happened. So
  a listener on `Resource_Changed` runs after the `modify` that caused it, never in the middle of
  it, and can change anything safely.
- **Cancelling:** only your own events and `Ability_Used` can be cancelled; other lifecycle
  events report what already happened.

### Listeners

A listener is a rule attached to a status: while the status lasts, the listener runs whenever
its event happens. Its **owner** is the entity holding the status. That is how statuses do
things beyond modifiers: burn at turn start, halve fire damage, end concentration when hit,
strike back. Rules that react to each other meet only through events, never by naming each
other: Fire Resistance does not know about Fire Bolt, it listens to `Damaged`.

#### One event, several listeners

A fire bolt deals 12 fire damage to a wizard who is concentrating, resistant to fire and
raging:

```odin
emit Damaged(target, damage.fire) [12] { modify(target.hp, -ev.amount) }
```

| Step | Who | What happens |
|---|---|---|
| before, priority -10 | Fire_Resistance | `ev.amount` 12 → 6 |
| body | the emit | hp -6 |
| after | Concentrating | rolls a concentration save against 10 |
| after | Rage | gains 1 rage: `modify($rage, 1)` |

The log records each change with its source (`Damaged.amount 12 -> 6 (Fire_Resistance)`), so the
game can show why the wizard lost 6.

#### Before or after

- **`before`** listeners run while the event can still change: they adjust its adjustable
  fields or cancel it. Resistances, shields, damage reduction, counterspells (`ev.cancelled =
  true`).
- **`after`** listeners (the default) run once it has happened, and react: concentration
  checks, thorns, "when an ally falls", counting hits. They see the world after the change, and
  cannot change the event any more.
- **`decided`** exists for checks only: the outcome is known but can still be changed (Lucky,
  Bardic Inspiration, Shield). See *Checks*.

#### Who it listens for: `when [...]`

Without a filter, a listener hears the event for **every** entity in the world: right for an
aura, wrong for a resistance. The filter, in brackets, says which events concern it:

```odin
on before Damaged when [ev.target == owner] { ... }                              // damage to me
on after Damaged when [has_tag(ev.target, faction.party) && ev.target != owner] { ... }   // to my allies
on after Ability_Used when [ev.caster != owner && has_tag(ev.ability, spell)] { ... }     // spells by others
```

A listener whose filter is false does nothing (and is not logged).

#### Priority: who goes first

Before-listeners that change the same field must agree on an order: reducing damage by 3 and
then halving it is not halving and then reducing by 3. The priority follows the event name,
lower first:

```odin
Parry           :: passive { on before Damaged[-20] when [ev.target == owner] { ev.amount -= 3 } }
Fire_Resistance :: passive { on before Damaged[-10] when [ev.target == owner && ev.kind == damage.fire] { ev.amount = floor(ev.amount / 2) } }
```

12 damage: Parry first, 9, then halved, 4. Listeners of the same priority run in the owners'
order keys (*Listener order*), then in the order they were granted.

#### Rules

```odin
Fire_Resistance :: passive {
    on before Damaged[-10] when [ev.target == owner && ev.kind == damage.fire] {
        ev.amount = floor(ev.amount / 2)
    }
}

Concentrating :: status {
    on after Damaged when [ev.target == owner && ev.amount > 0] {
        if $hp == 0 || roll(d20) + $con_mod < max(10, floor(ev.amount / 2)) {
            end_self()
        }
    }
}
```
- **Form:** `on before Event[priority] when [condition] { body }` inside a status or passive.
  `before` / `after` (default `after`), `[priority]` and `when [...]` are optional. The priority
  follows the event name directly (`Damaged[-10]`). The condition goes in brackets and may span
  lines inside them.
- **Available names:** `owner`, `source` and `stacks` as in the status, and `ev.<field>`.
- **Changing the event:** before-listeners may assign the adjustable fields and `ev.cancelled`. A
  cancelled event skips the remaining before-listeners, the emit body and the after-listeners.
  Lifecycle events cannot be cancelled.
- **`end_self()`** ends the status instance that granted the listener; `remove_status` would end
  every instance of the status.
- **Order:**
  1. by priority, lower first (a whole number from -1000 to 1000, default 0)
  2. then by the owners' order keys (`set_order`; 0 when unset, see *Time*)
  3. then in the order the listeners were granted

  A listener only hears events raised after it was granted (not the one being dispatched, nor its
  own status's `Status_Applied`). A listener whose status ended, or whose owner is being
  destroyed, is skipped.
- **Subject listeners:** a `when [...]` condition containing `ev.<entity field> == owner` at the
  top level (alone or joined with `&&`) lets dispatch find the listener through that entity, so its
  cost does not grow with the number of entities in the world. Any other filter works too, but
  it is evaluated for every listener on the event.
- **Hook:** `on source_lost { }` is a listener on Source_Lost, for its own instance only.

### Lifecycle events

Declared by the library in module `arbiter` and visible in every module. Their names are reserved.

| Event | Fields | When |
|---|---|---|
| `Status_Applied` | `target`, `status`, `source` | a new instance (not a refresh or stack) |
| `Status_Removed` | `target`, `status`, `source` | removed, replaced or expired (not when its owner is destroyed) |
| `Entity_Spawned` | `entity` | once the entity is complete, including template statuses |
| `Entity_Destroyed` | `entity` | before anything is removed |
| `Resource_Changed` | `entity`, `resource`, `old`, `new` | any change of a resource's value |
| `Ability_Used` | `caster`, `ability`, `target`, `targets` (count) | an ability is used, after its costs are paid; the one lifecycle event that can be cancelled |
| `Source_Lost` | `target`, `status`, `source` | the entity that applied a status is destroyed or unloaded; once per instance still running |

Status, resource, spawn and destroy events are delivered once the instruction or API call that
caused them has finished, in the order they happened. A listener only hears events raised after
it was granted, so a status does not hear its own `Status_Applied`, and an entity's template
passives do not hear its `Entity_Spawned`. Attributes have no change event: they are computed
when read.

```odin
Counts_Hits :: passive {
    on Resource_Changed when [ev.entity == owner && ev.resource == hp && ev.new < ev.old] {
        modify($momentum, 1)
    }
}
```

## Checks

Every uncertain decision is a check: an attack roll, a saving throw, a percentage shot, a table
roll. A check computes its results and picks a named outcome (`#Hit`, `#Miss`). Statuses can
adjust it while it happens (advantage, Bless, a lucky reroll), and every step is recorded, so
the game can show where a result came from.

Dice are one way to decide; a check can also draw a percentage, pick from a table, or just
compare numbers.

**Why not just `roll(d20)` in an effect?** A roll inside an effect is invisible to the rest of the
rules. A check is an event: other rules can step in while it happens (Bless adds to it, Flanking
gives advantage, Lucky rerolls it, Shield raises the armor it is compared to), every step is in
the log for tooltips, and previews can compute the exact chance of each outcome. A check only
**decides**: it changes nothing in the world. The code that ran it does what the outcome means
(deal damage on `#Hit`, half on `#Failure`...), so one `Attack_Roll` serves every attack.

```odin
Attack_Roll :: check<attacker, defender>(base_bonus) [advantage, disadvantage, bonus] -> (natural, total, margin) {
    natural := advantage > 0 && disadvantage == 0 ? max(d20, d20) :
               disadvantage > 0 && advantage == 0 ? min(d20, d20) : d20
    total   := natural + base_bonus + bonus
    margin  := total - defender.armor
    #Crit   [natural == Crit_Threshold]
    #Fumble [natural == 1]
    #Hit    [margin >= 0]
    #Miss
}

Shot :: check<shooter, target>(aim) [chance] -> (p) {        // a percentage
    p := clamp(aim - target.defense + chance, 0, 100)
    #Hit [chance(p / 100)]
    #Miss
}

Dex_Save :: check<saver>(dc) [bonus] -> (total) {             // no opponent
    total := d20 + saver.dex_mod + bonus
    #Success [total >= dc]
    #Failure
}
```
### Writing a check

- **The header says everything the check uses and gives back:**

| Part | Means |
|---|---|
| `<attacker, defender>` | who is involved, named by the check. `<a, b?>`: the caller may leave the opponent out. `<a>`: there is none. |
| `(base_bonus)` | values the caller gives, in order |
| `[advantage, ...]` | values listeners adjust; 0 at the start of every check, unless the caller gives a starting value |
| `-> (natural, total, margin)` | its results: locals of the body that the caller and listeners can read |

  Types default to Number, with `name: Type` otherwise. Each part can be left out when a check
  has none: `Loot :: check<opener> { ... }`.
- **The body** is statements: locals, conditions, loops, dice. It reads the header's names
  (and `$x` for `<actor>.x`) and the world, may draw randomness, changes nothing, and does not
  `return`. It ends with its outcome lines, `#Name [condition]`, tried in order: the first true
  one wins, and the last has no condition. A caller handles the outcomes it cares about and
  ignores the others.
### Using a check

In effects, `resolve` and listeners. The participants are always written:

```odin
Attack_Roll<caster, target>(Attack_Bonus) {     // an outcome block
#Crit:
    deal_damage(target, roll(2d8) + Strength_Bonus)
#Hit, #Graze:
    deal_damage(target, roll(1d8) + Strength_Bonus)
}

r := Shot<caster, target>(caster.aim)            // r is the outcome; r.p a result
if r == #Hit { deal_damage(target, 3 + r.p / 20) }
Attack_Roll<caster, target>(Attack_Bonus) [advantage = 1] { ... }   // starting values, as for an emit
Dex_Save<t>(14) { #Failure: deal_damage(t, 8) }
```
- **Outcome blocks** run the branch of the outcome that came out; outcomes without a branch do
  nothing (`#Fumble` above). `#Hit, #Graze:` shares a branch.
- **Bound to a local**, a check gives its outcome, and its results as fields: `r.p`.
- Outcomes are written `#Name`, distinct from enum fields (`.Fractional`). They are typed per
  check: `#Crit` is checked against the check it meets, and outcomes of two different checks
  cannot be compared. A `switch r { case #Crit: ... }` works too.

### Who writes what

| Values | Written by | Example |
|---|---|---|
| participants `<attacker, defender>` | the caller | `Attack_Roll<caster, target>` |
| given `(base_bonus)` | the caller | the attacker's proficiency |
| adjustable `[advantage, bonus]` | listeners, starting from 0 or the caller's starting value | Flanking: `ev.advantage += 1` |
| results `-> (natural, total, margin)` | the body | `margin := total - defender.armor` |
| `outcome` | the body's outcome lines, or a decided-listener forcing one | `#Hit` |

### A check, step by step

A fighter attacks a goblin with armor 16, flanking it, with a Bardic Inspiration die to spend:

```odin
Attack_Roll<fighter, goblin>(5) { #Hit: ... }
```

1. **Before:** listeners adjust the adjustable values. Flanking: `advantage` 0 → 1.
2. **The body runs:** advantage, so two d20, 4 and 10: `natural` 10, `total` 10 + 5 + 0 = 15,
   `margin` 15 - 16 = -1. The outcome lines are tried in order: not a crit, not a fumble, the
   margin is below 0, so `#Miss`.
3. **Decided:** listeners see the outcome and may change it. Bardic Inspiration sees a miss and
   adds `ev.bonus += roll(1d6)`, a 4. Because an adjustable value changed, the body runs again
   **on the same d20s** (4 and 10, not new ones): `total` 19, `margin` 3, `#Hit`.
4. **After:** listeners react to the final outcome; they can no longer change it.
5. **The caller** runs its `#Hit` branch.

The log keeps it all, and the game can show it as one line:

```
Attack_Roll e1.1 vs e2.1: advantage 0 -> 1 (Flanking), d20 4, d20 10, d6 4, bonus 0 -> 4 (Bardic_Inspiration), natural 10, total 19, margin 3 -> Hit
```

### Phases

A check is also an event named like it. Its fields are its participants (by their names:
`ev.attacker`), the given values, the adjustable ones, the results and `ev.outcome`.

| Phase | Listeners may | Example |
|---|---|---|
| `on before Attack_Roll` | change the adjustable values | Bless `ev.bonus += roll(1d4)`, Flanking `ev.advantage += 1` |
| `on decided Attack_Roll` | see the outcome, and change it (three ways, below) | Bardic Inspiration, Lucky, auto-crit on a paralyzed target |
| `on after Attack_Roll` | read only | a reaction to a miss |

In the decided phase, there are three ways to change a result, and they differ in the dice:
- **Adjust a value** (`ev.bonus += 2`, `ev.armor_bonus += 5`): the body runs again on the **same
  draws**. A bonus can turn a miss into a hit, but the d20 stays what it was. Bardic Inspiration,
  Shield.
- **`retry()`**: the body runs again with **fresh draws**. Lucky. At most once per listener per
  check.
- **Force the outcome** (`ev.outcome = #Crit`): it stays that from then on, whatever the body
  computes. An automatic critical hit against a paralyzed target.

### Randomness and breakdowns

- **Randomness:**
  - `chance(p)` is true with probability p, a Number from 0 to 1 (`chance(35%)`).
  - `pick(w1, ..., wn)` is a weighted choice from 1 to n; zero weights are never picked, and all
    zeros gives 0.
  - Both work anywhere randomness does (formulas too), and replay exactly from the same seed.
- **Breakdowns:** inside a check the log records:
  - each adjustment with its source;
  - each draw (each die, `range`, `chance`, `pick`);
  - each retry and forced outcome;
  - the results and the outcome.

  The game can show one check as a tooltip line:

  ```
  Attack_Roll e1.1 vs e3.1: d4 2, bonus 0 -> 2 (Bless), advantage 0 -> 1 (Flanking), d20 5, d20 5,
  retry (Lucky), d20 2, d20 13, d6 1, bonus 2 -> 3 (Bardic_Inspiration), natural 13, total 18, margin 0 -> Hit
  ```

## Abilities

What entities can do: attacks, spells, actions. An ability says what it targets, what it costs,
when it can be used and what happens when it resolves. The game lists the usable ones for the
player, and the AI chooses among them.

An ability is the **entry point** of a turn's action: the game uses one on behalf of the player
or the AI, and everything else follows from it. Its `resolve` typically runs a check and, by
outcome, calls effects (damage, healing) and applies statuses. Reactions and listeners join in
through the events it raises.

```odin
Fire_Bolt :: ability {
    cost    { action = 1 }
    target  = single(range = 18)
    filter  = target != caster && target.hp > 0
    resolve {
        deal_typed_damage(target, roll(1d10) + $level / 5, damage.fire)
        cue(target, fx.fire.hit)
    }
}

Burning_Hands :: ability {
    cost    { action = 1, spell_slot[1] = 1 }
    target  = Cone(length = 5, angle = 90)  // Cone :: area(length, angle), declared in the content
    filter  = target != caster
    resolve {
        for t in targets {
            deal_typed_damage(t, roll(3d6), damage.fire)
        }
    }
}
```

| Item | Meaning |
|---|---|
| `target` | who or what it targets (descriptors below) |
| `filter` | checked for each target |
| `requires` | checked once |
| `level` | the use's level, e.g. an upcast |
| `cost { }` | resources spent on use |
| `tags { }` | what kind of ability it is (`spell.evocation`) |
| `ai { }` | hints for the game's AI |
| `resolve { }` | what it does |

### An ability use, step by step

The game first **asks** whether an ability can be used (to grey out buttons, to list options
for the AI), then **uses** it:

1. **Checks**, in order; the first that fails is the reason given (`Out_Of_Range`,
   `Not_Enough` and the resource, ...):
   - the caster exists and can act (not dormant);
   - the arguments match the ability's parameters;
   - the number of targets fits the descriptor;
   - each target is in range and in sight (asked of the game);
   - each target passes `filter`;
   - `requires` holds;
   - every cost can be paid.

   Asking stops here and changes nothing.
2. **The costs are paid.**
3. **`Ability_Used` is emitted, before-listeners first.** One may cancel the use (a
   counterspell): the costs stay paid, and nothing else happens.
4. **`resolve` runs**, with `caster`, `target` and `targets` bound.
5. **The after-listeners of `Ability_Used` run** (a reaction to a spell having been cast).

```odin
Fire_Bolt :: ability {
    cost    { action = 1 }                      // checked last, paid first
    tags    { spell.evocation }                 // what counterspells look for
    target  = single(range = 18)                // one entity, within 18, in sight
    filter  = target != caster && target.hp > 0 // not yourself, not the dead
    requires = !has_status(caster, Silenced)    // checked once
    resolve {
        Attack_Roll<caster, target>(Proficiency) {
        #Crit: deal_typed_damage(target, roll(2d10), damage.fire)
        #Hit:  deal_typed_damage(target, roll(1d10), damage.fire)
        }
    }
}
```

**`filter` or `requires`?** `filter` is about each target ("not an ally", "still alive"): for an
area, targets that fail it are left out. `requires` is about the use as a whole ("not
silenced", "in the first round", "at least 2 enemies"): failing it makes the ability unusable.
Neither may change the world or roll dice, so asking always gives the same answer.

### Parameters and levels

An ability can take parameters, given by the game when it uses it, like a spell slot for an
upcast or a number of hits. `level` tells listeners how strong this use is:

```odin
Flurry :: ability(hits: Number) {
    cost     { bonus_action = 1 }
    target   = single(range = 2)
    requires = hits >= 1 && hits <= 3
    level    = hits
    resolve {
        for i in 1 ..= hits {
            deal_damage(target, roll(1d4))
        }
    }
}
```

A counterspell can then read `ev.level` on `Ability_Used`, to decide whether it needs a check.

### Reference

- **Names:**
  - `caster` is the entity using the ability.
  - `target` is its first target (the caster for `self`).
  - `targets` is all of them, a `List` iterated with `for t in targets { }` (`len(targets)`).
  - `$x` is `caster.x`.
  - An ability can take parameters like an effect, `Upcast :: ability(level: Number) { ... }`;
    the game passes them when the ability is used.
  - `place` is the place a `place` or area target was given (0 for the others).
- **`target =`** a descriptor:

| Descriptor | The game passes | Targets |
|---|---|---|
| `self` | nothing | the caster |
| `single(range, measure, sight)` | one entity | it, if in range and in sight |
| `multi(count, range, measure, sight)` | 1 to `count` distinct entities | each, checked like `single` |
| `place(range, measure, sight)` | a place | none: `resolve` gets `place` (a summon, a trap, a teleport through a native) |
| `Cone(length = 6, angle = 60, range, measure, sight, cover)` | a place | the entities the game finds in the area there |

  - **Every value is optional** except `count` and an area's own values. `range` 0 or omitted:
    unlimited. `sight` is true by default.
  - **`range`, `count` and an area's values** are Numbers that may read the caster and the
    ability's parameters (`range = 6 + $level / 5`), not the targets and not dice: they are
    known before the targets are.
  - **`measure`** is a tag passed to the game's distance (`measure = measure.walk`): which
    distance this ability means, when the board has several (*Areas, places and boards*).
  - **`sight`** is `true`, `false` or a tag passed to the game's line of sight
    (`sight = vision.effect`). It is checked from the caster to each target, to the place, or
    to the area's place.
  - **`cover = true`** (areas): each entity inside must also be in sight from the area's place.
  - Areas are taken in spawn order, whatever order the game reports them in, and filtered. An
    empty area is still a valid use. The library never goes over all entities itself: the game
    answers who is inside.
- **`tags { spell.evocation }`** classifies the ability. `has_tag(ability, tag)` is true for
  its tags and every tag above them (`has_tag(ev.ability, spell)`). Abilities' tags never change.
- **`level = expression`** (optional) is evaluated when the ability is used, over the caster and
  the parameters (`level = slot` for an upcast). `Ability_Used` carries it as `ev.level`; 0 when
  absent.
- **`filter = condition`** is checked for each target, with `target` bound. A single or multi
  target that fails it makes the ability unusable; area targets that fail it are left out. For
  a `place` target it is checked once, with `place` bound (`filter = place != place_of(caster)`).
- **`requires = condition`** is checked once.
- **`cost { resource = amount, ... }`:** every resource must have at least that much, and it is
  spent on use. Family members are written `spell_slot[1] = 1`.
- `filter`, `requires` and costs may read the world, but not change it or roll dice: asking
  whether an ability can be used must give the same answer every time, for the UI and AI.
- **Using it:**
  - Asking whether it can be used runs every check and changes nothing.
  - Using it runs the same checks, pays the costs, then emits `Ability_Used`.
  - A before-listener may cancel the use (a counterspell): the costs stay paid and `resolve` does
    not run. Otherwise `resolve` runs, then the after-listeners.
- **Cues:** `cue(entity, name [, value])` sends the game a presentation cue; every use is
  bracketed by `Ability_Started` and `Ability_Finished` (see *Cues*).
- **Using an ability from DSL code** (effects, `resolve`, listeners), with the call form of
  checks: `Rebuke_Strike<owner, ev.caster>()`, `Second_Wind<caster>()`, `Volley<caster, targets>(3)`.
  - The participants are the caster, then the target: an entity for `single`, an entity or a
    list for `multi`, a place for `place` and areas (`here := place_of(caster)`, then
    `Shockwave<caster, here>()`), nothing for `self`.
  - It is a full use: the same checks as when the game uses it, its costs, `Ability_Used`, its own cue
    group. One that cannot be used logs why (`ability failed e2.1 Rebuke_Strike: Out_Of_Range`)
    and does nothing else.
  - Abilities and effects calling each other cannot form a cycle (E0314). Uses that trigger each
    other through listeners count towards the event depth limit (32).
- **`ai { key = value, ... }`** (optional): hints for the game's AI, which the rules never read.
  Values are fixed numbers or tags: `ai { role = ai_role.damage, threat = 2 }`. Keys are plain
  names shared by every module. Which keys mean what is agreed with the game's programmers. The
  example AI in the library's tests reads, on statuses, `harmful = 1` or `helpful = 1`, `value`
  (what it is worth, in health) and `damage_per_turn`; an AI previewing an ability sees the
  statuses it would apply and weighs them by these.

### Areas, places and boards

The library knows no geometry. Square grids, grids with height, hexes, triangles, free movement
and rows of slots all work the same way: the content names things, and the game answers.

- **Places** are the game's: a cell, a hex, a slot, a point of free space. In the DSL a `Place`
  is a value that can be compared (`==`, `!=`), passed to effects, events and natives, and
  returned by `place_of(e)` or a native. It has no coordinates and no arithmetic: anything
  geometric is the game's (`@behind(caster, target)`, `@height_of(place)`).
- **Areas** are declared by name, with the names of their values:

	```odin
	Sphere :: area(radius)        // free movement: around a place
	Cone   :: area(length, angle) // from the caster towards a place
	Burst  :: area(radius)        // hexes: every hex within `radius` steps
	Row    :: area                // a formation: the whole rank at a place
	```

  An ability targets one as `target = Cone(length = 6, angle = 60)`. The game receives the area,
  the caster, the place it was given and the values in declaration order, and says which
  entities are inside, with the geometry of its board (which cells a cone covers on hexes, which
  slots are behind a front line...). The values are numbers; `range`, `measure`, `sight`,
  `cover` and `count` are the target's own and cannot be area values.
- **Measures** are tags the game understands: `measure :: tag { steps, walk, reach }`. A grid
  with height might measure `walk` as steps plus climbing and `reach` as the larger of steps and
  height; a hex board has one distance. `single(range = 2, measure = measure.reach)`,
  `distance(a, b, measure.walk)`. Without a measure, the game's default.
- **Sight kinds** are tags too (`vision { effect, normal }`): glass blocks effects but not
  sight, magical darkness the other way round. What a character can see because of its statuses
  (Blinded, Darkvision) stays in `requires` and `filter`: the game answers geometry only.
- **Everything else is a native**: facing, flanking, pushing, paths, height advantage, terrain.

### Abilities on entities

```odin
fighter :: template {
    abilities { Attack, Second_Wind }
}
Haste :: status {
    duration  = 3 per Turn_Ended(owner)
    abilities { Dash }          // granted while it lasts
}
Learn_Spell :: effect(e: Entity) {
    if !has_ability(e, Fire_Bolt) {
        grant_ability(e, Fire_Bolt)
    }
}
```
- An entity has its template's abilities (from spawn), those of its statuses and passives while
  they last, and those granted by effects or by the game. Grants are counted like tags: two
  grants need two revokes, and a status's grant ends with it.
- `grant_ability(e, Ability)` and `revoke_ability(e, Ability)` are effect statements;
  `has_ability(e, Ability)` → Bool works in effects and formulas (not in attribute, resource or
  pipeline expressions).
- The list is what the game shows as the entity's abilities. Using an ability, from the game or
  with `Ability<caster>()`, does not require it.
- **Sides** are content too: `faction :: tag { party, goblins }` on templates, read with
  `has_tag`. The library has no notion of allies or enemies.

## Reactions

Reactions interrupt an ability or check to ask whether to respond, like Shield or Counterspell.
A reaction is a listener that asks first: the player, the AI or an "always" / "never" answer
set in advance decides.

**Reaction or listener?** A listener always runs: Fire Resistance halves fire damage every
time, with no choice and no cost. A reaction is a **choice that costs something**, usually the
one reaction an entity gets per round and often a resource besides (a spell slot). Because it is
scarce, its owner must decide whether this is the moment: spend Shield on this hit, or keep it
for the ogre? That decision is what `react` adds to a listener.

```odin
// 5e's Shield: when an attack would hit, +5 armor against it (the same d20, replayed).
Shield :: passive {
    react decided Attack_Roll when [ev.defender == owner && ev.outcome == #Hit] {
        cost { reaction = 1, spell_slot[1] = 1 }
        ev.armor_bonus += 5
    }
}

// 5e's Counterspell: whatever the spell targets, if the caster is in sight within 18 meters.
Counterspell :: passive {
    react before Ability_Used when [ev.caster != owner && has_tag(ev.ability, spell) &&
                                    distance(owner, ev.caster) <= 18 && sees(owner, ev.caster)] {
        cost { reaction = 1, spell_slot[3] = 1 }
        if ev.level > 3 {
            Ability_Check<owner>(10 + ev.level) {
            #Failure:
                return
            }
        }
        ev.cancelled = true
    }
}
```
### A reaction, step by step

A wizard casts Fire Bolt at a goblin shaman who has Counterspell, a reaction left and a level 3
slot:

1. **The window opens:** using the ability emits `Ability_Used`. Its before phase is where
   Counterspell listens.
2. **The filter:** the caster is not the shaman, the ability is a spell, the wizard is within 18
   and in sight: it matches.
3. **The costs:** the shaman has `reaction` 1 and `spell_slot[3]` 1, so it can be asked (an owner
   who cannot pay is never asked).
4. **The question:** the shaman's answer comes from a standing answer, the game's AI, or the
   player (*who decides*, below). Everything waits for it.
5. **Yes:** the costs are paid, and the body runs: Fire Bolt is level 0, so no check is needed,
   and `ev.cancelled = true`. Fire Bolt does not resolve; the wizard's action stays spent. The log
   reads `reaction accepted e2.1 testbed_d20::Counterspell`.
6. **No:** as if the shaman had no Counterspell; Fire Bolt resolves.

Shield works the same way in a check's decided phase: the attack totals 18 against armor 16, a
hit; the defender is asked; on a yes, `armor_bonus` +5 makes the same d20 a miss by 3.

### Where reactions fit

The phase a reaction listens to is its **window**, and it decides what the reaction can do:

| Window | What it can do | Examples |
|---|---|---|
| `react before Ability_Used` | stop the ability before it happens (`ev.cancelled = true`) | Counterspell |
| `react before Damaged` (an event of yours) | change what is about to land | Deflect Missiles, Uncanny Dodge (halve the damage) |
| `react decided Attack_Roll` (any check) | change an outcome, on the same dice | Shield (+5 armor), Cutting Words (−d6 to the roll) |
| `react after Ability_Used`, `react after Damaged` | respond to what happened | Hellish Rebuke, a riposte, an opportunity attack |

```odin
// 5e's Hellish Rebuke: when someone uses an ability on the warlock, fire back at them. It uses
// an ability, which the attacker may counterspell: a reaction to a reaction.
Hellish_Rebuke :: passive {
    react after Ability_Used when [ev.target == owner && ev.caster != owner] {
        cost { reaction = 1, spell_slot[1] = 1 }
        Rebuke_Strike<owner, ev.caster>()
    }
}
```

The once-per-round limit is not built in: it is the `reaction` resource in the cost, refilled
by a passive at turn start (`set($reaction, 1)`, see *Resources*). A rule set without reactions
per round uses other costs, or none.

### Rules

- **A reaction is a listener that asks first:** `react` instead of `on`, in any phase of any
  event, including a check's `decided` phase. Everything about listeners applies (filters,
  priorities, order, what each phase may change).
- **`cost { resource = amount }`**, the first line of the body (optional). Amounts are Numbers in
  the listener's scope, never random. A reaction whose owner cannot pay is not asked.
- **When the filter matches and the costs can be paid, the owner decides**, through the first of:
  1. an "always" or "never" answer the game set in advance for that entity: one set just for this
     reaction, otherwise the entity's default answer for all its reactions;
  2. the game's own decision code (typically the AI), answered at once;
  3. the player: the game shows the prompt, and everything waits for the answer;
  4. otherwise no.

  A yes pays the costs and runs the body. A no is as if the filter had not matched. Both are
  logged: `reaction accepted e3.1 testbed_d20::Counterspell`.
- **The prompt** shows who may react, with what (the status or passive, whose name is the
  prompt), to which event, and for what cost.
- **Order:** the candidates of one event phase are asked one at a time, in dispatch order. An
  earlier yes can change what later ones see (a cancelled event stops the remaining
  before-listeners).
- **Reactions to reactions** work: a reaction may use an ability, which other reactions can
  answer (Hellish Rebuke, then a Counterspell against it).
- **In previews** (the AI weighing an option), nobody is asked: a standing answer decides, or the
  preview assumes no.

The game's side, including waiting for the player: *Reactions and decisions* in `api-reference.md`.

## Cues

Cues tell the game what to show and play: a hit flash, a fire loop, a damage number. They never
affect the rules, so presentation can change without touching them. Nothing in the rules reacts
to cues, and they do not appear in the combat log.

The rules say **what happened** ("a fire hit landed on the goblin", "the goblin is burning");
the game decides **how it looks**: which animation, which sound, which particle effect, how long
to wait. A cue is a name and an entity, sometimes a value; the game maps names to its assets.

### What the game receives

A wizard's Fire Bolt hits a goblin for 7 and sets it on fire:

| # | Cue | At | Says |
|---|---|---|---|
| 1 | `Ability_Started` | the wizard | Fire Bolt begins, at the goblin: play the cast |
| 2 | `Custom fx.fire.hit` | the goblin | `cue(target, fx.fire.hit)` in `resolve`: the impact |
| 3 | `Custom fx.damage 7` | the goblin | from the damage effect: a damage number |
| 4 | `Status_Started fx.fire.loop` | the goblin | Burning was applied: start the flames |
| 5 | `Ability_Finished` | the wizard | the use is over |

Cues 1 to 5 share one use id, so the game can sequence them: cast animation, then the
projectile, then the impact and the number, then hand control back. Three turns later,
`Status_Stopped fx.fire.loop` for the same Burning instance stops the flames. Had the shaman
counterspelled, the game would have received `Ability_Started` and then `Ability_Cancelled`.

### Where to put cues

- **Next to the change they show.** A damage number belongs in the damage effect, where the
  final amount is known, not in every ability that deals damage: every source of damage then
  shows it, with the amount after resistances.
- **In `resolve` for what is specific to an ability:** its impact, its projectile.
- **On the status for what lasts** (`cue = fx.fire.loop`): the game gets a start and a stop,
  paired, whatever ends the status.
- **Name them by what they show**, in a hierarchy (`fx.fire.hit`, `fx.fire.loop`, `fx.heal`), so
  the game can organize its assets the same way.

```odin
fx :: cue {
    damage, heal
    fire { cast, hit, loop }
}

emit Damaged(target, kind) [amount] {
    modify(target.hp, -ev.amount)
    cue(target, fx.damage, ev.amount)      // damage numbers: the amount that landed
}

Burning :: status {
    duration = 3 per Turn_Ended(owner)
    cue      = fx.fire.loop                // flames from application to removal
}
```
### Rules

- **Cue names** are declared like tags, `fx :: cue { fire { cast, hit } }`, which names `fx`,
  `fx.fire`, `fx.fire.cast` and `fx.fire.hit`. They are not tags: they have their own table
  (up to 65,534 names), cost nothing per entity, and cannot be mixed with tags. The game finds them by full name,
  `module::fx.fire.hit`, and can check at startup that every cue has an asset.
- **`cue(entity, name)`, `cue(entity, name, value)`** (effects, listeners, `resolve`): a Custom cue
  at that entity. Its `source` is filled in: the caster while an ability is being used, the owner
  inside a status's listener.
- **Ability uses are bracketed:**
  - `Ability_Started` comes after the costs are paid, with the caster, the first target, the
    target count and the point.
  - `Ability_Finished` comes after resolve and the after-listeners, or `Ability_Cancelled` if a
    listener cancelled the use.
  - Every cue raised in between, including from listeners and status cues, carries the same
    `use` id, so the game can sequence the cast, the projectile, the impacts and the end.
- **Statuses with `cue = name`** raise `Status_Started` when an instance is applied and
  `Status_Stopped` when it ends for any reason, including its owner being destroyed. Both carry
  the instance in `status`, to pair them.
- **Overflow:** 4,096 cues wait for the game to read them. If it falls behind, the oldest are
  dropped.

The game's side: *Cues* in `api-reference.md`.

## Native procedures

For what the language cannot express, or what only the game knows (flanking, cover), the game's
programmers can provide procedures that rules call as `@name(...)`. A native is a piece of the
rules written in the game's code instead of in the DSL: the designer writes the call, a
programmer writes what it does.

```odin
Wild_Surge :: ability {
    cost    { bonus_action = 1 }
    target  = self
    resolve { @wild_surge(caster, roll(1d100)) }
}
Ambush :: ability {
    target  = single(range = 2)
    filter  = @is_flanked(target)          // a pure native
    resolve { deal_damage(target, roll(2d6)) }
}
```

### When to use one

- **What only the game knows:** flanking, cover, high ground, terrain, whether a door is open,
  what is in an inventory, a story flag. The library stores no positions or level geometry;
  `distance` and `sees` cover the common cases, natives the rest.
- **What would be awkward in the DSL:** a rule with many steps over game data, a table the game
  already has, a calculation the programmers have written anyway.

And when not to:
- **Anything the DSL can say.** A damage formula, a condition on attributes, a branch on tags:
  keep it in the DSL, where designers can read and change it, reload it, and mods can override
  it. A native is not faster for rules arithmetic (a call costs about as much as a few DSL
  operations).
- **To change the game's own world** (spawn a model, move a camera, play a sound): that is what
  cues and the game's code are for. A native may change the **rules' world** (attributes,
  statuses, resources) through the library, like a DSL statement.

### Pure or not

Programmers mark each native as **pure** or not, and that decides where it may be called:

| Kind | What it may do | Where |
|---|---|---|
| pure | read only: the library's state, and what the game knows | anywhere a condition goes: `filter`, `requires`, costs, `level`, check bodies, status values, and in effects |
| not pure | change the world through the library, and roll dice | effects, `resolve`, listeners and hooks |

`@is_flanked` is pure: it answers a question, so it can decide whether Ambush is usable, and
asking twice gives the same answer. `@wild_surge` is not: it rolls and may polymorph the caster.
Neither kind is allowed in attribute, resource or pipeline expressions, consts or formulas.

### Natives play by the rules

What a native changes goes through the same channels as a DSL statement:
- **Logged and evented:** a status a native applies shows in the combat log and raises
  `Status_Applied` like any other; listeners and reactions hear it.
- **Previews:** in a preview, a native's changes are undone with the rest. Its dice come from the
  library, so a preview of Wild Surge reports the chance of a polymorph exactly (5% for a roll of
  5 or less on 1d100).
- **Budgets:** each call counts against the action's instruction budget (*Limits*).

What the DSL loses is visibility: the log shows what a native changed, not why, and its logic can
only be changed by a programmer.

### The contract with programmers

A native's **name**, **parameters** and **result** are agreed between designer and programmer:
`@is_flanked(target: Entity) -> Bool`, `@wild_surge(caster: Entity, roll: Number)`. The game
registers its natives before loading content, so a call to an unknown name, with the wrong
number of arguments or the wrong types, is an error at load with the file and line, like any
other. Content (and mods) can call the natives the game provides, but never add their own.

### Rules

- `@name(args)` calls the procedure the game provides as `name`.
  Native names never clash with declarations or builtins. An unknown native is E0301; the
  arguments are checked like an effect's (E0303, E0304).
- A native with a result is an expression; any native can be a statement (a result is dropped).
- **Where:** as in *Pure or not*; a native where it is not allowed is E0311.
- Argument types: Entity, Number, Bool, Tag, Status, Ability, Resource, Cue, Dice, a list of
  entities (`targets`), or a string (`"potion_of_healing"`, see *Strings*). A native returns
  any of them except a list or a string.

## Limits

Every rule is guaranteed to finish: there are no unbounded loops or recursion, and everything
has a size limit. Most limits are checked when content loads, and reported with an error code;
a few can only be checked while the game runs.

### When content loads

| Limit | Value | Error |
|---|---|---|
| Expression nesting | 128 levels | E0401 |
| References between declarations, including inlined formulas | 256 levels | E0401 |
| Instructions per compiled formula, after inlining | 32,767 | E0401 |
| Distinct constants in all loaded content | 65,536 | E0402 |
| Consts or formulas | 65,534 of each | E0403 |
| Attributes, resources, tags | 127, 63, 1,023 (game settings) | E0403 |
| Buckets per pipeline | 16 | E0403 |
| Members per resource family | 64 | E0307 |
| Diagnostics reported per load (errors and warnings) | 100, then a final note | — |
| Targets per ability use | 64 | `multi(count)` above it is E0307 |
| Fields per event (checks: actor, opponent, parameters, factors, results, outcome) | 24 | E0403 |
| Options of one `pick` | 64 | E0304 |
| Events | 1,023 | E0403 |
| Costs per reaction | 8 | E0403 |
| Effect call depth | 64 | E0401 |
| Bytes per string literal | 1,024 | E0006 |
| Parameters per effect | 32 | E0403 |
| Parameters + locals per effect or block formula | 200 | E0401 |

### While the game runs

Everything that follows from one thing the game does (one ability use, one `advance` to the
next turn, one effect run) is one **action**, together with every listener, reaction and
ability use it sets off. An action shares these limits:

| Limit | Value |
|---|---|
| Instructions: each step of DSL code, loop iteration, call and rolled die | 1,000,000 |

Values known when content loads are computed then (constants, arithmetic on them, branches whose
condition is known), with exactly the results the code would give when it runs; so a step that
was folded does not count against the instruction budget, and a later version of the compiler
may count fewer instructions for the same content. The budget is a safety limit, not a rule of
the game: results never depend on how many instructions ran, only on whether the budget ran out.
| Listener runs | 10,000 |
| Events raised from inside listeners, nested | 32 levels |
| Random draws of the checks in progress | 4,096 |

When an action runs out, it stops where it is: what it already changed stays, and the log says
`action aborted: budget ... exceeded`. Development builds stop with an error instead, so it is
found early. Two passives answering each other's events forever (thorns against thorns) end
this way.

Per entity:

| Limit | Value |
|---|---|
| Different abilities it has | 32 |
| Reactions with an "always" or "never" answer set just for them (the entity's default answer for all its reactions doesn't count) | 8 |

The game's programmers can raise any of these (`ARBITER_INSTRUCTION_BUDGET`, `ARBITER_MAX_LISTENER_CALLS`,
`ARBITER_MAX_EVENT_DEPTH`, `ARBITER_DRAW_TAPE`, `ARBITER_MAX_ENTITY_ABILITIES`, `ARBITER_MAX_POLICIES`).

## Error codes

Every problem found when content loads is reported with its file, line and column, a code from
this table, and often a suggestion. A syntax error stops only the declaration it is in: the
rest is still checked, so one load shows every problem; uses of the broken declaration are not
reported again. Only a missing module, manifest or file, or a module cycle, stops checking.

| Code | Meaning |
|---|---|
| E0001 | unexpected character |
| E0002 | unterminated block comment |
| E0003 | invalid number literal (malformed, too many digits, too large) |
| E0004 | invalid dice literal |
| E0005 | unterminated string (a string ends on the line it starts) |
| E0006 | invalid string: an unknown escape, or more than 1,024 bytes |
| E0101 | expected a specific token (e.g. a closing `)`) |
| E0102 | expected an expression |
| E0103 | expected a declaration |
| E0201 | module not found (also a missing dependency) |
| E0202 | module has no `module.writ` manifest |
| E0203 | the manifest declares a different module name |
| E0204 | a file could not be read |
| E0205 | name declared twice in a module, or a dependency's name declared without `override` |
| E0301 | unknown name or procedure (with a "did you mean" suggestion, written in full for a dependency's name); a module that is not a dependency; a plain attribute or resource name that two dependencies declare |
| E0302 | a declaration depends on itself; a module depends on itself |
| E0303 | type mismatch (including chained comparisons) |
| E0304 | wrong number of arguments |
| E0305 | `const` is random (rolls dice or uses `range`) |
| E0306 | a builtin used without a call, or a const or formula called like a procedure |
| E0307 | invalid field value (unknown enum value, bucket kind, family index, a target descriptor, ...); an override that changes an interface |
| E0308 | unknown field or template section |
| E0309 | field, bucket, tag or section given twice |
| E0310 | missing required field (an attribute's `pipeline`, a pipeline's `result`) |
| E0311 | name not available here (`self` in a formula, `base` outside a pipeline, ...) |
| E0312 | random value where a stable one is required (attributes, pipelines, resource max, templates) |
| E0313 | a declaration used as something it is not (`pipeline = some_attribute`); an override of another kind; `extend` of a kind that cannot be extended |
| E0314 | effects calling each other in a cycle (recursion) |
| E0315 | assigning a loop variable |
| E0316 | an expression used as a statement without effect (`1 + 2`) |
| E0317 | a block formula path without `return value` |
| E0401 | expression too complex (nesting, inlining, size) |
| E0402 | too many distinct constants |
| E0403 | too many definitions |
| E0404 | content does not fit the definition arena, or the compiler's scratch memory (`load_content`'s `scratch_reserve`, by default `ARBITER_COMPILE_RESERVE`) |
| E0405 | stable id collision between two names (rename one) |
| E0498 | content cannot load now: entities exist (load before spawning, or save, load the content, then load the save), or the game called it from inside the library |
| E0499 | internal compiler error: generated bytecode failed verification (please report) |

### Warnings

Warnings do not stop content from loading. They print as
`warning W0501: ...`.

| Code | Meaning |
|---|---|
| W0501 | A formula returns a dice pool without rolling it. Example: `D20 :: formula d20` returns the pool `1d20`, not a number. Write `roll(d20)` (or `d20 + 0`) to roll, or use `const` to name a pool (`Hit_Die :: const 1d8`). |
| W0502 | Two modules override the same declaration. The one loaded later wins; the warning names both. |

W0501 warns only on a bare dice literal or a name of a dice value. Building a pool with
`dice(n, s)`, or choosing one with `?:`, is taken as intentional.
