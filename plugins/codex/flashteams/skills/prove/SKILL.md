---
name: prove
description: Use when the person asks to check, verify or prove that their code follows a rule written as a sentence, such as "a price is never below zero", "credits are never created or lost, whatever order the calls come in" or "only an active member of an organization reads that organization's rows". Works for any code that can be run, and for a database's row-level security policies. Writes the rule in exact form for the person to approve, then checks each piece of code with a solver on this computer, or with a written proof that a proof checker confirms, runs every break on the real code, and records what holds, what breaks and what is not settled in FlashTeams.
---

# Check code against a written rule

A rule is one sentence about the code that a person approved. This skill
writes the sentence in exact form, has the person approve it, lists every
piece of code the rule is about, and checks each piece on this computer.
Each piece gets one of three answers:

- **holds**: nothing breaks the rule, as far as the answer says it
  reaches.
- **disproved**: an input, or a sequence of actions, that breaks the rule,
  seen by running the code itself.
- **not settled**: the answer waits on something, which it names.

There are two routes, and one rule may use both for different pieces:

- **Database read policies** (who may read the rows of a PostgreSQL
  database, row-level security). The helper reads every policy itself and
  turns each into a question for the solver. Nobody writes a model.
- **Any other code**: a function, a route, a stored procedure, a job. You
  write a small model of the piece. The helper then picks inputs you did
  not choose, runs the real code and the model on each, and stops at the
  first difference. Only a model that agrees with the code is checked
  against the rule, by the solver or by a written proof, and every break
  is run on the real code before it is called a break.

Rules for the whole check:

- **The helper gives every answer, never you.** Do not change an answer
  it gave, and do not turn a database policy into solver input by hand.
  A piece the helper cannot read, or whose model differs from the code,
  is not settled, never holds.
- **A model is a claim until the helper has compared it.** Write it from
  the code as it is, faults included. Never bend a model, a range or an
  assumption to make a rule hold: when the helper finds a difference,
  read the code again and correct the model.
- **Say "holds" for what it is**: it holds in a model of the code, and
  the model agreed with the code on the inputs the helper generated (for
  a policy: in a model of the policy's text, as it was when the catalogue
  was read). Never say "proven
  for every input" or "secure".
- **Only read the database.** Run the one statement the helper prints and
  nothing else. Never write to it, and never read rows of data.
- **Run the real code only where it is safe**: on this computer, against
  test data or a scratch database. Never run a piece against production
  or anything shared.
- Never commit anything. Do not change code or policies unless the person
  asks. Keep the work folder outside the repository.
- **Never print or repeat a secret's value**, such as a database
  password: not in a message, a file or a command.

## The helper

Every step runs `flashteams-prove.py`, which comes with this plugin, in the
`prove` folder two levels above this skill's folder:

- Claude Code shows this skill's base directory when it loads the skill.
  The helper is `<base directory>/../../prove/flashteams-prove.py`.
- Codex shows the path of this `SKILL.md`. The helper is
  `<the folder holding SKILL.md>/../../prove/flashteams-prove.py`.
- Grok CLI: the same, from the path of this `SKILL.md` when it shows it.
  If it does not, the helper is the one
  `find "${GROK_HOME:-$HOME/.grok}/installed-plugins" -name flashteams-prove.py`
  prints.
- Cursor: the same, from the path of this `SKILL.md`. If you do not have
  it, the helper is the one
  `find "$HOME/.cursor/plugins" -name flashteams-prove.py` prints.
- OpenCode shows this skill's base directory when it loads the skill, as
  Claude Code does. If it does not, the helper is the one
  `find "$HOME/.config/opencode/skills" -name flashteams-prove.py` prints.

Below, `HELPER` stands for that full path. Write it out in double quotes in
every command, as `python3 "HELPER" ...` (on Windows, `python "HELPER"`),
since shell variables do not last from one command to the next. It needs
Python 3.9 or later and nothing added to it.

FlashTeams is reached through the `flashteams` command that Flash Console
provides. When the command is not here, use the FlashTeams MCP tools of the
same names and arguments if you have them. With neither, do the check here
and tell the person the results were not recorded in FlashTeams.

In Codex, `setup` and `send` need the network or Flash Console's socket:
run them outside the sandbox when Codex asks.

## Steps

1. **Agree what the rule is about.** Unless the person already said, ask
   which rule and which code. Look for a rule already recorded:
   `flashteams list_code_rules --repository '{"remote_url":"<git remote get-url origin>"}'`.
   When the same rule is there and approved, keep its `id` and skip the
   approval. Make the work folder once: `python3 "HELPER" folder` prints
   a new one under `~/.flashteams/prove/runs`, the place Flash Console
   lets an analysis read. Write that path out in every step. Run every
   helper command from the repository's top folder.

2. **Check the tools.** `python3 "HELPER" doctor`. Both routes use the
   cvc5 solver. The policy route also uses the sqlglot SQL parser, and
   PostgreSQL when it is on this computer. Lean is needed only in step 8.

3. **Offer to install what is missing, and wait for a yes.**
   `python3 "HELPER" setup` downloads cvc5 and sqlglot, each from its
   maker's own release page, and keeps each only when it matches the
   checksum the helper pins. They go in `~/.flashteams/prove`; nothing is
   added to Python. Tell the person that, and that cvc5's build includes
   the GMP library under the LGPL. Run it only when they agree.
   Flash Console installs the two itself, in the background, when a
   check starts from it, and `doctor` waits for an install under way, so
   there this step is seldom needed.

4. **List the pieces.** Find every piece of code the rule is about, with
   the code map when the product has one (`flashteams query_codebase`,
   `resolve_code_name`), else by reading the repository. Tell the person
   the list before checking, and which route each piece takes. A piece
   you leave out is a piece nobody checked: say what you left out and why.

5. **Have the person approve the wording.** Show them two things and ask
   whether it says what they mean: the sentence in plain words, and the
   exact form in plain words, one clause a line, such as:

   > for every amount from 0 to 1,000,000 and every coupon from 0 to
   > 1,000,000, for a member or not:
   > the price is at least 0, and at most the amount

   > starting from a balance of 0, after any number of add and spend
   > calls, in any order, each with an amount from 0 to 1,000:
   > the balance is at least 0

   The ranges, the starting state and any assumption are part of what
   they approve: a rule checked for amounts up to 1,000 says nothing
   about 1,001. Draft the helper's form first (step 6's `rule.json`, or
   step 7's `rule`, `assume`, `init` and ranges), so the plain words you
   show say exactly what it says.

   **Show them cases, too.** `python3 "HELPER" examples --out <work folder>`
   with `--case <folder>` for each piece (only `piece`, the inputs, the
   outputs or state, `rule` and `assume` need to be in `case.json` yet),
   or `--rule <work folder>/rule.json --catalogue <work folder>/catalogue.json`
   for policies. It lists cases the rule allows and cases it forbids,
   taken from the rule alone: in pairs where one value differs, so each
   pair shows an edge of the rule. Show the person the list with the
   exact form, and its notes: a rule that forbids nothing, or that does
   not depend on a value they expected it to, says something other than
   they meant. A person who cannot judge a formula can still say "that
   case should not be allowed".

   Change it as they ask, and show the cases again.
   Nothing is checked until they approve it.
   Then record it, the exact form followed by how the helper will be
   given it (`rule.json` for policies; the `rule`, `assume`, `init`,
   ranges and Lean `statement` of each case otherwise), so what was
   approved is what is checked:

   ```sh
   flashteams record_code_rule --repository '{"remote_url":"<remote>"}' --sentence "<sentence>" --exact_form "<exact form, then the helper's form>" --approved true
   ```

   Keep the `rule_id` it answers. If it answers `managers_only`, record
   it without `--approved` and tell the person who can approve it in the
   Factory Floor's Security tab; stop there until it is approved. If it
   answers `repository_not_linked` or `product_ambiguous`, ask the person
   which product and send again with `--product_id`.

6. **Check database read policies** (skip when the rule has none).

   `python3 "HELPER" query` prints one read-only statement (add
   `--schema <name>` for schemas beyond `public`, and `--role <name>`
   when signed-in people use a role other than `authenticated`). Run it
   with the database access you have: `psql` with a connection the person
   gives you, Flash Console's database tools, or a database MCP server.
   It answers one JSON value: the policies, the tables and their columns,
   the enum types and the helper functions the policies call. It holds no
   rows of data. Save it as `<work folder>/catalogue.json`.

   Read it to find the table that records who belongs to which group
   (often `organization_members`), and write `<work folder>/rule.json`
   before step 5, since it is part of what the person approves:

   ```json
   {
     "family": "postgres-read-policies",
     "person": "auth.uid()",
     "role": "authenticated",
     "membership": { "table": "organization_members", "person": "user_id", "group": "organization_id", "status": "status", "role": "role" },
     "group_column": "organization_id",
     "allow": { "statuses": ["active"], "own_row": true, "rows_without_group": true }
   }
   ```

   `allow` is who may read a row that belongs to a group: a member whose
   status is in `statuses`; with `own_row`, the person the row is about
   (`own_columns` limits which columns count); with `rows_without_group`,
   anyone, when the row has no group. Rows shared on purpose go in
   `rows_where`, written as the policy writes them.

   Then
   `python3 "HELPER" check --rule <work folder>/rule.json --catalogue <work folder>/catalogue.json --out <work folder>/policies`.
   When PostgreSQL is here it makes a scratch database from the
   catalogue, with no rows of the real one, tries each break there, and
   removes it. A `disproved` piece with `"seen": true` was seen there;
   one without was found by the solver only, and `not_seen_because` says
   why it was not tried.

7. **Check any other code.** For each piece, make a folder
   `<work folder>/cases/<piece>` holding three things.

   **`case.json`**, for a rule about one call:

   ```json
   {
     "piece": { "target_kind": "function", "target_name": "price", "path": "src/pricing.py" },
     "files": ["src/pricing.py"],
     "runner": ["python3", "<work folder>/cases/price/run.py"],
     "inputs": { "amount": { "type": "int", "min": 0, "max": 1000000 }, "member": { "type": "bool" }, "coupon": { "type": "int", "min": 0, "max": 1000000 } },
     "outputs": { "total": { "type": "int" } },
     "rule": "(and (>= total 0) (<= total amount))"
   }
   ```

   - `piece`: `target_kind` is `function`, `route`, `table` or `policy`.
   - `files`: the real code's files, as paths from the repository's top
     folder. They are recorded with the answer, so a later change to one
     puts the answer out of date.
   - `inputs` and `outputs`: each `int` (with `min` and `max` when the
     rule states a range), `bool`, or `choice` with `of`, a list of plain
     words. Turn anything else into these: a missing value becomes a
     `bool`, a kind of user becomes a `choice`.
   - `rule`, and `assume` when the rule only speaks of some inputs: one
     expression each in SMT-LIB, over the names of the inputs and outputs.

   For a rule about every sequence of actions, add `"kind": "sequence"`.
   `state` replaces `outputs` and names what the rule is about; `inputs`
   describe one action, usually an `action` choice and its values;
   `init` says what is true of the state at the start; `rule` is over the
   state; `supporting` may list further facts over the state:

   ```json
   {
     "kind": "sequence",
     "state": { "balance": { "type": "int" } },
     "inputs": { "action": { "type": "choice", "of": ["add", "spend"] }, "amount": { "type": "int", "min": 0, "max": 1000 } },
     "init": "(= balance 0)",
     "rule": "(>= balance 0)"
   }
   ```

   **`model.smt2`**: the model, as definitions only (`define-fun`; the
   helper refuses anything that states a fact). Define each output by
   name with no arguments, over the inputs; for a sequence, define
   `next_<name>` for each part of the state, over the state and the
   action:

   ```
   (define-fun after_member () Int (ite member (- amount (div amount 10)) amount))
   (define-fun total () Int (- after_member (ite (< coupon after_member) coupon after_member)))
   ```

   **The runner**: a small program that runs the real code. It reads one
   JSON object a line and prints one a line. For one call it reads the
   inputs and prints the outputs. For a sequence it reads
   `{"actions": [...]}`, starts the code fresh, and prints
   `{"start": {state}, "states": [the state after each action]}`. It must
   call the code in `files` itself, never a copy of its logic, and give
   the same answer every time.

   Then `python3 "HELPER" model --case <folder> --out <work folder>/code`
   (give `--case` again for each piece). For each piece the helper:

   1. generates the inputs (2,000, or 200 sequences of 12 actions; the
      ends of every range and every number the model names are always
      among them), runs the code and the model on each, and stops at the
      first difference;
   2. checks the rule on everything the code just did, so a break that
      shows in plain running is reported at once;
   3. asks the solver whether any input in the ranges breaks the rule in
      the model. For a sequence it asks whether the rule is true at the
      start and whether any single action can make it false, which
      covers every sequence of any length. When that fails it looks for a
      real breaking sequence from the code's own start;
   4. runs any break the solver finds on the real code, and reports it
      only when the code breaks the rule too.

   When a piece is not settled, `waits_on` and `note` say what to do:

   - **the model: it does not match the code**: the note gives the input
     and both answers. Read the code again, correct the model, run again.
   - **a supporting fact**: the rule alone is not carried from one action
     to the next. The note gives a state from which one action breaks it.
     If the code can never reach that state, add the fact that rules it
     out to `supporting` (such as `"(>= reserved 0)"`) and run again; the
     helper checks each supporting fact the same way as the rule, so a
     false one never makes a rule hold. A supporting fact is not part of
     the rule and needs no approval.
   - **the conditions: no input meets them**: the ranges and `assume`
     contradict each other. Correct them, and show the person if the
     exact form changes.
   - **the solver could not decide**: go to step 8.

8. **A written proof, when the solver cannot decide.** This is for rules
   about lists of any length, loops, or arithmetic the solver gives up
   on. It needs Lean, a proof checker: an 860 MB download that takes 3 GB
   of disk. Tell the person that, and that the piece stays not settled
   without it, and run `python3 "HELPER" setup --lean` only when they
   agree. It comes from Lean's own release page and is kept only when it
   matches the pinned checksum.

   In the piece's folder write `Model.lean`, the model as Lean
   definitions, and add to `case.json`:

   ```json
   "lean": {
     "statement": "∀ (amount coupon : Int) (member : Bool), 0 ≤ amount → 0 ≤ coupon → 0 ≤ price amount member coupon ∧ price amount member coupon ≤ amount",
     "outputs": { "total": "price {amount} {member} {coupon}" }
   }
   ```

   `statement` is the rule as a Lean proposition: show it to the person
   with the exact form in step 5, since it is what Lean will hold the
   proof to. `outputs` gives, for each output (for a sequence, each
   `next_<name>`), the Lean expression that computes it, with the inputs
   in braces. The helper writes `Goal.lean` from the statement. Write
   `Proof.lean`, which starts with `import Goal` and proves
   `theorem rule_holds : Goal`. Only Lean's own `Init` and `Std` may be
   imported, and the helper refuses `sorry`, `axiom`, `instance`,
   notations and macros, and anything else that could leave a step
   unproved or change what the statement's words mean.

   Run step 7's `model` command again. The helper compares the Lean
   model with the code on the generated inputs, has Lean check the proof
   against the goal, confirms it rests on nothing unproved, and replays
   it in Lean's second checker. A proof Lean does not accept leaves the
   piece not settled, with Lean's message in `note`: correct the proof,
   never the statement.

9. **Show it as an analysis, in Flash Console.** Only when you have
   Flash Console's analysis tools (`analysis__new`, `analysis__run`);
   otherwise skip this step. `python3 "HELPER" steps --out <folder> --examples <work folder>/examples.json`
   writes an `analysis` folder: `steps.json` holds each step's topic,
   title, finding and code, and the conclusions. Then:

   1. `analysis__new`. Flash Console lets an analysis read the work
      folder. Only if a step is kept from reading it (an older Flash
      Console), ask once with `analysis__grant` for the `analysis`
      folder; the person decides.
   2. For each step in order: `analysis__run` its `code` as it is, then
      `analysis__save_step` with its `topic`, `title` and `finding`.
   3. `analysis__answer`: a few plain sentences saying what the rule is,
      how many pieces hold, are disproved and are not settled, and what
      each break is, every number linked to its cell; one conclusion for
      each topic; and the `conclusions` from `steps.json` as they are.

   The analysis shows what the helper did: the cases the rule allows and
   forbids, every piece with its answer in full, and for each piece a
   chart of the model's answers against the code's. Never change a
   step's code or finding, and never add a step that gives an answer the
   helper did not. Tell the person it is in their Analysis tab. After a
   later check into the same folder, running the analysis again shows
   the new answers and says which conclusions no longer hold.

10. **Read what it found, and record it.** When breaks are behaviour the
    person meant, or the rule plainly says more than they meant, say so
    and propose a new wording. Once they approve it, record it as a new
    wording of the same rule (`record_code_rule --rule_id <id> ...`),
    change the helper's form to match, and check again. Every earlier
    wording is kept.

    `python3 "HELPER" send --out <folder> --rule-id <rule_id>`, once for
    `<work folder>/policies` and once for `<work folder>/code`. Policy
    breaks not seen on a real database are held back; send them too with
    `--unseen` only when the person agrees, and say they are unconfirmed.
    With only the MCP tools, pass the pieces of each `results.json` to
    `record_rule_results`, at most 500 a call, leaving out the fields
    `seen`, `not_seen_because`, `note` and `disagreement`.

11. **Tell the person**, in plain words: how many pieces hold, how many
    are disproved and how many are not settled; each disproved piece in
    one sentence, with the input or the actions that break it; how each
    piece that holds was settled (the solver, or a written proof) and on
    how many inputs its model was compared with the code; what the
    unsettled pieces wait on; and the link to the rule. Do not fix
    anything unless they ask. A fix is a change to their code or to a
    policy, which is theirs to review and apply.

## When the code has changed

Each answer was recorded with the files it was checked against. To see
which answers a change has put out of date, save what
`flashteams list_code_rules --rule_id <rule_id>` answers to a file in the
work folder and run, from the repository's top folder:

`python3 "HELPER" stale --pieces <that file>`

It lists each piece whose files differ from the ones it was checked
against, and ends with exit code 4 when there are any. An answer that is
out of date says nothing about the code as it is now: tell the person
which ones, and check those pieces again from step 7 (their cases and
models can be reused; correct a model where the code changed). When they
will not be checked again now, add `--send --rule-id <rule_id>`, which
marks each as waiting on a new check so nobody reads an old answer as a
current one. Pieces that are not in files, such as database policies,
are listed apart: check them again with step 6 to know whether they
still stand.

## In a sealed box: a Flash Agent deep analysis

A deep analysis runs this skill on a machine sealed from everything but a
copy of the customer's stack. It is marked so (FLASHTEAMS_PROVE_SEALED=1),
and these replace the steps they name:

- **The tools come with the machine.** The helper is
  /opt/flashteams/prove/flashteams-prove.py; cvc5 and the SQL parser are
  installed beside it. Nothing is downloaded here, and Lean is not in this
  box: skip steps 3 and 8, and a piece the solver cannot decide stays not
  settled, named so. There is no flashteams command and no Flash Console
  tool. Make work folders under /tmp.
- **No person approves the wording.** Write the sentence and its exact
  form yourself, from the code and what the analysis suspects (in place of
  steps 1 and 5), and keep both with what you record. A rule whose cases
  show it says more than you meant is reworded before it is checked.
- **Nothing is recorded in FlashTeams from here.** Skip record_code_rule,
  step 9 and `send` (the helper refuses it here); what the helper answers
  goes into the analysis' own record.
- **A solver answer is never a finding on its own.** A break the helper
  finds is a set of inputs or actions to try: run it on the copy of the
  customer's stack, and call it seen running only once the copy showed it.
- **"Holds" is said apart from "seen running".** A piece that holds holds
  in a model of the code that gave the code's answers on the generated
  inputs (for a policy, a model of the policy's text). It is never "the
  code is safe", and never a weakness seen running.
- **What it is for here:** inputs or sequences of actions that break an
  access or workflow rule (a step skipped or repeated, a balance, who may
  reach what); database read policies and role permission tables; and
  checking that a fix holds. Most suspicions are quicker tried straight on
  the copy: use this when the space of inputs or orders is too large to
  try by hand, or when a rule is written down as data.
