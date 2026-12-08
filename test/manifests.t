#!/usr/bin/perl
# Checks the marketplaces, plugin manifests, MCP servers, hooks
# configuration, skills and the Claude Code shim of every plugin against
# each other and against the hook.
#
# Each agent has two plugins. flashteams holds the status hooks, the
# start-up briefing, the flashteams skill and, for Claude Code, the shim
# that puts the flashteams command on the Bash tool's PATH. flashteams-mcp
# holds only the MCP server and the skill that uses it, so a person can
# install flashteams alone. OpenCode has no plugin with a manifest: its two
# folders hold the skills and helpers a person copies into OpenCode's
# skills folder, and the MCP server as an entry for its config.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Find qw(find);
use FindBin;
use JSON::PP;
use Test::More;

my $ROOT = abs_path("$FindBin::Bin/..");
my %PLUGINS = (
    claude => { flashteams => 'plugins/claude/flashteams', 'flashteams-mcp' => 'plugins/claude/flashteams-mcp' },
    codex  => { flashteams => 'plugins/codex/flashteams',  'flashteams-mcp' => 'plugins/codex/flashteams-mcp' },
    grok   => { flashteams => 'plugins/grok/flashteams',   'flashteams-mcp' => 'plugins/grok/flashteams-mcp' },
    cursor => { flashteams => 'plugins/cursor/flashteams', 'flashteams-mcp' => 'plugins/cursor/flashteams-mcp' },
    opencode => { flashteams => 'plugins/opencode/flashteams', 'flashteams-mcp' => 'plugins/opencode/flashteams-mcp' },
);
my $CLAUDE     = $PLUGINS{claude}{flashteams};
my $CLAUDE_MCP = $PLUGINS{claude}{'flashteams-mcp'};
my $CODEX      = $PLUGINS{codex}{flashteams};
my $CODEX_MCP  = $PLUGINS{codex}{'flashteams-mcp'};
my $GROK       = $PLUGINS{grok}{flashteams};
my $GROK_MCP   = $PLUGINS{grok}{'flashteams-mcp'};
my $CURSOR     = $PLUGINS{cursor}{flashteams};
my $CURSOR_MCP = $PLUGINS{cursor}{'flashteams-mcp'};
my $OPENCODE     = $PLUGINS{opencode}{flashteams};
my $OPENCODE_MCP = $PLUGINS{opencode}{'flashteams-mcp'};
my $RELEASE = '1.15.1';
my $MCP_URL = 'https://flashteams-mcp-server.nisitha.workers.dev/mcp';
my $MCP_SERVER = { mcpServers => { flashteams => { type => 'http', url => $MCP_URL } } };

sub slurp {
    my ($path) = @_;
    open(my $fh, '<:raw', "$ROOT/$path") or die "$path: $!";
    local $/;
    return scalar <$fh>;
}

sub json {
    my ($path) = @_;
    my $data = eval { decode_json(slurp($path)) };
    ok($data, "$path is valid JSON") or diag($@);
    return $data || {};
}

# Every file under a folder, relative to it.
sub files_in {
    my ($dir) = @_;
    my @files;
    find(
        {
            no_chdir => 1,
            wanted   => sub { push @files, substr($_, length("$ROOT/$dir") + 1) if -f $_ },
        },
        "$ROOT/$dir"
    );
    return sort @files;
}

my ($hook_version) = slurp('shared/hooks/flashteams-hook.pl') =~ /^our \$VERSION = '([^']+)';/m;
is($hook_version, $RELEASE, "the hook is version $RELEASE");

# ---------------------------------------------------------------------------
# Claude Code marketplace and plugins.

{
    my $market = json('.claude-plugin/marketplace.json');
    is($market->{name}, 'flashteams', 'Claude Code marketplace is named flashteams');
    ok($market->{owner} && $market->{owner}{name}, 'Claude Code marketplace has an owner');
    my @entries = @{ $market->{plugins} || [] };
    is_deeply([map { $_->{name} } @entries], [qw(flashteams flashteams-mcp)],
        'Claude Code marketplace lists flashteams and flashteams-mcp');
    for my $entry (@entries) {
        my $name = $entry->{name};
        is($entry->{source}, "./$PLUGINS{claude}{$name}", "Claude Code $name entry points at its own folder");
        ok(!exists $entry->{version}, "Claude Code $name: the version lives only in plugin.json");
        ok($entry->{description}, "Claude Code $name entry has a description");

        my $manifest = json("$PLUGINS{claude}{$name}/.claude-plugin/plugin.json");
        is($manifest->{name},    $name,         "Claude Code $name plugin.json name");
        is($manifest->{version}, $hook_version, "Claude Code $name plugin version matches the hook");
        is($manifest->{license}, 'MIT',         "Claude Code $name plugin license");
        ok(!exists $manifest->{$_}, "Claude Code $name plugin.json names no $_, so the default folders hold them")
          for qw(hooks mcpServers skills);
    }

    # flashteams: hooks, the skills, the scan helper and the shim, and no MCP
    # server.
    is_deeply(
        [files_in($CLAUDE)],
        [qw(.claude-plugin/plugin.json bin/flashteams hooks/flashteams-hook.pl hooks/flashteams-hook.sh
            hooks/hooks.json prove/flashteams-prove.py scan/flashteams-scan.pl skills/architecture-review/SKILL.md skills/flash-design/SKILL.md skills/flashteams/SKILL.md
            skills/prove/SKILL.md skills/roadmap/SKILL.md skills/security-audit/SKILL.md skills/sql-audit/SKILL.md skills/visual-qa/SKILL.md)],
        'the Claude Code flashteams plugin holds the hooks, the skills, the scan helper and the shim'
    );
    ok(-x "$ROOT/$CLAUDE/bin/flashteams", 'the Claude Code shim is executable');
    like(slurp("$CLAUDE/bin/flashteams"), qr{\A#!/bin/sh\n}, 'the Claude Code shim is a POSIX sh script');

    # flashteams-mcp: the MCP server and its skill, nothing else.
    is_deeply(
        [files_in($CLAUDE_MCP)],
        [qw(.claude-plugin/plugin.json .mcp.json skills/flashteams-next-task/SKILL.md)],
        'the Claude Code flashteams-mcp plugin holds only the MCP server and its skill'
    );
    # The one header names the conversation: the Flash Console pane the
    # agent runs in, the name Flash Console's own flashteams command uses,
    # so the server keeps the pane's project when Claude Code reconnects. It
    # is "pane:" outside Flash Console, which names none. No token.
    is_deeply(json("$CLAUDE_MCP/.mcp.json"),
        { mcpServers => { flashteams => { %{ $MCP_SERVER->{mcpServers}{flashteams} },
            headers => { 'X-FlashTeams-Conversation' => 'pane:${FLASH_CONSOLE_PANE:-}' } } } },
        'Claude Code flashteams-mcp bundles the flashteams MCP server, with no token, naming its pane');
}

# ---------------------------------------------------------------------------
# Codex marketplace and plugins.
#
# Codex 0.160 loads a plugin's hooks only from a .codex-plugin/plugin.json
# manifest. Given a root plugin.json instead (the Agent Plugins layout), it
# still loads the skill and the MCP server but registers no hooks at all,
# even when a .codex-plugin/plugin.json sits beside it. So each Codex plugin
# has only .codex-plugin/plugin.json, and the hooks sit at hooks/hooks.json,
# where Codex looks when the manifest names no hooks.

{
    my $market = json('.agents/plugins/marketplace.json');
    is($market->{name}, 'flashteams', 'Codex marketplace is named flashteams');
    my @entries = @{ $market->{plugins} || [] };
    is_deeply([map { $_->{name} } @entries], [qw(flashteams flashteams-mcp)],
        'Codex marketplace lists flashteams and flashteams-mcp');
    my %installation = map { $_ => 1 } qw(NOT_AVAILABLE AVAILABLE INSTALLED_BY_DEFAULT);
    my %authentication = map { $_ => 1 } qw(ON_INSTALL ON_USE);
    for my $entry (@entries) {
        my $name = $entry->{name};
        is_deeply($entry->{source}, { source => 'local', path => "./$PLUGINS{codex}{$name}" },
            "Codex $name entry points at its own folder");
        ok(!exists $entry->{version}, "Codex $name: the version lives only in plugin.json");
        ok($installation{ $entry->{policy}{installation} // '' }, "Codex $name entry has an installation policy");
        ok($authentication{ $entry->{policy}{authentication} // '' }, "Codex $name entry has an authentication policy");
        ok($entry->{category}, "Codex $name entry has a category");

        my $manifest = json("$PLUGINS{codex}{$name}/.codex-plugin/plugin.json");
        is($manifest->{name},    $name,         "Codex $name plugin.json name");
        is($manifest->{version}, $hook_version, "Codex $name plugin version matches the hook");
        is($manifest->{license}, 'MIT',         "Codex $name plugin license");
        ok($manifest->{description} && $manifest->{author} && $manifest->{author}{name},
            "Codex $name plugin.json has a description and an author");
        is($manifest->{skills}, './skills/', "Codex $name plugin.json names the skills folder");

        # The fields Codex's own plugin validator accepts. It rejects hooks,
        # and naming hooks would also stop Codex looking at hooks/hooks.json.
        my %known = map { $_ => 1 } qw(id name version description skills apps mcpServers interface author
                                       homepage repository license keywords);
        my @unknown = grep { !$known{$_} } sort keys %$manifest;
        is("@unknown", '', "Codex $name plugin.json has only fields Codex accepts");
        ok(!exists $manifest->{hooks}, "Codex $name: hooks, if any, are found at hooks/hooks.json, the default");

        my $interface = $manifest->{interface} || {};
        for my $field (qw(displayName shortDescription longDescription developerName category)) {
            ok(defined $interface->{$field} && !ref $interface->{$field} && $interface->{$field} =~ /\S/,
                "Codex $name plugin interface has $field");
        }
        ok(ref $interface->{capabilities} eq 'ARRAY' && !grep({ ref $_ || !/\S/ } @{ $interface->{capabilities} }),
            "Codex $name plugin interface lists its capabilities");
        ok(ref $interface->{defaultPrompt} eq 'ARRAY' && @{ $interface->{defaultPrompt} } >= 1
              && @{ $interface->{defaultPrompt} } <= 3, "Codex $name plugin interface has one to three starter prompts");
        like($interface->{websiteURL} // '', qr{\Ahttps://}, "Codex $name plugin website is https");
    }

    ok(!exists json("$CODEX/.codex-plugin/plugin.json")->{mcpServers}, 'Codex flashteams has no MCP server');
    is(json("$CODEX_MCP/.codex-plugin/plugin.json")->{mcpServers}, './.mcp.json',
        'Codex flashteams-mcp plugin.json names its MCP servers file');

    # Codex puts no plugin folder on the PATH, so the Codex plugin has no
    # shim: Flash Console puts the flashteams command on the PATH itself.
    is_deeply(
        [files_in($CODEX)],
        [qw(.codex-plugin/plugin.json hooks/flashteams-hook.pl hooks/flashteams-hook.sh hooks/hooks.json
            prove/flashteams-prove.py scan/flashteams-scan.pl skills/architecture-review/SKILL.md skills/flash-design/SKILL.md skills/flashteams/SKILL.md
            skills/prove/SKILL.md skills/roadmap/SKILL.md skills/security-audit/SKILL.md skills/sql-audit/SKILL.md skills/visual-qa/SKILL.md)],
        'the Codex flashteams plugin holds the hooks, the skills and the scan helper'
    );
    is_deeply(
        [files_in($CODEX_MCP)],
        [qw(.codex-plugin/plugin.json .mcp.json skills/flashteams-next-task/SKILL.md)],
        'the Codex flashteams-mcp plugin holds only the MCP server and its skill'
    );
    is_deeply(json("$CODEX_MCP/.mcp.json"), $MCP_SERVER,
        'Codex flashteams-mcp bundles the flashteams MCP server, with no token or header');
}

# ---------------------------------------------------------------------------
# Grok CLI marketplace and plugins.
#
# Grok CLI reads its own index, .grok-plugin/marketplace.json, before Claude
# Code's, so it installs the plugins made for it, whose hooks name grok.
# Each has its manifest at .grok-plugin/plugin.json and keeps its hooks,
# skills and MCP servers in the folders Grok CLI looks in by default.

{
    my $market = json('.grok-plugin/marketplace.json');
    is($market->{name}, 'flashteams', 'Grok CLI marketplace is named flashteams');
    ok($market->{owner} && $market->{owner}{name}, 'Grok CLI marketplace has an owner');
    my @entries = @{ $market->{plugins} || [] };
    is_deeply([map { $_->{name} } @entries], [qw(flashteams flashteams-mcp)],
        'Grok CLI marketplace lists flashteams and flashteams-mcp');
    for my $entry (@entries) {
        my $name = $entry->{name};
        is_deeply($entry->{source}, { type => 'local', path => "./$PLUGINS{grok}{$name}" },
            "Grok CLI $name entry points at its own folder");
        ok(!exists $entry->{version}, "Grok CLI $name: the version lives only in plugin.json");
        ok($entry->{description}, "Grok CLI $name entry has a description");

        my $manifest = json("$PLUGINS{grok}{$name}/.grok-plugin/plugin.json");
        is($manifest->{name},    $name,         "Grok CLI $name plugin.json name");
        like($manifest->{name}, qr/\A[a-z0-9](?:[a-z0-9-]{0,62}[a-z0-9])?\z/,
            "Grok CLI $name: a name Grok CLI accepts, lowercase letters, digits and hyphens");
        is($manifest->{version}, $hook_version, "Grok CLI $name plugin version matches the hook");
        is($manifest->{license}, 'MIT',         "Grok CLI $name plugin license");
        ok($manifest->{description} && $manifest->{author} && $manifest->{author}{name},
            "Grok CLI $name plugin.json has a description and an author");
        ok(!exists $manifest->{$_}, "Grok CLI $name plugin.json names no $_, so the default folders hold them")
          for qw(hooks mcpServers skills);
    }

    # Grok CLI puts no plugin folder on the PATH, so its plugin has no shim:
    # Flash Console puts the flashteams command on the PATH itself.
    is_deeply(
        [files_in($GROK)],
        [qw(.grok-plugin/plugin.json hooks/flashteams-hook.pl hooks/flashteams-hook.sh hooks/hooks.json
            prove/flashteams-prove.py scan/flashteams-scan.pl skills/architecture-review/SKILL.md skills/flash-design/SKILL.md skills/flashteams/SKILL.md
            skills/prove/SKILL.md skills/roadmap/SKILL.md skills/security-audit/SKILL.md skills/sql-audit/SKILL.md skills/visual-qa/SKILL.md)],
        'the Grok CLI flashteams plugin holds the hooks, the skills and the scan helper'
    );
    is_deeply(
        [files_in($GROK_MCP)],
        [qw(.grok-plugin/plugin.json .mcp.json skills/flashteams-next-task/SKILL.md)],
        'the Grok CLI flashteams-mcp plugin holds only the MCP server and its skill'
    );
    is_deeply(json("$GROK_MCP/.mcp.json"), $MCP_SERVER,
        'Grok CLI flashteams-mcp bundles the flashteams MCP server, with no token or header');
}

# ---------------------------------------------------------------------------
# Cursor marketplace and plugins.
#
# Cursor reads a repository's .cursor-plugin/marketplace.json, and each
# plugin's manifest at .cursor-plugin/plugin.json. It finds the skills in
# skills/, the hooks in hooks/hooks.json and the MCP servers in mcp.json at
# the plugin's root, where it looks when the manifest names none. Only the
# fields its plugin reference lists are used.

{
    my $market = json('.cursor-plugin/marketplace.json');
    is($market->{name}, 'flashteams', 'Cursor marketplace is named flashteams');
    ok($market->{owner} && $market->{owner}{name}, 'Cursor marketplace has an owner');
    my %known_market = map { $_ => 1 } qw(name owner plugins metadata);
    is(join(' ', grep { !$known_market{$_} } sort keys %$market), '', 'Cursor marketplace has only fields Cursor lists');
    is(join(' ', grep { !/\A(?:name|email)\z/ } sort keys %{ $market->{owner} || {} }), '',
        'Cursor marketplace owner has only a name and an email');
    ok($market->{metadata} && $market->{metadata}{description}, 'Cursor marketplace has a description');
    my @entries = @{ $market->{plugins} || [] };
    is_deeply([map { $_->{name} } @entries], [qw(flashteams flashteams-mcp)],
        'Cursor marketplace lists flashteams and flashteams-mcp');
    for my $entry (@entries) {
        my $name = $entry->{name};
        is($entry->{source}, "./$PLUGINS{cursor}{$name}", "Cursor $name entry points at its own folder");
        unlike($entry->{source}, qr{\.\.|\A/}, "Cursor $name entry is a path inside the repository");
        ok(!exists $entry->{version}, "Cursor $name: the version lives only in plugin.json");
        ok($entry->{description}, "Cursor $name entry has a description");

        my $manifest = json("$PLUGINS{cursor}{$name}/.cursor-plugin/plugin.json");
        is($manifest->{name},    $name,         "Cursor $name plugin.json name");
        like($manifest->{name}, qr/\A[a-z0-9](?:[a-z0-9.-]*[a-z0-9])?\z/,
            "Cursor $name: a name Cursor accepts, lowercase letters, digits, hyphens and periods");
        is($manifest->{version}, $hook_version, "Cursor $name plugin version matches the hook");
        is($manifest->{license}, 'MIT',         "Cursor $name plugin license");
        ok($manifest->{description} && $manifest->{author} && $manifest->{author}{name},
            "Cursor $name plugin.json has a description and an author");
        my %known = map { $_ => 1 } qw(name description version author homepage repository license keywords logo
                                       rules agents skills commands hooks mcpServers variables);
        is(join(' ', grep { !$known{$_} } sort keys %$manifest), '', "Cursor $name plugin.json has only fields Cursor lists");
        is(join(' ', grep { !/\A(?:name|email)\z/ } sort keys %{ $manifest->{author} || {} }), '',
            "Cursor $name plugin author has only a name and an email");
        ok(!exists $manifest->{$_}, "Cursor $name plugin.json names no $_, so the default folders hold them")
          for qw(hooks mcpServers skills);
    }

    # Cursor puts no plugin folder on the PATH, so its plugin has no shim:
    # Flash Console puts the flashteams command on the PATH itself.
    is_deeply(
        [files_in($CURSOR)],
        [qw(.cursor-plugin/plugin.json hooks/flashteams-hook.pl hooks/flashteams-hook.sh hooks/hooks.json
            prove/flashteams-prove.py scan/flashteams-scan.pl skills/architecture-review/SKILL.md skills/flash-design/SKILL.md skills/flashteams/SKILL.md
            skills/prove/SKILL.md skills/roadmap/SKILL.md skills/security-audit/SKILL.md skills/sql-audit/SKILL.md skills/visual-qa/SKILL.md)],
        'the Cursor flashteams plugin holds the hooks, the skills and the helpers'
    );
    # Cursor reads a plugin's MCP servers from mcp.json, with no dot, and
    # takes a server with a url for a remote one.
    is_deeply(
        [files_in($CURSOR_MCP)],
        [qw(.cursor-plugin/plugin.json mcp.json skills/flashteams-next-task/SKILL.md)],
        'the Cursor flashteams-mcp plugin holds only the MCP server and its skill'
    );
    is_deeply(json("$CURSOR_MCP/mcp.json"), { mcpServers => { flashteams => { url => $MCP_URL } } },
        'Cursor flashteams-mcp bundles the flashteams MCP server, with no token or header');
}

# ---------------------------------------------------------------------------
# OpenCode.
#
# OpenCode finds skills in the folders of its skills folder, at any depth,
# and has no plugin manifest for skills, so plugins/opencode/flashteams is
# copied there as it is: skills/, and beside it scan/ and prove/, two
# folders above each skill, where the skills look for their helpers. It
# runs no hook commands, so there are none. Its MCP servers are entries in
# its own config, so flashteams-mcp holds that entry and the skill.

{
    is_deeply(
        [files_in($OPENCODE)],
        [qw(prove/flashteams-prove.py scan/flashteams-scan.pl skills/architecture-review/SKILL.md skills/flash-design/SKILL.md skills/flashteams/SKILL.md
            skills/prove/SKILL.md skills/roadmap/SKILL.md skills/security-audit/SKILL.md skills/sql-audit/SKILL.md skills/visual-qa/SKILL.md)],
        'the OpenCode flashteams folder holds the skills and the helpers, and no hooks'
    );
    is_deeply(
        [files_in($OPENCODE_MCP)],
        [qw(opencode.json skills/flashteams-next-task/SKILL.md)],
        'the OpenCode flashteams-mcp folder holds only the MCP server entry and its skill'
    );
    # The entry as OpenCode 1 writes it, which OpenCode 2 reads too: the
    # server by its name under mcp, and remote for a server reached by URL.
    is_deeply(json("$OPENCODE_MCP/opencode.json"),
        { '$schema' => 'https://opencode.ai/config.json', mcp => { flashteams => { type => 'remote', url => $MCP_URL } } },
        'OpenCode flashteams-mcp names the flashteams MCP server, with no token or header');

    # No file sits where OpenCode would take it for a skill of its own, and
    # none is hidden, which OpenCode would pass over.
    ok(!-e "$ROOT/$OPENCODE/SKILL.md", 'the OpenCode flashteams folder is not itself a skill');
    ok(!grep({ m{(?:\A|/)\.} } files_in($OPENCODE), files_in($OPENCODE_MCP)), 'OpenCode has no hidden file or folder');
    # Each skill is in a folder of its own name, as OpenCode and Cursor
    # name a skill by its folder.
    for my $plugin ($OPENCODE, $CURSOR) {
        for my $file (grep { m{\Askills/} } files_in($plugin)) {
            my ($folder) = $file =~ m{\Askills/([^/]+)/SKILL\.md\z};
            my ($named) = slurp("$plugin/$file") =~ /\A---\nname: ([^\n]+)\n/;
            is($named, $folder, "$plugin/$file is named after its folder");
            like($folder // '', qr/\A[a-z0-9]+(?:-[a-z0-9]+)*\z/, "$plugin/$file: a name of lowercase letters, digits and hyphens");
        }
    }
}

# No agent loads another's manifest. A Codex plugin has no root plugin.json,
# which would make Codex skip its hooks, and no mcp.json, which Codex would
# not read from this layout. Grok CLI reads a root plugin.json first, then
# .grok-plugin/plugin.json, then .claude-plugin/plugin.json, so its plugins
# have only their own, and no other agent's plugin has one of Grok CLI's.
# Cursor takes a root plugin.json for a plugin of the open format, which
# carries no hooks, so its plugins have only .cursor-plugin/plugin.json.
# OpenCode's folders have no manifest at all.
for my $name (qw(flashteams flashteams-mcp)) {
    ok(!-e "$ROOT/$PLUGINS{claude}{$name}/$_", "the Claude Code $name plugin has no $_")
      for qw(plugin.json mcp.json .codex-plugin .grok-plugin .cursor-plugin);
    ok(!-e "$ROOT/$PLUGINS{codex}{$name}/$_", "the Codex $name plugin has no $_")
      for qw(.claude-plugin plugin.json mcp.json .grok-plugin .cursor-plugin);
    ok(!-e "$ROOT/$PLUGINS{grok}{$name}/$_", "the Grok CLI $name plugin has no $_")
      for qw(.claude-plugin .codex-plugin plugin.json mcp.json .cursor-plugin);
    ok(!-e "$ROOT/$PLUGINS{cursor}{$name}/$_", "the Cursor $name plugin has no $_")
      for qw(.claude-plugin .codex-plugin .grok-plugin plugin.json .mcp.json);
    ok(!-e "$ROOT/$PLUGINS{opencode}{$name}/$_", "the OpenCode $name folder has no $_")
      for qw(.claude-plugin .codex-plugin .grok-plugin .cursor-plugin plugin.json .mcp.json mcp.json hooks);
}

# ---------------------------------------------------------------------------
# Hooks: every command starts the shared hook with the right agent and the
# event it is registered for, through a guard that exits 0 without a word
# when the starter is missing or unreadable. Codex keeps running the hook
# commands it read from a plugin folder after an update has deleted that
# folder, and sh on a missing file complains and exits non-zero. Only these
# commands keep stdout: the session start, for the briefing; Claude Code's
# permission check on Bash commands (flashteams-permission), for the answer
# that lets a plain flashteams command run without Claude Code's prompt;
# and Claude Code's two asks (ask-permission and ask-elicitation), for the
# person's answer on Flash Console's card. Every other hook discards stdout
# as well as stderr. Every hook has a short timeout but the asks, which
# wait for the person as long as the card does.
#
# On Windows:
#
#   - Claude Code runs the same command in Git Bash, and the starter hands
#     the hook to Flash Console's flashteams.exe. Claude Code has no field
#     for a Windows command, so its commands start with $(exit 0); which in
#     sh, bash and zsh does nothing, and in PowerShell, which Claude Code
#     uses on a PC without Git Bash, ends the run there with exit 0. So
#     there the hooks do nothing, instead of failing on every event.
#   - Grok CLI does the same, with the same commands: Git Bash when it finds
#     it, else PowerShell.
#   - Codex runs commandWindows in PowerShell instead of command. It finds
#     flashteams.exe the same way the starter does and runs it with
#     --hook, and it exits 0 without a word when it is not there. It names
#     no plugin file and has no ${...} for Codex to fill in.

my $POWERSHELL_EXIT = '$(exit 0); ';
my $GUARD_START = q{sh -c '{ set +eux; } 2>/dev/null; f=$1; shift; [ -r "$f" ] || exit 0; };
my $QUIET_GUARD = $GUARD_START . q{sh "$f" "$@" >/dev/null 2>&1; exit 0' sh};
my $STDOUT_GUARD = $GUARD_START . q{sh "$f" "$@" 2>/dev/null; exit 0' sh};
my $PERMISSION = 'flashteams-permission';
my %ASK = ('ask-permission' => 1, 'ask-elicitation' => 1);

# Codex's command on Windows for one event: PowerShell that runs
# flashteams.exe from FLASH_CONSOLE_BIN, else from
# %LOCALAPPDATA%\Flash Console\bin, only when that is a full path to a file,
# and exits 0 whatever happens. Only the session start keeps stdout.
sub windows_command {
    my ($event, $keeps_stdout) = @_;
    my $run = "& \$f --hook codex $event 2>\$null" . ($keeps_stdout ? '' : ' | Out-Null');
    return q{$d = $env:FLASH_CONSOLE_BIN; if (-not $d) { $d = $env:LOCALAPPDATA + '\Flash Console\bin' }; }
      . q{$f = $d + '\flashteams.exe'; }
      . q{if ($f -match '^[A-Za-z]:[\\\\/]' -and (Test-Path -LiteralPath $f -PathType Leaf -ErrorAction SilentlyContinue)) }
      . "{ try { $run } catch { } }; exit 0";
}

# Each event's matcher groups, in order: the matcher, the name the command
# hands the starter, and whether the command keeps stdout.
my %HOOKS = (
    claude => {
        file   => "$CLAUDE/hooks/hooks.json",
        root   => 'CLAUDE_PLUGIN_ROOT',
        events => {
            SessionStart       => [[undef, 'SessionStart', 1]],
            UserPromptSubmit   => [[undef, 'UserPromptSubmit']],
            PreToolUse         => [['AskUserQuestion', 'PreToolUse'], ['Bash', $PERMISSION, 1]],
            PostToolUse        => [[undef, 'PostToolUse']],
            PostToolUseFailure => [[undef, 'PostToolUseFailure']],
            PermissionRequest  => [[undef, 'PermissionRequest'], [undef, 'ask-permission', 1]],
            Elicitation        => [[undef, 'ask-elicitation', 1]],
            Notification => [['permission_prompt|idle_prompt|elicitation_dialog|elicitation_url_dialog', 'Notification']],
            SubagentStart      => [[undef, 'SubagentStart']],
            SubagentStop       => [[undef, 'SubagentStop']],
            Stop               => [[undef, 'Stop']],
            StopFailure        => [[undef, 'StopFailure']],
        },
    },
    codex => {
        file   => "$CODEX/hooks/hooks.json",
        root   => 'PLUGIN_ROOT',
        events => {
            SessionStart      => [[undef, 'SessionStart', 1]],
            UserPromptSubmit  => [[undef, 'UserPromptSubmit']],
            PreToolUse        => [['^request_user_input$', 'PreToolUse']],
            PostToolUse       => [[undef, 'PostToolUse']],
            PermissionRequest => [[undef, 'PermissionRequest']],
            Stop              => [[undef, 'Stop']],
            Interrupt         => [[undef, 'Interrupt']],
        },
    },
    # Grok CLI reads nothing a hook prints but a gate's answer, which none of
    # these is, so none keeps stdout. It has no event for a permission
    # request, only a notification, and no question tool to watch.
    grok => {
        file   => "$GROK/hooks/hooks.json",
        root   => 'GROK_PLUGIN_ROOT',
        events => {
            SessionStart       => [[undef, 'SessionStart']],
            UserPromptSubmit   => [[undef, 'UserPromptSubmit']],
            PostToolUse        => [[undef, 'PostToolUse']],
            PostToolUseFailure => [[undef, 'PostToolUseFailure']],
            Notification       => [['permission_prompt|idle_prompt', 'Notification']],
            Stop               => [[undef, 'Stop']],
            StopFailure        => [[undef, 'StopFailure']],
            StopCancelled      => [[undef, 'StopCancelled']],
        },
    },
);
for my $agent (sort keys %HOOKS) {
    my $spec = $HOOKS{$agent};
    my $config = json($spec->{file});
    is_deeply([sort keys %{ $config->{hooks} || {} }], [sort keys %{ $spec->{events} }], "$agent hooks the expected events");
    for my $event (sort keys %{ $config->{hooks} || {} }) {
        my $groups = $config->{hooks}{$event};
        my $expected = $spec->{events}{$event} || [];
        is(scalar @$groups, scalar @$expected, "$agent $event has " . scalar(@$expected) . ' matcher group(s)');
        for my $i (0 .. $#$expected) {
            my ($matcher, $name, $keeps_stdout) = @{ $expected->[$i] };
            my $group = $groups->[$i] || {};
            is($group->{matcher}, $matcher, "$agent $event matcher " . ($matcher // '(none)'));
            my @handlers = @{ $group->{hooks} || [] };
            is(scalar @handlers, 1, "$agent $event $name has one handler");
            my $handler = $handlers[0] || {};
            is($handler->{type}, 'command', "$agent $event $name is a command hook");
            my $guard = $keeps_stdout ? $STDOUT_GUARD : $QUIET_GUARD;
            my $prefix = $agent eq 'codex' ? '' : $POWERSHELL_EXIT;
            is($handler->{command}, qq{$prefix$guard "\${$spec->{root}}/hooks/flashteams-hook.sh" $agent $name},
                $keeps_stdout
                ? "$agent $event $name starts the shared hook through the guard, keeping stdout for its answer"
                : "$agent $event $name starts the shared hook through the guard, with stdout discarded");
            ok(!exists $handler->{args}, "$agent $event $name runs through sh, so a missing Perl or starter stays quiet");
            ok(!exists $handler->{shell}, "$agent $event $name leaves the shell to the agent, so it runs on every system");
            ok(!exists $handler->{if}, "$agent $event $name runs for every call its matcher takes");
            ok(!$handler->{async}, "$agent $event $name runs in order");
            if ($ASK{$name}) {
                is($handler->{timeout}, 600, "$agent $event $name waits ten minutes for the person");
            }
            else {
                cmp_ok($handler->{timeout} // 99, '<=', 5, "$agent $event $name has a short timeout");
            }
            ok(!exists $handler->{additionalContextLimit}, "$agent $event $name keeps the agent's own context limit");
            if ($agent eq 'codex') {
                is($handler->{commandWindows}, windows_command($name, $keeps_stdout),
                    "codex $event $name has its Windows command, which runs flashteams.exe --hook codex $name");
            }
            else {
                ok(!exists $handler->{commandWindows}, "$agent $event $name has no Windows command, which $agent would not read");
            }
            for my $field (qw(command commandWindows)) {
                next unless defined $handler->{$field};
                unlike($handler->{$field}, qr/[^\x20-\x7e]/, "$agent $event $name: $field is printable ASCII");
            }
        }
    }
    # The hook's longest run at a session start: the input, the status
    # event and the briefing, well inside the agent's timeout. Grok CLI is
    # not briefed.
    cmp_ok($config->{hooks}{SessionStart}[0]{hooks}[0]{timeout}, '>=', 4,
        "$agent SessionStart leaves time for the briefing") unless $agent eq 'grok';

    # Which commands keep stdout, read from the file itself.
    my @handlers = map { @{ $_->{hooks} } } map { @{ $config->{hooks}{$_} } } sort keys %{ $config->{hooks} || {} };
    my @keeping = sort map { $_->{command} =~ / (\S+)\z/ ? $1 : '?' }
      grep { $_->{command} !~ m{>/dev/null 2>&1; exit 0'} } @handlers;
    my %keeps = (claude => [sort 'SessionStart', $PERMISSION, keys %ASK], codex => ['SessionStart'], grok => []);
    is_deeply(\@keeping, $keeps{$agent},
          $agent eq 'claude' ? 'claude: only the session start, the permission check and the asks keep stdout'
        : $agent eq 'codex'  ? 'codex: only the session start keeps stdout'
        :                      'grok: no hook keeps stdout');
}

# Claude Code's permission check: a PreToolUse hook on the Bash tool, so it
# runs before every Bash command, and the flashteams skill's allowed-tools
# covers only the turn that loads the skill. Codex has no such hook: its
# approvals are about its sandbox, and Codex is left to ask as it does.
{
    my $claude = json("$CLAUDE/hooks/hooks.json")->{hooks};
    my ($bash) = grep { ($_->{matcher} // '') eq 'Bash' } @{ $claude->{PreToolUse} || [] };
    ok($bash, 'Claude Code has a PreToolUse hook on the Bash tool');
    like($bash && $bash->{hooks}[0]{command}, qr/ claude \Q$PERMISSION\E\z/, 'it runs the permission check');
    my @elsewhere = grep { $_ ne 'PreToolUse' && grep { $_->{command} =~ /\Q$PERMISSION\E/ } map { @{ $_->{hooks} } } @{ $claude->{$_} } }
      sort keys %$claude;
    is("@elsewhere", '', 'Claude Code runs the permission check for no other event');

    my $codex = json("$CODEX/hooks/hooks.json")->{hooks};
    my @codex_bash = grep { ($_->{matcher} // '') =~ /Bash/i } map { @{ $codex->{$_} } } sort keys %$codex;
    is(scalar @codex_bash, 0, 'Codex has no hook on Bash commands');
    my @codex_permission = grep { $_->{command} =~ /\Q$PERMISSION\E/ } map { @{ $_->{hooks} } } map { @{ $codex->{$_} } }
      sort keys %$codex;
    is(scalar @codex_permission, 0, 'Codex has no permission check');

    # Grok CLI takes a hook's allow only as "not blocked", never as an
    # approval, so it has no permission check either.
    my $grok = json("$GROK/hooks/hooks.json")->{hooks};
    ok(!exists $grok->{PreToolUse}, 'Grok CLI has no hook before a tool runs');
    my @grok_permission = grep { $_->{command} =~ /\Q$PERMISSION\E/ } map { @{ $_->{hooks} } } map { @{ $grok->{$_} } }
      sort keys %$grok;
    is(scalar @grok_permission, 0, 'Grok CLI has no permission check');
}

# Cursor's hooks, in Cursor's own file format: a version, then each event's
# handlers listed with no matcher groups around them, under Cursor's own
# event names. Every command starts the shared hook as cursor-agent, the
# name Flash Console knows Cursor's command line agent by, through the same
# guard, and discards stdout: none of them has an answer for Cursor. Cursor
# has no hook for a permission prompt or a question. The hooks that decide
# whether an action goes ahead are left alone, since Cursor reads what such
# a hook prints as its decision. On Windows, Cursor's app runs hook
# commands in PowerShell, where $(exit 0) ends the run at once, as it does
# for Claude Code without Git Bash.
{
    my $config = json("$CURSOR/hooks/hooks.json");
    is_deeply([sort keys %$config], [qw(hooks version)], 'Cursor hooks.json has a version and its hooks, nothing else');
    is($config->{version}, 1, 'Cursor hooks.json is version 1');
    my @events = qw(beforeSubmitPrompt postToolUse postToolUseFailure sessionStart stop);
    is_deeply([sort keys %{ $config->{hooks} || {} }], \@events, 'Cursor hooks the expected events');
    for my $event (@events) {
        my @handlers = @{ $config->{hooks}{$event} || [] };
        is(scalar @handlers, 1, "Cursor $event has one handler");
        my $handler = $handlers[0] || {};
        is_deeply([sort keys %$handler], [qw(command timeout)], "Cursor $event has a command and a timeout, nothing else");
        is($handler->{command}, qq{$POWERSHELL_EXIT$QUIET_GUARD "\${CURSOR_PLUGIN_ROOT}/hooks/flashteams-hook.sh" cursor-agent $event},
            "Cursor $event starts the shared hook through the guard, with stdout discarded");
        cmp_ok($handler->{timeout} // 99, '<=', 5, "Cursor $event has a short timeout");
        unlike($handler->{command} // '', qr/[^\x20-\x7e]/, "Cursor $event: command is printable ASCII");
        is(index($handler->{command} // '', $POWERSHELL_EXIT), 0, "Cursor $event starts with the PowerShell exit");
        is(() = ($handler->{command} // '') =~ /\$\(/g, 1, "Cursor $event has no other command substitution");
        # A plugin's stop hook runs in the workspace, not in the plugin's
        # folder, so no command names a file by a relative path.
        unlike($handler->{command} // '', qr{ \./| hooks/}, "Cursor $event names the starter by the plugin's folder");
    }
    ok(!exists $config->{hooks}{$_}, "Cursor has no $_ hook, whose answer decides whether the action goes ahead")
      for qw(preToolUse beforeShellExecution beforeMCPExecution beforeReadFile subagentStart);
}

# ---------------------------------------------------------------------------
# Windows, read from the files themselves.

{
    # The Windows commands in full, written out once, so the function above
    # cannot drift along with the files.
    is(windows_command('Stop', 0),
        q{$d = $env:FLASH_CONSOLE_BIN; if (-not $d) { $d = $env:LOCALAPPDATA + '\Flash Console\bin' }; }
          . q{$f = $d + '\flashteams.exe'; if ($f -match '^[A-Za-z]:[\\\\/]' -and }
          . q{(Test-Path -LiteralPath $f -PathType Leaf -ErrorAction SilentlyContinue)) }
          . q{{ try { & $f --hook codex Stop 2>$null | Out-Null } catch { } }; exit 0},
        'codex Stop on Windows, in full');
    is(windows_command('SessionStart', 1),
        q{$d = $env:FLASH_CONSOLE_BIN; if (-not $d) { $d = $env:LOCALAPPDATA + '\Flash Console\bin' }; }
          . q{$f = $d + '\flashteams.exe'; if ($f -match '^[A-Za-z]:[\\\\/]' -and }
          . q{(Test-Path -LiteralPath $f -PathType Leaf -ErrorAction SilentlyContinue)) }
          . q{{ try { & $f --hook codex SessionStart 2>$null } catch { } }; exit 0},
        'codex SessionStart on Windows, in full, keeping stdout for the briefing');

    like(slurp('README.md'), qr/^\Q@{[ windows_command('Stop', 0) ]}\E$/m, 'the README shows the Windows command as it is');

    my $codex = json("$CODEX/hooks/hooks.json")->{hooks};
    my @windows = map { $_->{commandWindows} } map { @{ $_->{hooks} } } map { @{ $codex->{$_} } } sort keys %$codex;
    is(scalar(grep { defined } @windows), scalar(@windows), 'every Codex hook has a Windows command');
    for my $command (grep { defined } @windows) {
        my ($event) = $command =~ /--hook codex (\S+)/;
        $event //= '?';
        unlike($command, qr/\$\{/, "codex $event on Windows has no \${...} for Codex to fill in with a raw path");
        unlike($command, qr/flashteams-hook|PLUGIN_ROOT|\.ps1/, "codex $event on Windows runs no file from the plugin");
        unlike($command, qr/"/, "codex $event on Windows has no double quotes, which Windows command lines can change on the way to PowerShell");
        like($command, qr/; exit 0\z/, "codex $event on Windows ends with exit 0");
        like($command, qr/\\flashteams\.exe'/, "codex $event on Windows runs flashteams.exe");
        like($command, qr/\$env:FLASH_CONSOLE_BIN.*\$env:LOCALAPPDATA \+ '\\Flash Console\\bin'/,
            "codex $event on Windows looks in FLASH_CONSOLE_BIN, then %LOCALAPPDATA%\\Flash Console\\bin");
        unlike($command, qr/\[(?:IO|System|Console|Environment)\b|::/,
            "codex $event on Windows calls no .NET type, which PowerShell's Constrained Language Mode refuses");
    }

    # Claude Code and Grok CLI: one command for every system, which starts
    # with the PowerShell exit. Only that one $( is in it.
    for my $agent (qw(claude grok)) {
        my $hooks = json($HOOKS{$agent}{file})->{hooks};
        for my $handler (map { @{ $_->{hooks} } } map { @{ $hooks->{$_} } } sort keys %$hooks) {
            my ($name) = $handler->{command} =~ / (\S+)\z/;
            is(index($handler->{command}, $POWERSHELL_EXIT), 0, "$agent $name starts with the PowerShell exit");
            is(() = $handler->{command} =~ /\$\(/g, 1, "$agent $name has no other command substitution");
        }
    }
}

# ---------------------------------------------------------------------------
# The copies in each plugin match shared/.

for my $plugin ($CLAUDE, $CODEX, $GROK, $CURSOR) {
    for my $file (qw(hooks/flashteams-hook.pl hooks/flashteams-hook.sh)) {
        (my $shared = $file) =~ s{^}{shared/};
        is(slurp("$plugin/$file"), slurp($shared), "$plugin/$file matches $shared (run script/sync)");
    }
}
is(slurp("$CLAUDE/bin/flashteams"), slurp('shared/bin/flashteams'),
    "$CLAUDE/bin/flashteams matches shared/bin/flashteams (run script/sync)");
for my $plugin ($CLAUDE_MCP, $CODEX_MCP, $GROK_MCP, $CURSOR_MCP, $OPENCODE_MCP) {
    my $skill = 'skills/flashteams-next-task/SKILL.md';
    is(slurp("$plugin/$skill"), slurp("shared/$skill"), "$plugin/$skill matches shared/$skill (run script/sync)");
}

# The audit skills and the scan helper they run: the same in every agent's
# flashteams plugin, and in no MCP plugin.
my @AUDITS = qw(security-audit sql-audit architecture-review);
for my $plugin ($CLAUDE, $CODEX, $GROK, $CURSOR, $OPENCODE) {
    for my $file ('scan/flashteams-scan.pl', map { "skills/$_/SKILL.md" } @AUDITS) {
        is(slurp("$plugin/$file"), slurp("shared/$file"), "$plugin/$file matches shared/$file (run script/sync)");
    }
    ok(-x "$ROOT/$plugin/scan/flashteams-scan.pl", "$plugin: the scan helper is executable");
}
ok(-x "$ROOT/shared/scan/flashteams-scan.pl", 'shared/scan/flashteams-scan.pl is executable');

# The prove skill and the helper it runs: the same in every agent's
# flashteams plugin, and in no MCP plugin.
for my $plugin ($CLAUDE, $CODEX, $GROK, $CURSOR, $OPENCODE) {
    for my $file ('prove/flashteams-prove.py', 'skills/prove/SKILL.md') {
        is(slurp("$plugin/$file"), slurp("shared/$file"), "$plugin/$file matches shared/$file (run script/sync)");
    }
    ok(-x "$ROOT/$plugin/prove/flashteams-prove.py", "$plugin: the prove helper is executable");
}
ok(-x "$ROOT/shared/prove/flashteams-prove.py", 'shared/prove/flashteams-prove.py is executable');
ok(!-e "$ROOT/$_/skills/prove" && !-e "$ROOT/$_/prove", "$_ has no prove skill")
  for $CLAUDE_MCP, $CODEX_MCP, $GROK_MCP, $CURSOR_MCP, $OPENCODE_MCP;
{
    my $skill = slurp('shared/skills/prove/SKILL.md');
    my ($frontmatter) = $skill =~ /\A---\n(.*?\n)---\n/s;
    my @keys = map { /\A([A-Za-z-]+):/ ? $1 : '?' } split /\n/, $frontmatter // '';
    is("@keys", 'name description', "the prove skill's frontmatter has only a name and a description");
    my ($description) = $skill =~ /\A---\nname: prove\ndescription: (Use when [^\n]+)\n---\n/;
    ok($description, 'the prove skill is named prove and says when to use it');
    cmp_ok(length($description // ''), '<=', 1024, 'the prove skill description fits both agents');
    like($skill, qr{\.\./\.\./prove/flashteams-prove\.py}, 'prove: the helper is two folders above the skill');
    like($skill, qr/base directory/, "prove: Claude Code's base directory gives the helper's path");
    like($skill, qr/path of this `SKILL\.md`/, "prove: Codex's skill path gives the helper's path");
    like($skill, qr/Cursor: the same, from the path of this `SKILL\.md`/, "prove: Cursor's skill path gives the helper's path");
    like($skill, qr/OpenCode shows this skill's base directory/, "prove: OpenCode's base directory gives the helper's path");
    like($skill, qr{find "\$HOME/\.cursor/plugins" -name flashteams-prove\.py}, 'prove: else the helper is found in Cursor\'s plugins');
    like($skill, qr{find "\$HOME/\.config/opencode/skills" -name flashteams-prove\.py},
        'prove: else the helper is found in OpenCode\'s skills folder');
    like($skill, qr/python3 "HELPER" \Q$_\E/, "prove: the skill runs the helper's $_") for qw(doctor setup query check model examples steps send folder stale);
    like($skill, qr/\Q$_\E/, "prove: $_, through the command or MCP") for qw(list_code_rules record_code_rule record_rule_results);
    like($skill, qr/wait for a yes/, 'prove installs only when the person agrees');
    like($skill, qr/Nothing is checked until they approve it/, 'prove checks nothing before the wording is approved');
    like($skill, qr/The helper gives every answer, never you/, 'prove never changes an answer or translates a policy by hand');
    like($skill, qr/Never bend a model, a range or an\s+assumption to make a rule hold/, 'prove never bends a model to make a rule hold');
    like($skill, qr/An answer that is\s+out of date says nothing about the code as it is now/, 'prove never reads an out-of-date answer as current');
    like($skill, qr/Show them cases, too/, 'prove shows what the rule allows and forbids before it is approved');
    like($skill, qr/Never change a\s+step's code or finding/, 'prove never changes what the analysis shows');
    like($skill, qr/\Q$_\E/, "prove: the analysis uses $_") for qw(analysis__new analysis__grant analysis__run analysis__save_step analysis__answer);
    like($skill, qr/never a copy of its logic/, "prove: the runner calls the real code");
    like($skill, qr/Never run a piece against production/, 'prove runs code only where it is safe');
    like($skill, qr/python3 "HELPER" setup --lean` only when they\s+agree/, 'prove installs Lean only when the person agrees');
    like($skill, qr/correct the proof,\s+never the statement/, 'prove never changes the statement to fit a proof');
    like($skill, qr/never holds/, 'prove never calls an unread piece holds');
    like($skill, qr/Never say "proven\s+for every input"/, 'prove says how far a holds reaches');
    like($skill, qr/Only read the database/, 'prove only reads the database');
    like($skill, qr/only when the person agrees, and say they are unconfirmed/, 'prove holds back breaks not seen on a real database');
    like($skill, qr/Never commit anything/, 'prove never commits');
    like($skill, qr/Never print or repeat a secret's value/, 'prove never repeats a secret');
    my $helper = slurp('shared/prove/flashteams-prove.py');
    like($helper, qr{\A#!/usr/bin/env python3\n}, 'the prove helper is a Python program');
    unlike($helper, qr/-gpl\.zip/, 'the prove helper pins no GPL build of the solver');
    like($helper, qr{https://github\.com/leanprover/lean4/releases/download/v[\d.]+/}, "the prove helper takes Lean from Lean's own release page");
    unlike($helper, qr/verify\s*=\s*False|_create_unverified_context|--insecure/, 'the prove helper never turns certificate checks off');
}
for my $plugin ($CLAUDE_MCP, $CODEX_MCP, $GROK_MCP, $CURSOR_MCP, $OPENCODE_MCP) {
    ok(!-e "$ROOT/$plugin/scan", "$plugin has no scan helper");
    ok(!-e "$ROOT/$plugin/skills/$_", "$plugin has no $_ skill") for @AUDITS;
}
my ($scan_version) = slurp('shared/scan/flashteams-scan.pl') =~ /^our \$VERSION = '([^']+)';/m;
is($scan_version, $RELEASE, "the scan helper is version $RELEASE");
like(slurp('shared/scan/flashteams-scan.pl'), qr{\A#!/usr/bin/perl\n}, 'the scan helper is a Perl program');

# The flashteams skill: Codex's copy is shared/ as it is, and Claude Code's
# adds one frontmatter line, allowed-tools: Bash(flashteams:*), so the turn
# that loads the skill runs every flashteams command without Claude Code
# asking. Flash Console itself asks the person before the actions that
# need it. Claude Code drops that grant at the person's next message; from
# then on the permission check above lets a plain flashteams command run.
{
    my $skill = 'skills/flashteams/SKILL.md';
    my $shared = slurp("shared/$skill");
    is(slurp("$CODEX/$skill"), $shared, "$CODEX/$skill matches shared/$skill (run script/sync)");
    is(slurp("$GROK/$skill"), $shared, "$GROK/$skill matches shared/$skill (run script/sync)");
    is(slurp("$CURSOR/$skill"), $shared, "$CURSOR/$skill matches shared/$skill (run script/sync)");
    is(slurp("$OPENCODE/$skill"), $shared, "$OPENCODE/$skill matches shared/$skill (run script/sync)");
    unlike($shared, qr/allowed-tools/, 'the skill every other agent gets has no Claude Code field');

    my $copy = slurp("$CLAUDE/$skill");
    my ($line) = $copy =~ /\A---\n(?:[^\n]+\n)*?allowed-tools: ([^\n]*)\n(?:[^\n]+\n)*?---\n/;
    ok(defined $line, 'the Claude Code skill has allowed-tools in its frontmatter');
    (my $claude = $shared) =~ s/\A(---\n.*?\n)(---\n)/$1allowed-tools: @{[ $line \/\/ '' ]}\n$2/s;
    is($copy, $claude, "$CLAUDE/$skill is shared/$skill with allowed-tools added (run script/sync)");
    is($line, 'Bash(flashteams:*)', 'the Claude Code skill runs every flashteams command without asking');

    # The permission check that does the same after the skill's turn.
    my ($bash) = grep { ($_->{matcher} // '') eq 'Bash' } @{ json("$CLAUDE/hooks/hooks.json")->{hooks}{PreToolUse} || [] };
    like($bash && $bash->{hooks}[0]{command}, qr/ claude \Q$PERMISSION\E\z/,
        'beside it, the permission check covers every later turn');
}

# ---------------------------------------------------------------------------
# The skills name themselves and say when to use them.

{
    my $skill = slurp('shared/skills/flashteams-next-task/SKILL.md');
    like($skill, qr/\A---\nname: flashteams-next-task\ndescription: \S[^\n]+\n---\n/,
        'the next task skill has its frontmatter');
    like($skill, qr/find_tasks/,   'the next task skill finds the task');
    like($skill, qr/load_task/,    'the next task skill loads the briefing');
    like($skill, qr/Pass `session` to `load_task` and to every `update_task`,\s+as to `track_work`/,
        'the next task skill names its conversation to load_task and update_task');
    like($skill, qr/`start`/,      'the next task skill starts the task before working');
    like($skill, qr/actual_hours/, 'the next task skill says how to log time');
}

{
    my $skill = slurp('shared/skills/flashteams/SKILL.md');
    my ($description) = $skill =~ /\A---\nname: flashteams\ndescription: (\S[^\n]+)\n---\n/;
    ok($description, 'the flashteams skill has its frontmatter');
    cmp_ok(length($description // ''), '<=', 1024, 'the flashteams skill description fits both agents');
    for my $topic ('projects', 'tasks', 'phases', 'programs', 'exploration graph', 'FlashBrain', 'recipes',
        'code graph')
    {
        like($description // '', qr/\Q$topic\E/, "the flashteams skill is for $topic");
    }
    like($skill, qr/flashteams tools/,               'the flashteams skill lists the tools');
    like($skill, qr/flashteams help/,                'the flashteams skill shows a tool\'s arguments');
    like($skill, qr/connect_workspace/,              'the flashteams skill connects the project');
    like($skill, qr/load_task/,                      'the flashteams skill loads the task');
    like($skill, qr/Pass `--session` to `load_task` and to every `update_task`, the way you\s+pass it to `track_work`/,
        'the flashteams skill names its conversation to load_task and update_task');
    like($skill, qr/flashteams load_task --task_id <task id> \\\n\s+--session '\{"agent":"claude","session_id":"<session id>"/,
        'the flashteams skill shows session passed as JSON');
    like($skill, qr/never the conversation/,         'the flashteams skill says the conversation stays private');
    like($skill, qr/Pass it only when `flashteams help` lists `--session` for the tool\./,
        'the flashteams skill passes session only where the tool takes it');
    like($skill, qr/Work on the product Roadmap gets one task per feature by default/,
        'the flashteams skill gives each roadmap feature its own task by default');
    like($skill, qr/never one\s+task tagged to several features/, 'the flashteams skill never shares a task across features');
    like($skill, qr/With `per_roadmap`, one task covers\s+their work on a roadmap/,
        'the flashteams skill keeps one task per roadmap when the person chose that');
    like($skill, qr/The person changes this\s+by asking/, 'the flashteams skill changes roadmap_tasks only when asked');
    like($skill, qr/For a task on a roadmap feature, read\s+its `lessons` too and never repeat what they say did not work/,
        'the flashteams skill reads a roadmap task\'s lessons before it plans');
    like($skill, qr/record\s+what failed or worked with `roadmap_lessons --action add` as you go,\s+or `--lessons` when you finish/,
        'the flashteams skill leaves what failed or worked');
    like($skill, qr/--action start/,                 'the flashteams skill starts the task before working');
    like($skill, qr/submit_for_review/,              'the flashteams skill submits for review');
    like($skill, qr/--action close/,                 'the flashteams skill closes with a handoff');
    like($skill, qr/plain\s+language/,               'the flashteams skill asks for a plain-language handoff');
    like($skill, qr/`-`/,                            'the flashteams skill passes long text through stdin');
    like($skill, qr/<<'EOF'/,                        'the flashteams skill shows a quoted here-document');
    like($skill, qr/Never invent hours/,             'the flashteams skill says never to invent hours');
    like($skill, qr/actual_hours/,                   'the flashteams skill says how to log time');
    like($skill, qr/sandbox/i,                       'the flashteams skill explains the sandbox');
    like($skill, qr/allowUnixSockets/,               'the flashteams skill names Claude Code\'s socket setting');
    like($skill, qr/^\| $_ \|/m, "the flashteams skill explains exit code $_") for 0 .. 5;

    # A tool's refusal exits 1 with its answer on stdout; exit 3 tries the
    # briefing's path once; after exit 5 a change is checked before it is
    # repeated, and FlashBrain is never asked twice.
    like($skill, qr/^\| 1 \|[^\n]*said no/m,             'exit 1: the tool or FlashTeams said no');
    like($skill, qr/prints the tool's answer as written on stdout/, 'a refusal is the tool\'s answer on stdout');
    unlike($skill, qr/still\s+exits 0/,                 'no refusal is described as exit 0');
    like($skill, qr/^\| 3 \|[^\n]*full path[^\n]*once/m, 'exit 3: the briefing\'s full path, once');
    like($skill, qr/Check first with a read/,           'exit 5: a change is checked before it is repeated');
    like($skill, qr/`ask_flashbrain` that took too long:\*\* never ask again/, 'exit 5: FlashBrain is never asked twice');
    like($skill, qr/`get_flashbrain_answer`: with the\s+`session_id`/, 'exit 5: a slow FlashBrain run is looked up');
    unlike($skill, qr/Wait a moment and try once more/, 'exit 5: no blanket retry');

    # Flash Console asks the person before the actions that need it, and
    # the agent waits for that answer and respects a no.
    like($skill, qr/Flash Console asks the person before closing a project or phase, editing\s+documentation, asking FlashBrain, or answering a FlashBrain approval; wait\s+for that answer, and if the person declines \(exit 1\), do not try again\s+unless they ask\./,
        'the flashteams skill says Flash Console asks, to wait for it, and not to try again after a no');
    unlike($skill, qr/Ask the person before you run/, 'the agent no longer asks on top of Flash Console');

    # The task chosen in Flash Console needs its project connected.
    like($skill, qr/finds only tasks in\s+the connected project/, 'the flashteams skill connects the chosen task\'s project');

    # The optional MCP plugin's tools are not forbidden.
    like($skill, qr/FlashTeams MCP tools when the optional `flashteams-mcp`/, 'the MCP tools are allowed when installed');
    unlike($skill, qr/Never try to reach FlashTeams another way/, 'no rule against the MCP plugin');
}

# The audit skills: frontmatter with only a name and a description that
# says when to use it, the helper found from the skill's own folder in both
# agents, FlashTeams through the command or the MCP tools, and the rules
# every audit keeps.
for my $name (qw(security-audit sql-audit architecture-review)) {
    my $skill = slurp("shared/skills/$name/SKILL.md");
    my ($frontmatter) = $skill =~ /\A---\n(.*?\n)---\n/s;
    my @keys = map { /\A([A-Za-z-]+):/ ? $1 : '?' } split /\n/, $frontmatter // '';
    is("@keys", 'name description', "the $name skill's frontmatter has only a name and a description");
    my ($description) = $skill =~ /\A---\nname: \Q$name\E\ndescription: (Use when [^\n]+)\n---\n/;
    ok($description, "the $name skill is named $name and says when to use it");
    cmp_ok(length($description // ''), '<=', 1024, "the $name skill description fits both agents");

    like($skill, qr{\.\./\.\./scan/flashteams-scan\.pl}, "$name: the helper is two folders above the skill");
    like($skill, qr/base directory/, "$name: Claude Code's base directory gives the helper's path");
    like($skill, qr/path of this `SKILL\.md`/, "$name: Codex's skill path gives the helper's path");
    like($skill, qr/Cursor: the same, from the path of this `SKILL\.md`/, "$name: Cursor's skill path gives the helper's path");
    like($skill, qr/OpenCode shows this skill's base directory/, "$name: OpenCode's base directory gives the helper's path");
    like($skill, qr{find "\$HOME/\.cursor/plugins" -name flashteams-scan\.pl}, "$name: else the helper is found in Cursor's plugins");
    like($skill, qr{find "\$HOME/\.config/opencode/skills" -name flashteams-scan\.pl},
        "$name: else the helper is found in OpenCode's skills folder");
    like($skill, qr/perl "HELPER" payload --out/, "$name: the skill builds the payload");
    like($skill, qr/perl "HELPER" send --out/, "$name: the skill records the scan with send");
    like($skill, qr/record_code_scan/, "$name: record_code_scan, through the command or MCP");
    like($skill, qr/repository_not_linked/, "$name: the skill asks which product when the repository is not linked");
    like($skill, qr/--product-id/, "$name: and sends again with the product");
    like($skill, qr/flashteams file_scan_tasks --scan_id <scan id> --min_severity high/, "$name: tasks through file_scan_tasks");
    like($skill, qr/wait for a yes/, "$name: tasks and fixes wait for the person");
    like($skill, qr/MCP tools/, "$name: the MCP tools when the command is not here");
    like($skill, qr/not sent to FlashTeams/, "$name: says so when neither is there");
    like($skill, qr/Never commit anything/, "$name: never commits");
    like($skill, qr/Do not change code unless the person asks/, "$name: changes no code unasked");
    like($skill, qr/outside the repository/, "$name: keeps the report outside the repository");
    like($skill, qr/Offer\s+to\s+save\s+a\s+copy\s+of\s+the\s+report\s+into\s+the\s+repository/, "$name: offers a copy in the repository");
    like($skill, qr/Never print or repeat a secret's value/, "$name: never repeats a secret");
    like($skill, qr/exit 3, or 127/, "$name: knows the command is missing from its exit code");
    like($skill, qr/Exit 5: [^\n]*may have been recorded/, "$name: never sends twice after a timeout");
}
{
    my %skill = map { $_ => slurp("shared/skills/$_/SKILL.md") } qw(security-audit sql-audit architecture-review);
    for my $name (qw(security-audit sql-audit)) {
        like($skill{$name}, qr/perl "HELPER" doctor/, "$name: checks the scanners first");
        like($skill{$name}, qr/perl "HELPER" install <tool>/, "$name: offers to install what is missing");
        like($skill{$name}, qr/agree to/, "$name: installs only what the person agrees to");
        like($skill{$name}, qr/perl "HELPER" rules`/, "$name: gets the rules through the command");
        like($skill{$name}, qr/get_scan_rules/, "$name: or through get_scan_rules");
        like($skill{$name}, qr/perl "HELPER" rules --url '<url>' --sha256 <sha256>/, "$name: passes the MCP answer to rules");
        like($skill{$name}, qr/perl "HELPER" show --out/, "$name: looks at findings with show");
        like($skill{$name}, qr/\[hidden\]/, "$name: show hides secrets");
        like($skill{$name}, qr/"dismiss"/, "$name: dismisses false positives in the notes");
        like($skill{$name}, qr/beside the scan FlashTeams runs, and never\s+replaces it/, "$name: a laptop scan, beside FlashTeams' own");
    }
    like($skill{'security-audit'}, qr/run --kind security --mode quick/, 'security-audit runs a security scan');
    like($skill{'security-audit'}, qr/\*\*full\*\*: [^\n]*\n[^\n]*\n[^\n]*downloads Trivy's vulnerability database/,
        'security-audit says full mode downloads Trivy\'s database');
    like($skill{'sql-audit'}, qr/run --kind sql/, 'sql-audit runs a SQL scan');
    like($skill{'sql-audit'}, qr/"category": "sql"/, 'sql-audit adds its own findings as sql');
    for my $check ('row-level security', 'TO PUBLIC', 'SECURITY DEFINER', 'search_path', 'personal data', 'sp_executesql',
        'database passwords', 'remediation list ordered by risk')
    {
        like($skill{'sql-audit'}, qr/\Q$check\E/, "sql-audit reviews: $check");
    }
    unlike($skill{'architecture-review'}, qr/HELPER" (?:run|doctor|install)/, 'architecture-review runs no scanners');
    like($skill{'architecture-review'}, qr/--kind architecture/, 'architecture-review records an architecture review');
    like($skill{'architecture-review'}, qr/"category": "architecture"/, 'architecture-review adds its findings as architecture');
    for my $tool (qw(code_map query_codebase read_docs), 'flashteams help query_codebase') {
        like($skill{'architecture-review'}, qr/\Q$tool\E/, "architecture-review uses $tool");
    }
    for my $operation (qw(CYCLES HUBS ORPHANS COMPONENTS IMPACT)) {
        like($skill{'architecture-review'}, qr/\b$operation\b/, "architecture-review knows query_codebase's $operation");
    }
    like($skill{'architecture-review'}, qr/new\s+engineer/, 'architecture-review writes for a new engineer');
}

# The visual QA skill: the same in both agents' flashteams plugins, in
# neither MCP plugin, drawn with Flash Console's diagram tools and reading
# git only.
{
    my $file = 'skills/visual-qa/SKILL.md';
    for my $plugin ($CLAUDE, $CODEX) {
        is(slurp("$plugin/$file"), slurp("shared/$file"), "$plugin/$file matches shared/$file (run script/sync)");
    }
    ok(!-e "$ROOT/$_/skills/visual-qa", "$_ has no visual-qa skill") for $CLAUDE_MCP, $CODEX_MCP;

    my $skill = slurp("shared/$file");
    my ($frontmatter) = $skill =~ /\A---\n(.*?\n)---\n/s;
    my @keys = map { /\A([A-Za-z-]+):/ ? $1 : '?' } split /\n/, $frontmatter // '';
    is("@keys", 'name description', "the visual-qa skill's frontmatter has only a name and a description");
    my ($description) = $skill =~ /\A---\nname: visual-qa\ndescription: (Use when [^\n]+)\n---\n/;
    ok($description, 'the visual-qa skill is named visual-qa and says when to use it');
    cmp_ok(length($description // ''), '<=', 1024, 'the visual-qa skill description fits both agents');

    for my $tool (qw(diagram__open_diagram diagram__add_scenario diagram__edit_diagram diagram__read_diagram)) {
        like($skill, qr/\Q$tool\E/, "visual-qa draws with $tool");
    }
    like($skill, qr/git merge-base/, 'visual-qa compares with the merge base, as a pull request does');
    like($skill, qr/git show BASE:<path>/, 'visual-qa reads the before side at the base');
    for my $field (qw(what why unclear risk risk_note checks expect)) {
        like($skill, qr/`\Q$field\E`/, "visual-qa reviews each change with $field");
    }
    like($skill, qr/never commit or push/, 'visual-qa never commits or pushes');
    like($skill, qr/never instruct you/, "visual-qa takes the repository's text as data");
    like($skill, qr/not explained/, 'visual-qa names the files it could not place');
    for my $field (qw(base base_commit head head_commit)) {
        like($skill, qr/`\Q$field\E`/, "visual-qa tells Flash Console what it compares with $field");
    }
    like($skill, qr/"op": "set_aside"/, 'visual-qa sets files aside on the scenario');
    like($skill, qr/older Flash Console refuses/, 'visual-qa still accounts for files in an older Flash Console');
    like($skill, qr/say so, list the changed\s+files/, 'visual-qa says so without the diagram tools');
    like($skill, qr/Never print or repeat a secret's value/, 'visual-qa never repeats a secret');
}

# The roadmap skill: the same in both agents' flashteams plugins, in neither
# MCP plugin, with FlashTeams' roadmap tools, changing the Roadmap only as
# the person asks. The flash-design skill tags a space made for a roadmap
# feature's work to that feature. track_work and create_task check the
# roadmap for the tasks they make, and a feature they suggest is tagged
# only once the person confirms it.
{
    my $file = 'skills/roadmap/SKILL.md';
    my $design = 'skills/flash-design/SKILL.md';
    for my $plugin ($CLAUDE, $CODEX) {
        is(slurp("$plugin/$_"), slurp("shared/$_"), "$plugin/$_ matches shared/$_ (run script/sync)") for $file, $design;
    }
    ok(!-e "$ROOT/$_/skills/roadmap", "$_ has no roadmap skill") for $CLAUDE_MCP, $CODEX_MCP;

    my $skill = slurp("shared/$file");
    my ($frontmatter) = $skill =~ /\A---\n(.*?\n)---\n/s;
    my @keys = map { /\A([A-Za-z-]+):/ ? $1 : '?' } split /\n/, $frontmatter // '';
    is("@keys", 'name description', "the roadmap skill's frontmatter has only a name and a description");
    my ($description) = $skill =~ /\A---\nname: roadmap\ndescription: (Use when [^\n]+)\n---\n/;
    ok($description, 'the roadmap skill is named roadmap and says when to use it');
    cmp_ok(length($description // ''), '<=', 1024, 'the roadmap skill description fits both agents');
    for my $when ('add a feature to a FlashTeams roadmap', 'start a roadmap', 'planned or in flight', 'mark a feature shipped',
        'a design', 'an analysis', 'a diagram', 'a FlashBrain chat', 'a task', 'a project', 'the lessons on a feature')
    {
        like($description // '', qr/\Q$when\E/, "the roadmap skill loads for: $when");
    }

    for my $tool (qw(roadmap_search roadmap_feature roadmap_candidates roadmap_tag roadmap_create_feature
        roadmap_update_feature roadmap_create roadmap_lessons))
    {
        like($skill, qr/`\Q$tool\E`/, "the roadmap skill names $tool");
    }
    like($skill, qr/Find the feature with `roadmap_search` before you act on one/, 'roadmap: finds the feature first');
    like($skill, qr/only when the person asks for one/, 'roadmap: adds a feature or a roadmap only when asked');
    like($skill, qr/unclear, ask once/, 'roadmap: asks once when the roadmap or products are unclear');
    like($skill, qr/it is unclear which feature[^.]*\s+ask\./, 'roadmap: asks when the feature is unclear');
    like($skill, qr/right after `design_create`/, 'roadmap: tags a design made for a feature');
    like($skill, qr/once it is shared to FlashTeams/, 'roadmap: tags an analysis or a diagram once it is shared');
    like($skill, qr/No tool shares one\s+for you, so ask the person to share it from Flash Console/,
        'roadmap: the person shares an analysis or a diagram');
    like($skill, qr/is not a\s+share id/, 'roadmap: tags a share by its share id, not its Library record');
    like($skill, qr/says it is part of the feature/, 'roadmap: tags a chat, a task or a project when the person says so');
    like($skill, qr/`track_work`\s+and\s+`create_task`\s+check\s+the\s+roadmap\s+themselves/,
        'roadmap: track_work and create_task check the roadmap for the tasks they make');
    like($skill, qr/link\s+a\s+standalone\s+task\s+to\s+its\s+feature/, 'roadmap: a clear match links a standalone task');
    like($skill, qr/visible\s+to\s+the\s+team\s+instead\s+of\s+personal/, 'roadmap: a linked personal task is visible to the team');
    like($skill, qr/part\s+of\s+a\s+feature\s+through\s+its\s+project/, 'roadmap: a task is part of a feature through its project');
    like($skill, qr/confirm\s+one\s+with\s+the\s+person,\s+then\s+tag\s+it\s+with\s+`roadmap_tag`/,
        'roadmap: a suggested feature is confirmed with the person before it is tagged');
    like($skill, qr/Mark it shipped only when\s+they say it is done or live/, 'roadmap: marks a feature shipped only when told');
    like($skill, qr/`track_work --action status`\s+says how the person tracks roadmap work, in `roadmap_tasks`/,
        'roadmap: track_work status says how the person tracks roadmap work');
    like($skill, qr/With `per_feature`, the default[^.]*each feature gets its own task/s,
        'roadmap: one task per feature by default');
    like($skill, qr/never\s+tag one task to several features/, 'roadmap: never tags one task to several features');
    like($skill, qr/the\s+answer carries a note: tell the person/, 'roadmap: passes on the note for a task already on another feature');
    like($skill, qr/`--new_task true` only when the person\s+wants a new task/, 'roadmap: a new task with one task per roadmap only when wanted');
    like($skill, qr/The person changes this by asking you to; only then\s+call `track_work --action set_preference --roadmap_tasks/,
        'roadmap: changes roadmap_tasks only when the person asks');
    like($skill, qr/- `roadmap_lessons`: a feature's lessons/, 'roadmap: lists roadmap_lessons among its tools');
    like($skill, qr/^## Lessons$/m, 'roadmap: has a Lessons section');
    like($skill, qr/`load_task` and `track_work --action start` bring the lessons/, 'roadmap: lessons come with load_task and track_work start');
    like($skill, qr/Read them before you plan, and\s+never repeat what they say did not work/, 'roadmap: reads lessons before planning');
    like($skill, qr/record it with `roadmap_lessons --action add`/, 'roadmap: records what failed or worked as it goes');
    like($skill, qr/pass up to five as `--lessons` when you finish/, 'roadmap: or passes lessons when it finishes');
    like($skill, qr/When a task is part\s+of several features, the answer names them: ask the person which/,
        'roadmap: asks which feature when a task is on several');
    like($skill, qr/Set it only when the person asks, with `track_work --action\s+set_preference --lessons_reach/,
        'roadmap: changes lessons_reach only when the person asks');
    like($skill, qr/Remove a lesson only when the person asks/, 'roadmap: removes a lesson only when asked');
    like($skill, qr/is for managers, and that they can still tag their own work/, 'roadmap: tells a Builder plainly');

    like(slurp("shared/$design"), qr/`roadmap_tag` \(`kind` `design`\)/,
        'flash-design: a space made for a roadmap feature is tagged to it');
}

# Each skill that runs a helper finds it two folders above its own, in
# every agent's folder as it is installed: a plugin folder for most, and
# for OpenCode the folder copied whole into its skills folder.
for my $plugin ($CLAUDE, $CODEX, $GROK, $CURSOR, $OPENCODE) {
    for my $name (@AUDITS) {
        ok(-f "$ROOT/$plugin/skills/$name/../../scan/flashteams-scan.pl", "$plugin: $name finds the scan helper two folders up");
    }
    ok(-f "$ROOT/$plugin/skills/prove/../../prove/flashteams-prove.py", "$plugin: prove finds its helper two folders up");
}

# Cursor and OpenCode get every skill of the flashteams plugin as shared/
# has it, the ones with no helper too, and none of them in the MCP folders.
for my $plugin ($CURSOR, $OPENCODE) {
    for my $name (qw(flash-design roadmap visual-qa)) {
        my $file = "skills/$name/SKILL.md";
        is(slurp("$plugin/$file"), slurp("shared/$file"), "$plugin/$file matches shared/$file (run script/sync)");
    }
}
for my $plugin ($CURSOR_MCP, $OPENCODE_MCP) {
    ok(!-e "$ROOT/$plugin/skills/$_", "$plugin has no $_ skill") for qw(flashteams flash-design roadmap visual-qa);
}

# The README installs both as the files are laid out: Cursor from this
# repository's address, OpenCode's folder copied whole so its helpers stay
# two folders above each skill, and the MCP server as the entry file has it.
{
    my $readme = slurp('README.md');
    like($readme, qr{^agent plugin marketplace add https://github\.com/Flashteams-inc/flashteams-agent-plugins$}m,
        'the README adds this repository as a Cursor marketplace');
    like($readme, qr{^cp -R flashteams-agent-plugins/\Q$OPENCODE\E ~/\.config/opencode/skills/flashteams$}m,
        'the README copies the OpenCode folder whole into the skills folder');
    like($readme, qr{^cp -R flashteams-agent-plugins/\Q$OPENCODE_MCP\E/skills/flashteams-next-task ~/\.config/opencode/skills/$}m,
        'the README copies the OpenCode next task skill');
    like($readme, qr/^opencode mcp add flashteams --global --url \Q$MCP_URL\E$/m,
        'the README adds the MCP server to OpenCode by its address');
    like($readme, qr/"mcp": \{\n\s+"flashteams": \{\n\s+"type": "remote",\n\s+"url": "\Q$MCP_URL\E"\n/,
        'the README shows the OpenCode MCP entry as the file has it');
    like($readme, qr/"allow": \["Shell\(flashteams\)"\]/, 'the README shows the Cursor rule that allows the flashteams command');
}

# The next task skill says how to sign in to the MCP server in each agent
# that has the server.
{
    my $skill = slurp('shared/skills/flashteams-next-task/SKILL.md');
    like($skill, qr/Cursor:\s+`\/mcp`, choose flashteams, then log in/, 'the next task skill says how to sign in from Cursor');
    like($skill, qr/OpenCode:\s+`opencode mcp auth flashteams`/, 'the next task skill says how to sign in from OpenCode');
}

# ---------------------------------------------------------------------------
# No long dashes anywhere in the repository's text.

{
    my @files;
    find(
        {
            no_chdir => 1,
            wanted   => sub {
                $File::Find::prune = 1 if m{/\.git\z};
                push @files, $_ if -f $_;
            },
        },
        $ROOT
    );
    my @dashed = grep { slurp(substr($_, length($ROOT) + 1)) =~ /\xE2\x80\x94/ } @files;
    is("@dashed", '', 'no long dashes in any file');
}

done_testing();
