# SLIP

![alt text](https://img.shields.io/badge/Status-Alpha-orange.svg) ![alt text](https://img.shields.io/badge/Python-3.10%2B-blue.svg) ![alt text](https://img.shields.io/badge/Coverage-80%25-brightgreen.svg) ![alt text](https://img.shields.io/badge/License-Apache_2.0-blue.svg)

SLIP is a programming language designed for domain modelling. It combines prototype inheritance, generic functions, and explicit state ownership in a small, composable programming model.

Use it to write ordinary scripts, define your own control structures, or give an application its own domain-specific commands.

**Why SLIP?** Read the [design rationale](<docs/Appendix C - Design Philosophy.md>) for the motivation, influences, and choices behind the language.

### Dive Deeper

This README introduces the language. For a practical guide, start with SLIP Scripting, then continue through SLIP Programs and SLIP Advanced. Use the references and design rationale as needed:

- **[01 SLIP Scripting](<docs/01 SLIP Scripting.md>)** — Learn just enough SLIP to be productive quickly.
- **[02 SLIP Programs](<docs/02 SLIP Programs.md>)** — Share rules across modules, use prototypes and dispatch, and test your program.
- **[03 SLIP Advanced](<docs/03 SLIP Advanced.md>)** — Validate inputs, transform batches, inspect rules, and expose commands to Python.
- **[04 SLIP Best Practices](<docs/04 SLIP Best Practices.md>)** — Keep rules easy to change.
- **[05 SLIP Concurrency](<docs/05 SLIP Concurrency.md>)** — Overlap external I/O and coordinate competing requests with local resolvers.
- **[Appendix A - StdLib Reference](<docs/Appendix A - StdLib Reference.md>)** — Check the current standard library surface.
- **[Appendix B - SLIP Style Guide](<docs/Appendix B - SLIP Style Guide.md>)** — Follow the canonical formatting and idioms.
- **[Appendix C - Design Philosophy](<docs/Appendix C - Design Philosophy.md>)** — Understand the "why" behind SLIP's design.

Then use the README paths as needed:

- **[See the Core Ideas Below »](#the-core-ideas)** — Continue reading for a quick, scannable summary of the key features.
- **[Get Started Immediately »](#getting-started)** — Jump to the instructions to clone the repo and run your first script.

### A Taste of SLIP

SLIP's features work together to let you define domain concepts and express their behavior as separate rules.

For example, a poison effect can damage characters while leaving stone golems unharmed.

```slip
Character: scope #{}
Golem: scope #{} |inherit Character

-- First, define the rules of your world using functions.
-- This is the general rule for applying poison to any character.
handle-effect: fn {target: Character, effect |where effect = `poison`} [
    target.hp: target.hp - 5
    emit "log" "{{target.name}} takes 5 poison damage."
]

-- This is a more specific rule that runs ONLY for Golems.
-- SLIP automatically chooses the most specific rule to run.
handle-effect: fn {target: Golem, effect |where effect = `poison`} [
    emit "log" "The {{target.name}} is immune to poison!"
]

goblin: create Character [
    name: "Goblin"
    hp: 30
]
golem: create Golem [
    name: "stone Golem"
    hp: 100
]

world: #{
    dungeons: #{
        dragons-lair: #{ creatures: #[goblin, golem] }
    }
}

-- Apply the effect to every creature in the lair.
foreach {creature} world.dungeons.dragons-lair.creatures [
    handle-effect creature `poison`
]

#[goblin.hp, golem.hp]
-- => #[25, 100]
```

---

## The Core Ideas

SLIP's power comes from a few key concepts that make it uniquely suited for modeling complex systems.

#### 1. Model Behavior With Prototypes And Dispatch

SLIP's object model supports stateful domains where behavior is often clearer as a set of separate rules instead of one giant conditional.

**How it works:** You define functions for the cases you care about. SLIP's dispatch engine selects the best match based on the runtime arguments.

```slip
Character: scope #{}
Golem: scope #{} |inherit Character

handle-effect: fn {target: Character, effect |where effect = `poison`} [
    target.hp: target.hp - 5
]

handle-effect: fn {target: Golem, effect |where effect = `poison`} [
    print "The Golem is immune to poison!"
]
```

This is made possible by SLIP's dispatch model, which keeps fallback behavior explicit and lets you break complex logic into smaller rules.

#### 2. A Single, Powerful Tool for Finding and Changing Things

SLIP unifies variable access, object properties, and data filtering into a single, consistent syntax called a **path**. You don't need to learn separate syntaxes for each.

**How it works:** Everything from a simple variable `x` to a complex query `players[.hp > 100].name` is the same type of object: a `path`. This makes data navigation and filtering a core, native part of the language.

```slip
-- A single expression to find the names of all active warriors with low health.
wounded-warriors: players[.class = "Warrior" and (.is-active = true) and (.hp < 50)].name
```

This is SLIP's **unified path system**, where identity, location, and queries are a single, first-class concept.

#### 3. Extend the Language with Your Own Commands

In most languages, words like `for` or `if` are special keywords baked into the grammar. In SLIP, they are just regular functions. This means you can extend the language with your own control structures.

**How it works:** A block of code in square brackets `[...]` isn't run immediately. It's treated as a `code` object—a piece of data you can pass to other functions. A function like `for` simply receives this `code` object and decides when and how to run it.

```slip
-- 'for' is just a function that takes a code block as an argument
for {i} 0 5 [
    print "The number is {{i}}"
]
```

This is possible because SLIP is **homoiconic**. It allows for powerful, runtime metaprogramming without a separate macro system.

#### 4. Explicit Background I/O

Local SLIP execution is synchronous and runs to completion. Python owns scheduling, timers, and local state changes.

**How it works:** Background I/O uses one runner-owned worker. Local [resolver transactions](<docs/05 SLIP Concurrency.md#what-does-a-resolver-do-for-me>) run sequentially per owner. An ordinary transaction call waits; `submit` returns a pollable native Future. Local `task`/`sleep` suspension remains deferred.

---

## For the Language Designer: Revisiting First Principles

SLIP's simplicity is the result of a deep architectural choice: it revisits three fundamental assumptions of conventional language design.

1.  **Source order:** The parser preserves groups and paths. Binding captures known functions and recognizes infix aliases. The evaluator reads live values and applies calls from left to right.

2.  **Paths, Not Symbols:** The `path` is the language's true primitive for identity and location. A "symbol" is just a path with one segment. This unifies variable lookup, member access, and data queries into a single, powerful mechanism.

3.  **Functions, Not Keywords:** With the exception of assignment (`:`) and short-circuiting `and`/`or`, control flow is handled by regular functions operating on first-class `code` objects. This makes the language's core grammar radically simple and user-extensible by default.

To read the full argument for this design, see **[Appendix C - Design Philosophy](<docs/Appendix C - Design Philosophy.md>)**.

To follow a call through the [Python interpreter](slip/slip_core.py), start
with the runnable example at the top. `execute` walks a block, `evaluate`
handles one expression, and `operands` shows how `add 5 1` and `5 + 1` give
the same function its two arguments.

See [Parsing with Koine](grammar/koine-docs.md) for grammar examples.
[Design proposals](docs/proposals/) describe ideas for tables and compiler
optimizations, separate from the current language guides.

---

### Project Status & Roadmap

This project is a **stable alpha**. The Python implementation is the active reference runtime.

- **Current:** Refine the language through the Python prototype and an interactive-fiction application that exercises its features together.
- **Next:** Build a standalone Nim interpreter using native values and JSON-compatible interchange. The initial implementation does not require a JIT.
- **Known Focus Area:** The current work is on persistence boundaries, host integration, and keeping the practical documentation aligned with the real runtime.

### Getting Started

#### Prerequisites

- Python 3.10+
- Git
- uv

#### Installation & Running

1.  **Clone the repository:**

    ```bash
    git clone https://github.com/chrsbats/SLIP.git
    cd SLIP
    ```

2.  **Create a project virtual environment and sync dependencies:**

    ```bash
    uv venv
    uv sync --extra dev
    ```

3.  **Run a script file:** Save `print 'Hello, SLIP'` in `test.slip`, then run:
    ```bash
    uv run python3 slip.py test.slip
    ```
    _(Note: Running `uv run python3 slip.py` with no arguments will start a REPL for interactive use.)_

    Installed packages also provide `slip my-script.slip` and
    `python3 -m slip my-script.slip`; omit the filename for the REPL.

#### Embedding in Python

Use an ordinary context manager and synchronous calls. Keep one Runner alive when
preloading mechanics for repeated calls; closing it cleans up its I/O worker.

```python
from slip import ScriptRunner

script = """
        -- Find players with hp over a threshold and return their names
        strong-players: players[.hp > 100]
        strong-players.name
"""

context = {
        "players": [
            {"name": "Karl", "hp": 120, "class": "Warrior"},
            {"name": "Jaina", "hp": 45, "class": "Mage"},
        ]
}

with ScriptRunner() as runner:
    runner.root_scope["players"] = context["players"]
    result = runner.handle_script(script)

    if result.status == 'ok':
        print(f"Script succeeded! Strong players: {result.value}")

```

### Agent Guidance

- **[Agent Skill: SLIP](<.agents/skills/slip/SKILL.md>):** Repository-local skill for agents writing idiomatic SLIP.

### License

This project is licensed under the **Apache License 2.0**. See the [LICENSE](LICENSE) file for details.
