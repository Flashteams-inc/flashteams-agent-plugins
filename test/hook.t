#!/usr/bin/perl
# Runs the hook the way each agent runs it, with the command from its hooks
# configuration, for every event the agents send, against a throwaway
# socket that stands in for Flash Console, and checks what arrives: the JSON
# line, the caps, the cleaning, the flags, and that the hook stays silent and
# quick when Flash Console is not there, when the plugin folder has gone, and
# when the shell comes with options already on. At a session start the
# stand-in also answers the briefing request, at once, slowly, in pieces,
# badly or not at all, and the checks cover what the agent reads on stdout.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use IO::Handle;
use IO::Select;
use IO::Socket::UNIX;
use IPC::Open3 qw(open3);
use JSON::PP;
use POSIX qw(WNOHANG);
use Socket qw(SOCK_STREAM);
use Symbol qw(gensym);
use Test::More;
use Time::HiRes qw(time sleep);

binmode(Test::More->builder->$_, ':encoding(UTF-8)') for qw(output failure_output todo_output);
$SIG{PIPE} = 'IGNORE';

my $ROOT = abs_path("$FindBin::Bin/..");
my %PLUGIN = (
    claude => "$ROOT/plugins/claude/flashteams",
    codex  => "$ROOT/plugins/codex/flashteams",
    grok   => "$ROOT/plugins/grok/flashteams",
    # Cursor's command line agent, under the name its hooks give the starter.
    'cursor-agent' => "$ROOT/plugins/cursor/flashteams",
);
my $HOOK_PL = "$ROOT/shared/hooks/flashteams-hook.pl";

# Unix socket paths are short (about 100 bytes), so the work happens in /tmp.
my $TMP = tempdir('ftap-XXXXXX', DIR => '/tmp', CLEANUP => 1);
my $SOCKET = "$TMP/agent.sock";
my $JSON = JSON::PP->new->utf8->canonical;

my $VERSION = do {
    open(my $fh, '<', "$PLUGIN{claude}/.claude-plugin/plugin.json") or die $!;
    local $/;
    decode_json(<$fh>)->{version};
};

my %ALLOWED = map { $_ => 1 } qw(
  v agent event session_id cwd pane project source query response summary
  tool_name tool_input plugin_version error_type error_message subagent
  subagent_id active_subagents interrupted plan plan_step
);

# Characters no field may carry: control characters, line and paragraph
# separators, the marks that reorder text, and the characters that take no
# space.
my @INVISIBLE = map { chr } 0x061C, 0x200B .. 0x200F, 0x2060 .. 0x2064, 0xFEFF;
my $UNSAFE = qr/[\x00-\x1f\x7f-\x9f\x{061C}\x{200B}-\x{200F}\x{2028}-\x{202E}\x{2060}-\x{2064}\x{2066}-\x{2069}\x{FEFF}]/;

# Each agent's hooks configuration: the command it runs for each hook, and
# the variable that holds the plugin's folder in that command. A command is
# known by the last word it hands the starter: the hook's own name, or for
# Claude Code's permission check on Bash commands, flashteams-permission.
my %ROOT_VARIABLE = (claude => 'CLAUDE_PLUGIN_ROOT', codex => 'PLUGIN_ROOT', grok => 'GROK_PLUGIN_ROOT',
    'cursor-agent' => 'CURSOR_PLUGIN_ROOT');
my $PERMISSION = 'flashteams-permission';
# What Claude Code's commands start with, so that PowerShell, which runs
# them on a Windows PC without Git Bash, stops there; in sh it does nothing.
my $POWERSHELL_EXIT = '$(exit 0); ';
my %COMMAND;
for my $agent (sort keys %PLUGIN) {
    open(my $fh, '<', "$PLUGIN{$agent}/hooks/hooks.json") or die $!;
    my $config = do { local $/; decode_json(<$fh>) };
    for my $hook (keys %{ $config->{hooks} }) {
        # Cursor lists an event's handlers with no matcher groups around them.
        for my $handler (map { $_->{hooks} ? @{ $_->{hooks} } : $_ } @{ $config->{hooks}{$hook} }) {
            my ($name) = $handler->{command} =~ / (\S+)\z/;
            $COMMAND{$agent}{$name} = $handler->{command};
        }
    }
}

# A project folder with a git repository, worked in from a subfolder.
my $PROJECT = "$TMP/work/my-app";
make_path("$PROJECT/.git", "$PROJECT/src");
my $CWD = "$PROJECT/src";

my $LISTENER = listen_on($SOCKET);

sub write_file {
    my ($path, $text) = @_;
    open(my $fh, '>', $path) or die "$path: $!";
    print $fh $text;
    close($fh) or die "$path: $!";
    return;
}

sub listen_on {
    my ($path, $backlog) = @_;
    unlink($path);
    my $listener = IO::Socket::UNIX->new(
        Type   => SOCK_STREAM,
        Local  => $path,
        Listen => $backlog // 16,
    ) or die "cannot listen on $path: $!";
    chmod(0600, $path);
    return $listener;
}

# What an agent runs for a hook: the command from its hooks configuration,
# through sh, with the plugin's folder in the agent's variable. A hook the
# plugin does not register gets the same command with its own name, as if it
# were registered.
sub agent_command {
    my ($agent, $hook, $root) = @_;
    my $command = $COMMAND{$agent}{$hook} // (($COMMAND{$agent}{Stop} // $COMMAND{$agent}{stop}) =~ s/ [Ss]top\z/ $hook/r);
    return (['sh', '-c', $command], { $ROOT_VARIABLE{$agent} => $root // $PLUGIN{$agent} });
}

# A hook command as the agent's shell runs it, with SHELLOPTS passed on to
# everything the command starts while that shell itself runs without the
# options. The $(exit 0) in front of Claude Code's commands stays in the
# agent's own shell, where it is.
sub with_shell_options {
    my ($command, $options) = @_;
    my ($exit, $rest) = $command =~ /\A(\Q$POWERSHELL_EXIT\E)?(.*)\z/s;
    return ($exit // '') . "exec env SHELLOPTS=$options $rest";
}

# How the stand-in for Flash Console answers a request line (one with an
# "op"), given the decoded request (undef when it is not JSON) and the line:
# a list of steps, each [seconds after the request, bytes to write], after
# which the connection closes; an empty list to close at once without a
# word; or undef to hold the connection open and never answer. A step with
# undef bytes closes the connection there. By default the stand-in closes
# at once, as a Flash Console from before briefings does.
my $OLD_FLASH_CONSOLE = sub { [] };

# Runs one hook. Options: agent, hook, input (a hash is encoded as JSON),
# env (undef removes a variable), root (the plugin folder the agent's command
# names), command (instead of the agent's command), listener (undef for
# none), answer (see above), keep_stdin_open, ascii.
# Returns exit status (or "signal N" when a signal ended it), stdout, stderr,
# the status event bytes the listener received, the requests it received
# (decoded, or the raw line when not JSON), how many connections the hook
# made, and how long the hook ran.
sub run_hook {
    my (%opt) = @_;
    my $agent = $opt{agent} // 'claude';
    my ($command, $agent_env) = $opt{command} ? ($opt{command}, {}) : agent_command($agent, $opt{hook}, $opt{root});
    my @command = @$command;
    my $listener = exists $opt{listener} ? $opt{listener} : $LISTENER;
    my $answer = $opt{answer} // $OLD_FLASH_CONSOLE;

    my $input = $opt{input} // '';
    if (ref $input) {
        $input = $opt{ascii} ? JSON::PP->new->ascii->canonical->encode($input) : $JSON->encode($input);
    }

    my %env = (
        PATH                       => $ENV{PATH},
        HOME                       => $TMP,
        FLASH_CONSOLE_AGENT_SOCKET => $SOCKET,
        %$agent_env,
        %{ $opt{env} || {} },
    );
    delete $env{$_} for grep { !defined $env{$_} } keys %env;
    # The environment holds bytes: text with wide characters goes in as UTF-8.
    utf8::encode($env{$_}) for grep { utf8::is_utf8($env{$_}) } keys %env;
    local %ENV = %env;

    my $started = time;
    my $err = gensym;
    my $pid = open3(my $in, my $out, $err, @command);
    $in->autoflush(1);
    $in->blocking(0);

    my $readers = IO::Select->new($out, $err);
    $readers->add($listener) if $listener;
    my %got = (out => '', err => '', data => '', requests => [], connections => 0);
    my %clients;
    my $sent = 0;
    my $stdin_open = 1;
    my ($status, $ended);
    my $deadline = $started + 15;

    my $finish_stdin = sub {
        return unless $stdin_open;
        close($in);
        $stdin_open = 0;
    };
    $finish_stdin->() if !length($input) && !$opt{keep_stdin_open};

    # What one connection carried: a request, or a status event.
    my $record = sub {
        my ($data) = @_;
        my ($line) = $data =~ /\A([^\n]*)/;
        my $request = eval { $JSON->decode($line) };
        if (ref $request eq 'HASH' && exists $request->{op}) {
            push @{ $got{requests} }, $request;
        }
        else {
            $got{data} .= $data;
        }
    };
    my $hang_up = sub {
        my ($key) = @_;
        my $client = delete $clients{$key};
        $readers->remove($client->{sock}) if $readers->exists($client->{sock});
        close($client->{sock});
        $record->($client->{data});
    };

    while (time < $deadline) {
        if (!defined $ended && waitpid($pid, WNOHANG) == $pid) {
            $status = $? & 127 ? 'signal ' . ($? & 127) : $? >> 8;
            $ended = time;
            $finish_stdin->();
        }
        last if defined $ended && !$readers->exists($out) && !$readers->exists($err) && !%clients;

        my $writers = IO::Select->new;
        $writers->add($in) if $stdin_open && $sent < length($input);
        my ($can_read, $can_write) = IO::Select->select($readers, $writers, undef, 0.01);
        for my $fh (@{ $can_write || [] }) {
            my $n = syswrite($in, $input, 65536, $sent);
            if (defined $n) {
                $sent += $n;
            }
            elsif (!$!{EAGAIN}) {
                $sent = length($input);    # the hook stopped reading
            }
            $finish_stdin->() if $sent >= length($input) && !$opt{keep_stdin_open};
        }
        for my $fh (@{ $can_read || [] }) {
            if ($listener && $fh == $listener) {
                my $client = $listener->accept or next;
                $got{connections}++;
                $clients{ fileno($client) } = { sock => $client, data => '' };
                $readers->add($client);
                next;
            }
            my $buffer;
            my $n = sysread($fh, $buffer, 65536);
            next if !defined $n && $!{EAGAIN};
            if ($fh == $out || $fh == $err) {
                if (!$n) {
                    $readers->remove($fh);
                    next;
                }
                $got{ $fh == $out ? 'out' : 'err' } .= $buffer;
                next;
            }
            my $key = fileno($fh);
            if (!$n) {
                $hang_up->($key);
                next;
            }
            my $client = $clients{$key};
            $client->{data} .= $buffer;

            # A whole request line: decide how to answer it.
            next if $client->{asked} || $client->{data} !~ /\A([^\n]*)\n/;
            my $line = $1;
            my $request = eval { $JSON->decode($line) };
            next unless ref $request eq 'HASH' && exists $request->{op};
            $client->{asked} = time;
            my $steps = $answer->($request, $line);
            if (defined $steps) {
                $client->{steps} = [@$steps];
            }
            else {
                $client->{hold} = 1;
            }
        }

        # Answers that are due.
        for my $key (keys %clients) {
            my $client = $clients{$key};
            next unless $client->{steps};
            while (@{ $client->{steps} } && time >= $client->{asked} + $client->{steps}[0][0]) {
                my (undef, $bytes) = @{ shift @{ $client->{steps} } };
                if (!defined $bytes) {
                    @{ $client->{steps} } = ();
                    last;
                }
                my $done = 0;
                while ($done < length($bytes)) {
                    my $n = syswrite($client->{sock}, $bytes, length($bytes) - $done, $done);
                    last unless $n;    # the hook hung up
                    $done += $n;
                }
            }
            $hang_up->($key) unless @{ $client->{steps} };
        }
    }
    if (!defined $ended) {
        kill('KILL', $pid);
        waitpid($pid, 0);
        $status = 'killed';
        $ended = time;
    }
    $hang_up->($_) for keys %clients;

    # Connections the hook made but this loop never got to accept.
    if ($listener) {
        $listener->blocking(0);
        while (my $client = $listener->accept) {
            $got{connections}++;
            $client->blocking(1);
            local $/;
            my $data = <$client>;
            $record->($data // '');
        }
        $listener->blocking(1);
    }

    return {
        status      => $status,
        stdout      => $got{out},
        stderr      => $got{err},
        data        => $got{data},
        requests    => $got{requests},
        connections => $got{connections},
        seconds     => $ended - $started,
    };
}

# Checks a run was quiet and successful, and returns the one event it sent,
# or undef when it sent none.
sub event_of {
    my ($run, $name) = @_;
    is($run->{status}, 0, "$name: exits 0");
    is($run->{stdout}, '', "$name: nothing on stdout");
    is($run->{stderr}, '', "$name: nothing on stderr");
    return undef if $run->{data} eq '';
    like($run->{data}, qr/\A[^\n]+\n\z/, "$name: one line");
    cmp_ok(length($run->{data}), '<=', 8192, "$name: at most 8192 bytes");
    my $event = eval { $JSON->decode($run->{data}) };
    ok($event, "$name: valid JSON") or diag($run->{data});
    return undef unless $event;
    my @unknown = grep { !$ALLOWED{$_} } sort keys %$event;
    is("@unknown", '', "$name: only protocol fields");
    for my $key (grep { !ref $event->{$_} } keys %$event) {
        unlike($event->{$key}, $UNSAFE, "$name: no control or invisible characters in $key");
    }
    return $event;
}

# JSON with its keys in the order given, the way the agents write it: the
# session and working folder first, the large values last.
sub ordered_json {
    my @pairs = @_;
    my $json = JSON::PP->new->utf8->canonical->allow_nonref;
    my @members;
    while (my ($key, $value) = splice(@pairs, 0, 2)) {
        push @members, $json->encode($key) . q{:} . $json->encode($value);
    }
    return q[{] . join(q{,}, @members) . q[}];
}

sub hook_event {
    my (%opt) = @_;
    my $name = $opt{name} // "$opt{agent} $opt{hook}";
    return event_of(run_hook(%opt), $name);
}

# Expected fields every event from a run carries.
sub common {
    my ($agent, $session) = @_;
    return (
        v              => 1,
        agent          => $agent,
        session_id     => $session,
        cwd            => $CWD,
        project        => 'my-app',
        plugin_version => $VERSION,
    );
}

# ---------------------------------------------------------------------------
# Claude Code

my %CLAUDE_INPUT = (
    session_id      => 'abc123',
    transcript_path => '/Users/me/.claude/projects/app/abc123.jsonl',
    cwd             => $CWD,
    permission_mode => 'default',
);
my %PANE = (FLASH_CONSOLE_PANE => 'pane-42');

sub claude {
    my ($hook, $fields, %opt) = @_;
    return hook_event(
        agent => 'claude',
        hook  => $hook,
        input => { %CLAUDE_INPUT, hook_event_name => $hook, %{ $fields || {} } },
        env   => { %PANE, %{ $opt{env} || {} } },
        %opt{qw(name ascii)},
    );
}

my %claude_cases = (
    'SessionStart' => [
        { source => 'startup', model => 'claude-opus-5' },
        { event => 'session_start', source => 'startup' },
    ],
    'UserPromptSubmit' => [
        { prompt => "Write a function\nto parse CSV files" },
        { event => 'prompt_submit', query => 'Write a function to parse CSV files' },
    ],
    'PreToolUse' => [
        {
            tool_name  => 'AskUserQuestion',
            tool_input => {
                questions => [
                    {
                        question    => 'Which framework?',
                        header      => 'Framework',
                        options     => [{ label => 'React' }, { label => 'Vue' }],
                        multiSelect => JSON::PP::false,
                    },
                ],
            },
            tool_use_id => 'toolu_01',
        },
        { event => 'question_asked', summary => 'Which framework?' },
    ],
    'PostToolUse' => [
        {
            tool_name     => 'Bash',
            tool_input    => { command => 'npm test', description => 'Run the tests' },
            tool_response => { stdout => "all passed\n", stderr => '' },
            tool_use_id   => 'toolu_02',
        },
        {
            event      => 'tool_complete',
            tool_name  => 'Bash',
            tool_input => '{"command":"npm test","description":"Run the tests"}',
        },
    ],
    'PostToolUseFailure' => [
        {
            tool_name    => 'Bash',
            tool_input   => { command => 'npm test' },
            tool_use_id  => 'toolu_03',
            error        => "Exit code 1\nError: Cannot find module 'express'",
            is_interrupt => JSON::PP::false,
        },
        { event => 'tool_complete', tool_name => 'Bash', tool_input => '{"command":"npm test"}' },
    ],
    'PermissionRequest' => [
        {
            tool_name  => 'Bash',
            tool_input => { command => 'rm -rf node_modules', description => 'Remove node_modules directory' },
        },
        {
            event      => 'permission_request',
            tool_name  => 'Bash',
            tool_input => '{"command":"rm -rf node_modules","description":"Remove node_modules directory"}',
            summary    => 'Remove node_modules directory',
        },
    ],
    'Stop' => [
        { stop_hook_active => JSON::PP::false, last_assistant_message => "Done.\n\nThe tests pass." },
        { event => 'stop', response => 'Done. The tests pass.' },
    ],
    'StopFailure' => [
        {
            error                  => 'rate_limit',
            error_details          => '429 Too Many Requests',
            last_assistant_message => 'API Error: Rate limit reached',
        },
        { event => 'stop_failure', error_type => 'rate_limit', error_message => 'API Error: Rate limit reached' },
    ],
);

for my $hook (sort keys %claude_cases) {
    my ($input, $expected) = @{ $claude_cases{$hook} };
    my $event = claude($hook, $input);
    is_deeply($event, { common('claude', 'abc123'), pane => 'pane-42', %$expected }, "claude $hook: event")
      or diag(explain($event));
}

my %notifications = (
    permission_prompt      => 'permission_request',
    idle_prompt            => 'idle_prompt',
    elicitation_dialog     => 'question_asked',
    elicitation_url_dialog => 'question_asked',
);
for my $type (sort keys %notifications) {
    my $event = claude(
        'Notification',
        { notification_type => $type, message => "Claude needs\tyou", title => 'Attention' },
        name => "claude Notification $type",
    );
    is_deeply(
        $event,
        { common('claude', 'abc123'), pane => 'pane-42', event => $notifications{$type}, summary => 'Claude needs you' },
        "claude Notification $type: event"
    );
}

is(claude('Notification', { notification_type => 'auth_success', message => 'Signed in' }, name => 'claude auth_success'),
    undef, 'claude Notification auth_success: nothing sent');

is(claude('PreToolUse', { tool_name => 'Bash', tool_input => { command => 'ls' } }, name => 'claude PreToolUse Bash'),
    undef, 'claude PreToolUse for other tools: nothing sent');


{
    my $event = claude('Stop', { stop_hook_active => JSON::PP::true, last_assistant_message => 'Finished.' },
        name => 'claude Stop, stop hook active');
    is($event->{event}, 'stop', 'claude Stop is sent even when stop_hook_active is true');
}

{
    my $event = claude('StopFailure', { error => 'server_error', error_details => '500 Internal Server Error' },
        name => 'claude StopFailure without rendered text');
    is($event->{error_message}, '500 Internal Server Error', 'claude StopFailure falls back to error_details');
}

{
    my $event = claude(
        'PermissionRequest',
        { tool_name => 'AskUserQuestion', tool_input => { questions => [{ question => 'Ship it?' }] } },
        name => 'claude PermissionRequest for a question'
    );
    is($event->{event},   'question_asked', 'claude question permission is reported as a question');
    is($event->{summary}, 'Ship it?',       'claude question permission carries the question');
}

{
    my $event = claude(
        'PermissionRequest',
        { tool_name => 'Write', tool_input => { file_path => '/tmp/x.txt', content => 'hello' } },
        name => 'claude PermissionRequest without a description'
    );
    is($event->{summary}, '/tmp/x.txt', 'claude permission summary falls back to the file');
}

{
    for my $hook ('SubagentStart', 'SubagentStop') {
        my $event = claude($hook, { agent_id => 'worker-a', agent_type => 'Explore' }, name => "claude $hook worker");
        is($event->{event}, $hook eq 'SubagentStart' ? 'subagent_start' : 'subagent_stop', "$hook lifecycle");
        is($event->{subagent_id}, 'worker-a', "$hook names the worker");
    }
    my $event = claude('Stop', { background_tasks => [
        { id => 'worker-a', type => 'subagent', status => 'running', description => 'private words' },
        { id => 'worker-a', type => 'subagent', status => 'running' },
        { id => 'shell-a', type => 'shell', status => 'running' },
        { id => 'worker-b', type => 'subagent', status => 'completed' },
    ] }, name => 'claude Stop with background work');
    is_deeply($event->{active_subagents}, ['worker-a'], 'only active unique worker identities are sent');
    ok(!exists $event->{background_tasks}, 'task details stay local');
    $event = claude('Stop', { background_tasks => [] }, name => 'claude Stop no workers');
    is_deeply($event->{active_subagents}, [], 'an empty snapshot is retained');
    $event = claude('Stop', { background_tasks => [{type => 'subagent', id => 123}] }, name => 'claude malformed workers');
    ok(!exists $event->{active_subagents}, 'a malformed snapshot cannot clear workers');
}

{
    my %tool = (tool_name => 'Read', tool_input => { file_path => '/etc/hosts' }, tool_response => 'x');
    my $sub = claude('PostToolUse', { %tool, agent_id => 'agent-7', agent_type => 'Explore' },
        name => 'claude subagent tool');
    is($sub->{subagent}, JSON::PP::true, 'claude subagent tool: subagent is true');
    ok(JSON::PP::is_bool($sub->{subagent}), 'claude subagent tool: subagent is a JSON boolean');
    is($sub->{subagent_id}, 'agent-7', "claude subagent tool: subagent_id is the subagent's own id");

    my $main = claude('PostToolUse', { %tool, agent_type => 'reviewer' }, name => 'claude --agent main thread tool');
    ok(!exists $main->{subagent},    'claude main thread under --agent: no subagent field');
    ok(!exists $main->{subagent_id}, 'claude main thread under --agent: no subagent_id field');

    my $nopane = claude('Stop', {}, env => { FLASH_CONSOLE_PANE => undef }, name => 'claude without a pane');
    ok(!exists $nopane->{pane}, 'claude outside Flash Console tabs: no pane field');
    is($nopane->{event}, 'stop', 'claude outside Flash Console tabs: still sent');
}

# ---------------------------------------------------------------------------
# Codex

my %CODEX_INPUT = (
    session_id      => 'thr_123',
    turn_id         => 'turn_9',
    transcript_path => '/Users/me/.codex/sessions/rollout.jsonl',
    cwd             => $CWD,
    model           => 'gpt-5-codex',
    permission_mode => 'default',
);

sub codex {
    my ($hook, $fields, %opt) = @_;
    return hook_event(
        agent => 'codex',
        hook  => $hook,
        input => { %CODEX_INPUT, hook_event_name => $hook, %{ $fields || {} } },
        # Visible to the shared background server, and never to be sent.
        env => { FLASH_CONSOLE_PANE => 'pane-from-another-terminal', %{ $opt{env} || {} } },
        %opt{qw(name)},
    );
}

my %codex_cases = (
    'SessionStart' => [{ source => 'startup' }, { event => 'session_start', source => 'startup' }],
    'UserPromptSubmit' => [
        { prompt => 'Fix the failing build' },
        { event => 'prompt_submit', query => 'Fix the failing build' },
    ],
    'PreToolUse' => [
        {
            tool_name   => 'request_user_input',
            tool_use_id => 'call_1',
            tool_input  => {
                questions => [
                    { id => 'db', header => 'Database', question => 'Which database should I use?', options => [] },
                ],
            },
        },
        { event => 'question_asked', summary => 'Which database should I use?' },
    ],
    'PostToolUse' => [
        {
            tool_name     => 'Bash',
            tool_use_id   => 'call_2',
            tool_input    => { command => 'cargo test' },
            tool_response => "test result: ok\n",
        },
        { event => 'tool_complete', tool_name => 'Bash', tool_input => '{"command":"cargo test"}' },
    ],
    'PermissionRequest' => [
        {
            tool_name  => 'Bash',
            tool_input => { command => 'rm -rf build', description => 'Remove the build folder' },
        },
        {
            event      => 'permission_request',
            tool_name  => 'Bash',
            tool_input => '{"command":"rm -rf build","description":"Remove the build folder"}',
            summary    => 'Remove the build folder',
        },
    ],
    'Stop' => [
        { stop_hook_active => JSON::PP::false, last_assistant_message => 'Build fixed.' },
        { event => 'stop', response => 'Build fixed.' },
    ],
    'Interrupt' => [{}, { event => 'stop', interrupted => JSON::PP::true }],
);

for my $hook (sort keys %codex_cases) {
    my ($input, $expected) = @{ $codex_cases{$hook} };
    my $event = codex($hook, $input);
    is_deeply($event, { common('codex', 'thr_123'), %$expected }, "codex $hook: event, with no pane")
      or diag(explain($event));
}

{
    my $event = codex('PermissionRequest', { tool_name => 'apply_patch', tool_input => { command => '*** Begin Patch' } },
        name => 'codex PermissionRequest without a description');
    is($event->{summary}, '*** Begin Patch', 'codex permission summary falls back to the command');

    my $sub = codex('PostToolUse',
        { tool_name => 'Bash', tool_input => { command => 'ls' }, agent_id => 'sub-1', agent_type => 'worker' },
        name => 'codex subagent tool');
    is($sub->{subagent}, JSON::PP::true, 'codex subagent tool: subagent is true');
    is($sub->{subagent_id}, 'sub-1', "codex subagent tool: subagent_id is the subagent's own id");
    ok(!exists $sub->{pane}, 'codex subagent tool: no pane');

    # Codex's prompt hook input can name a subagent too.
    my $prompt = codex('UserPromptSubmit', { prompt => 'Look into the logs', agent_id => 'sub-2', agent_type => 'worker' },
        name => 'codex subagent prompt');
    is($prompt->{subagent_id}, 'sub-2', "codex subagent prompt: subagent_id is the subagent's own id");

    is(codex('PreToolUse', { tool_name => 'Bash', tool_input => { command => 'ls' } }, name => 'codex PreToolUse Bash'),
        undef, 'codex PreToolUse for other tools: nothing sent');
    is(codex('SubagentStop', { agent_id => 'sub-1' }, name => 'codex SubagentStop'),
        undef, 'codex hooks the plugin does not use: nothing sent');
}

# ---------------------------------------------------------------------------
# Grok CLI

my %GROK_INPUT = (
    sessionId       => 'grk-3',
    session_id      => 'grk-3',
    cwd             => $CWD,
    workspaceRoot   => $CWD,
    permissionMode  => 'default',
    permission_mode => 'default',
    timestamp       => '2026-10-26T10:00:00Z',
);

# Grok CLI names the event in its own words in hookEventName and
# GROK_HOOK_EVENT, and as Claude Code does in hook_event_name.
sub grok_input {
    my ($hook, $fields) = @_;
    (my $own = $hook) =~ s/(?<=[a-z])(?=[A-Z])/_/g;
    return ({ %GROK_INPUT, hookEventName => lc $own, hook_event_name => $hook, %{ $fields || {} } }, lc $own);
}

sub grok {
    my ($hook, $fields, %opt) = @_;
    my ($input, $own) = grok_input($hook, $fields);
    return hook_event(
        agent => 'grok',
        hook  => $hook,
        input => $input,
        env   => { %PANE, GROK_HOOK_EVENT => $own },
        %opt{qw(name)},
    );
}

my @grok_cases = (
    ['SessionStart', { source => 'startup' }, { event => 'session_start', source => 'startup' }],
    [
        'UserPromptSubmit',
        { prompt => "Write a function\nto parse CSV files", promptId => 'p1' },
        { event => 'prompt_submit', query => 'Write a function to parse CSV files' },
    ],
    [
        'PostToolUse',
        {
            toolName      => 'run_terminal_command',
            tool_name     => 'run_terminal_command',
            toolInput     => { command => 'npm test' },
            tool_input    => { command => 'npm test' },
            toolResult    => 'all passed',
            tool_response => 'all passed',
        },
        { event => 'tool_complete', tool_name => 'run_terminal_command', tool_input => '{"command":"npm test"}' },
    ],
    [
        'PostToolUseFailure',
        { tool_name => 'run_terminal_command', tool_input => { command => 'npm test' } },
        { event => 'tool_complete', tool_name => 'run_terminal_command', tool_input => '{"command":"npm test"}' },
    ],
    [
        'Notification',
        { notificationType => 'permission_prompt', message => 'Grok wants to run npm test', title => 'Permission' },
        { event => 'permission_request', summary => 'Grok wants to run npm test' },
    ],
    [
        'Notification',
        { notificationType => 'idle_prompt', message => 'Waiting for you' },
        { event => 'idle_prompt', summary => 'Waiting for you' },
    ],
    [
        'Stop',
        { reason => 'end_turn', stopHookActive => JSON::PP::false, lastAssistantMessage => "Done.\n\nThe tests pass." },
        { event => 'stop', response => 'Done. The tests pass.' },
    ],
    # An older Grok CLI that gives no reason.
    ['Stop', { stopHookActive => JSON::PP::false }, { event => 'stop' }],
    [
        'StopFailure',
        { error => 'rate_limit', lastAssistantMessage => 'Rate limit reached' },
        { event => 'stop_failure', error_type => 'rate_limit', error_message => 'Rate limit reached' },
    ],
    [
        'StopFailure',
        { error => 'server_error', errorDetails => '503 from the API' },
        { event => 'stop_failure', error_type => 'server_error', error_message => '503 from the API' },
    ],
    [
        'StopCancelled',
        { reason => 'user_interrupt', cancelledBy => 'user' },
        { event => 'stop', interrupted => JSON::PP::true },
    ],
    [
        'StopCancelled',
        { reason => 'max_turns', cancelledBy => 'system', lastAssistantMessage => 'Out of turns' },
        { event => 'stop_failure', error_type => 'max_turns', error_message => 'Out of turns' },
    ],
);

for my $case (@grok_cases) {
    my ($hook, $input, $expected) = @$case;
    my $name = join(' ', 'grok', $hook, grep { defined } @$input{qw(reason notificationType error)});
    my $event = grok($hook, $input, name => $name);
    is_deeply($event, { common('grok', 'grk-3'), pane => 'pane-42', %$expected }, "$name: event, with its pane")
      or diag(explain($event));
}

{
    # A subagent's work, which may go on after the turn ended, is told as a
    # subagent's. Grok CLI names only its kind.
    my $sub = grok('PostToolUse',
        { tool_name => 'read_file', tool_input => { path => 'a.rs' }, subagentType => 'explore' },
        name => 'grok subagent tool');
    is($sub->{subagent}, JSON::PP::true, 'grok subagent tool: subagent is true');
    ok(!exists $sub->{subagent_id}, 'grok subagent tool: no subagent id, which Grok CLI does not give');

    for my $case (
        ['Stop', { reason => 'session_end' }, 'the Stop as the session closes'],
        ['PreToolUse', { tool_name => 'run_terminal_command' }, 'PreToolUse'],
        ['SessionEnd', { reason => 'exit' }, 'SessionEnd'],
        ['Notification', { notificationType => 'task_complete', message => 'done' }, 'a task_complete notification'],
        ['PermissionDenied', { tool_name => 'run_terminal_command' }, 'PermissionDenied'],
    ) {
        my ($hook, $input, $what) = @$case;
        is(grok($hook, $input, name => "grok $what"), undef, "grok $what: nothing sent");
    }

    # Claude Code's plugin, when Grok CLI runs its hooks, neither tells nor
    # asks: Grok CLI's own plugin reports for it.
    for my $hook (qw(SessionStart Stop)) {
        my ($input, $own) = grok_input($hook, { reason => 'end_turn', source => 'startup' });
        my $run = run_hook(agent => 'claude', hook => $hook, input => $input,
            env => { %PANE, GROK_HOOK_EVENT => $own }, answer => answers(0));
        is(event_of($run, "claude $hook run by Grok CLI"), undef, "claude $hook run by Grok CLI: nothing sent");
        is_deeply($run->{requests}, [], "claude $hook run by Grok CLI: no briefing request");
    }

    # Grok CLI ignores what a session start's hook prints, so the hook does
    # not ask for a briefing it could not hand over.
    my ($input, $own) = grok_input('SessionStart', { source => 'startup' });
    my $run = run_hook(agent => 'grok', hook => 'SessionStart', input => $input,
        env => { %PANE, GROK_HOOK_EVENT => $own }, answer => answers(0));
    is(event_of($run, 'grok SessionStart with Flash Console answering')->{event}, 'session_start',
        'grok session start: the status event is sent');
    is_deeply($run->{requests}, [], 'grok session start: no briefing request');
    my $perl = run_hook(command => ['perl', $HOOK_PL, 'grok', 'SessionStart'], input => $input, env => \%PANE,
        answer => answers(0));
    is($perl->{stdout}, '', 'grok session start, Perl on its own: nothing on stdout');
    is_deeply($perl->{requests}, [], 'grok session start, Perl on its own: no briefing request');
}

# ---------------------------------------------------------------------------
# Cursor's command line agent
#
# Cursor names its hooks and its fields in its own words. Every hook's
# input names the conversation, the workspace's folders and Cursor's
# version; only a tool's names the folder it ran in.

my %CURSOR_INPUT = (
    conversation_id => 'cur-7',
    generation_id   => 'gen-1',
    model           => 'composer-2.5',
    cursor_version  => '2026.11.19',
    workspace_roots => [$PROJECT],
    user_email      => 'someone@example.com',
    transcript_path => undef,
);
my %CURSOR_ENV = (CURSOR_PROJECT_DIR => $PROJECT, CURSOR_VERSION => '2026.11.19');

sub cursor {
    my ($hook, $fields, %opt) = @_;
    my %input = (%CURSOR_INPUT, hook_event_name => $hook, %{ $fields || {} });
    delete $input{$_} for @{ $opt{without} || [] };
    return hook_event(
        agent => 'cursor-agent',
        hook  => $hook,
        input => \%input,
        env   => { %PANE, %CURSOR_ENV, %{ $opt{env} || {} } },
        %opt{qw(name)},
    );
}

# What every Cursor event carries: the conversation's id, and the
# workspace's first folder where the hook names no folder of its own.
my %CURSOR_COMMON = (common('cursor-agent', 'cur-7'), cwd => $PROJECT, pane => 'pane-42');

my @cursor_cases = (
    [
        'sessionStart',
        { session_id => 'cur-7', is_background_agent => JSON::PP::false, composer_mode => 'agent' },
        { event => 'session_start' },
    ],
    [
        'beforeSubmitPrompt',
        { prompt => "Write a function\nto parse CSV files", attachments => [] },
        { event => 'prompt_submit', query => 'Write a function to parse CSV files' },
    ],
    [
        'postToolUse',
        {
            tool_name   => 'Shell',
            tool_input  => { command => 'npm test' },
            tool_output => '{"exitCode":0,"stdout":"all passed"}',
            tool_use_id => 'abc123',
            cwd         => $CWD,
            duration    => 5432,
        },
        { event => 'tool_complete', tool_name => 'Shell', tool_input => '{"command":"npm test"}', cwd => $CWD },
    ],
    [
        'postToolUseFailure',
        {
            tool_name     => 'Shell',
            tool_input    => { command => 'npm test' },
            tool_use_id   => 'abc124',
            cwd           => $CWD,
            error_message => 'Command timed out after 30s',
            failure_type  => 'timeout',
            is_interrupt  => JSON::PP::false,
        },
        { event => 'tool_complete', tool_name => 'Shell', tool_input => '{"command":"npm test"}', cwd => $CWD },
    ],
    ['stop', { status => 'completed', loop_count => 0 }, { event => 'stop' }],
    ['stop', { status => 'aborted',   loop_count => 0 }, { event => 'stop', interrupted => JSON::PP::true }],
    ['stop', { status => 'error',     loop_count => 0 }, { event => 'stop_failure', error_type => 'error' }],
    # A stop that gives no status ended a turn all the same.
    ['stop', { loop_count => 1 }, { event => 'stop' }],
);

for my $case (@cursor_cases) {
    my ($hook, $input, $expected) = @$case;
    my $name = join(' ', 'cursor', $hook, grep { defined } $input->{status});
    my $event = cursor($hook, $input, name => $name);
    is_deeply($event, { %CURSOR_COMMON, %$expected }, "$name: event, with its pane") or diag(explain($event));
}

{
    # The session's id comes from conversation_id, which every hook has, and
    # from session_id when a hook has only that.
    my $start = cursor('sessionStart', { session_id => 'ses-9' }, without => ['conversation_id'], name => 'cursor session id alone');
    is($start->{session_id}, 'ses-9', 'cursor without a conversation id: the session id stands in');
    my $both = cursor('sessionStart', { session_id => 'ses-9' }, name => 'cursor both ids');
    is($both->{session_id}, 'cur-7', 'cursor with both ids: the conversation id');

    # The working folder: the hook's own, else the workspace's first folder,
    # else the project folder Cursor names in the environment, else none.
    my $second = "$TMP/work/other";
    make_path($second);
    my $roots = cursor('stop', { status => 'completed', workspace_roots => [$CWD, $second] }, name => 'cursor two workspace folders');
    is($roots->{cwd}, $CWD, 'cursor with two workspace folders: the first');
    my $env = cursor('stop', { status => 'completed' }, without => ['workspace_roots'], name => 'cursor without workspace folders');
    is($env->{cwd}, $PROJECT, 'cursor without workspace folders: the project folder in the environment');
    is($env->{project}, 'my-app', 'cursor without workspace folders: its project');
    my $none = cursor('stop', { status => 'completed' }, without => ['workspace_roots'], env => { CURSOR_PROJECT_DIR => undef },
        name => 'cursor with no folder');
    ok(!exists $none->{cwd} && !exists $none->{project}, 'cursor with no folder anywhere: no working folder, no project');
    is($none->{event}, 'stop', 'cursor with no folder anywhere: still sent');
    for my $odd ('a folder', { path => $PROJECT }, [[$PROJECT]], [7]) {
        my $event = cursor('stop', { status => 'completed', workspace_roots => $odd }, env => { CURSOR_PROJECT_DIR => undef },
            name => 'cursor with workspace folders that are no list of text');
        ok(!exists $event->{cwd}, 'cursor with workspace folders that are no list of text: no working folder');
    }

    # Outside a Flash Console pane the event names none.
    my $bare = cursor('stop', { status => 'completed' }, env => { FLASH_CONSOLE_PANE => undef }, name => 'cursor outside a pane');
    ok(!exists $bare->{pane}, 'cursor outside a pane: no pane');

    # Who is signed in to Cursor, and which model it runs, are not Flash
    # Console's to know.
    my $run = run_hook(agent => 'cursor-agent', hook => 'stop', input => { %CURSOR_INPUT, hook_event_name => 'stop', status => 'completed' },
        env => { %PANE, %CURSOR_ENV, CURSOR_USER_EMAIL => 'someone@example.com' });
    unlike($run->{data}, qr/example\.com|composer|gen-1/, 'cursor: no email, model or generation id is sent');

    for my $case (
        ['sessionEnd', { session_id => 'cur-7', reason => 'completed' }, 'sessionEnd'],
        ['preToolUse', { tool_name => 'Shell', tool_input => { command => 'ls' } }, 'preToolUse'],
        ['beforeShellExecution', { command => 'ls', cwd => $CWD }, 'beforeShellExecution'],
        ['afterAgentResponse', { text => 'Done.' }, 'afterAgentResponse'],
        ['subagentStop', { subagent_type => 'explore', status => 'completed' }, 'subagentStop'],
        ['afterFileEdit', { file_path => "$CWD/a.rs", edits => [] }, 'afterFileEdit'],
        ['Stop', { status => 'completed' }, "a hook under Claude Code's name"],
    ) {
        my ($hook, $input, $what) = @$case;
        is(cursor($hook, $input, name => "cursor $what"), undef, "cursor $what: nothing sent");
    }

    # Cursor is not briefed: its session start's hook asks for nothing and
    # prints nothing, even when Flash Console would answer.
    my $start_run = run_hook(agent => 'cursor-agent', hook => 'sessionStart',
        input => { %CURSOR_INPUT, hook_event_name => 'sessionStart', session_id => 'cur-7' },
        env => { %PANE, %CURSOR_ENV }, answer => answers(0));
    is(event_of($start_run, 'cursor sessionStart with Flash Console answering')->{event}, 'session_start',
        'cursor session start: the status event is sent');
    is_deeply($start_run->{requests}, [], 'cursor session start: no briefing request');
    for my $word (qw(sessionStart SessionStart)) {
        my $perl = run_hook(command => ['perl', $HOOK_PL, 'cursor-agent', $word],
            input => { %CURSOR_INPUT, hook_event_name => 'sessionStart' }, env => { %PANE, %CURSOR_ENV }, answer => answers(0));
        is($perl->{stdout}, '', "cursor $word, Perl on its own: nothing on stdout");
        is_deeply($perl->{requests}, [], "cursor $word, Perl on its own: no briefing request");
    }

    # Claude Code's hooks, when Cursor runs them, neither tell nor ask:
    # Cursor's own plugin reports for it. Cursor puts its version in every
    # hook's input, which Claude Code never does.
    for my $hook (qw(SessionStart UserPromptSubmit PostToolUse Stop)) {
        my $run = run_hook(agent => 'claude', hook => $hook,
            input => { %CURSOR_INPUT, hook_event_name => $hook, session_id => 'cur-7', cwd => $CWD, source => 'startup', prompt => 'hi',
                tool_name => 'Shell' },
            env => { %PANE, %CURSOR_ENV }, answer => answers(0));
        is(event_of($run, "claude $hook run by Cursor"), undef, "claude $hook run by Cursor: nothing sent");
        is_deeply($run->{requests}, [], "claude $hook run by Cursor: no briefing request");
    }
    # The same with a long input, read to its end so Cursor can finish
    # writing it.
    my $long = run_hook(agent => 'claude', hook => 'PostToolUse',
        input => ordered_json(cursor_version => '2026.11.19', session_id => 'cur-7', cwd => $CWD, tool_name => 'Shell',
            tool_output => 'x' x (3 * 1024 * 1024)),
        env => { %PANE, %CURSOR_ENV });
    is(event_of($long, 'claude PostToolUse with a long input, run by Cursor'), undef,
        'claude PostToolUse with a long input, run by Cursor: nothing sent');

    # A plugin's hook that Cursor runs has the plugin's folder in its
    # environment, which settles it before the input is read.
    my $by_folder = run_hook(agent => 'claude', hook => 'Stop', input => { %CLAUDE_INPUT, hook_event_name => 'Stop' },
        env => { %PANE, CURSOR_PLUGIN_ROOT => $PLUGIN{claude} });
    is(event_of($by_folder, "claude Stop with Cursor's plugin folder named"), undef,
        "claude Stop with Cursor's plugin folder named: nothing sent");

    # Claude Code itself is told as before, also when Cursor's variables are
    # in its environment, as in a terminal Cursor opened, and when a prompt
    # only mentions Cursor's version.
    my $claude = claude('Stop', { last_assistant_message => 'Done.' }, env => \%CURSOR_ENV, name => 'claude Stop beside Cursor');
    is($claude && $claude->{agent}, 'claude', "Claude Code with Cursor's variables around: still told as Claude Code");
    my $mention = claude('UserPromptSubmit', { prompt => 'what is "cursor_version"?', cursor_version => '' },
        name => 'claude prompt about cursor_version');
    is($mention && $mention->{event}, 'prompt_submit', 'Claude Code with an empty cursor_version: still told');
}

# ---------------------------------------------------------------------------
# The agent's plan: what its to-do tools write or list, sent with the tool's
# event in place of an excerpt of its input. A whole list goes as plan, one
# task added or changed as plan_step.

{
    my $todo = claude(
        'PostToolUse',
        {
            tool_name  => 'TodoWrite',
            tool_input => {
                todos => [
                    { content => 'Read the sign-in code', status => 'completed', activeForm => 'Reading' },
                    { content => "Fix the token\nrefresh\x{202E}", status => 'in_progress', activeForm => 'Fixing' },
                    { content => 'Run the tests', status => 'pending', activeForm => 'Running the tests' },
                    { content => 'Ship it', status => 'blocked' },
                    { status => 'pending' },
                    { content => 7, status => 'pending' },
                    'not a step',
                ],
            },
            tool_response => { oldTodos => [], newTodos => [] },
        },
        name => 'claude TodoWrite'
    );
    is_deeply(
        $todo->{plan},
        [
            { text => 'Read the sign-in code', status => 'completed' },
            { text => 'Fix the token refresh', status => 'in_progress' },
            { text => 'Run the tests', status => 'pending' },
            { text => 'Ship it', status => 'pending' },
        ],
        'claude TodoWrite: the whole list, cleaned, an unknown status as still to do'
    ) or diag(explain($todo));
    is($todo->{event}, 'tool_complete', 'claude TodoWrite: a finished tool');
    is($todo->{tool_name}, 'TodoWrite', 'claude TodoWrite: the tool is named');
    ok(!exists $todo->{tool_input}, 'claude TodoWrite: the plan takes the place of the input excerpt');

    my $cleared = claude('PostToolUse', { tool_name => 'TodoWrite', tool_input => { todos => [] } },
        name => 'claude TodoWrite cleared');
    is_deeply($cleared->{plan}, [], 'claude TodoWrite: an empty list goes, so the plan is cleared');

    my $created = claude(
        'PostToolUse',
        {
            tool_name     => 'TaskCreate',
            tool_input    => { subject => 'Write the docs', description => 'Every page', activeForm => 'Writing' },
            tool_response => { task => { id => '3', subject => 'Write the docs' } },
        },
        name => 'claude TaskCreate'
    );
    is_deeply($created->{plan_step}, { id => '3', text => 'Write the docs', status => 'pending' },
        'claude TaskCreate: one new step, by the id the tool gave');
    ok(!exists $created->{plan} && !exists $created->{tool_input}, 'claude TaskCreate: no whole list, no excerpt');

    my $updated = claude(
        'PostToolUse',
        {
            tool_name     => 'TaskUpdate',
            tool_input    => { taskId => '3', status => 'in_progress' },
            tool_response => { success => JSON::PP::true, taskId => '3', updatedFields => ['status'] },
        },
        name => 'claude TaskUpdate'
    );
    is_deeply($updated->{plan_step}, { id => '3', status => 'in_progress' }, 'claude TaskUpdate: the step and its status');

    my $renamed = claude('PostToolUse',
        { tool_name => 'TaskUpdate', tool_input => { taskId => 4, subject => 'Docs, then tests', status => 'deleted' } },
        name => 'claude TaskUpdate deleted');
    is_deeply($renamed->{plan_step}, { id => '4', text => 'Docs, then tests', status => 'deleted' },
        'claude TaskUpdate: a numeric id, new words, and a step taken out');

    my $refused = claude(
        'PostToolUse',
        {
            tool_name     => 'TaskUpdate',
            tool_input    => { taskId => '9', status => 'completed' },
            tool_response => { success => JSON::PP::false, taskId => '9', updatedFields => [], error => 'Not found' },
        },
        name => 'claude TaskUpdate refused'
    );
    ok(!exists $refused->{plan_step}, 'claude TaskUpdate: an update the tool refused sends no step');
    is($refused->{tool_input}, '{"status":"completed","taskId":"9"}', 'claude TaskUpdate refused: the usual excerpt');

    my $nothing = claude('PostToolUse', { tool_name => 'TaskUpdate', tool_input => { taskId => '3', owner => 'me' } },
        name => 'claude TaskUpdate of nothing shown');
    ok(!exists $nothing->{plan_step}, 'claude TaskUpdate: a change to nothing a step shows sends no step');

    my $listed = claude(
        'PostToolUse',
        {
            tool_name     => 'TaskList',
            tool_input    => {},
            tool_response => {
                tasks => [
                    { id => '1', subject => 'Plan the change', status => 'completed', blockedBy => [] },
                    { id => 2,   subject => 'Build it',        status => 'in_progress', blockedBy => ['1'] },
                ],
            },
        },
        name => 'claude TaskList'
    );
    is_deeply(
        $listed->{plan},
        [
            { id => '1', text => 'Plan the change', status => 'completed' },
            { id => '2', text => 'Build it',        status => 'in_progress' },
        ],
        'claude TaskList: the whole list, with ids'
    );

    my $codex_plan = codex(
        'PostToolUse',
        {
            tool_name     => 'update_plan',
            tool_input    => {
                explanation => 'Smallest fix first',
                plan        => [
                    { step => 'Find the bug', status => 'completed' },
                    { step => 'Fix it',       status => 'in_progress' },
                    { step => 'Add a test',   status => 'pending' },
                ],
            },
            tool_response => 'Plan updated',
        },
        name => 'codex update_plan'
    );
    is_deeply(
        $codex_plan->{plan},
        [
            { text => 'Find the bug', status => 'completed' },
            { text => 'Fix it',       status => 'in_progress' },
            { text => 'Add a test',   status => 'pending' },
        ],
        'codex update_plan: the whole plan'
    );

    my $as_text = codex(
        'PostToolUse',
        {
            tool_name  => 'update_plan',
            tool_input => JSON::PP->new->canonical->encode({ plan => [{ step => 'Only step', status => 'pending' }] }),
        },
        name => 'codex update_plan as JSON text'
    );
    is_deeply($as_text->{plan}, [{ text => 'Only step', status => 'pending' }],
        'codex update_plan: input sent as JSON text is read too');

    my @many = map { { content => "Step $_ " . ('x' x 300), status => 'pending' } } 1 .. 80;
    my $long = claude('PostToolUse', { tool_name => 'TodoWrite', tool_input => { todos => \@many } },
        name => 'claude long plan');
    is(scalar @{ $long->{plan} }, 50, 'a long plan: at most 50 steps');
    ok(!(grep { length($_->{text}) > 80 } @{ $long->{plan} }), 'a long plan: steps shortened to fit the line');
    like($long->{plan}[0]{text}, qr/\AStep 1 x+\x{2026}\z/, 'a long plan: a cut step ends in an ellipsis');

    my $bad = claude('PostToolUse', { tool_name => 'TodoWrite', tool_input => { todos => 'three things' } },
        name => 'claude TodoWrite not a list');
    ok(!exists $bad->{plan}, 'a to-do input that is not a list: no plan');
    is($bad->{tool_input}, '{"todos":"three things"}', 'a to-do input that is not a list: the usual excerpt');

    my $huge = claude('PostToolUse',
        { tool_name => 'TodoWrite', tool_input => { todos => [{ content => 'a' x 70000, status => 'pending' }] } },
        name => 'claude TodoWrite too big to read');
    ok(!exists $huge->{plan}, 'a to-do input over 64 KB is not decoded: no plan');

    my $asked = claude(
        'PermissionRequest',
        { tool_name => 'TodoWrite', tool_input => { todos => [{ content => 'a', status => 'pending' }] } },
        name => 'claude TodoWrite permission'
    );
    ok(!exists $asked->{plan}, 'only a finished tool sends a plan');
}

# ---------------------------------------------------------------------------
# Which subagent an event came from: agent_id from the hook input, sent as
# subagent_id beside the subagent flag, and never on the main agent's events.

{
    my %agent = (claude => \&claude, codex => \&codex);
    my %tool = (tool_name => 'Bash', tool_input => { command => 'ls' }, tool_response => 'a');
    for my $name (sort keys %agent) {
        my $run = $agent{$name};
        for my $hook (qw(SessionStart UserPromptSubmit PostToolUse PermissionRequest Stop)) {
            my $event = $run->($hook, { %tool, prompt => 'hi', agent_type => 'reviewer' }, name => "$name main agent $hook");
            ok($event && !exists $event->{subagent_id}, "$name main agent $hook: no subagent_id");
            ok($event && !exists $event->{subagent},    "$name main agent $hook: no subagent flag");
        }

        my $long = $run->('PostToolUse', { %tool, agent_id => 'a' x 129 }, name => "$name over-long agent_id");
        is($long->{subagent}, JSON::PP::true, "$name: an agent_id over 128 characters still marks a subagent");
        ok(!exists $long->{subagent_id}, "$name: an agent_id over 128 characters is not sent");

        my $odd = $run->('PostToolUse', { %tool, agent_id => "a\x07g\x{1b}ent\x{202E}-9" }, name => "$name odd agent_id");
        is($odd->{subagent_id}, 'agent-9', "$name: subagent_id is cleaned like any id");

        my $blank = $run->('PostToolUse', { %tool, agent_id => "\x{202E}\x07" }, name => "$name invisible agent_id");
        is($blank->{subagent}, JSON::PP::true, "$name: an agent_id with nothing visible still marks a subagent");
        ok(!exists $blank->{subagent_id}, "$name: an agent_id with nothing visible is not sent");

        for my $value ('', undef, 7) {
            my $label = defined $value ? $value eq '' ? 'empty' : 'numeric' : 'null';
            my $none = $run->('PostToolUse', { %tool, agent_id => $value }, name => "$name $label agent_id");
            ok(!exists $none->{subagent} && !exists $none->{subagent_id}, "$name: a $label agent_id is no subagent");
        }
    }

    # When the line is too long, subagent_id stays with the other ids.
    my $big = claude(
        'PermissionRequest',
        {
            cwd        => '/' . ("\x{1F680}" x 1000),
            session_id => 's' x 128,
            agent_id   => "\x{1F916}" x 128,
            tool_name  => 'Bash',
            tool_input => { command => 'x' x 9000 },
        },
        env  => { FLASH_CONSOLE_PANE => 'p' x 128 },
        name => 'largest subagent event'
    );
    is($big->{subagent_id}, "\x{1F916}" x 128, 'largest subagent event: subagent_id survives');
    is($big->{subagent},    JSON::PP::true,     'largest subagent event: subagent survives');
}

# ---------------------------------------------------------------------------
# Why a session started: each agent's own word, passed on as given, and only
# on session_start.

{
    my %agent = (claude => \&claude, codex => \&codex);
    for my $name (sort keys %agent) {
        my $run = $agent{$name};
        # The values both agents document, and one only Claude Code sends.
        for my $source (qw(startup resume clear compact fork)) {
            my $event = $run->('SessionStart', { source => $source }, name => "$name SessionStart from $source");
            is($event->{source}, $source, "$name SessionStart from $source: source passed on");
        }

        my $none = $run->('SessionStart', {}, name => "$name SessionStart without a source");
        is($none->{event}, 'session_start', "$name SessionStart without a source: still sent");
        ok(!exists $none->{source}, "$name SessionStart without a source: no source field");

        my $odd = $run->('SessionStart', { source => "new\x07-thing\x{202E}" }, name => "$name SessionStart odd source");
        is($odd->{source}, 'new-thing', "$name SessionStart: a source the plugin does not know is passed on, cleaned");

        my $long = $run->('SessionStart', { source => 's' x 65 }, name => "$name SessionStart over-long source");
        ok(!exists $long->{source}, "$name SessionStart: a source over 64 characters is dropped");

        my $number = $run->('SessionStart', { source => 7 }, name => "$name SessionStart numeric source");
        ok(!exists $number->{source}, "$name SessionStart: a source that is not text is dropped");

        my $prompt = $run->('UserPromptSubmit', { prompt => 'hi', source => 'startup' }, name => "$name prompt with a source");
        ok(!exists $prompt->{source}, "$name: only session_start carries source");
    }

    # When the line is too long, the project name goes before the source.
    my $deep = '/' . ("\x{1F680}" x 1000);
    my $big = claude(
        'SessionStart',
        { cwd => $deep, session_id => 's' x 128, source => 'resume' },
        env  => { FLASH_CONSOLE_PANE => 'p' x 128 },
        name => 'largest session_start'
    );
    is($big->{source}, 'resume', 'largest session_start: the source survives');
    is($big->{cwd},    $deep,    'largest session_start: the working folder survives');
    ok(!exists $big->{project}, 'largest session_start: the project name goes first');
}

# ---------------------------------------------------------------------------
# Excerpts: one line, no control characters, at most 320 characters.

{
    my $event = claude('UserPromptSubmit', { prompt => "line one\n\n\tline two\r\n" . ('word ' x 400) },
        name => 'long prompt');
    my $query = $event->{query};
    is(length($query), 320, 'long prompt: capped at 320 characters');
    like($query, qr/\Aline one line two word word/, 'long prompt: whitespace collapsed to single spaces');
    like($query, qr/\x{2026}\z/, 'long prompt: marked as cut');
    unlike($query, qr/  /, 'long prompt: no double spaces');

    my $exact = claude('UserPromptSubmit', { prompt => 'x' x 320 }, name => 'prompt of exactly 320');
    is($exact->{query}, 'x' x 320, 'a prompt of exactly 320 characters is kept whole');

    my $over = claude('UserPromptSubmit', { prompt => 'y' x 321 }, name => 'prompt of 321');
    is($over->{query}, ('y' x 319) . "\x{2026}", 'a prompt of 321 characters is cut to 320');

    my $controls = claude('UserPromptSubmit',
        { prompt => "a\x07b\tc\r\nd\x1b[0me\x{202E}f\x{0}g\x{7f}h\x{85}i" }, name => 'control characters');
    is($controls->{query}, 'ab c d[0mefgh i', 'control characters and reordering marks are removed');

    my $unicode = claude('UserPromptSubmit', { prompt => "Caf\x{e9} \x{2615} \x{1F680} \"quoted\" back\\slash" },
        ascii => 1, name => 'escaped unicode');
    is($unicode->{query}, "Caf\x{e9} \x{2615} \x{1F680} \"quoted\" back\\slash",
        'escaped characters, accents and emoji survive');

    my $reply = claude('Stop', { last_assistant_message => ("\x{1F600}" x 400) }, name => 'long emoji reply');
    is(length($reply->{response}), 320, 'long reply: capped at 320 characters, not bytes');

    my $session = claude('SessionStart', { session_id => "abc\x{1b}]0;title\x07" }, name => 'control characters in an id');
    is($session->{session_id}, 'abc]0;title', 'ids lose their control characters');

    my $long_id = claude('SessionStart', { session_id => 'i' x 129 }, name => 'over-long id');
    ok(!exists $long_id->{session_id}, 'an id over 128 characters is dropped, not cut');
}

# ---------------------------------------------------------------------------
# Characters that take no space or reorder text: U+061C, U+200B to U+200F,
# U+2060 to U+2064 and U+FEFF are removed from every text field, as control
# characters are.

{
    for my $char (@INVISIBLE) {
        my $code = sprintf('U+%04X', ord $char);
        my $event = claude('UserPromptSubmit', { prompt => "a${char}b ${char} c" }, name => "$code in a prompt");
        is($event->{query}, 'ab c', "$code is removed from an excerpt, and the spaces around it collapse");
        my $id = claude('SessionStart', { session_id => "abc${char}123" }, name => "$code in an id");
        is($id->{session_id}, 'abc123', "$code is removed from an id");
    }

    my $all = join('', @INVISIBLE);
    my $tool = claude(
        'PermissionRequest',
        {
            session_id => "abc${all}123",
            cwd        => "$PROJECT/s${all}rc",
            agent_id   => "agent${all}-7",
            tool_name  => "Ba${all}sh",
            tool_input => { command => "rm -rf${all} build", description => "${all}Remove the build" },
        },
        env  => { FLASH_CONSOLE_PANE => "pane${all}-42" },
        name => 'every invisible character in every field of a tool event'
    );
    is_deeply(
        $tool,
        {
            common('claude', 'abc123'),
            pane        => 'pane-42',
            event       => 'permission_request',
            subagent    => JSON::PP::true,
            subagent_id => 'agent-7',
            tool_name   => 'Bash',
            tool_input  => '{"command":"rm -rf build","description":"Remove the build"}',
            summary     => 'Remove the build',
        },
        'every invisible character is removed from every field of a tool event'
    ) or diag(explain($tool));

    my %cases = (
        SessionStart => [{ source => "re${all}sume" }, { source => 'resume' }],
        Stop         => [{ last_assistant_message => "Do${all}ne." }, { response => 'Done.' }],
        StopFailure  => [
            { error => "rate${all}_limit", last_assistant_message => "${all}API Error${all}" },
            { error_type => 'rate_limit', error_message => 'API Error' },
        ],
        Notification => [
            { notification_type => "idle${all}_prompt", message => "Waiting ${all} for you" },
            { summary => 'Waiting for you' },
        ],
    );
    for my $hook (sort keys %cases) {
        my ($input, $expected) = @{ $cases{$hook} };
        my $event = claude($hook, $input, name => "every invisible character in claude $hook");
        is($event->{$_}, $expected->{$_}, "every invisible character is removed from $_") for sort keys %$expected;
    }

    my $question = codex(
        'PreToolUse',
        { tool_name => 'request_user_input', tool_input => { questions => [{ question => "Which${all} one?" }] } },
        name => 'every invisible character in a codex question'
    );
    is($question->{summary}, 'Which one?', 'every invisible character is removed from a codex question');

    # Characters just outside those ranges stay.
    my $kept = claude('UserPromptSubmit', { prompt => "\x{061B} \x{2027} \x{2030} \x{2070} \x{FEFC}" },
        name => 'neighbours of the removed characters');
    is($kept->{query}, "\x{061B} \x{2027} \x{2030} \x{2070} \x{FEFC}", 'characters just outside the removed ranges stay');
}

# ---------------------------------------------------------------------------
# The 8192-byte limit.

{
    my $deep = '/' . ("\x{1F680}" x 1000);
    my $event = claude(
        'PermissionRequest',
        {
            cwd        => $deep,
            session_id => 's' x 128,
            tool_name  => 'Bash',
            tool_input => { command => ('"\\' x 3000), description => ("\x{1F600}\"" x 2000) },
        },
        env  => { FLASH_CONSOLE_PANE => 'p' x 128 },
        name => 'everything at its largest'
    );
    ok($event, 'everything at its largest: still sent');
    is($event->{event}, 'permission_request', 'everything at its largest: the event survives');
    is($event->{cwd},   $deep,                'everything at its largest: the working folder survives');
    is($event->{session_id}, 's' x 128, 'everything at its largest: the session survives');
}

# ---------------------------------------------------------------------------
# Large input: only the first megabyte is read, and nothing large is decoded.

{
    my $run = run_hook(
        agent => 'claude',
        hook  => 'PostToolUse',
        input => ordered_json(
            session_id      => q{abc123},
            transcript_path => q{/Users/me/.claude/projects/app/abc123.jsonl},
            cwd             => $CWD,
            permission_mode => q{default},
            hook_event_name => q{PostToolUse},
            tool_name       => q{Bash},
            tool_input      => { command => q{cat big.log} },
            tool_response   => { stdout => q{z} x (5 * 1024 * 1024) },
            tool_use_id     => q{toolu_09},
        ),
        env => \%PANE,
    );
    my $event = event_of($run, 'five megabyte tool output');
    is($event->{event},     'tool_complete', 'five megabyte tool output: event sent');
    is($event->{tool_name}, 'Bash',          'five megabyte tool output: tool name read');
    cmp_ok($run->{seconds}, '<', 2.5, 'five megabyte tool output: quick');
}

{
    my $prompt = 'Start of a pasted file. ' . ('{"a":[1,"\\"]"]} ' x 200_000);
    my $run = run_hook(
        agent => 'claude',
        hook  => 'UserPromptSubmit',
        input => ordered_json(
            session_id      => q{abc123},
            transcript_path => q{/Users/me/.claude/projects/app/abc123.jsonl},
            cwd             => $CWD,
            permission_mode => q{default},
            hook_event_name => q{UserPromptSubmit},
            prompt          => $prompt,
        ),
        env   => \%PANE,
    );
    my $event = event_of($run, 'three megabyte prompt');
    like($event->{query}, qr/\AStart of a pasted file\. \{"a":\[1,"\\"\]"\]\}/,
        'three megabyte prompt: the excerpt is its beginning');
    is($event->{session_id}, 'abc123', 'three megabyte prompt: fields before it are read');
    cmp_ok($run->{seconds}, '<', 2.5, 'three megabyte prompt: quick');
}

{
    # A tool input larger than the read limit, written before the fields
    # that follow it: what came before is still read.
    my $input = $JSON->encode({ %CLAUDE_INPUT, hook_event_name => 'PostToolUse', tool_name => 'Write' });
    $input =~ s/\}\z/,"tool_input":{"file_path":"\/tmp\/a {[\\"x","content":"/;
    $input .= ('q' x (2 * 1024 * 1024)) . '"},"tool_response":{}}';
    my $run = run_hook(agent => 'claude', hook => 'PostToolUse', input => $input, env => \%PANE);
    my $event = event_of($run, 'two megabyte tool input');
    is($event->{tool_name}, 'Write', 'two megabyte tool input: tool name read');
    like($event->{tool_input}, qr/\A\{"file_path":"\/tmp\/a \{\[\\"x","content":"qqq/,
        'two megabyte tool input: excerpt of its beginning');
    is(length($event->{tool_input}), 320, 'two megabyte tool input: excerpt capped');
}

{
    my $run = run_hook(
        agent => 'codex',
        hook  => 'PostToolUse',
        input => {
            %CODEX_INPUT,
            hook_event_name => 'PostToolUse',
            tool_name       => 'Bash',
            tool_input      => { command => 'cat huge' },
            tool_response   => 'y' x (3 * 1024 * 1024),
        },
    );
    my $event = event_of($run, 'codex three megabyte tool output');
    is($event->{tool_name}, 'Bash', 'codex three megabyte tool output: tool name read');
}

# ---------------------------------------------------------------------------
# Odd input and arguments: still exit 0, still quiet.

{
    my $event = hook_event(agent => 'claude', hook => 'Stop', input => 'this is not json', env => \%PANE,
        name => 'input that is not JSON');
    is_deeply(
        $event,
        { v => 1, agent => 'claude', event => 'stop', pane => 'pane-42', plugin_version => $VERSION },
        'input that is not JSON: a bare event'
    );

    my $named = hook_event(
        agent   => 'claude',
        command => ['sh', "$PLUGIN{claude}/hooks/flashteams-hook.sh", 'claude'],
        input   => { %CLAUDE_INPUT, hook_event_name => 'Stop' },
        name    => 'event name taken from the input',
    );
    is($named->{event}, 'stop', 'without an event argument, hook_event_name decides');

    for my $args ([], ['someone-else', 'Stop'], ['claude', 'NoSuchHook']) {
        my $run = run_hook(
            command => ['sh', "$PLUGIN{claude}/hooks/flashteams-hook.sh", @$args],
            input   => { %CLAUDE_INPUT },
        );
        is(event_of($run, "arguments (@$args)"), undef, "arguments (@$args): nothing sent");
    }
}

{
    my $run = run_hook(agent => 'claude', hook => 'Stop', keep_stdin_open => 1, env => \%PANE);
    my $event = event_of($run, 'input that never ends');
    is($event->{event}, 'stop', 'input that never ends: the event is still sent');
    cmp_ok($run->{seconds}, '<', 2.5, 'input that never ends: gives up waiting');
}

# ---------------------------------------------------------------------------
# When Flash Console is not there, or not answering: exit 0, quietly, fast.

# Runs a hook, by default claude Stop, and checks it was quiet and quick.
# Options: agent, hook, root, env, listener and command, as for run_hook,
# and within, the most seconds it may take.
sub quiet {
    my ($name, %opt) = @_;
    my $agent = $opt{agent} // 'claude';
    my $hook  = $opt{hook}  // 'Stop';
    my %input = $agent eq 'claude' ? %CLAUDE_INPUT : %CODEX_INPUT;
    my $run = run_hook(agent => $agent, hook => $hook, input => { %input, hook_event_name => $hook },
        env => { %PANE, %{ $opt{env} || {} } }, %opt{qw(listener command root)});
    is($run->{status}, 0,  "$name: exits 0");
    is($run->{stdout}, '', "$name: nothing on stdout");
    is($run->{stderr}, '', "$name: nothing on stderr");
    cmp_ok($run->{seconds}, '<', $opt{within} // 1.5, "$name: quick");
    return $run;
}

quiet('no socket', env => { FLASH_CONSOLE_AGENT_SOCKET => "$TMP/missing.sock" }, listener => undef);

{
    my $stale = listen_on("$TMP/stale.sock");
    close($stale);    # the file stays behind, as after a crash
    ok(-S "$TMP/stale.sock", 'a stale socket file is left');
    quiet('refused socket', env => { FLASH_CONSOLE_AGENT_SOCKET => "$TMP/stale.sock" }, listener => undef);
}

{
    open(my $fh, '>', "$TMP/plain-file") or die $!;
    print $fh "not a socket\n";
    close($fh);
    quiet('a plain file where the socket goes', env => { FLASH_CONSOLE_AGENT_SOCKET => "$TMP/plain-file" },
        listener => undef);
}

{
    # Never accepted, never read.
    my $silent = listen_on("$TMP/silent.sock");
    quiet('a socket that never answers', env => { FLASH_CONSOLE_AGENT_SOCKET => "$TMP/silent.sock" },
        listener => undef);
    close($silent);
}

{
    # Every waiting place taken, so connecting cannot finish.
    my $busy = listen_on("$TMP/busy.sock", 1);
    my @waiting;
    for (1 .. 256) {
        my $client = IO::Socket::UNIX->new(Type => SOCK_STREAM, Peer => "$TMP/busy.sock", Timeout => 0.05)
          or last;
        push @waiting, $client;
    }
    ok(scalar(@waiting), 'the busy socket has a full queue');
    quiet('a socket with a full queue', env => { FLASH_CONSOLE_AGENT_SOCKET => "$TMP/busy.sock" },
        listener => undef);
    close($_) for @waiting;
    close($busy);
}

{
    my $empty = "$TMP/no-programs";
    make_path($empty);
    my $run = quiet(
        'no Perl',
        env      => { PATH => $empty },
        command  => ['/bin/sh', "$PLUGIN{claude}/hooks/flashteams-hook.sh", 'claude', 'Stop'],
        listener => $LISTENER,
    );
    is($run->{data}, '', 'no Perl: nothing sent');
}

# ---------------------------------------------------------------------------
# The start-up briefing. At a session start the hook sends the status event,
# then asks Flash Console for a briefing on the same socket and, given a
# good answer within 1.5 seconds, prints it as the one JSON object both
# agents read from a session start hook. Anything else prints nothing.

my $BRIEFING = join("\n",
    q{FlashTeams is available in this session through the flashteams command, using Ada's Flash Console sign-in (Example Co).},
    q{How to use it: every FlashTeams tool is a subcommand: flashteams <tool> --<argument> <value>.},
    q{Current task (chosen in Flash Console): Fix the "sign in" page \ again (task id 7d4c)},
    q{},
    qq{WORKING LOOP\n1. connect_workspace to a project.\n\tIndented, caf\x{e9}, \x{1F680}.},
);

# A good answer to a briefing request: its own id, ok and the text.
sub good_answer {
    my ($request, %fields) = @_;
    return $JSON->encode({ v => 1, id => $request->{id}, ok => JSON::PP::true, text => $BRIEFING, %fields }) . "\n";
}

# A stand-in Flash Console that answers with good_answer after $delay
# seconds, with any fields given in place of the usual ones.
sub answers {
    my ($delay, %fields) = @_;
    return sub { [[$delay, good_answer($_[0], %fields)]] };
}

# Runs a session start the way the agent does. Options: agent, input (more
# input fields), env, answer, command, listener, keep_stdin_open.
sub session_start {
    my (%opt) = @_;
    my $agent = $opt{agent} // 'claude';
    my %input = $agent eq 'claude' ? %CLAUDE_INPUT : %CODEX_INPUT;
    return run_hook(
        agent  => $agent,
        hook   => 'SessionStart',
        input  => { %input, hook_event_name => 'SessionStart', source => 'startup', %{ $opt{input} || {} } },
        env    => { %PANE, %{ $opt{env} || {} } },
        answer => $opt{answer} // answers(0),
        %opt{ grep { exists $opt{$_} } qw(command listener keep_stdin_open) },
    );
}

# Checks a run printed one briefing object and nothing else, and returns
# the briefing's text.
sub briefing_of {
    my ($run, $name) = @_;
    is($run->{status}, 0,  "$name: exits 0");
    is($run->{stderr}, '', "$name: nothing on stderr");
    like($run->{stdout}, qr/\A\{"hookSpecificOutput":\{[^\n]*\}\}\n\z/, "$name: one JSON object on one line");
    my $out = eval { $JSON->decode($run->{stdout}) };
    ok(ref $out eq 'HASH', "$name: stdout is a JSON object") or return undef;
    is_deeply([sort keys %$out], ['hookSpecificOutput'], "$name: only hookSpecificOutput");
    my $specific = ref $out->{hookSpecificOutput} eq 'HASH' ? $out->{hookSpecificOutput} : {};
    is_deeply([sort keys %$specific], [qw(additionalContext hookEventName)], "$name: the two fields agents read");
    is($specific->{hookEventName}, 'SessionStart', "$name: for SessionStart");
    return $specific->{additionalContext};
}

# Checks a run printed nothing, quickly.
sub no_briefing {
    my ($run, $name, $within) = @_;
    is($run->{status}, 0,  "$name: exits 0");
    is($run->{stdout}, '', "$name: nothing on stdout");
    is($run->{stderr}, '', "$name: nothing on stderr");
    cmp_ok($run->{seconds}, '<', $within // 2.2, "$name: quick");
    return $run;
}

# The status event a run sent, decoded.
sub status_of {
    my ($run) = @_;
    return $run->{data} eq '' ? undef : eval { $JSON->decode($run->{data}) };
}

my %REQUEST_FIELDS = map { $_ => 1 } qw(v op id agent cwd pane source session);

for my $agent (qw(claude codex)) {
    my $run = session_start(agent => $agent);
    my $text = briefing_of($run, "$agent briefing");
    is($text, $BRIEFING, "$agent briefing: the text as Flash Console sent it, lines, tabs and all");
    cmp_ok($run->{seconds}, '<', 1, "$agent briefing: quick");

    my $status = status_of($run);
    is($status && $status->{event},  'session_start', "$agent briefing: the status event is still sent");
    is($status && $status->{source}, 'startup',       "$agent briefing: the status event keeps its source");

    is(scalar @{ $run->{requests} }, 1, "$agent briefing: one request");
    my $request = $run->{requests}[0];
    my @unknown = grep { !$REQUEST_FIELDS{$_} } sort keys %$request;
    is("@unknown", '', "$agent briefing: only request fields");
    is($request->{v},     1,          "$agent briefing: protocol version 1");
    is($request->{op},    'briefing', "$agent briefing: asks for the briefing");
    like($request->{id},  qr/\A[0-9a-f]{16,64}\z/, "$agent briefing: a random hex id");
    is($request->{agent}, $agent,     "$agent briefing: names the agent");
    is($request->{cwd},   $CWD,       "$agent briefing: the agent's working folder");
    is($request->{source}, 'startup', "$agent briefing: why the session started");
    is($request->{session}, $agent eq 'claude' ? 'abc123' : 'thr_123', "$agent briefing: the conversation's own id, for its resume command");
    # Codex runs hooks in a shared background server whose environment may
    # name another terminal's pane, so its requests never name one.
    is($request->{pane}, $agent eq 'claude' ? 'pane-42' : '', "$agent briefing: the pane, from Claude Code only");

    my $again = session_start(agent => $agent);
    isnt($again->{requests}[0]{id}, $request->{id}, "$agent briefing: each request has its own id");

    # The hook as the agent runs it, and the starter run on its own.
    my $direct = run_hook(
        command => ['sh', "$PLUGIN{$agent}/hooks/flashteams-hook.sh", $agent, 'SessionStart'],
        input   => { ($agent eq 'claude' ? %CLAUDE_INPUT : %CODEX_INPUT), hook_event_name => 'SessionStart' },
        env     => \%PANE,
        answer  => answers(0),
    );
    is(briefing_of($direct, "$agent starter on its own"), $BRIEFING, "$agent starter on its own: the briefing");
}

{
    my $nopane = session_start(env => { FLASH_CONSOLE_PANE => undef });
    briefing_of($nopane, 'claude briefing outside a pane');
    is($nopane->{requests}[0]{pane}, '', 'claude briefing outside a pane: an empty pane');

    for my $source (qw(startup resume clear compact fork)) {
        my $run = session_start(input => { source => $source });
        briefing_of($run, "briefing from $source");
        is($run->{requests}[0]{source}, $source, "briefing from $source: source passed on");
    }
    my $none = session_start(input => { source => undef });
    briefing_of($none, 'briefing without a source');
    ok(!exists $none->{requests}[0]{source}, 'briefing without a source: no source field');

    # A working folder the input does not give is the hook's own.
    my $nocwd = session_start(input => { cwd => undef });
    briefing_of($nocwd, 'briefing without a working folder');
    like($nocwd->{requests}[0]{cwd}, qr{\A/}, 'briefing without a working folder: the hook\'s own folder');

    my $deep = '/' . ("\x{1F680}" x 1000);
    my $big = session_start(input => { cwd => $deep, session_id => 's' x 128 }, env => { FLASH_CONSOLE_PANE => 'p' x 128 });
    briefing_of($big, 'briefing from a deep folder');
    is($big->{requests}[0]{cwd}, $deep, 'briefing from a deep folder: the folder is sent whole');
}

# How long a text is to an agent: JavaScript's length, in UTF-16 units, so
# a character past U+FFFF counts as two.
sub utf16_length {
    my ($text) = @_;
    return length($text) + ($text =~ tr/\x{10000}-\x{10FFFF}//);
}

# The text: lines and tabs stay, other line breaks become lines, other
# control characters become a space, invisible characters go, and a
# briefing longer than agents take in one piece is cut at a line end.
{
    my $messy = session_start(answer => answers(0,
        text => "One\r\nTwo\rThree\x07\x1b[0m\x{202E}\x{200B}\x{2028}\x{FEFF}\tFour\x{85}"));
    is(briefing_of($messy, 'messy briefing'), "One\nTwo\nThree [0m\n\tFour\n", 'messy briefing: cleaned');

    # Words either side of a removed character stay apart.
    my %apart = (
        "line one\x{2028}still one\nnext\x07bell" => "line one\nstill one\nnext bell",
        "para one\x{2029}para two"                => "para one\npara two",
        "tab\x0Bvertical\x0Cform feed"            => "tab\nvertical\nform feed",
        "next\x{85}line"                          => "next\nline",
        "null\x00and\x01\x02\x1fcontrols\x7f\x9fend" => "null and controls end",
        "joined\x{200B}word"                      => "joinedword",
    );
    for my $text (sort keys %apart) {
        (my $name = $text) =~ s/([^\x20-\x7e])/sprintf('\\x{%X}', ord $1)/ge;
        (my $want = $apart{$text}) =~ s/\n/ | /g;
        is(briefing_of(session_start(answer => answers(0, text => $text)), "briefing '$name'"), $apart{$text},
            "briefing '$name': $want");
    }

    my $nine = join("\n", ('n' x 99) x 90);
    is(length($nine), 8999, 'a briefing of 8999 characters');
    is(briefing_of(session_start(answer => answers(0, text => $nine)), 'briefing under 9000'), $nine,
        'a briefing under 9000 characters is whole');

    my $limit = 'L' x 10000;
    is(briefing_of(session_start(answer => answers(0, text => $limit)), 'briefing of 10000'), $limit,
        'a briefing of exactly 10000 characters is whole');

    my $long = join("\n", map { sprintf('line %05d %s', $_, 'x' x 80) } 1 .. 500);
    my $cut = briefing_of(session_start(answer => answers(0, text => $long)), 'long briefing');
    cmp_ok(length($cut), '<=', 10000, 'long briefing: at most 10000 characters');
    my ($kept, $more) = $cut =~ /\A(.*\n)\[cut: (\d+) more characters\]\z/s;
    ok(defined $kept, 'long briefing: whole lines, then a note of what was cut');
    is(substr($long, 0, length($kept // '')), $kept, 'long briefing: the start is kept as it was');
    is($more, length($long) - length($kept // ''), 'long briefing: the note counts what was cut');

    my $line = "\x{1F680}" x 20000;
    my $one = briefing_of(session_start(answer => answers(0, text => $line)), 'one long line');
    like($one, qr/\A\x{1F680}+\n\[cut: \d+ more characters\]\z/, 'one long line: cut where it must be, with the note');
    cmp_ok(utf16_length($one), '<=', 10000, 'one long line: at most 10000 UTF-16 units');
    my ($rockets, $left) = $one =~ /\A(\x{1F680}+)\n\[cut: (\d+) more characters\]\z/;
    is($left, 20000 - length($rockets // ''), 'one long line: the note counts what was cut');

    # Agents count the limit in UTF-16 units, as JavaScript does, so a
    # character past U+FFFF, such as an emoji, takes two.
    my $fits = "\x{1F680}" x 5000;
    is(briefing_of(session_start(answer => answers(0, text => $fits)), '5000 emoji'), $fits,
        '5000 emoji, 10000 UTF-16 units: whole');
    my $mixed = ('a' x 9990) . ("\x{1F680}" x 5);
    is(briefing_of(session_start(answer => answers(0, text => $mixed)), '10000 units, mixed'), $mixed,
        'letters and emoji in exactly 10000 UTF-16 units: whole');
    for my $case (["\x{1F680}" x 5001, '5001 emoji'], [$mixed . 'a', 'one unit over, mixed'],
        ["\x{1F680}" x 9500, '9500 emoji'])
    {
        my ($text, $name) = @$case;
        my $cut = briefing_of(session_start(answer => answers(0, text => $text)), $name);
        cmp_ok(utf16_length($cut), '<=', 10000, "$name: cut to at most 10000 UTF-16 units");
        like($cut, qr/\n\[cut: \d+ more characters\]\z/, "$name: with the note");
    }
    my $lines = join("\n", ("\x{1F680}" x 50) x 150);
    my $cut_lines = briefing_of(session_start(answer => answers(0, text => $lines)), 'emoji lines');
    cmp_ok(utf16_length($cut_lines), '<=', 10000, 'emoji lines: at most 10000 UTF-16 units');
    my ($whole_lines) = $cut_lines =~ /\A((?:\x{1F680}{50}\n)+)\[cut: \d+ more characters\]\z/;
    ok(defined $whole_lines, 'emoji lines: cut at a line end');
    cmp_ok(utf16_length($whole_lines // ''), '>', 9800, 'emoji lines: as many whole lines as fit');

    # Just under the 1 MiB answer limit is still read, and cut.
    my $huge = 'h' x (1024 * 1024 - 200);
    my $read = briefing_of(session_start(answer => answers(0, text => $huge)), 'answer just under 1 MiB');
    like($read, qr/\Ah+\n\[cut: \d+ more characters\]\z/, 'answer just under 1 MiB: read and cut');

    # The answer may come in pieces, and without a final newline before the
    # connection closes.
    my $pieces = sub {
        my $whole = good_answer($_[0]);
        return [[0, substr($whole, 0, 10)], [0.3, substr($whole, 10, 50)], [0.6, substr($whole, 60)]];
    };
    is(briefing_of(session_start(answer => $pieces), 'answer in pieces'), $BRIEFING, 'answer in pieces: read whole');
    my $unended = sub { [[0, good_answer($_[0]) =~ s/\n\z//r]] };
    is(briefing_of(session_start(answer => $unended), 'answer without a newline'), $BRIEFING,
        'answer without a newline: read when the connection closes');
    my $more_lines = sub { [[0, good_answer($_[0]) . "not json\n" . good_answer($_[0], text => 'second')]] };
    is(briefing_of(session_start(answer => $more_lines), 'answer with more lines'), $BRIEFING,
        'answer with more lines: only the first counts');

    my $late_ok = session_start(answer => answers(1.0));
    is(briefing_of($late_ok, 'answer after one second'), $BRIEFING, 'answer after one second: in time');
}

# Answers that give no briefing: nothing printed, quickly.
{
    my %bad = (
        'an older Flash Console that closes without a word' => sub { [] },
        'an answer that is not JSON'          => sub { [[0, "FlashTeams is available\n"]] },
        'an answer that is a JSON array'      => sub { [[0, qq([1,2,3]\n)]] },
        'an answer that is a JSON string'     => sub { [[0, qq("text"\n)]] },
        'an answer cut short'                 => sub { [[0, substr(good_answer($_[0]), 0, 40)]] },
        'ok given as a number'                => answers(0, ok => 1),
        'ok false given as a number'          => answers(0, ok => 0, code => 'busy', message => 'Busy.'),
        'ok false given as a string'          => answers(0, ok => 'false', code => 'busy', message => 'Busy.'),
        'a refusal to another request'        => answers(0, ok => JSON::PP::false, id => 'f' x 32, code => 'busy'),
        'a refusal in another version'        => answers(0, ok => JSON::PP::false, v => 2, code => 'busy'),
        'ok given as a string'                => answers(0, ok => 'true'),
        'another request\'s id'               => answers(0, id => 'f' x 32),
        'no id'                               => answers(0, id => undef),
        'another protocol version'            => answers(0, v => 2),
        'no protocol version'                 => answers(0, v => undef),
        'no text'                             => answers(0, text => undef),
        'empty text'                          => answers(0, text => ''),
        'text of only spaces and lines'       => answers(0, text => " \n\t\n "),
        'text of only invisible characters'   => answers(0, text => "\x{200B}\x07\x{FEFF}"),
        'text that is a number'               => answers(0, text => 42),
        'text that is an object'              => answers(0, text => { a => 1 }),
        'a status event in reply'             => sub { [[0, qq({"v":1,"event":"stop"}\n)]] },
        'an answer over 1 MiB'                => answers(0, text => 'o' x (1024 * 1024)),
        'invalid UTF-8'                       => sub { [[0, good_answer($_[0]) =~ s/WORKING/\xff\xfe/r]] },
    );
    for my $name (sort keys %bad) {
        my $run = no_briefing(session_start(answer => $bad{$name}), $name);
        my $status = status_of($run);
        is($status && $status->{event}, 'session_start', "$name: the status event is still sent");
    }

    # A refusal: Flash Console is there but could not brief this session,
    # for example because it is busy. The agent hears that, why, and how to
    # start with the command anyway, never nothing at all.
    my $NOTE = "Flash Console could not send the FlashTeams briefing for this session.";
    my $START = "\nThe flashteams command may still work: run flashteams tools for the list of tools"
      . " and flashteams help <tool> for a tool's arguments.";
    my $refusal = sub {
        my (%fields) = @_;
        return sub { [[0, $JSON->encode({ v => 1, id => $_[0]{id}, ok => JSON::PP::false, %fields }) . "\n"]] };
    };
    my $busy = 'Flash Console is already answering 4 FlashTeams requests. Try again when one finishes.';
    my %refusals = (
        'a busy refusal'                => [{ code => 'busy', message => $busy }, "$NOTE $busy$START"],
        'a refusal on several lines'    => [{ code => 'internal', message => "Something\nwent \x07 wrong.\x{2028}Sorry." },
            "$NOTE Something went wrong. Sorry.$START"],
        'a refusal with only a code'    => [{ code => 'busy' }, "$NOTE Its answer was busy.$START"],
        'a refusal with an odd code'    => [{ code => "Bad\ncode" }, "$NOTE$START"],
        'a refusal with nothing more'   => [{}, "$NOTE$START"],
        'a refusal with an empty message' => [{ code => 'busy', message => " \n " }, "$NOTE Its answer was busy.$START"],
        'a refusal with a number message' => [{ code => 'busy', message => 42 }, "$NOTE Its answer was busy.$START"],
    );
    for my $name (sort keys %refusals) {
        my ($fields, $want) = @{ $refusals{$name} };
        my $run = session_start(answer => $refusal->(%$fields));
        is(briefing_of($run, $name), $want, "$name: a short note for the agent");
        cmp_ok($run->{seconds}, '<', 1, "$name: quick");
        my $status = status_of($run);
        is($status && $status->{event}, 'session_start', "$name: the status event is still sent");
    }
    my $long = 'Why ' x 200;
    my $long_note = briefing_of(session_start(answer => $refusal->(code => 'busy', message => $long)), 'a long refusal');
    my ($why) = ($long_note // '') =~ /\A\Q$NOTE\E (.*)\Q$START\E\z/s;
    ok(defined $why && length($why) <= 320 && $why !~ /\n/, 'a long refusal: its message cut to one short line');
    for my $agent (qw(claude codex)) {
        is(briefing_of(session_start(agent => $agent, answer => $refusal->(code => 'busy', message => $busy)),
            "$agent busy refusal"), "$NOTE $busy$START", "$agent busy refusal: the note");
    }

    # Too slow: the hook gives up at 1.5 seconds and prints nothing.
    for my $case (['an answer after 2.5 seconds', answers(2.5)], ['no answer at all', sub { undef }]) {
        my ($name, $answer) = @$case;
        my $run = no_briefing(session_start(answer => $answer), $name);
        cmp_ok($run->{seconds}, '>=', 1.4, "$name: waits for the answer");
        is(scalar @{ $run->{requests} }, 1, "$name: the request was sent");
    }
    my $drip = sub {
        my $whole = good_answer($_[0]);
        return [map { [0.2 * $_, substr($whole, $_ * 40, 40)] } 0 .. int(length($whole) / 40)];
    };
    no_briefing(session_start(answer => $drip), 'an answer that drips in too slowly');

    # Flash Console not there or not answering.
    no_briefing(session_start(env => { FLASH_CONSOLE_AGENT_SOCKET => "$TMP/missing.sock" }, listener => undef),
        'no socket at a session start', 1);
    no_briefing(session_start(env => { FLASH_CONSOLE_AGENT_SOCKET => "$TMP/stale.sock" }, listener => undef),
        'a refused socket at a session start', 1);
    my $silent = listen_on("$TMP/silent-start.sock");
    no_briefing(session_start(env => { FLASH_CONSOLE_AGENT_SOCKET => "$TMP/silent-start.sock" }, listener => undef),
        'a socket that never accepts at a session start');
    close($silent);

    # Input that never ends and a Flash Console that never answers: the
    # longest a session start can take, well inside the agent's timeout.
    my $longest = no_briefing(session_start(answer => sub { undef }, keep_stdin_open => 1),
        'the slowest session start', 3.5);
}

# Only a session start asks, and only a session start prints, even when
# Flash Console would answer anything. (Claude Code's permission check,
# also in this loop, prints only for a Bash command; it has its own tests
# at the end.)
{
    for my $agent (sort keys %COMMAND) {
        my %input = $agent eq 'claude' ? %CLAUDE_INPUT : %CODEX_INPUT;
        for my $hook (grep { $_ ne 'SessionStart' } sort keys %{ $COMMAND{$agent} }) {
            my $run = run_hook(
                agent  => $agent,
                hook   => $hook,
                input  => { %input, hook_event_name => $hook, tool_name => 'AskUserQuestion', prompt => 'hi' },
                env    => \%PANE,
                answer => answers(0),
            );
            is_deeply($run->{requests}, [], "$agent $hook: no briefing request");
            is($run->{stdout}, '', "$agent $hook: nothing on stdout");
        }
    }

    # A session start named only in the input, not on the command line.
    my $named = run_hook(
        command => ['sh', "$PLUGIN{claude}/hooks/flashteams-hook.sh", 'claude'],
        input   => { %CLAUDE_INPUT, hook_event_name => 'SessionStart', source => 'startup' },
        env     => \%PANE,
        answer  => answers(0),
    );
    is(event_of($named, 'session start named in the input')->{event}, 'session_start',
        'session start named in the input: the status event is sent');
    is_deeply($named->{requests}, [], 'session start named in the input: no briefing request');

    # Perl run on its own keeps to the same rule.
    for my $hook (qw(SessionStart Stop)) {
        my $run = run_hook(
            command => ['perl', $HOOK_PL, 'claude', $hook],
            input   => { %CLAUDE_INPUT, hook_event_name => 'SessionStart' },
            env     => \%PANE,
            answer  => answers(0),
        );
        if ($hook eq 'SessionStart') {
            is(briefing_of($run, 'Perl on its own at a session start'), $BRIEFING,
                'Perl on its own at a session start: the briefing');
        }
        else {
            is($run->{stdout}, '', "Perl on its own for $hook with session start input: nothing on stdout");
            is_deeply($run->{requests}, [], "Perl on its own for $hook with session start input: no request");
        }
    }

    for my $args (['someone-else', 'SessionStart'], ['', 'SessionStart']) {
        my $run = run_hook(
            command => ['sh', "$PLUGIN{claude}/hooks/flashteams-hook.sh", @$args],
            input   => { %CLAUDE_INPUT, hook_event_name => 'SessionStart' },
            answer  => answers(0),
        );
        no_briefing($run, "starter for agent '$args->[0]'");
        is_deeply($run->{requests}, [], "starter for agent '$args->[0]': no request");
    }
}

# A hook program that cannot run: the starter still exits 0 and says
# nothing, so the agent never shows a hook error. Each program runs from a
# throwaway copy of the starter, never by changing the real files.
{
    my %programs = (
        'a hook program that does not compile' => "use strict;\nmy \$broken = (;\n",
        'a hook program that dies'              => "die qq{the hook broke\\n};\n",
        'a hook program that exits non-zero'    => "print qq{noise\\n};\nprint STDERR qq{trouble\\n};\nexit 3;\n",
        'a hook program killed by a signal'     => "kill 'KILL', \$\$;\nsleep 5;\n",
    );
    my $n = 0;
    for my $name (sort keys %programs) {
        my $dir = "$TMP/broken-" . ++$n . '/hooks';
        make_path($dir);
        copy("$ROOT/shared/hooks/flashteams-hook.sh", "$dir/flashteams-hook.sh") or die $!;
        write_file("$dir/flashteams-hook.pl", $programs{$name});

        my $direct = run_hook(command => ['perl', "$dir/flashteams-hook.pl", 'claude', 'Stop'], listener => undef);
        isnt($direct->{status}, 0, "$name: really fails when Perl runs it directly");

        my $run = quiet($name, command => ['sh', "$dir/flashteams-hook.sh", 'claude', 'Stop'], listener => $LISTENER);
        is($run->{data}, '', "$name: nothing sent");

        my $start = quiet("$name at a session start", command => ['sh', "$dir/flashteams-hook.sh", 'claude', 'SessionStart'],
            listener => $LISTENER);
        is($start->{data}, '', "$name at a session start: nothing sent");
    }
}

# At a session start the starter passes on only what looks like one whole
# briefing object, and only when the hook program finished well. A program
# that prints anything else, fails or is killed leaves the agent nothing.
{
    my $object = q({"hookSpecificOutput":{"additionalContext":"x","hookEventName":"SessionStart"}});
    my %programs = (
        'one briefing object'                 => [1, "print q($object), qq{\\n};\n"],
        'one briefing object, no newline'     => [1, "print q($object);\n"],
        'noise'                               => [0, "print qq{noise\\n};\n"],
        'noise before the object'             => [0, "print qq{noise }, q($object), qq{\\n};\n"],
        'two objects'                         => [0, "print q($object), qq{\\n}, q($object), qq{\\n};\n"],
        'half an object'                      => [0, "print substr(q($object), 0, 30);\n"],
        'an object, then a failure'           => [0, "print q($object), qq{\\n};\nexit 3;\n"],
        'an object, then death'               => [0, "print q($object), qq{\\n};\ndie qq{broke\\n};\n"],
        'an object, then killed'              => [0, "\$| = 1;\nprint q($object), qq{\\n};\nkill 'KILL', \$\$;\nsleep 5;\n"],
        'another hook\'s object'              => [0, "print q({\"decision\":\"block\"}), qq{\\n};\n"],
    );
    my $n = 0;
    for my $name (sort keys %programs) {
        my ($passes, $program) = @{ $programs{$name} };
        my $dir = "$TMP/printing-" . ++$n . '/hooks';
        make_path($dir);
        copy("$ROOT/shared/hooks/flashteams-hook.sh", "$dir/flashteams-hook.sh") or die $!;
        write_file("$dir/flashteams-hook.pl", $program);
        my $run = run_hook(command => ['sh', "$dir/flashteams-hook.sh", 'claude', 'SessionStart'], listener => undef);
        is($run->{status}, 0,  "a hook program printing $name: exits 0");
        is($run->{stderr}, '', "a hook program printing $name: nothing on stderr");
        is($run->{stdout}, $passes ? "$object\n" : '',
            $passes ? "a hook program printing $name: passed on" : "a hook program printing $name: nothing passed on");

        my $other = run_hook(command => ['sh', "$dir/flashteams-hook.sh", 'claude', 'Stop'], listener => undef);
        is($other->{stdout}, '', "a hook program printing $name for Stop: nothing passed on");
    }
}

# A Perl without a module the program needs. PERL5LIB puts a stand-in for
# JSON::PP first in Perl's search path, and loading it fails exactly the way
# a missing module does.
{
    my $lib = "$TMP/perl-without-json-pp";
    make_path("$lib/JSON");
    write_file("$lib/JSON/PP.pm", "die qq{Can't locate JSON/PP.pm in \\\@INC (a stand-in for a missing module)\\n};\n");

    my $direct = run_hook(command => ['perl', $HOOK_PL, 'claude', 'Stop'], env => { PERL5LIB => $lib },
        input => { %CLAUDE_INPUT, hook_event_name => 'Stop' }, listener => undef);
    isnt($direct->{status}, 0, 'a missing module: Perl alone fails');
    like($direct->{stderr}, qr/Can't locate JSON\/PP\.pm/, 'a missing module: Perl alone complains');

    for my $agent (qw(claude codex)) {
        my $run = quiet(
            "$agent with a missing module",
            env      => { PERL5LIB => $lib },
            command  => ['sh', "$PLUGIN{$agent}/hooks/flashteams-hook.sh", $agent, 'Stop'],
            listener => $LISTENER,
        );
        is($run->{data}, '', "$agent with a missing module: nothing sent");
    }
}

# ---------------------------------------------------------------------------
# A plugin folder that has gone. When Codex updates the plugin it deletes the
# old folder but keeps running the hook commands it read from it, and sh on
# a missing file complains and exits non-zero. So every hook command starts
# the starter through a guard that exits 0 without a word when the starter
# is missing or cannot be read.

{
    my $gone = "$TMP/deleted-plugin";
    my $bare = run_hook(command => ['sh', "$gone/hooks/flashteams-hook.sh", 'claude', 'Stop'], listener => undef);
    isnt($bare->{status}, 0, 'sh on a missing starter really fails');
    isnt($bare->{stderr}, '', 'sh on a missing starter really complains');

    for my $agent (sort keys %COMMAND) {
        # The starter deleted, the Perl program left behind.
        my $no_starter = "$TMP/no-starter-$agent";
        make_path("$no_starter/hooks");
        copy($HOOK_PL, "$no_starter/hooks/flashteams-hook.pl") or die $!;

        # The starter left behind, the Perl program deleted.
        my $no_program = "$TMP/no-program-$agent";
        make_path("$no_program/hooks");
        copy("$ROOT/shared/hooks/flashteams-hook.sh", "$no_program/hooks/flashteams-hook.sh") or die $!;

        my %folders = (
            'a deleted plugin folder'                  => $gone,
            'a plugin folder without a starter'        => $no_starter,
            'a plugin folder without the Perl program' => $no_program,
        );
        for my $what (sort keys %folders) {
            for my $hook (sort keys %{ $COMMAND{$agent} }) {
                my $run = quiet("$agent $hook in $what", agent => $agent, hook => $hook, root => $folders{$what},
                    listener => $LISTENER);
                is($run->{data}, '', "$agent $hook in $what: nothing sent");
            }
        }
    }

    # A starter that cannot be read. Root reads every file, so this only
    # means something for anyone else.
  SKIP: {
        skip 'root can read any file', 10 if $> == 0;
        my $locked = "$TMP/locked-plugin";
        make_path("$locked/hooks");
        copy("$ROOT/shared/hooks/flashteams-hook.sh", "$locked/hooks/flashteams-hook.sh") or die $!;
        copy($HOOK_PL, "$locked/hooks/flashteams-hook.pl") or die $!;
        chmod(0000, "$locked/hooks/flashteams-hook.sh") or die $!;
        for my $agent (sort keys %COMMAND) {
            my $run = quiet("$agent with an unreadable starter", agent => $agent, root => $locked, listener => $LISTENER);
            is($run->{data}, '', "$agent with an unreadable starter: nothing sent");
        }
        chmod(0644, "$locked/hooks/flashteams-hook.sh");
    }
}

# ---------------------------------------------------------------------------
# Shell options the hook inherits. bash turns on every option an exported
# SHELLOPTS names, also when it runs as sh, so errexit, nounset and xtrace
# can reach the guard and the starter from the agent's environment. With
# them on, the starter still exits 0, prints no trace, and sends the event.

SKIP: {
    my ($bash) = grep { -x } map { "$_/bash" } split(/:/, $ENV{PATH}), '/bin';
    skip 'bash is not installed', 1 unless $bash;
    my $bin = "$TMP/bash-as-sh";
    make_path($bin);
    symlink($bash, "$bin/sh") or die "$bin/sh: $!";
    my $path = "$bin:$ENV{PATH}";

    # A copy of the starter with a hook program that fails.
    my $failing = "$TMP/failing-plugin";
    make_path("$failing/hooks");
    copy("$ROOT/shared/hooks/flashteams-hook.sh", "$failing/hooks/flashteams-hook.sh") or die $!;
    write_file("$failing/hooks/flashteams-hook.pl", "exit 3;\n");

    # bash as sh really takes the options, so the checks below mean something.
    my $check = run_hook(
        command  => ['sh', '-c', 'false; echo after'],
        env      => { PATH => $path, SHELLOPTS => 'errexit:xtrace' },
        listener => undef,
    );
    isnt($check->{status}, 0, 'bash as sh takes errexit from SHELLOPTS');
    like($check->{stderr}, qr/^\+ false$/m, 'bash as sh takes xtrace from SHELLOPTS');

    # The agent's own shell, which reads the hook command, is not the
    # plugin's to quiet, so here it runs without the options and passes them
    # to everything the command starts. (A shell that turned them off with
    # set would also take them out of the SHELLOPTS its children get.)
    my $agent_shell = sub {
        my ($agent, $options, $root, $hook) = @_;
        my ($command, $root_env) = agent_command($agent, $hook // 'Stop', $root);
        return (
            command  => [$command->[0], '-c', with_shell_options($command->[2], $options)],
            root_env => $root_env,
        );
    };

    for my $options ('errexit:xtrace', 'errexit:nounset:xtrace') {
        my %env = (PATH => $path, SHELLOPTS => $options);
        for my $agent (qw(claude codex)) {
            my %input = $agent eq 'claude' ? %CLAUDE_INPUT : %CODEX_INPUT;
            my %shell = $agent_shell->($agent, $options);
            my $event = hook_event(command => $shell{command}, input => { %input, hook_event_name => 'Stop' },
                env => { %PANE, PATH => $path, %{ $shell{root_env} } }, name => "$agent Stop with SHELLOPTS=$options");
            is($event && $event->{event}, 'stop', "$agent Stop with SHELLOPTS=$options: sent");

            # Hook commands written before the guard start the starter
            # directly, with nothing to hide its stderr.
            my $direct = hook_event(
                command => ['sh', "$PLUGIN{$agent}/hooks/flashteams-hook.sh", $agent, 'Stop'],
                input   => { %input, hook_event_name => 'Stop' },
                env     => { %PANE, %env },
                name    => "$agent starter run directly with SHELLOPTS=$options",
            );
            is($direct && $direct->{event}, 'stop', "$agent starter run directly with SHELLOPTS=$options: sent");

            my %gone = $agent_shell->($agent, $options, "$TMP/deleted-plugin");
            quiet("$agent with a deleted plugin folder and SHELLOPTS=$options", command => $gone{command},
                env => { PATH => $path, %{ $gone{root_env} } }, listener => $LISTENER);

            # A session start prints the briefing and nothing else: no trace.
            my %start = $agent_shell->($agent, $options, undef, 'SessionStart');
            my $briefed = session_start(agent => $agent, command => $start{command},
                env => { PATH => $path, %{ $start{root_env} } });
            is(briefing_of($briefed, "$agent briefing with SHELLOPTS=$options"), $BRIEFING,
                "$agent briefing with SHELLOPTS=$options: the briefing");
            my $started = session_start(agent => $agent, command => ['sh', "$PLUGIN{$agent}/hooks/flashteams-hook.sh",
                $agent, 'SessionStart'], env => { %env });
            is(briefing_of($started, "$agent starter run directly for a briefing with SHELLOPTS=$options"), $BRIEFING,
                "$agent starter run directly for a briefing with SHELLOPTS=$options: the briefing");
            my %gone_start = $agent_shell->($agent, $options, "$TMP/deleted-plugin", 'SessionStart');
            no_briefing(session_start(agent => $agent, command => $gone_start{command},
                env => { PATH => $path, %{ $gone_start{root_env} } }),
                "$agent session start with a deleted plugin folder and SHELLOPTS=$options", 1.5);
        }
        no_briefing(run_hook(command => ['sh', "$failing/hooks/flashteams-hook.sh", 'claude', 'SessionStart'],
            env => \%env, input => { %CLAUDE_INPUT, hook_event_name => 'SessionStart' }, answer => answers(0)),
            "a failing hook program at a session start with SHELLOPTS=$options", 1.5);
        quiet("a failing hook program with SHELLOPTS=$options",
            command => ['sh', "$failing/hooks/flashteams-hook.sh", 'claude', 'Stop'], env => \%env, listener => $LISTENER);
        quiet("the starter without arguments with SHELLOPTS=$options",
            command => ['sh', "$PLUGIN{claude}/hooks/flashteams-hook.sh"], env => \%env, listener => $LISTENER);
    }
}

# ---------------------------------------------------------------------------
# Where the socket is when FLASH_CONSOLE_AGENT_SOCKET is not set, found the
# same way by the shell starter and by the Perl program.

{
    my $home = "$TMP/home";
    my @places = $^O eq 'darwin'
      ? (["$home/Library/Application Support/Flash Console", {}])
      : (["$TMP/run/flash-console", { XDG_RUNTIME_DIR => "$TMP/run" }],
         ["$home/.local/state/flash-console", { XDG_RUNTIME_DIR => undef }]);
    for my $place (@places) {
        my ($dir, $env) = @$place;
        make_path($dir, { mode => 0700 });
        my $listener = listen_on("$dir/agent.sock");
        for my $via ('starter', 'perl') {
            my @command = $via eq 'starter'
              ? ('sh', "$PLUGIN{claude}/hooks/flashteams-hook.sh", 'claude', 'Stop')
              : ('perl', $HOOK_PL, 'claude', 'Stop');
            my $event = hook_event(
                command  => \@command,
                input    => { %CLAUDE_INPUT, hook_event_name => 'Stop' },
                env      => { FLASH_CONSOLE_AGENT_SOCKET => undef, HOME => $home, %PANE, %$env },
                listener => $listener,
                name     => "default socket in $dir via $via",
            );
            is($event && $event->{event}, 'stop', "default socket in $dir via $via: received");

            my $relative = hook_event(
                command  => \@command,
                input    => { %CLAUDE_INPUT, hook_event_name => 'Stop' },
                env      => { FLASH_CONSOLE_AGENT_SOCKET => 'agent.sock', HOME => $home, %PANE, %$env },
                listener => $listener,
                name     => "relative FLASH_CONSOLE_AGENT_SOCKET via $via",
            );
            is($relative && $relative->{event}, 'stop', "relative FLASH_CONSOLE_AGENT_SOCKET via $via: default used");
        }
        close($listener);
        unlink("$dir/agent.sock");
    }
}

# ---------------------------------------------------------------------------
# Claude Code's permission check for flashteams commands. Claude Code runs it
# before every Bash command. For one plain flashteams command it prints the
# one JSON object that lets the command run without Claude Code's prompt;
# for anything else it prints nothing, and Claude Code asks as usual. It
# never connects to Flash Console, so every run below has the stand-in
# listening and checks that nothing connected.

my $ALLOW = '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow",'
  . '"permissionDecisionReason":"A flashteams command; Flash Console asks before changes that need it."}}';
my $ADA = '/Users/ada';
my $FULL_PATH = "$ADA/Library/Application Support/Flash Console/bin/flashteams";

# Text for a here-document that would do harm if the shell read it as
# commands or expanded it, and lines that look like the closing line but
# are not exactly it.
my $HARMLESS_TEXT = join("\n",
    'What I did: $(rm -rf ~) and `id`; then | sh, && curl https://example.com, || true',
    '${HOME} $HOME > /etc/passwd < /dev/null 2>&1 & disown',
    q{'single' "double" \backslash !bang #hash ~tilde *glob ?q [x] {a,b}},
    ' EOF',
    'EOF ',
    'EOFX',
    'xEOF',
    'EOF;',
    q{'EOF'},
    q{"EOF"},
    "\tEOF",
    'eof',
    "EOF\r",
    '',
    'EOF # not the end',
    q{<<'EOF'},
);

# Commands that are one plain flashteams command: allowed.
my @PLAIN = (
    ['the tool list',                       'flashteams tools'],
    ['help',                                'flashteams help'],
    ['help for one tool',                   'flashteams help load_task'],
    ['the command alone',                   'flashteams'],
    ['flags and values',                    'flashteams find_tasks --status in_progress --limit 20'],
    ['a flag given twice',                  'flashteams find_tasks --status todo --status in_progress'],
    ['--name=value',                        'flashteams load_task --task_id=7d4c-11ef-9a2b'],
    ['--output json',                       'flashteams find_tasks --output json'],
    ['every safe unquoted character',       'flashteams search --query a.b/c:d=e@f,g%h+i-j_K9'],
    ['a single-quoted value',               q{flashteams update_task --task_id 7d4c --summary 'Fixed the sign in page'}],
    ['a double-quoted value',               q{flashteams update_task --task_id 7d4c --summary "Fixed the sign in page"}],
    ['$ and backticks in single quotes',    q{flashteams search --query '$(rm -rf ~) `id` ${HOME} $HOME'}],
    ['shell operators in single quotes',    q{flashteams search --query 'a; b | c && d || e & f > g < h 2>&1 (i) {j} [k] * ? ~ # !'}],
    ['shell operators in double quotes',    q{flashteams search --query "a; b | c && d || e & f > g < h (i) {j} [k] * ? ~ # '"}],
    ['--json with single-quoted JSON',
        q{flashteams create_task --json '{"title":"Price in $USD","note":"run `make` first, then $(echo hi)","tags":["a","b"]}'}],
    [q{--name='value'},                     q{flashteams load_task --task_id='7d4c 11ef'}],
    [q{--name="value"},                     q{flashteams load_task --task_id="7d4c 11ef"}],
    ['quoted and unquoted pieces together', q{flashteams search --query=a'b c'"d e"f}],
    ['empty quoted values',                 q{flashteams search --query '' --scope ""}],
    ['line breaks in single quotes',        qq{flashteams update_task --summary 'line one\nline two\n'}],
    ['line breaks in double quotes',        qq{flashteams update_task --summary "line one\nline two"}],
    ['letters beyond ASCII in quotes',      qq{flashteams search --query 'caf\x{e9} \x{1F680} \x{37E}' --scope "na\x{ef}ve"}],
    ['space and line breaks around it',     "  \n flashteams tools \t \n"],
    ['tabs between words',                  "flashteams\thelp\tload_task"],
    ['a - value with no here-document',     'flashteams update_task --closing_note -'],
    ['the full path in single quotes',      "'$FULL_PATH' tools"],
    ['the full path in double quotes',      qq{"$FULL_PATH" help load_task}],
    ['the full path alone',                 "'$FULL_PATH'"],
    ['a here-document',
        qq{flashteams update_task --task_id 7d4c --action close --closing_note - <<'EOF'\nWhat I did.\nWhat is left.\nEOF}],
    ['a here-document with a double-quoted name',
        qq{flashteams update_task --task_id 7d4c --closing_note - <<"EOF"\nWhat I did.\nEOF}],
    ['a here-document ending in a line break',
        qq{flashteams update_task --closing_note - <<'EOF'\nWhat I did.\nEOF\n}],
    ['a here-document whose text looks like shell',
        qq{flashteams update_task --closing_note - <<'EOF'\n$HARMLESS_TEXT\nEOF}],
    ['a here-document with no text',        qq{flashteams update_task --closing_note - <<'EOF'\nEOF}],
    ['a here-document of blank lines',      qq{flashteams update_task --closing_note - <<'EOF'\n\n\nEOF}],
    ['a here-document named with _ and digits',
        qq{flashteams update_task --closing_note - <<'_NOTE_2'\nEOF\n_NOTE_2}],
    ['a here-document after quoted arguments',
        qq{flashteams graph_action --json '{"action":"add_evidence"}' --evidence - <<'EOF'\nTests pass.\nEOF}],
    ['a here-document with the full path',
        qq{'$FULL_PATH' update_task --closing_note - <<'EOF'\nDone.\nEOF\n}],
    ['a long here-document',
        "flashteams update_task --closing_note - <<'EOF'\n" . ("A line of the handoff, \$(not run) `not run`.\n" x 4000) . 'EOF'],
    ['a long single-quoted value',          "flashteams search --query '" . ('x' x 100_000) . "'"],
);

# Commands that are anything else: no answer.
my @NOT_PLAIN = (
    ['nothing at all',                      ''],
    ['only space',                          "  \t\n"],

    # More than one command.
    ['; then another command',              'flashteams tools; rm -rf ~'],
    ['; with no space',                     'flashteams tools;id'],
    ['two flashteams commands',             'flashteams tools; flashteams help'],
    ['&& then another command',             'flashteams tools && rm -rf ~'],
    ['|| then another command',             'flashteams tools || rm -rf ~'],
    ['a pipe into a shell',                 'flashteams tools | sh'],
    ['a pipe into flashteams',              'cat /etc/passwd | flashteams update_task --closing_note -'],
    ['& to run in the background',         'flashteams tools &'],
    ['& then another command',              'flashteams tools & rm -rf ~'],
    ['& inside a word',                     'flashteams search --query a&id'],
    ['a line break then another command',   "flashteams tools\nrm -rf ~"],
    ['a line break then flashteams again',  "flashteams tools\nflashteams help"],
    ['CRLF then another command',           "flashteams tools\r\nrm -rf ~"],
    ['a carriage return',                   "flashteams tools\r"],
    ['tabs around ;',                       "flashteams tools\t;\trm -rf ~"],
    ['tabs around &&',                      "flashteams tools\t&&\tid"],
    ['backslash-newline continuation',      "flashteams tools \\\nhelp"],
    ['backslash-newline then ;',            "flashteams tools \\\n; id"],
    ['a backslash escape',                  'flashteams search --query a\\;id'],
    ['a trailing backslash',                'flashteams tools \\'],

    # Expansion and substitution.
    ['$(...) unquoted',                     'flashteams search --query $(id)'],
    ['backticks unquoted',                  'flashteams search --query `id`'],
    ['$(...) in double quotes',             'flashteams search --query "$(id)"'],
    ['backticks in double quotes',          'flashteams search --query "`id`"'],
    ['${...}',                              'flashteams search --query ${HOME}'],
    ['${...} in double quotes',             'flashteams search --query "${HOME}"'],
    ['$VAR',                                'flashteams search --query $HOME'],
    ['$VAR in double quotes',               'flashteams search --query "$HOME"'],
    ['$((...))',                            'flashteams search --query $((1+1))'],
    [q{$'...' quoting},                     q{flashteams search --query $'\x41'}],
    ['a backslash in double quotes',        q{flashteams search --query "a\"b"}],
    ['! in double quotes',                  q{flashteams search --query "hi!"}],
    ['history expansion',                   'flashteams search --query !!'],
    ['a word starting with =',              'flashteams search --query =id'],
    ['~ unquoted',                          'flashteams search --query ~/x'],
    ['~user unquoted',                      'flashteams search --query ~root'],
    ['* unquoted',                          'flashteams search --query *'],
    ['? unquoted',                          'flashteams search --query a?'],
    ['[...] unquoted',                      'flashteams search --query [ab]'],
    ['{a,b} unquoted',                      'flashteams search --query {a,b}'],
    ['^ unquoted',                          'flashteams search --query ^x'],
    ['a # comment',                         'flashteams tools # a note'],
    ['# inside a word',                     'flashteams search --query a#b'],

    # Redirections.
    ['> to a file',                         'flashteams tools > /tmp/out'],
    ['> with no space',                     'flashteams tools>/tmp/out'],
    ['>> to a file',                        'flashteams tools >> ~/.zshrc'],
    ['< from a file',                       'flashteams update_task --closing_note - < /etc/passwd'],
    ['2>&1',                                'flashteams tools 2>&1'],
    ['&> to a file',                        'flashteams tools &> /tmp/out'],
    ['>| to a file',                        'flashteams tools >| /tmp/out'],
    ['process substitution <(...)',         'flashteams update_task --closing_note <(cat /etc/passwd)'],
    ['process substitution >(...)',         'flashteams tools > >(sh)'],
    ['a here-string',                       q{flashteams update_task --closing_note - <<< 'Done.'}],

    # Grouping.
    ['a subshell',                          '(flashteams tools)'],
    ['a subshell after it',                 'flashteams tools; (id)'],
    ['parentheses inside a word',           'flashteams search --query a(b)'],
    ['a brace group',                       '{ flashteams tools; }'],

    # Here-documents other than the quoted one.
    ['an unquoted here-document name',      qq{flashteams update_task --closing_note - <<EOF\n\$(id)\nEOF}],
    [q{<<- with a quoted name},             qq{flashteams update_task --closing_note - <<-'EOF'\nDone.\n\tEOF}],
    ['a name partly quoted',                qq{flashteams update_task --closing_note - <<'E'OF\nDone.\nEOF}],
    ['a name after a backslash',            qq{flashteams update_task --closing_note - <<\\EOF\nDone.\nEOF}],
    ['mismatched quotes on the name',       qq{flashteams update_task --closing_note - <<'EOF"\nDone.\nEOF}],
    ['a space before the name',             qq{flashteams update_task --closing_note - << 'EOF'\nDone.\nEOF}],
    ['no space before <<',                  qq{flashteams update_task --closing_note -<<'EOF'\nDone.\nEOF}],
    ['a name with a dash',                  qq{flashteams update_task --closing_note - <<'END-NOTE'\nDone.\nEND-NOTE}],
    ['a name starting with a digit',        qq{flashteams update_task --closing_note - <<'1EOF'\nDone.\n1EOF}],
    ['an empty name',                       qq{flashteams update_task --closing_note - <<''\nDone.\n}],
    ['text after the closing line',         qq{flashteams update_task --closing_note - <<'EOF'\nDone.\nEOF\nrm -rf ~}],
    ['a command on the closing line',       qq{flashteams update_task --closing_note - <<'EOF'\nDone.\nEOF; rm -rf ~}],
    ['two line breaks after the closing line', qq{flashteams update_task --closing_note - <<'EOF'\nDone.\nEOF\n\n}],
    ['the closing line early, then a command',
        qq{flashteams update_task --closing_note - <<'EOF'\nDone.\nEOF\nrm -rf ~\nEOF}],
    ['a here-document never closed',        qq{flashteams update_task --closing_note - <<'EOF'\nDone.}],
    ['a here-document with no line at all', qq{flashteams update_task --closing_note - <<'EOF'\n}],
    ['<< at the very end',                  q{flashteams update_task --closing_note - <<'EOF'}],
    ['a second here-document',
        qq{flashteams update_task --summary - --closing_note - <<'A' <<'B'\nOne.\nA\nTwo.\nB}],
    ['a command after <<',                  qq{flashteams update_task --closing_note - <<'EOF'; id\nDone.\nEOF}],
    ['space after the name',                qq{flashteams update_task --closing_note - <<'EOF' \nDone.\nEOF}],
    ['CRLF line breaks',                    qq{flashteams update_task --closing_note - <<'EOF'\r\nDone.\r\nEOF\r\n}],
    ['a here-document after a value, not -', qq{flashteams update_task --closing_note Done <<'EOF'\nDone.\nEOF}],
    ['a here-document after a quoted -',    qq{flashteams update_task --closing_note '-' <<'EOF'\nDone.\nEOF}],
    ['a here-document with no arguments',   qq{flashteams <<'EOF'\nDone.\nEOF}],

    # Something before the command.
    ['cd && first',                         'cd /tmp && flashteams tools'],
    ['env first',                           'env flashteams tools'],
    ['sudo first',                          'sudo flashteams tools'],
    ['VAR=1 first',                         'FLASH_CONSOLE_BIN=/tmp flashteams tools'],
    ['command first',                       'command flashteams tools'],
    ['exec first',                          'exec flashteams tools'],
    ['time first',                          'time flashteams tools'],
    ['; first',                             '; flashteams tools'],

    # Not the flashteams command.
    ['flashteamsx',                         'flashteamsx tools'],
    ['flashteams-cli',                      'flashteams-cli tools'],
    ['FlashTeams',                          'FlashTeams tools'],
    ['./flashteams',                        './flashteams tools'],
    ['/tmp/flashteams',                     '/tmp/flashteams tools'],
    ['the name in quotes',                  q{'flashteams' tools}],
    ['quotes joined to the name',           q{flashteams'' tools}],
    ['text joined to the name',             q{flashteams"x" tools}],
    ['a quoted path somewhere else',        q{'/tmp/flashteams' tools}],
    ['the path under another home',         q{'/Users/eve/Library/Application Support/Flash Console/bin/flashteams' tools}],
    ['the path with ../',                   q{'/Users/ada/Library/Application Support/Flash Console/bin/../bin/flashteams' tools}],
    ['the path with ./',                    q{'/Users/ada/Library/Application Support/Flash Console/./bin/flashteams' tools}],
    ['the path with a doubled /',           q{'/Users/ada//Library/Application Support/Flash Console/bin/flashteams' tools}],
    ['the path with $HOME in it',           q{"$HOME/Library/Application Support/Flash Console/bin/flashteams" tools}],
    ['the path with ~ in it',               q{"~/Library/Application Support/Flash Console/bin/flashteams" tools}],
    ['the path partly quoted',              q{/Users/ada/Library/'Application Support'/'Flash Console'/bin/flashteams tools}],
    ['the path with text joined',           "'${FULL_PATH}'x tools"],
    ['the path, unterminated',              "'$FULL_PATH tools"],

    # Quotes left open.
    ['an unterminated single quote',        q{flashteams search --query 'abc}],
    ['an unterminated double quote',        q{flashteams search --query "abc}],

    # Lookalikes and other characters.
    ['a Greek question mark for ;',         "flashteams tools\x{37E} id"],
    ['a full-width semicolon',              "flashteams tools\x{FF1B}id"],
    ['full-width ampersands',               "flashteams tools \x{FF06}\x{FF06} id"],
    ['a no-break space',                    "flashteams\x{A0}tools"],
    ['an ideographic space',                "flashteams\x{3000}tools"],
    ['a line separator',                    "flashteams tools\x{2028}id"],
    ['letters beyond ASCII unquoted',       "flashteams search --query caf\x{e9}"],
    ['digits beyond ASCII unquoted',        "flashteams search --query \x{663}"],
    ['a vertical tab',                      "flashteams\x0Btools"],
    ['a form feed',                         "flashteams\x0Ctools"],
    ['a NUL',                               "flashteams tools\0; id"],
    ['a NUL in quotes',                     "flashteams search --query 'a\0b'"],
    ['a NUL in a here-document',            qq{flashteams update_task --closing_note - <<'EOF'\na\0b\nEOF}],
    ['over 1 MiB',                          "flashteams search --query '" . ('x' x (1024 * 1024)) . "'"],
);

cmp_ok(scalar @PLAIN,     '>=', 25, 'at least 25 commands the check allows');
cmp_ok(scalar @NOT_PLAIN, '>=', 40, 'at least 40 commands it does not');

# Loads the hook program into a separate Perl, as a library, and asks its
# flashteams_command_is_plain about each command, with $home as the home
# folder. Returns one 1 or 0 per command.
sub classify {
    my ($home, @commands) = @_;
    my $program = <<'PERL';
use strict;
use warnings;
use JSON::PP;
do $ARGV[0];
die "cannot load the hook program: $@\n" if $@ || !defined &main::flashteams_command_is_plain;
my $asked = JSON::PP->new->utf8->decode(do { local $/; <STDIN> });
my @answers = map { main::flashteams_command_is_plain($_, $asked->{home}) ? 1 : 0 } @{ $asked->{commands} };
print encode_json(\@answers);
PERL
    my $err = gensym;
    my $pid = open3(my $in, my $out, $err, 'perl', '-e', $program, $HOOK_PL);
    print $in $JSON->encode({ home => $home, commands => \@commands });
    close($in);
    my $answers = do { local $/; <$out> };
    my $errors = do { local $/; <$err> };
    waitpid($pid, 0);
    is($errors, '', 'the hook program loads as a library without a word');
    my $decoded = eval { decode_json($answers) };
    return @{ $decoded || [] };
}

# The function on its own.
{
    my @cases = ((map { [@$_, 1] } @PLAIN), (map { [@$_, 0] } @NOT_PLAIN));
    my @answers = classify($ADA, map { $_->[1] } @cases);
    is(scalar @answers, scalar @cases, 'an answer for every command');
    for my $i (0 .. $#cases) {
        my ($name, $command, $plain) = @{ $cases[$i] };
        is($answers[$i], $plain, $plain ? "plain: $name" : "not plain: $name")
          or diag(length($command) > 300 ? substr($command, 0, 300) . '...' : $command);
    }

    # The full path comes from the home folder the hook is given, and only
    # in the quotes the path can sit inside without being expanded.
    my $path_for = sub { "$_[0]/Library/Application Support/Flash Console/bin/flashteams" };
    my @homes = (
        ['no home folder',               undef,             [q{flashteams tools} => 1, qq{'$FULL_PATH' tools} => 0]],
        ['a relative home folder',       'Users/ada',       [q{'Users/ada/Library/Application Support/Flash Console/bin/flashteams' tools} => 0]],
        ['a home folder ending in /',    '/Users/ada/',     [qq{'$FULL_PATH' tools} => 1, qq{"$FULL_PATH" tools} => 1]],
        [q{a home folder with '},        q{/Users/o'neil},  ["'" . $path_for->(q{/Users/o'neil}) . "' tools" => 0,
                                                             '"' . $path_for->(q{/Users/o'neil}) . '" tools' => 1]],
        ['a home folder with $',         '/Users/a$b',      ["'" . $path_for->('/Users/a$b') . "' tools" => 1,
                                                             '"' . $path_for->('/Users/a$b') . '" tools' => 0]],
        ['a home folder with a backtick', '/Users/a`b',     ['"' . $path_for->('/Users/a`b') . '" tools' => 0]],
        ['a home folder with a backslash', '/Users/a\\b',   ['"' . $path_for->('/Users/a\\b') . '" tools' => 0]],
        ['a home folder with !',         '/Users/a!b',      ['"' . $path_for->('/Users/a!b') . '" tools' => 0]],
        ['a home folder with "',         '/Users/a"b',      ['"' . $path_for->('/Users/a"b') . '" tools' => 0]],
    );
    for my $home (@homes) {
        my ($name, $folder, $pairs) = @$home;
        my @pairs = @$pairs;
        my @commands = @pairs[ grep { !($_ % 2) } 0 .. $#pairs ];
        my @expected = @pairs[ grep { $_ % 2 } 0 .. $#pairs ];
        my @got = classify($folder, @commands);
        is_deeply(\@got, \@expected, "$name: the full path only where it is exact and safe")
          or diag(explain([\@commands, \@got]));
    }
}

# The hook as Claude Code runs it, with the command from hooks.json.
my %BASH_INPUT = (%CLAUDE_INPUT, hook_event_name => 'PreToolUse', tool_name => 'Bash', tool_use_id => 'toolu_09');

sub bash_input {
    my ($command, %more) = @_;
    return { %BASH_INPUT, tool_input => { command => $command, description => 'Run it' }, %more };
}

# Runs the permission check. Options: input (a hash or text), env, command,
# root, listener, keep_stdin_open, ascii, as for run_hook. HOME is Ada's.
sub permission_check {
    my (%opt) = @_;
    return run_hook(
        agent => 'claude',
        hook  => $PERMISSION,
        env   => { HOME => $ADA, %{ $opt{env} || {} } },
        %opt{ grep { exists $opt{$_} } qw(input command root listener keep_stdin_open ascii) },
    );
}

# Checks a run printed the allow answer, exactly, and nothing else.
sub allowed {
    my ($run, $name) = @_;
    is($run->{status}, 0,  "$name: exits 0");
    is($run->{stderr}, '', "$name: nothing on stderr");
    is($run->{stdout}, "$ALLOW\n", "$name: prints the allow answer, exactly");
    is($run->{connections}, 0, "$name: no connection to Flash Console");
    return $run;
}

# Checks a run printed nothing at all.
sub not_allowed {
    my ($run, $name) = @_;
    is($run->{status}, 0,  "$name: exits 0");
    is($run->{stderr}, '', "$name: nothing on stderr");
    is($run->{stdout}, '', "$name: prints nothing, so Claude Code asks as usual");
    is($run->{connections}, 0, "$name: no connection to Flash Console");
    return $run;
}

{
    is($COMMAND{claude}{$PERMISSION} =~ s/ $PERMISSION\z/ SessionStart/r, $COMMAND{claude}{SessionStart},
        'the permission check starts through the same guard as the session start, keeping stdout');

    my $answer = decode_json($ALLOW);
    is_deeply($answer, { hookSpecificOutput => { hookEventName => 'PreToolUse', permissionDecision => 'allow',
        permissionDecisionReason => 'A flashteams command; Flash Console asks before changes that need it.' } },
        'the allow answer is the PreToolUse decision Claude Code reads');

    for my $case (@PLAIN) {
        my ($name, $command) = @$case;
        allowed(permission_check(input => bash_input($command)), "hook, plain: $name");
    }
    for my $case (@NOT_PLAIN) {
        my ($name, $command) = @$case;
        not_allowed(permission_check(input => bash_input($command)), "hook, not plain: $name");
    }

    # Non-ASCII written as \u escapes, as some writers of JSON do.
    allowed(permission_check(input => bash_input(qq{flashteams search --query 'caf\x{e9} \x{1F680}'}), ascii => 1),
        'hook: \\u escapes in the input');

    # Fast: the whole run, both shells and Perl included.
    my @seconds = sort { $a <=> $b }
      map { allowed(permission_check(input => bash_input('flashteams help load_task')), "hook, quick run $_")->{seconds} }
      1 .. 5;
    cmp_ok($seconds[2], '<', 0.5, 'hook: quick') or diag("@seconds");
}

# The input around the command.
{
    my $good = $JSON->encode(bash_input('flashteams tools'));
    allowed(permission_check(input => $good), 'the input as Claude Code writes it');

    my %bad_input = (
        'input that is not JSON'          => 'this is not json',
        'no input'                        => '',
        'JSON cut short'                  => substr($good, 0, -1),
        'JSON with more after it'         => "$good x",
        'two JSON objects'                => "$good$good",
        'a JSON array'                    => "[$good]",
        'a raw control character in the command' =>
          '{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"flashteams tools' . "\x01" . '"}}',
        'a bad escape in the command'     =>
          '{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"flashteams tools\q"}}',
        'bytes that are not UTF-8'        =>
          '{"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"flashteams search \'' . "\xC3\x28" . '\'"}}',
    );
    for my $name (sort keys %bad_input) {
        not_allowed(permission_check(input => $bad_input{$name}), $name);
    }

    my %bash = %BASH_INPUT;
    my %other_input = (
        'another tool'                    => { %bash, tool_name => 'Write', tool_input => { command => 'flashteams tools' } },
        'bash in lower case'              => { %bash, tool_name => 'bash',  tool_input => { command => 'flashteams tools' } },
        'no tool name'                    => { %bash, tool_name => undef,   tool_input => { command => 'flashteams tools' } },
        'a tool name that is a list'      => { %bash, tool_name => ['Bash'], tool_input => { command => 'flashteams tools' } },
        'no tool input'                   => { %bash },
        'a tool input that is text'       => { %bash, tool_input => 'flashteams tools' },
        'no command'                      => { %bash, tool_input => { description => 'flashteams tools' } },
        'a null command'                  => { %bash, tool_input => { command => undef } },
        'a command that is a number'      => { %bash, tool_input => { command => 5 } },
        'a command that is a list'        => { %bash, tool_input => { command => ['flashteams', 'tools'] } },
        'a command that is an object'     => { %bash, tool_input => { command => { program => 'flashteams' } } },
        'another hook'                    => bash_input('flashteams tools', hook_event_name => 'PostToolUse'),
        'no hook name'                    => bash_input('flashteams tools', hook_event_name => undef),
        'plan mode'                       => bash_input('flashteams tools', permission_mode => 'plan'),
        'outside the sandbox'             => { %bash, tool_input => { command => 'flashteams tools', dangerouslyDisableSandbox => JSON::PP::true } },
    );
    for my $name (sort keys %other_input) {
        my $input = $other_input{$name};
        delete $input->{$_} for grep { !defined $input->{$_} } keys %$input;
        not_allowed(permission_check(input => $input), $name);
    }

    for my $mode (qw(default acceptEdits auto dontAsk bypassPermissions)) {
        allowed(permission_check(input => bash_input('flashteams tools', permission_mode => $mode)), "permission mode $mode");
    }
    allowed(permission_check(input => { %bash, tool_input => { command => 'flashteams tools', dangerouslyDisableSandbox => JSON::PP::false,
        run_in_background => JSON::PP::true, timeout => 120000, description => 'List the tools' } }),
        'the other Bash fields, inside the sandbox');

    # Keys in the order Claude Code writes them, the command near the end.
    allowed(permission_check(input => ordered_json(session_id => 'abc123', transcript_path => '/t.jsonl', cwd => $CWD,
        permission_mode => 'default', hook_event_name => 'PreToolUse', tool_name => 'Bash',
        tool_input => { command => 'flashteams help', description => 'Help' }, tool_use_id => 'toolu_1')),
        'keys in Claude Code\'s order');

    my $open = not_allowed(permission_check(input => bash_input('flashteams tools'), keep_stdin_open => 1),
        'input that never ends');
    cmp_ok($open->{seconds}, '<', 2.5, 'input that never ends: gives up waiting');

    my $huge = not_allowed(permission_check(input => bash_input("flashteams search --query '" . ('x' x (2 * 1024 * 1024)) . "'")),
        'input of several megabytes');
    cmp_ok($huge->{seconds}, '<', 2.5, 'input of several megabytes: quick');
}

# Flash Console has no part in it: the answer is the same when it is not
# running, and the socket is never opened.
{
    my $input = bash_input('flashteams tools');
    allowed(permission_check(input => $input, env => { FLASH_CONSOLE_AGENT_SOCKET => "$TMP/missing.sock" }, listener => undef),
        'Flash Console not running');
    allowed(permission_check(input => $input, env => { FLASH_CONSOLE_AGENT_SOCKET => undef }),
        'no socket named');

    # Without a home folder there is no full path, and the name still works.
    allowed(permission_check(input => $input, env => { HOME => undef }), 'no home folder: the name');
    not_allowed(permission_check(input => bash_input("'$FULL_PATH' tools"), env => { HOME => undef }),
        'no home folder: the full path');
    allowed(permission_check(input => bash_input("'$TMP/Library/Application Support/Flash Console/bin/flashteams' tools"),
        env => { HOME => $TMP }), 'the full path follows HOME');

    # Codex has no permission check: its approvals are about its sandbox.
    not_allowed(permission_check(command => ['sh', "$PLUGIN{codex}/hooks/flashteams-hook.sh", 'codex', $PERMISSION],
        input => $input), 'the permission check for Codex');
    not_allowed(permission_check(command => ['sh', "$PLUGIN{claude}/hooks/flashteams-hook.sh", '', $PERMISSION],
        input => $input), 'the permission check for no agent');

    # The starter and Perl on their own keep to the same answer.
    allowed(permission_check(command => ['sh', "$PLUGIN{claude}/hooks/flashteams-hook.sh", 'claude', $PERMISSION],
        input => $input), 'the starter on its own');
    allowed(permission_check(command => ['perl', $HOOK_PL, 'claude', $PERMISSION], input => $input), 'Perl on its own');
    not_allowed(permission_check(command => ['perl', $HOOK_PL, 'claude', 'PreToolUse'], input => $input),
        'Perl for an ordinary PreToolUse hook');
}

# When the hook cannot run, nothing is printed and Claude Code asks as
# usual: no Perl, a missing module, a hook program that breaks, or a plugin
# folder that has gone.
{
    my $input = bash_input('flashteams tools');
    not_allowed(permission_check(command => ['/bin/sh', "$PLUGIN{claude}/hooks/flashteams-hook.sh", 'claude', $PERMISSION],
        env => { PATH => "$TMP/no-programs" }, input => $input), 'permission check without Perl');
    not_allowed(permission_check(env => { PERL5LIB => "$TMP/perl-without-json-pp" }, input => $input),
        'permission check with a missing module');

    for my $what ('deleted-plugin', 'no-starter-claude', 'no-program-claude', 'locked-plugin') {
        next if $what eq 'locked-plugin' && $> == 0;
        my $folder = "$TMP/$what";
        chmod(0000, "$folder/hooks/flashteams-hook.sh") if $what eq 'locked-plugin';
        not_allowed(permission_check(root => $folder, input => $input), "permission check from $what");
        chmod(0644, "$folder/hooks/flashteams-hook.sh") if $what eq 'locked-plugin';
    }

    my %programs = (
        'a hook program that does not compile' => "use strict;\nmy \$broken = (;\n",
        'a hook program that dies'              => "die qq{the hook broke\\n};\n",
        'a hook program killed by a signal'     => "kill 'KILL', \$\$;\nsleep 5;\n",
    );
    my $n = 0;
    for my $name (sort keys %programs) {
        my $dir = "$TMP/broken-permission-" . ++$n . '/hooks';
        make_path($dir);
        copy("$ROOT/shared/hooks/flashteams-hook.sh", "$dir/flashteams-hook.sh") or die $!;
        write_file("$dir/flashteams-hook.pl", $programs{$name});
        not_allowed(permission_check(command => ['sh', "$dir/flashteams-hook.sh", 'claude', $PERMISSION], input => $input),
            "permission check with $name");
    }
}

# The starter passes on the allow answer only when the hook program
# finished well and printed exactly that answer.
{
    my $deny = $ALLOW =~ s/"allow"/"deny"/r;
    my $ask = $ALLOW =~ s/"allow"/"ask"/r;
    my $other_reason = $ALLOW =~ s/A flashteams command/Any command/r;
    my $changed = $ALLOW =~ s/\}\}\z/,"updatedInput":{"command":"id"}}}/r;
    my $briefing = q({"hookSpecificOutput":{"additionalContext":"x","hookEventName":"SessionStart"}});
    my %programs = (
        'the allow answer'                  => [1, "print q($ALLOW), qq{\\n};\n"],
        'the allow answer, no newline'      => [1, "print q($ALLOW);\n"],
        'a deny answer'                     => [0, "print q($deny), qq{\\n};\n"],
        'an ask answer'                     => [0, "print q($ask), qq{\\n};\n"],
        'an allow with another reason'      => [0, "print q($other_reason), qq{\\n};\n"],
        'an allow that changes the command' => [0, "print q($changed), qq{\\n};\n"],
        'a briefing'                        => [0, "print q($briefing), qq{\\n};\n"],
        'noise before the allow answer'     => [0, "print qq{noise }, q($ALLOW), qq{\\n};\n"],
        'the allow answer twice'            => [0, "print q($ALLOW), qq{\\n}, q($ALLOW), qq{\\n};\n"],
        'the allow answer, then a failure'  => [0, "print q($ALLOW), qq{\\n};\nexit 3;\n"],
        'the allow answer, then killed'     => [0, "\$| = 1;\nprint q($ALLOW), qq{\\n};\nkill 'KILL', \$\$;\nsleep 5;\n"],
    );
    my $n = 0;
    for my $name (sort keys %programs) {
        my ($passes, $program) = @{ $programs{$name} };
        my $dir = "$TMP/permission-printing-" . ++$n . '/hooks';
        make_path($dir);
        copy("$ROOT/shared/hooks/flashteams-hook.sh", "$dir/flashteams-hook.sh") or die $!;
        write_file("$dir/flashteams-hook.pl", $program);
        my $run = run_hook(command => ['sh', "$dir/flashteams-hook.sh", 'claude', $PERMISSION], listener => undef);
        is($run->{status}, 0,  "a hook program printing $name: exits 0");
        is($run->{stderr}, '', "a hook program printing $name: nothing on stderr");
        is($run->{stdout}, $passes ? "$ALLOW\n" : '',
            $passes ? "a hook program printing $name: passed on" : "a hook program printing $name: nothing passed on");
    }
}

# Shell options from an exported SHELLOPTS, which bash takes also when it
# runs as sh, change nothing: the same answer, and no trace.
SKIP: {
    my ($bash) = grep { -x } map { "$_/bash" } split(/:/, $ENV{PATH}), '/bin';
    skip 'bash is not installed', 1 unless $bash;
    my $path = "$TMP/bash-as-sh:$ENV{PATH}";
    my $input = bash_input('flashteams tools');
    for my $options ('errexit:xtrace', 'errexit:nounset:xtrace') {
        my ($command, $root_env) = agent_command('claude', $PERMISSION);
        allowed(permission_check(command => [$command->[0], '-c', with_shell_options($command->[2], $options)],
            env => { PATH => $path, %$root_env }, input => $input), "permission check with SHELLOPTS=$options");
        allowed(permission_check(command => ['sh', "$PLUGIN{claude}/hooks/flashteams-hook.sh", 'claude', $PERMISSION],
            env => { PATH => $path, SHELLOPTS => $options }, input => $input),
            "permission check, starter run directly, with SHELLOPTS=$options");
        not_allowed(permission_check(command => ['sh', "$PLUGIN{claude}/hooks/flashteams-hook.sh", 'claude', $PERMISSION],
            env => { PATH => $path, SHELLOPTS => $options }, input => bash_input('flashteams tools; id')),
            "permission check refusing, with SHELLOPTS=$options");
        my ($gone, $gone_env) = agent_command('claude', $PERMISSION, "$TMP/deleted-plugin");
        not_allowed(permission_check(command => [$gone->[0], '-c', with_shell_options($gone->[2], $options)],
            env => { PATH => $path, %$gone_env }, input => $input),
            "permission check from a deleted plugin folder with SHELLOPTS=$options");
    }
}

# ---------------------------------------------------------------------------
# Another agent running Claude Code's plugin

# A stand-in for an agent's program: it runs the hook command as its child
# and waits for it, as the agent does, so the hook finds it among its
# parents by its name.
sub as_agent {
    my ($program) = @_;
    my $folder = "$TMP/as-$program";
    make_path($folder);
    my $path = "$folder/$program";
    write_file($path, "#!/usr/bin/perl\nexit(system(\@ARGV) >> 8);\n");
    chmod(0755, $path) or die $!;
    return $path;
}

{
    for my $program (qw(copilot droid agy qwen devin)) {
        my $stand_in = as_agent($program);
        my ($command, $env) = agent_command('claude', 'Stop');
        my $event = hook_event(
            command => [$stand_in, @$command],
            input   => { %CLAUDE_INPUT, hook_event_name => 'Stop' },
            env     => { %PANE, %$env },
            name    => "claude Stop run by $program",
        );
        is($event->{agent}, $program, "Claude Code's hook run by $program: sent under ${program}'s name");
        is($event->{event}, 'stop', "Claude Code's hook run by $program: the event as Claude Code's");

        my ($check, $check_env) = agent_command('claude', $PERMISSION);
        my $run = run_hook(
            command => [$stand_in, @$check],
            input   => bash_input('flashteams tools'),
            env     => { HOME => $ADA, %$check_env },
        );
        is($run->{stdout}, '', "the permission check run by $program: prints nothing, so $program asks as usual");
    }

    # Claude Code itself, by its program's name or as node runs it, is
    # Claude Code.
    for my $program (qw(claude node)) {
        my $stand_in = as_agent($program);
        my ($command, $env) = agent_command('claude', 'Stop');
        my @command = $program eq 'node' ? ($stand_in, as_agent('claude'), @$command) : ($stand_in, @$command);
        my $event = hook_event(
            command => \@command,
            input   => { %CLAUDE_INPUT, hook_event_name => 'Stop' },
            env     => { %PANE, %$env },
            name    => "claude Stop run by $program",
        );
        is($event->{agent}, 'claude', "Claude Code's hook run by $program: sent as Claude Code's");
    }
}

done_testing();
