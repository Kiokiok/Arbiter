# Arbiter designer guide

This guide teaches Writ, the declarative language Arbiter reads its rules from, by building a
small game, one step at a time.

The game we build is *Skirmish*, a small rule set in the spirit of a tabletop RPG (the kind of
rules a pen-and-paper game book describes). Characters have attributes and health, roll a d20
against a defense to hit, and get one action and one reaction per turn. There are spells that
cost a resource, burning and guarding statuses, armor that softens blows, a dodge, and an order
of turns. Three heroes face a goblin band. Each step introduces one idea, then uses it, and the
last step leaves a complete set of rules that a game can load.

Arbiter is a rules solver, and Writ is declarative: you describe the rules (what a character is
made of, what an action costs and checks, what a status changes, what reacts to what), and
Arbiter works out the consequences whenever the game asks whether something is allowed,
what happens, or what would happen. The game runs the main loop, draws everything and decides
what characters do; it asks the rules the rest.

The guide is written for designers who script. You should be comfortable with variables,
expressions and types, conditions, loops, and calling and writing functions: about the level of
Lua, GDScript, or spreadsheet formulas taken a bit further. You do not need to know Odin, the
language the library and the game are written in.

- **Example #1** builds Skirmish, a simple TTRPG-like set of rules, step by step.
- **Example #2** shows squad tactics, with percentile shots, cover, action points and overwatch, to show that nothing in the library assumes dice against armor.
- **Example #3** builds a real-time game in the souls-like style, where a clock replaces turns.
- **Example #4** shows elemental reactions in a real time game, where statuses combine.
- *The board* then shows how content and the game share the board.

The *Writ reference* (`dsl-reference.md`) has the full rules of each feature; this guide links
to it instead of repeating it. Programmers integrating the library want the *integration guide*.

The finished game is in `content/tutorial/`. Every step below is checked: the files as they
stand after it load without an error.

## Example #1: Skirmish, step by step

### What you write, and what the game does

The rules live in text files that the game loads when it starts. They say what a character is
made of (its numbers, its pools, its labels), what it can do, and what happens when it does.
The game draws, moves and decides, and asks the rules what is allowed and what happens. You
write how much damage a sword does, what a fire bolt costs, how long burning lasts and who goes
first. The game handles where characters stand, what the player clicks, what the AI chooses and
what is shown on screen.

When the game loads your files, they are compiled and checked. A mistake is reported with its
file, line and column, and the game does not start with broken rules. To check files without
starting the game, a programmer can give you `writ_check`:

```
build writ_check content tutorial
```

It prints every problem, or nothing when all is well.

### When the rules rely on the game

Some things the rules use come from the game, and a programmer writes that side (the
*integration guide*). You only need to know what to expect from it:

| The rules use | The game provides | Where in Skirmish |
|---|---|---|
| distance and line of sight (`range = 6`, `sight`) | the answer for any two characters or places, on its own board (squares, hexes, free movement) | step 10 |
| areas (`Blast :: area(radius)`) | who stands inside a given area at a given place; the rules only name the shape and its values | step 14 |
| turns and rounds (`Turn_Started`, `Round_Ended`) | the order of turns (by an initiative roll, by sides, or any other way) and the moment each turn and round starts and ends, as events | steps 9 and 13 |
| initiative (`Initiative :: check<...>`) | rolling it, when the game uses initiative at all, and sorting the characters by it | step 13 |
| time in seconds (`3 of Game_Time`) | moving the clock forward each frame | *Clocks* |
| reactions (`react`) | whether to use one: the player's answer, a setting, or the AI's choice | step 12 |

When the game does not provide something, the rule that needs it does not apply: without a
`Turn_Ended` ever emitted, nothing counting turns counts down; without distance, a ranged ability
cannot be checked. Agree with the programmers on these early.

### Step 1: a module

Content is organised in **modules**: a folder of `.writ` files with a manifest, `module.writ`,
that names it. A game loads one or more modules; a mod is a module that changes another
(*Files and modules* in the Writ reference).

```odin
// tutorial/module.writ
module tutorial
```

That is a complete module: it loads, and does nothing yet. Every other file of the folder is
part of it, in any order.

### Step 2: constants

Everything in a module is a **declaration**: `Name :: kind ...`. The simplest kind is a
**constant**, a number with a name. Naming numbers keeps the rules readable and puts every
tuning value in one place.

```odin
// tutorial/rules.writ
// Tuning values of Skirmish.
Base_Defense :: const 10
Hit_Bonus    :: const 2
```

Numbers are exact (no rounding surprises: `0.1 + 0.2` is `0.3`), and can be fractions. Dice
are values too: `1d6`, `2d8`, `d20` (*Numbers and dice*).

### Step 3: attributes

An **attribute** is a number every character has: strength, speed, defense. Each character
has its own value, and statuses can raise or lower it for a while (a blessing, a curse), so an
attribute has a **base** and a list of **modifiers**.

How the modifiers combine is a **pipeline**: a set of named **buckets** and a `result`
formula. A modifier goes into one bucket; the buckets are folded (`sum` adds them up), and the
result reads `base` and the buckets. Skirmish needs one pipeline, with a single bucket of flat
bonuses:

```odin
// tutorial/world.writ
// Modifiers add up: +2 and -1 make +1.
Stat :: pipeline {
    flat: sum
    result = base + flat
}

might      :: attribute { pipeline = Stat, base = 10, min = 1, max = 20 }
agility    :: attribute { pipeline = Stat, base = 10, min = 1, max = 20 }
max_health :: attribute { pipeline = Stat, base = 10, min = 1 }

// Not set directly: computed from agility, and still raised by modifiers.
defense    :: attribute { pipeline = Stat, derived = Base_Defense + self.agility / 2 }
```

- `base` is the starting value; `min` and `max` bound the result.
- `derived = expression` computes the base from other attributes. `self` is the character the
  value belongs to: a nimble character is harder to hit. When agility changes, defense follows.
- Lowercase names for attributes, resources and tags; capitalised names for the rest. The
  language does not enforce it, but every example does.

Bigger games use several pipelines: percentages, "only the best bonus counts", overrides
(*Pipelines: how modifiers combine*).

### Step 4: resources

A **resource** is a pool a character spends and refills: health, an action per turn, mana,
ammunition. Unlike an attribute it has no modifiers: it is simply its current value, kept
between a `min` (0 by default) and a `max`.

```odin
// tutorial/world.writ
health   :: resource { max = self.max_health }   // follows the attribute
action   :: resource { max = 1 }                 // one action per turn
reaction :: resource { max = 1 }                 // one reaction per round (step 12)
```

A new character starts with every resource full.

### Step 5: tags

A **tag** is a label a character has or not: on fire, knocked down, a goblin. Tags are
hierarchical: `damage.fire` is a kind of `damage`, and asking for `damage` finds both.

```odin
// tutorial/world.writ
side   :: tag { heroes, monsters }      // who is on whose side is content too
state  :: tag { down, burning }
damage :: tag { blunt, fire }
```

The library has no notion of allies, death or damage types: these tags are what Skirmish
means by them, and another game would declare its own.

### Step 6: effects and events

An **effect** is a named piece of rules that changes the world, with parameters, like a
function: deal damage, heal, push. It is where `if`, loops and local values are written.

Damage in Skirmish goes through an **event**. An event is an announcement ("this character is
about to take this much fire damage") that other rules can listen to and change: armor can
lower the amount, a shield can cancel it. The effect `emit`s the event with its values, and the
block after it runs once listeners have had their say, with the final values in `ev`. Listeners
come in step 11; for now the event simply passes through.

A **cue** is a message to the game for presentation: play a hit effect, show the damage
number. The rules never read cues.

```odin
// tutorial/rules.writ
// Presentation cues for the game: effects, sounds, numbers on screen.
fx :: cue { hit, burn }

// Damage about to land. Fields in (...) are fixed; fields in [...] may be changed by listeners.
Damaged :: event(target: Entity, attacker: Entity, kind: Tag) [amount]

deal_damage :: effect(target: Entity, attacker: Entity, amount: Number, kind: Tag) {
    emit Damaged(target, attacker, kind) [amount] {
        modify(target.health, -ev.amount)
        cue(target, fx.hit, ev.amount)
        if target.health == 0 && !has_tag(target, state.down) {
            add_tag(target, state.down)
        }
    }
}
```

- `modify(target.health, -ev.amount)` changes a resource by an amount; health cannot go
  below its `min`.
- `add_tag`, `remove_tag` and `has_tag` work with tags.
- Parameters are typed: `Entity` (a character), `Number`, `Tag`, and a few more (*Types*).

*Effects* and *Events and listeners* in the Writ reference have the details.

### Step 7: checks

A **check** is a roll that decides between outcomes: an attack hits or misses, a save
succeeds or fails. It names its participants (`<attacker, defender>`), takes values in `(...)`,
has **factors** in `[...]` that listeners may adjust (advantage, a bonus), computes its
results, and lists its outcomes in order: the first whose condition holds wins.

```odin
// tutorial/rules.writ
// A d20 against the defender's defense. Advantage rolls twice and keeps the best.
Attack :: check<attacker, defender>(bonus) [advantage] -> (natural, total) {
    natural := advantage > 0 ? max(d20, d20) : d20
    total   := natural + bonus
    #Critical [natural == 20]
    #Hit      [total >= defender.defense]
    #Miss
}
```

- `x := ...` declares a local value. A dice value in arithmetic is rolled: `d20` is a number
  from 1 to 20 here, and `max(d20, d20)` rolls two.
- Outcomes start with `#`. `#Miss` has no condition: it is what is left.
- The combat log records every die, every result and the outcome, so the game can show the
  roll as a breakdown with every term and its source.

This is Skirmish's rule, not the library's: another game writes a percentile check (Example #2),
or a 2d6 one. See *Checks*.

### Step 8: a first ability

An **ability** is something a character can do: attack, cast, drink a potion. It says what it
costs, what it targets, which targets are allowed, and what happens: its `resolve` block.

```odin
// tutorial/abilities.writ
// A melee blow: an action, one adjacent target that is still standing.
Strike :: ability {
    cost    { action = 1 }
    target  = single(range = 1)
    filter  = target != caster && !has_tag(target, state.down)
    resolve {
        Attack<caster, target>(Hit_Bonus + floor($might / 5)) {
        #Critical:
            deal_damage(target, caster, roll(2d6) + 2, damage.blunt)
        #Hit:
            deal_damage(target, caster, roll(1d6) + 2, damage.blunt)
        }
    }
}
```

- `caster` is who uses it, `target` the chosen target; `$might` is short for `caster.might`.
- `cost`: the resources spent. The ability cannot be used without them.
- `target = single(range = 1)`: one character, within 1 of the caster. What "1" means (a
  square, a meter, a hex) is the game's: *The board*.
- `filter` is checked for each target; the game's interface and AI ask before offering the
  ability.
- The check is called with its participants and values, and a branch per outcome. A miss has
  no branch: nothing happens.
- `roll(2d6)` rolls; `floor` rounds down.

See *Abilities*.

### Step 9: statuses and passives

A **status** is something that stays on a character for a while: burning, blessed, guarded.
It can last a number of turns or rounds, carry tags, add modifiers to attributes, and run rules
on events. Inside a status, `owner` is the character that has it and `source` the one that
applied it.

A **passive** is a status that never ends, given by a character's template: how its actions
come back, a natural armor, a special sense.

Turns and rounds are the game's: it decides who acts and when. The rules only need to hear
when a turn starts and ends, and when a round is over, so they declare those moments as events
(step 6) that the game emits:

```odin
// tutorial/rules.writ
// Time: the game runs the turns and tells the rules when they start and end.
Turn_Started :: event(entity: Entity)
Turn_Ended   :: event(entity: Entity)
Round_Ended  :: event()
```

Statuses listen to them, and count them:

```odin
// tutorial/statuses.writ
// Every character's action and reaction come back at the start of its turn.
Action_Economy :: passive {
    on after Turn_Started when [ev.entity == owner] {
        set($action, 1)
        set($reaction, 1)
    }
}

// Fire damage at the start of each of the owner's turns, for two turns.
Burning :: status {
    duration = 2 per Turn_Ended(owner)
    cue      = fx.burn
    tags { state.burning }
    on after Turn_Started when [ev.entity == owner] {
        deal_damage(owner, source, 2, damage.fire)
    }
}

// Harder to hit until the end of the next round.
Guarded :: status {
    duration = 2 per Round_Ended
    modifiers { defense.flat = 2 }
}
```

- `on after Turn_Started when [ev.entity == owner] { ... }` runs at the start of each of the
  owner's turns: the event happens for everyone's turns, and the condition keeps the owner's.
- `set($action, 1)` sets a resource; in a status, `$action` is the owner's.
- `duration = 2 per Turn_Ended(owner)` counts the ends of the owner's turns; `2 per
  Round_Ended` counts rounds (*Counted durations*). A real-time game counts seconds instead,
  `duration = 3 of Game_Time` (*Clocks*).
- `modifiers { defense.flat = 2 }` puts +2 in the `flat` bucket of defense while the status
  lasts: the pipeline of step 3 does the rest.
- `cue = fx.burn` tells the game when the status starts and stops, for a looping effect.
- Applying a status again refreshes it by default; it can also stack, extend or keep the
  strongest (*Applying again: stacking*).

### Step 10: range, sight and applying statuses

Two more abilities. A spell that reaches far and can set the target on fire, and a defensive
stance on oneself.

```odin
// tutorial/abilities.writ
// A bolt of fire on a target in sight, up to 6 away. A critical sets it burning.
Firebolt :: ability {
    cost    { action = 1 }
    target  = single(range = 6)
    filter  = target != caster && !has_tag(target, state.down)
    resolve {
        Attack<caster, target>(Hit_Bonus) {
        #Critical:
            deal_damage(target, caster, roll(2d6), damage.fire)
            apply_status(target, Burning, caster)
        #Hit:
            deal_damage(target, caster, roll(1d6), damage.fire)
        }
    }
}

// Raise your guard: harder to hit for a while.
Guard :: ability {
    cost    { action = 1 }
    target  = self
    resolve {
        apply_status(caster, Guarded, caster)
    }
}
```

- Ranged targets need line of sight by default: the game answers whether the caster sees the
  target (*The board*).
- `apply_status(who, Status, source)`: the source is who `source` is inside the status (the
  burner, for the damage of step 9).
- `target = self`: no choice to make, the caster is the target.

### Step 11: listeners

A **listener** is a rule that runs when an event happens. Statuses and passives carry them:
`on before Damaged` runs before the damage lands and may change it, `on after Damaged` runs
after, with the damage that landed. `when [...]` says which events it cares about; `ev` is the
event's values.

```odin
// tutorial/statuses.writ
// Thick hide: one less blunt damage from every blow.
Thick_Hide :: passive {
    on before Damaged when [ev.target == owner && ev.kind == damage.blunt] {
        ev.amount = max(ev.amount - 1, 0)
    }
}
```

- Only the fields in `[...]` can be changed (`amount`), and only before.
- Several listeners on one event run in a fixed order: by priority, then by turn order, then by
  when they were applied. `on before Damaged[-10]` runs earlier (*Listeners*).
- A listener's changes are logged with their source, so the game can show why 5 damage became 4.

### Step 12: reactions

A **reaction** is a listener whose owner chooses whether to use it: the game asks the player
(or the AI) at that moment, and the rules wait for the answer. It has a cost, paid if the
owner accepts.

```odin
// tutorial/statuses.writ
// Dodge: when about to be hurt, spend the reaction to take half the damage.
Dodge :: passive {
    react before Damaged when [ev.target == owner && ev.amount > 0] {
        cost { reaction = 1 }
        ev.amount = floor(ev.amount / 2)
    }
}
```

- `react` instead of `on`; the `cost` block comes first.
- It is only offered when the owner can pay, and the condition holds.
- The game decides how to ask: a prompt, a setting ("always dodge"), the AI's choice
  (*Reactions*).

### Step 13: turn order

Skirmish runs combat in **rounds**; in each round every character takes a **turn**, in the
order of their **initiative**. That is Skirmish's choice, not the library's: another game could
alternate sides or let the player always go first, and write nothing here. The game keeps the
order, but how initiative is rolled is a rule, so the content writes it, as a check (step 7):

```odin
// tutorial/rules.writ
// A d20 plus half the agility, rolled by the game when combat starts to order the turns.
Initiative :: check<character>() -> (total) {
    total := d20 + character.agility / 2
    #Rolled
}
```

A listener could change it like any check: an alert character adding 5.

**On the game side:** when combat starts, the game rolls `Initiative` for every character
(`roll_check`), sorts them by `total`, and decides ties. Then, for each turn in that order, it
emits `Turn_Started` and `Turn_Ended` for the character, and `Round_Ended` after the last one
(*Time*). It also gives each character its place in the order as an order key, so two equal
reactions answer in turn order. If the game used sides or a fixed order instead, this check
would simply never be rolled, and nothing else in the rules would change.

### Step 14: an area

Some abilities hit everyone in an area. The language does not know shapes: it names them, and
the game answers who is inside, whatever its board is (a grid of squares, hexes, free
movement). An **area** is declared with the names of its values:

```odin
// tutorial/world.writ
// Around a place, `radius` away (in the game's distance).
Blast :: area(radius)
```

An ability targets it with values, and `resolve` goes over the characters inside:

```odin
// tutorial/abilities.writ
// A burst of fire up to 6 away: everyone within 1 of that place, friend or foe.
Fire_Burst :: ability {
    cost    { action = 1 }
    target  = Blast(radius = 1, range = 6)
    resolve {
        for t in targets {
            deal_damage(t, caster, roll(1d6), damage.fire)
        }
    }
}
```

- The player (or AI) picks a **place**, which the game understands: a square, a hex, a point.
  `range = 6` is how far that place may be.
- `targets` is the list of characters inside; `for t in targets { ... }` visits each.
- No `filter`: everyone in the area is hit, the caster too if it stands there.

**On the game side:** when Fire_Burst is used at a place, the library asks the game which
characters are within `radius` 1 of it (the game's area callback, on its own board), and
whether the place is within `range` 6 of the caster (its distance callback). To offer the
player places to aim at, it asks the game for candidate places. The same `Blast` hits 3
goblins on a square grid and 2 on a hex grid when their boards say so: the rules do not change.

### Step 15: templates

A **template** is what a character starts as: its tags, attribute values, passives and
abilities. The game spawns characters from templates; what happens to each afterwards changes
that character only.

```odin
// tutorial/world.writ
knight :: template {
    tags       { side.heroes }
    attributes { might = 14, agility = 8, max_health = 22 }
    statuses   { Action_Economy, Thick_Hide }
    abilities  { Strike, Guard }
}

mage :: template {
    tags       { side.heroes }
    attributes { might = 8, agility = 12, max_health = 14 }
    statuses   { Action_Economy, Dodge }
    abilities  { Strike, Firebolt, Fire_Burst }
}

scout :: template {
    tags       { side.heroes }
    attributes { agility = 16, max_health = 16 }
    statuses   { Action_Economy, Dodge }
    abilities  { Strike, Guard }
}

goblin :: template {
    tags       { side.monsters }
    attributes { might = 8, agility = 14, max_health = 8 }
    statuses   { Action_Economy, Thick_Hide }
    abilities  { Strike }
}
```

Values left out keep the attribute's `base`; resources start full (*Templates*). That is the
whole game.

### What happens when it runs

The game spawns a knight, a mage, a scout and four goblins, places them on its board, rolls
`Initiative` for each and starts the first turn. On the knight's turn, the player (or the AI) asks which
abilities are usable and on which targets, and chooses Strike on a goblin. The rules then:

1. Check that the knight has an action and the goblin is within 1 and still standing; spend
   the action.
2. Roll `Attack`: a d20 plus 4 (`Hit_Bonus` 2, and `floor(14 / 5)` from the knight's might)
   against the goblin's defense, 17 (10 plus half its agility of 14). A 19: total 23, `#Hit`.
3. Run the hit branch: `deal_damage` with 1d6 + 2, here 8, blunt.
4. Emit `Damaged`: the goblin's `Thick_Hide` lowers it to 7 before it lands.
5. Lower the goblin's health by 7, from 8 to 1, and send the game an `fx.hit` cue with 7.

Every step is in the combat log, with its source. This is that turn, as the integration
guide's first program prints it (entity `e1.1` is the knight, `e4.1` the goblin):

```
#96 resource e1.1 tutorial::action 1 -> 0
#97 ability e1.1 tutorial::Strike -> e4.1
#98   check tutorial::Attack e1.1 vs e4.1
#99     d20 19
#100     result natural = 19
#101     result total = 23
#102     outcome Hit
#103   end
#104   event tutorial::Damaged (Before)
#105     tutorial::Damaged.amount 8 -> 7 (tutorial::Thick_Hide)
#106   end
#107   resource e4.1 tutorial::health 8 -> 1
#108 end
```

The game shows what it wants of it: a damage number, a tooltip with the roll, a line in a
combat feed. Before the goblin chose, the AI could also **preview** each option: what Strike
would most likely do, or the exact chance of each outcome, without changing anything.

## Example #2: squad tactics

Nothing in Skirmish is built into the library: hit points, actions, a d20, defense are all
declarations. To show it, `content/testbed_tactics` is a game with very different rules, in the
style of turn-based squad tactics: two teams take turns, each soldier has two action points, and
a shot hits on a **percentage** that aim, defense and cover decide.

**The world.** Aim, defense and crit are percentages; armor stops damage. Cover is a number the
game reads from its board, so the rules only name the usual values. Time is the teams' turns,
and the moves the game makes on the board.

```odin
// from content/testbed_tactics/world.writ
// Squad tactics: two teams take turns; each soldier has two action points; shots hit on a
// percentage that aim, defense and cover decide.
Stat :: pipeline {
    flat: sum
    result = base + flat
}

aim        :: attribute { pipeline = Stat, base = 65 }   // percent, before defense and cover
defense    :: attribute { pipeline = Stat, base = 0 }
crit       :: attribute { pipeline = Stat, base = 10 }   // percent of hits that are critical
armor      :: attribute { pipeline = Stat, base = 0, min = 0 }
max_health :: attribute { pipeline = Stat, base = 6, min = 1 }

health :: resource { max = self.max_health }
ap     :: resource { max = 2 }                  // action points, back at the team's turn

// Cover between a shooter and its target, which the game reads from its board.
No_Cover   :: const 0                           // in the open, or flanked
Half_Cover :: const 20
Full_Cover :: const 40

team  :: tag { squad, hostiles }
state :: tag { overwatching, marked }
fx    :: cue { shot, miss, crit, shred }

// Time: teams take turns; the game emits a team's turn, then that soldier's moves.
Team_Turn :: event(team: Tag)
Moved     :: event(unit: Entity)
```

- `Team_Turn` carries a **team**, not a soldier: the whole squad acts, then the hostiles. That is
  the game's turn order, declared by the content; Skirmish's `Turn_Started` carried one
  character.
- `Moved` is emitted by the game when a unit moves on the board: the rules need it for
  overwatch.

**A percentile shot.** The chance is computed, clamped to 0 to 100, and compared with a d100.
The lowest part of the hits, set by the shooter's `crit`, are critical. `aim_bonus` is
adjustable: listeners can change it before the roll.

```odin
// from content/testbed_tactics/combat.writ
// A shot: the chance is aim, minus the target's defense and cover, clamped to 0..100. One d100:
// at or under the chance hits; the lowest part of the hits, set by `crit`, are critical.
Shot :: check<shooter, target>(cover) [aim_bonus] -> (chance, roll) {
    chance := clamp(shooter.aim + aim_bonus - target.defense - cover, 0, 100)
    roll   := d100
    #Crit [roll <= chance * shooter.crit / 100]
    #Hit  [roll <= chance]
    #Miss
}
```

Damage goes through an event, so armor (and anything else) can change it; the shot effect reads
the outcome:

```odin
// from content/testbed_tactics/combat.writ
// Damage about to land: armor stops some of it, at least 1 gets through.
Wounded :: event(target: Entity, attacker: Entity) [amount]

wound :: effect(target: Entity, attacker: Entity, amount: Number) {
    emit Wounded(target, attacker) [amount = max(amount - target.armor, 1)] {
        modify(target.health, -ev.amount)
        cue(target, fx.shot, ev.amount)
    }
}
```

```odin
// from content/testbed_tactics/combat.writ
// A shot with a weapon dealing 3 to 5 (critical: +3).
shoot :: effect(shooter: Entity, target: Entity, cover: Number) {
    Shot<shooter, target>(cover) {
    #Crit:
        cue(target, fx.crit)
        wound(target, shooter, range(3, 5) + 3)
    #Hit:
        wound(target, shooter, range(3, 5))
    #Miss:
        cue(target, fx.miss)
    }
}
```

**Action points.** Two per team turn, refilled when the soldier's team starts its turn. Firing
costs one point and ends the soldier's turn; marking a target costs only one, so a soldier can
mark, then fire.

```odin
// from content/testbed_tactics/combat.writ
// Two action points each team turn.
Action_Points :: passive {
    on after Team_Turn when [has_tag(owner, ev.team)] {
        set($ap, 2)
    }
}
```

```odin
// from content/testbed_tactics/abilities.writ
// Fire at an enemy in sight. The game passes the cover it reads between the two (0 if flanked).
Fire :: ability(cover: Number) {
    cost    { ap = 1 }
    target  = single(range = 20)
    filter  = target != caster
    resolve {
        shoot(caster, target, cover)
        set($ap, 0)                 // firing ends the soldier's turn
    }
}
```

- `Fire :: ability(cover: Number)` takes the cover as a **parameter**: the game reads it from its
  board (half cover 20, full 40, flanked 0) and passes it when the player fires. The rules do
  not know where anyone stands.

**Overwatch.** Instead of shooting now, a soldier watches: the first enemy that moves in sight
draws a snap shot at -15 aim. The status counts **team turns**: two of them, the enemy's turn
and then its own, so an unused overwatch ends when its team acts again.

```odin
// from content/testbed_tactics/abilities.writ
// Watch instead of shooting now: the first enemy to move in sight draws a shot.
Overwatch :: ability {
    cost    { ap = 1 }
    target  = self
    resolve {
        apply_status(caster, Overwatching, caster)
        set($ap, 0)
    }
}
```

```odin
// from content/testbed_tactics/combat.writ
// Watching: the first enemy that moves in sight draws a shot (at -15 aim, a snap shot). It lasts
// until the soldier's team's next turn: the enemy's turn, then its own, are two team turns.
Overwatching :: status {
    duration = 2 per Team_Turn
    tags { state.overwatching }
    on after Moved when [has_tag(ev.unit, team.squad) != has_tag(owner, team.squad) && sees(owner, ev.unit)] {
        Shot<owner, ev.unit>(No_Cover) [aim_bonus = -15] {
        #Crit, #Hit:
            wound(ev.unit, owner, range(3, 5))
        #Miss:
            cue(ev.unit, fx.miss)
        }
        end_self()
    }
}
```

**Changing the odds from outside.** Marking a target gives every shot at it +15 aim: a listener on
the check's `before` phase, like Skirmish's statuses on its attack roll.

```odin
// from content/testbed_tactics/combat.writ
// Marked: every shot at it gets +15 aim, until the end of the marking team's next turn.
Marked :: status {
    duration = 2 per Team_Turn
    tags { state.marked }
    on before Shot when [ev.target == owner] {
        ev.aim_bonus += 15
    }
}
```

**On the game side:** the game runs the team turns (`Team_Turn` for one team, every soldier of it
acts, then the other team), reads cover from its board when a soldier fires and passes it as the
ability's parameter, emits `Moved` whenever a unit moves, and answers line of sight (`sees`).

The repository has more rule sets in this spirit: `content/testbed_bands` (narrative rules: 2d6
read in bands, stress instead of health, momentum to spend) and `content/testbed_d20` (spell
slots, concentration, counterspells, saving throws, criticals).

## Example #3: real time

Skirmish waits for turns. Many games do not: in an action game, the game advances a clock every
frame, and the rules count seconds. `content/testbed_souls` is a small real-time rule set in the
style of souls-likes: every action costs stamina, rolling through a blow avoids it, a parry
timed right staggers the attacker, poise breaks under heavy hits, bleed builds up until it
bursts, and healing takes time. A hit depends on the player's timing; there are no dice.

**A clock instead of turns, and what a character is made of.** The game advances `Game_Time`
in seconds, every frame (`advance_clock`); nothing in the rules asks whose turn it is. The rest
is the same kind of declarations as Skirmish's steps 2 to 5: attributes, the pools they cap,
a constant, tags and cues.

```odin
// from content/testbed_souls/world.writ
// A real-time action game in the souls-like style: no turns, the game advances `Game_Time` in
// seconds every frame. Every action costs stamina; reading the enemy and timing matter more
// than dice.
Game_Time :: clock

Stat :: pipeline {
    flat: sum
    result = base + flat
}

max_health  :: attribute { pipeline = Stat, base = 100, min = 1 }
max_stamina :: attribute { pipeline = Stat, base = 100, min = 1 }
max_poise   :: attribute { pipeline = Stat, base = 30, min = 1 }
strength    :: attribute { pipeline = Stat, base = 10, min = 1 }

// How much bleed fills the meter.
Bleed_Cap :: const 100

health  :: resource { max = self.max_health }
stamina :: resource { max = self.max_stamina }
poise   :: resource { max = self.max_poise }    // broken at 0: staggered
bleed   :: resource { max = Bleed_Cap }         // builds up; full, it bursts
flasks  :: resource { max = 3 }                 // healing flasks, refilled when resting

side  :: tag { player, enemy }
state :: tag { invulnerable, staggered, parrying, winded }
fx    :: cue { hit, bleed_burst, parried, stagger, heal }
```

- `stamina` pays for every action; `poise` breaks into a stagger at 0; `bleed` is a meter that
  bursts when it reaches `Bleed_Cap`; `flasks` are healing charges.
- The `state` tags mark the windows and conditions below, so the game can show them.

**A blow.** Every hit goes through one event, so rolls, parries and staggers can change or cancel
it, and one effect that also takes poise. Another effect marks a character as having just acted.

```odin
// from content/testbed_souls/combat.writ
// A blow about to land: listeners may soften it, or cancel it (a roll's invulnerability, a parry).
Hit :: event(target: Entity, attacker: Entity) [amount, poise_damage]

// Resting at a checkpoint: the game emits it when the player rests; flasks come back.
Rested :: event(entity: Entity)

hit :: effect(target: Entity, attacker: Entity, amount: Number, poise_damage: Number) {
    emit Hit(target, attacker) [amount, poise_damage] {
        modify(target.health, -ev.amount)
        cue(target, fx.hit, ev.amount)
        modify(target.poise, -ev.poise_damage)
        if target.poise == 0 && !has_status(target, Staggered) {
            apply_status(target, Staggered, attacker)
            cue(target, fx.stagger)
        }
    }
}
```

```odin
// from content/testbed_souls/combat.writ
// Every action spends stamina, and stops it coming back for a moment.
exert :: effect(e: Entity) {
    apply_status(e, Winded, e)
}
```

`Staggered`, `Winded` and `Rested` are described below.

**Pools that refill over time.** Stamina is a resource like any other; a passive brings it back
with an `every` block, and its `when` condition pauses it while the character is winded. Every
action applies `Winded` for 0.6 s, so stamina only comes back once you stop acting: the
souls-like rhythm of attacking, then backing off to breathe.

```odin
// from content/testbed_souls/combat.writ
// Stamina comes back quickly (30 a second), but not while winded.
Stamina_Regen :: passive {
    every 0.1 of Game_Time when [!has_status(owner, Winded)] {
        modify($stamina, 3)
    }
}
```

```odin
// from content/testbed_souls/combat.writ
// Just exerted: no stamina regeneration for 0.6 s. Acting again restarts it.
Winded :: status {
    duration = 0.6 of Game_Time
    tags { state.winded }
}
```

- `0.6 of Game_Time` is a **timed duration**: the status ends when that much time has passed on
  the clock. Applying it again refreshes it, so attacking keeps you winded.
- `every 0.1 of Game_Time when [...]` runs its body every tenth of a second while the condition
  holds; when it does not, that tick is skipped and the next one comes a tenth of a second later.

**Abilities cost stamina, not actions.** There is no action per turn: whatever the player can
pay for, they can do, as fast as the game lets them press buttons.

```odin
// from content/testbed_souls/abilities.writ
// Quick and cheap: little poise damage.
Light_Attack :: ability {
    cost    { stamina = 15 }
    target  = single(range = 2)
    filter  = target != caster
    resolve {
        exert(caster)
        hit(target, caster, 10 + floor($strength / 2), 8)
    }
}
```

**Windows of time.** A roll grants 0.4 s of invulnerability; a parry, a quarter of a second in
which a blow is deflected and its attacker staggered. Both are short timed statuses with a
listener that cancels the hit. Whether the player pressed the button at the right moment is the
game's input; whether the window was still open is the rules'.

```odin
// from content/testbed_souls/combat.writ
// The roll's invulnerability frames: hits in this window do not land.
Rolling :: status {
    duration = 0.4 of Game_Time
    tags { state.invulnerable }
    on before Hit[-100] when [ev.target == owner] {
        ev.cancelled = true
    }
}

// A parry's window: a hit landing in it is deflected, and staggers the attacker.
Parrying :: status {
    duration = 0.25 of Game_Time
    tags { state.parrying }
    on before Hit[-50] when [ev.target == owner] {
        ev.cancelled = true
        cue(owner, fx.parried)
        apply_status(ev.attacker, Staggered, owner)
    }
}
```

**Poise and stagger.** Each hit also takes poise; at 0 the target is staggered for 1.5 s and takes
double damage (a riposte). Poise comes back over time, and in full when the stagger ends: a
listener on `Status_Removed`, kept on the passive, since a status's own listeners end with it.

```odin
// from content/testbed_souls/combat.writ
// Poise recovers: 10 a second, not while staggered; a stagger that ends leaves it full.
Poise_Regen :: passive {
    every 1 of Game_Time when [!has_status(owner, Staggered)] {
        modify($poise, 10)
    }
    on after Status_Removed when [ev.target == owner && ev.status == Staggered] {
        set($poise, owner.max_poise)
    }
}
```

**Buildup.** Bleed is a meter: each serrated cut fills it, a full meter bursts for 15% of max
health and empties, and an unfilled meter drains on its own.

```odin
// from content/testbed_souls/combat.writ
// Bleed builds up with each cut; when the meter fills, it bursts for a share of max health.
build_bleed :: effect(target: Entity, attacker: Entity, amount: Number) {
    modify(target.bleed, amount)
    if target.bleed >= Bleed_Cap {
        set(target.bleed, 0)
        cue(target, fx.bleed_burst)
        hit(target, attacker, floor(target.max_health * 15 / 100), 0)
    }
}
```

The draining is a passive every character carries (both templates list `Bleed_Decay`): every
half second, while there is any bleed in the meter, it takes 5 out. A cut every few seconds never
fills it; three quick cuts in a row do.

```odin
// from content/testbed_souls/combat.writ
// An unfilled bleed meter drains on its own.
Bleed_Decay :: passive {
    every 0.5 of Game_Time when [$bleed > 0] {
        modify($bleed, -5)
    }
}
```

- `when [$bleed > 0]` skips the tick on an empty meter, so a character who was never cut does
  nothing every half second but check it.
- The meter only drains while it is not full: a full meter bursts in `build_bleed` and is emptied
  at once, before the next tick.
- Example: a cut at 0 s (35), another at 2 s (35 - 4 × 5 = 15, + 35 = 50), a third at 2.5 s
  (50 - 5 = 45, + 35 = 80): no burst. The same three cuts within half a second: 105, a burst.

**Healing over time.** A flask does not heal at once: it is a 1.5 s status that heals in four
ticks a second, so drinking in the middle of a fight is a risk.

```odin
// from content/testbed_souls/combat.writ
// A healing flask: healing over a second and a half, not all at once (drinking is a commitment).
Flask_Heal :: status {
    duration = 1.5 of Game_Time
    every 0.25 of Game_Time {
        modify($health, owner.max_health * 7 / 100)
    }
}
```

At 1.5 s both the last tick and the end fall at the same moment: `every` blocks run before the
expiry, so all six ticks land.

**Events still matter.** Real time does not mean everything is a clock: resting at a checkpoint is a
moment the game reports, an event like Skirmish's turns.

```odin
// from content/testbed_souls/combat.writ
// Resting at a checkpoint: flasks and health back.
Rest :: passive {
    on after Rested when [ev.entity == owner] {
        set($flasks, 3)
        set($health, owner.max_health)
    }
}
```

**On the game side:** the game calls `advance_clock` once per frame (or per fixed step) with the
time that passed, uses abilities when the player presses buttons or the AI decides, and emits
`Rested` when the player rests at a checkpoint. Everything due in a step happens in time order,
so a frame that took longer gives the same result as two short ones. A pause menu stops
advancing the clock.

What stays the same as Skirmish: attributes and pipelines, resources, tags, effects, events and
listeners, abilities and their costs. Only time changed. A game can also mix both: turns in
combat, a clock while exploring, and a status counts whichever its duration names.

## Example #4: elemental reactions

In some action games, elements combine: water on a target, then fire, makes steam that hurts
twice as much; frost and water freeze it; a frozen target shatters under a heavy blow. Every
pair of elements can do something different. `content/testbed_elements` is such a rule set, with original elements and reactions. It runs on
a clock, like Example #3.

The rules never list the combinations in one table. Each element left on a target is a **status**
(its *aura*), and each aura says, with listeners, what it does when another element hits it.
A reaction is one listener; a new element or reaction is one more listener, and nothing else
changes.

**The world.** Elements are tags, so a hit can carry one as a value; the auras and the states
reactions cause are tags too, so the game can show them.

```odin
// from content/testbed_elements/world.writ
// Elemental reactions, in real time: hits leave an element on their target as an aura, and a
// second element meeting that aura reacts with it. Each aura is a status whose listeners say
// what it does with each other element, so reactions combine without any central table.
Game_Time :: clock

Stat :: pipeline {
    flat: sum
    result = base + flat
}

max_health :: attribute { pipeline = Stat, base = 200, min = 1 }
health     :: resource { max = self.max_health }

// The elements a hit can carry; `physical` leaves no aura.
elem  :: tag { ember, tide, rime, surge, physical }
aura  :: tag { ember, tide, rime, surge }
state :: tag { frozen, brittle }
fx    :: cue { hit, scald, freeze, shatter, overcharge, brittle }

// How long an element lingers on its target.
Aura_Time :: const 8

// What the damaging reactions add.
Overcharge_Damage :: const 40
Shatter_Damage    :: const 60
```

**A hit carries an element.** Every elemental hit is one event, `Infused`. Its before-listeners
(the auras) may react: change the amount, apply a status, end themselves, and set `reacted`. If
nothing reacted, the element stays on the target as its own aura.

```odin
// from content/testbed_elements/reactions.writ
// An elemental hit about to land. Aura listeners may react: change the amount, apply a status,
// consume themselves, and mark it `reacted` so it leaves no aura of its own.
Infused :: event(target: Entity, attacker: Entity, kind: Tag) [amount, reacted]

infuse :: effect(target: Entity, attacker: Entity, amount: Number, kind: Tag) {
    emit Infused(target, attacker, kind) [amount, reacted = 0] {
        modify(target.health, -ev.amount)
        cue(target, fx.hit, ev.amount)
        if ev.reacted == 0 {
            leave_aura(target, attacker, kind)
        }
    }
}
```

```odin
// from content/testbed_elements/reactions.writ
// An element that reacted with nothing stays on the target (again: its aura is refreshed).
leave_aura :: effect(target: Entity, attacker: Entity, kind: Tag) {
    if kind == elem.ember {
        apply_status(target, Ember_Aura, attacker)
    }
    if kind == elem.tide {
        apply_status(target, Tide_Aura, attacker)
    }
    if kind == elem.rime {
        apply_status(target, Rime_Aura, attacker)
    }
    if kind == elem.surge {
        apply_status(target, Surge_Aura, attacker)
    }
}
```

- `[amount, reacted = 0]` gives the adjustable field `reacted` its starting value; listeners set
  it to 1.
- A second hit of the same element meets no listener for it: `leave_aura` applies the aura again,
  which refreshes it (stacking `.Refresh`, the default).

**An aura, and its reactions.** Water on the target: ember scalds it, rime freezes it. Each
listener checks `ev.reacted == 0`, so one hit causes at most one reaction, and ends its own aura
(`end_self()`): a reaction consumes it.

```odin
// from content/testbed_elements/reactions.writ
// Water on the target. Ember on it scalds (double damage); rime freezes it in place.
Tide_Aura :: status {
    duration = Aura_Time of Game_Time
    tags { aura.tide }
    on before Infused when [ev.target == owner && ev.reacted == 0 && ev.kind == elem.ember] {
        ev.amount = ev.amount * 2
        ev.reacted = 1
        cue(owner, fx.scald)
        end_self()
    }
    on before Infused when [ev.target == owner && ev.reacted == 0 && ev.kind == elem.rime] {
        ev.reacted = 1
        apply_status(owner, Frozen, ev.attacker)
        end_self()
    }
}
```

The other three auras are written the same way. Together they make this table, which is nowhere
in the content: it is what the listeners add up to.

Each pair reacts the same way whichever element came first: the two auras involved each carry
the listener for the other.

| Elements (either order) | Reaction |
|---|---|
| tide + ember | Scald: double damage |
| ember + surge | Overcharge: +40 damage |
| rime + tide | Freeze: the target is Frozen |
| rime + surge | Brittle: the target is Brittle |
| the same element twice | none: the aura is refreshed |
| anything on an aura older than 8 s | none: the aura is gone |

**States that react too.** Frozen is not an aura but takes part the same way: a physical blow
(which leaves no aura) shatters it.

```odin
// from content/testbed_elements/reactions.writ
// Frozen: held in ice for 3 s. A physical blow shatters it for heavy damage.
Frozen :: status {
    duration = 3 of Game_Time
    tags { state.frozen }
    cue      = fx.freeze
    on before Infused when [ev.target == owner && ev.kind == elem.physical] {
        ev.amount = ev.amount + Shatter_Damage
        cue(owner, fx.shatter)
        end_self()
    }
}
```

**A modifier of everything.** Brittle reacts with nothing; it makes every hit a quarter
stronger. Its priority `[10]` places it after the reactions (priority 0), so it multiplies what
they produced: a scald on a brittle target deals 40, then 50.

```odin
// from content/testbed_elements/reactions.writ
// Brittle: every hit for the next 6 s deals a quarter more. It reacts with nothing: it changes
// how much, not what.
Brittle :: status {
    duration = 6 of Game_Time
    tags { state.brittle }
    cue      = fx.brittle
    on before Infused[10] when [ev.target == owner] {
        ev.amount = floor(ev.amount * 5 / 4)
    }
}
```

Three things make the reactions combine:
- Two statuses on one target both hear the same hit, in priority order: an aura reacts, then
  Brittle scales the result. Neither knows about the other.
- The `reacted` field lets one listener claim a hit, so a second aura on the target does not
  react to it too.
- A reaction applies Frozen or Brittle, which have listeners of their own, so reactions can
  chain without extra rules.

**On the game side:** nothing special. The game uses abilities when the player casts, advances
`Game_Time` every frame (auras, Frozen and Brittle fade on time), and shows the auras and states
from their tags and cues.

## The board

The library knows no geometry. A grid of squares, a grid with height, hexes, free movement,
rows of fighters in a formation: they all work the same way. The content names things; the
game, which owns the board, answers.

### What the game answers

- **Distance**, for `range`: "is the target within 6?" The game measures, in its own unit:
  squares, hexes, meters.
- **Line of sight**, for ranged targets: "does the caster see the target?" Walls, darkness and
  cover are the game's.
- **Who is in an area**: "who is in a `Blast` of radius 1 at this place?" The game finds them,
  with its own idea of what a radius covers.
- **Places**: whatever the game calls a position (a square, a hex, a slot, a point). In the
  rules a place can be passed around and compared, never computed with.

So the same Skirmish files work on any board. On a square grid, `range = 1` means an adjacent
square and a `Blast` of radius 1 is a 3×3 square; on hexes, the six neighbours and a small
hexagon; in free movement, a meter and a circle. Only the numbers might change, to suit the
scale.

### Choosing what is asked

- **Several distances.** Some boards have more than one: walking around obstacles, or reaching
  over them. Declare them as tags and choose per ability:
  `measure :: tag { walk, reach }`, then `single(range = 2, measure = measure.reach)`. The game
  measures each kind its way; without a measure, it uses its default.
- **Several kinds of sight.** Glass blocks spells but not sight; magical darkness the other
  way round. `sight = vision.effect` asks for that kind; `sight = false` needs no line of sight.
- **Cover in areas.** `cover = true`: only those inside the area who are also in sight of its
  center are hit, so a wall shelters.
- **Places as targets.** `target = place(range = 6)` asks for a place instead of a character:
  a teleport, a trap, a summon. `resolve` receives it as `place`.

The d20 testbed's areas are written for free movement, in meters:

```odin
// from content/testbed_d20/world.writ
Sphere :: area(radius)        // around the place
Cone   :: area(length, angle) // from the caster towards the place; angle in degrees
Line   :: area(length, width) // from the caster towards the place
```

and Fireball uses one with cover:

```odin
// from content/testbed_d20/abilities.writ
    target  = Sphere(radius = 6, range = 45, cover = true)
```

### What stays the game's

Anything geometric beyond these questions: facing, flanking, pushing, paths, height, terrain.
When the rules need one of these, a programmer provides it as a **native procedure**, which
content calls by name with `@`: `filter = @behind(caster, target)`, `@push(target, 2)`. Ask
your programmers which natives your game has (*Native procedures*).

## Where to go next

- The **Writ reference** has every feature in full: the rest of the pipeline and stacking
  options, effects and statements, checks with breakdowns, ability parameters and levels,
  reactions, cues, and the limits content must stay within.
- **`content/testbed_d20`** is the most complete example: read its files next to the reference.
- To see your rules run, a programmer can load them into the game, or into the example program
  of the integration guide, which prints the combat log.
