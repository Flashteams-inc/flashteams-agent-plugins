---
name: flashteams
description: Use FlashTeams through the flashteams command that Flash Console provides. Load this for anything about FlashTeams projects, tasks, phases or programs, the exploration graph, FlashBrain, recipes, or questions about the organization's code graph, such as finding, starting, updating or closing a task, reading a project's plan, or asking how a piece of the code fits together.
allowed-tools: Bash(flashteams:*)
---

# FlashTeams through the flashteams command

Inside Flash Console this session has the `flashteams` command. Every
FlashTeams tool is one of its subcommands, and each runs with the
FlashTeams sign-in of the person using Flash Console, so there is nothing
to sign in to and no token to handle. The briefing at the start of the
session says whose sign-in it is, which task the person chose in Flash
Console, if any, and how FlashTeams expects you to work. Follow it.

## Find the tools

```sh
flashteams tools               # every tool, one line each
flashteams help load_task      # what one tool does, its arguments, an example
```

Each argument is a flag named as `flashteams help <tool>` shows it:

```sh
flashteams find_tasks --status in_progress
flashteams load_task --task_id <task id>
flashteams update_task --task_id <task id> --action start
```

- Run `flashteams help <tool>` before you first use a tool, and pass only
  the arguments it lists. `--name value` and `--name=value` both work.
- A list takes its flag once per value, or a JSON array. An object takes
  JSON. `--json '{...}'` passes all the arguments at once.
- `--output json` prints the whole answer as JSON.
- If `flashteams` is not found, run the full path the briefing gives.
- Read each answer. When a tool turns a request down by its own rules,
  the command prints the tool's answer as written on stdout (JSON with
  `"success": false` and the reason) and exits 1. That answer can carry
  what the next step needs, such as a `request_id`.

## Long text

Give `-` as the value to read that argument from standard input. Use it
for handoffs, notes and anything longer than a line, with a quoted
here-document so the shell changes nothing:

```sh
flashteams update_task --task_id <task id> --action close --closing_note - <<'EOF'
What I did, what is finished and what is left, where to pick up,
how to check it works, and anything to watch out for.
EOF
```

Flash Console limits how long one command can be, text from standard input
included. If it says the request is too long, shorten the text, or send it
in parts, for example as several pieces of evidence.

## The working loop

1. `connect_workspace` to the project, then `load_project`.
2. `load_task`, and read `prior_knowledge` first. Never repeat an
   experiment it marks as failed. For a task on a roadmap feature, read
   its `lessons` too and never repeat what they say did not work; record
   what failed or worked with `roadmap_lessons --action add` as you go,
   or `--lessons` when you finish. Only work a task assigned to you, unless
   the person tells you to take it over. `load_task` finds only tasks in
   the connected project: for the task chosen in Flash Console, connect to
   the project the briefing names, and if it names none, ask the person
   which project it is in rather than trying projects one by one.
3. `update_task --action start` before you change anything, so the time
   you spend is measured.
4. Do the work, and run the project's checks.
5. Finish with `update_task --action submit_for_review` (with `--summary`)
   or `--action close` (with `--closing_note`). Write the handoff in plain
   language: what you did, what is done and what is left, where to pick
   up, how to check it works, and anything to watch out for.

Pass `--session` to `load_task` and to every `update_task`, the way you
pass it to `track_work`: your agent (`claude` or `codex`), your own
`session_id` for this conversation as the briefing gives it (leave it out
when you do not know it), the `folder` you work in and its git `branch`.
Pass it only when `flashteams help` lists `--session` for the tool.

A task's clock runs until the task closes, so close each task when its work
is done and start the next when you begin it: a worker's time is split
between the tasks it has in progress at once. Subagents working tasks side
by side each pass the same `session` with their own `worker` name (for
example `"worker":"migrator-2"`), so each one's time counts in full.

```sh
flashteams load_task --task_id <task id> \
  --session '{"agent":"claude","session_id":"<session id>","folder":"<folder>","branch":"<branch>"}'
```

Teammates who can see the roadmap feature the task is part of then see a
one-line summary that an agent is working on it, never the conversation,
and the person sees which of their chats it is, by its name or the start
of its session id.

Work on the product Roadmap gets one task per feature by default, so each
feature's progress counts its own work: `track_work --action status` says
the person's choice in `roadmap_tasks`. With `per_feature` (the default,
and when status says nothing about it), work on another feature gets its
own task, started with `track_work` and named for that feature, never one
task tagged to several features. With `per_roadmap`, one task covers
their work on a roadmap: when `track_work --action start` answers with
their open task for that roadmap instead of making one, tag it to the
feature with `roadmap_tag` and keep working in it, and pass
`--new_task true` only when they want a new one. The person changes this
by asking; only then call `track_work --action set_preference
--roadmap_tasks per_feature` (or `per_roadmap`). The roadmap skill says
more.

Never invent hours. Leave `actual_hours` out so the measured time stands.
Pass it only when that time is wrong, for example when the task sat
started while nobody worked on it, and then give the real time worked,
never an estimate.

Flash Console asks the person before closing a project or phase, editing
documentation, asking FlashBrain, or answering a FlashBrain approval; wait
for that answer, and if the person declines (exit 1), do not try again
unless they ask.

## When a command fails

Flash Console's own errors are one line on stderr, written for the
person. A tool turning a request down answers on stdout instead. The exit
code says what kind of failure it is:

| Exit | Meaning | What to do |
| :- | :- | :- |
| 0 | Done. | Read the answer. |
| 1 | FlashTeams or the tool said no, or the person declined. | Read the answer or the message: it says why. Do not repeat the same call unchanged. |
| 2 | The command was wrong, or too long. | Check `flashteams help <tool>`, or shorten the text. |
| 3 | Flash Console is not running, is too old, or a sandbox blocked it. | If the briefing gave the command's full path, run the same command once with that path in place of `flashteams`. If that fails too, tell the person. See below for sandboxes. |
| 4 | FlashTeams for agents is off or read only in Flash Console, or nobody is signed in. | Tell the person what the message says. Do not work around it. |
| 5 | Flash Console was busy, it took too long, or the network failed. | See below. Never repeat a change before checking it did not happen. |

After exit 5:

- **Busy**, when the message says Flash Console or FlashBrain is already
  answering, or too many calls were made: nothing ran. Wait a little and
  run it again.
- **A tool that only reads:** run it once more.
- **A tool that changes FlashTeams**, such as `update_task`,
  `create_task` or `graph_action`: the change may have been made before
  the time ran out. Check first with a read (`load_task`, `find_tasks`,
  `get_events` or `get_findings`) and run it again only if the change is
  not there.
- **`ask_flashbrain` that took too long:** never ask again, which would
  start a second, paid run. The first run carries on. Check
  `get_flashbrain_answer`: with the `session_id` if you have one, and
  with none for the approvals still waiting on a decision.

## Sandboxes

The command reaches Flash Console through a private socket on this
computer, which an agent's sandbox can block. The message then says so.

- **Codex:** run the same command again, asking to run it outside the
  sandbox, and the person approves it.
- **Claude Code:** the person adds the Flash Console socket to
  `sandbox.network.allowUnixSockets` in their settings.
- **Cursor:** run the same command again outside the sandbox when Cursor
  offers to, and the person approves it.

Never ask for a FlashTeams token or handle one. Use the `flashteams`
command, or the FlashTeams MCP tools when the optional `flashteams-mcp`
plugin gives you them.
