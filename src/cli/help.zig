const std = @import("std");

/// Version of the `am` binary. Bump on each release. Surfaced via `am --version`.
pub const AM_VERSION: []const u8 = "0.0.0";

/// Brief `am --help` text: every command in one line each. Points to
/// `am <command> --help` and `-u` for the rest.
pub const HELP_TEXT: []const u8 =
    \\am — entry capture for projects
    \\
    \\Usage: am                              Open the TUI
    \\       am [-cf <path>] <command> ...
    \\
    \\Commands:
    \\  project [<name>]                List or show projects
    \\  project create|delete|restore <name>
    \\                                  Change projects
    \\  entry <gid>[/<path>]            Show entries or parts of them
    \\  entry create -p <project> -t "<title>" -c <chunk>
    \\                                  Create an entry
    \\  entry append|rewrite|combine|delete ...
    \\                                  Change or delete entries
    \\  prefix list|add|remove|reset [-p <project>]
    \\                                  Title prefixes: global, or a project's
    \\  find "<string>"                 Find topics by meaning
    \\  find "<text>" -e                Find entries whose title contains the text
    \\  find correct --id <find> -cn <entry path> [-cn ...]
    \\                                  Save the nodes a find should have returned
    \\  embed [reset]                   Update (or delete) what find searches
    \\  log [-y event|trace|snapshot|find|embed]
    \\                                  Sessions and their records, finds, embed runs
    \\  prune [-n]                      Remove invalid lines from every entry
    \\  upaupa [<key> [on|off]]         Show or change settings
    \\  upaupa config [<path>|--default]
    \\                                  Show the config file, put <path> into vin/
    \\                                  as vin/am.json, or go back to the default
    \\  status                          Install status (runs amconfig)
    \\  uninstall [-a] [-n]             Uninstall (runs amconfig)
    \\
    \\Options:
    \\  -h, --help                      This help; `am <command> --help` for one
    \\  -V, --version                   Print the version
    \\  -u, --upaupa                    The full help page
    \\  -cf, --config <path>            Use this config for this run only (before the command)
    \\  -n, --dry-run                   Check a change and say what it would do
    \\
;

// The full help page, one constant per section. `FULL_HELP_TEXT` joins them;
// `forCommand` prints the sections that cover one command, so the two never
// say different things.

const TITLE =
    \\am — entry capture for projects
    \\
;

const OVERVIEW =
    \\Running bare `am` opens the TUI on a menu of projects: `new` first, then
    \\the projects, most recently modified first. Choosing one opens a menu of
    \\its entries the same way; `new` there opens the title page. Up/Down move,
    \\Enter chooses, Ctrl+G goes back (and quits from the project menu and
    \\from an entry). In the menus, /rename and /delete (and /move, entry
    \\menu) + Enter act on the highlighted line. /find + Enter searches by
    \\meaning (every project from the project menu, that project from an
    \\entry menu): results open read-only, and /correction records which
    \\nodes the search should have found. /corrections + Enter lists the 10
    \\latest finds; Enter on one opens its corrections, to correct it or
    \\change its corrections. On the command line, commands
    \\that work on a project name it; commands on one entry take its gid.
    \\
;

const USAGE =
    \\Usage:
    \\  am                              Open the TUI
    \\  am [-cf <path>] <command> [<subcommand>] [<arguments>] [<options>]
    \\
    \\  Commands: project, entry, prefix, find, embed, log, prune, upaupa,
    \\  status, uninstall; each has a section below. An option is written
    \\  short (-x) or long (--name); one that takes a value is -x <value>,
    \\  --name <value> or --name=<value>. A word after `--` is never an
    \\  option. An unknown command, subcommand or option, a missing value, a
    \\  stray word or an option given twice (only -c, -g of combine and -cn
    \\  repeat) is exit 1. Every command that changes something takes
    \\  -n (--dry-run): every check runs, then it says what it would do and
    \\  changes nothing. Results go to stdout and messages to stderr, so the
    \\  shell sends them to a file or a pipe (> file, 2> file, > file 2>&1, |).
    \\  stdout: data, the one result line of a change (`<object> <done>:
    \\  <subject>`, e.g. `project created: notes (id=3)`) and dry-run lines
    \\  (`dry run: would create project: notes`). stderr: `am: error: ...`,
    \\  `am: warning: ...`, `am: usage: ...`, progress as `am: ...`, g/n
    \\  questions, and for embed, embed reset, find (by meaning) and prune
    \\  `am: == start: <command>` and `am: == done|failed|stopped: <command>`.
    \\
    \\  Every option has one meaning wherever it is used:
    \\    -h  --help            -p  --project         -y  --type
    \\    -V  --version         -t  --title           -s  --session
    \\    -u  --upaupa          -c  --content         -lm --limit
    \\    -cf --config          -g  --gid             -e  --exact
    \\    -n  --dry-run         -l  --path            -b  --body
    \\    -a  --all             -i  --inspect         -cs --case-sensitive
    \\                          -d  --deleted         -dg --diagnostics
    \\                          -cn --correct-nodes       --id (long form only)
    \\
;

const BODY =
    \\BODY (gtext; the same rules the TUI enforces)
    \\  Lines:    name:          a topic (upa)
    \\            [text]         a sentence
    \\            |text|         a connection
    \\  Names may not be blank; a line starting with [ or | is never a topic.
    \\  Levels: one tab (or 8 spaces) per level. Top-level lines are topics;
    \\  under a topic go sentences and connections; under a connection go
    \\  topics; nothing goes under a sentence.
    \\  Canonical form: every write stores tabs for levels, no trailing
    \\  whitespace, no leading/trailing blank lines, no final newline.
    \\  `am entry <gid>` prints that form, so it can be parsed by the same
    \\  rules.
    \\
    \\  Entry path: the gid alone names a whole entry; the gid followed by
    \\  '/' and the chain of lines from the top level down names one line
    \\  (and what is under it). Each step is the line's exact text; write a
    \\  literal '/' as \/ and '\' as \\. Each step must match exactly one line
    \\  under the previous step. Examples:
    \\    g00000012
    \\    g00000012/project ideas:/|related reading|/books:
    \\  `am entry <entry-path>` shows it; `am entry append|rewrite` take the
    \\  gid as -g and the part after the gid's '/' as -l:
    \\    -g g00000012 -l "project ideas:/|related reading|/books:"
    \\
;

const PROJECTS =
    \\PROJECTS
    \\  am project [-i] [-d]            List existing projects. -i (--inspect)
    \\                                  adds each one's id and created time
    \\                                  (ms); -d (--deleted) lists deleted
    \\                                  projects too, marked (with -i: their
    \\                                  deleted time).
    \\  am project <name> [-i]          Show a project: name, id, created time
    \\                                  (ms), its title prefixes, then its
    \\                                  active entries, newest first, one
    \\                                  "gid  title" line each. Exit 2 if it
    \\                                  does not exist. -i adds when each
    \\                                  prefix was added and each entry's
    \\                                  created and updated times.
    \\  am project create <name> [-n]   Create a new project
    \\  am project delete <name> [-n]   Soft-delete a project (cascades to entries)
    \\  am project restore <name> [-n]  Restore the most recently deleted <name>
    \\                                  and the entries its delete removed
    \\
    \\  A name is 1..64 of a-z, 0-9, '_' and '-', and does not start with
    \\  '-'. A deleted project's name can be reused at once. Restoring needs
    \\  the name to be free again (delete the newer project first). A
    \\  project whose name starts with '-' or is a subcommand word (like
    \\  `create`) is shown, deleted or restored with `--` before the name:
    \\    am project delete -- <name>
    \\
;

const ENTRIES =
    \\ENTRIES
    \\  am entry <entry-path> [<entry-path> ...] [-i]
    \\                                  Show entries (any project) or parts of
    \\                                  them. A gid shows the whole entry; a gid
    \\                                  with a path shows that line and what is
    \\                                  under it, moved to the top level (ready
    \\                                  for rewrite). Each view starts with
    \\                                    === title: <title>
    \\                                    === path: <entry path>
    \\                                  then the body; views are separated by a
    \\                                  blank line. -i (--inspect) adds
    \\                                    === project / created / updated /
    \\                                    sessions (TUI sessions that touched it;
    \\                                    see `am log`)
    \\  am entry create -p <project> -t "<title>" -c <chunk> [-c <chunk> ...]
    \\                                  Create an entry in an existing project
    \\                                  (am project create <name>). -p, -t and
    \\                                  -c are all required, in any order. A
    \\                                  chunk is text, @<file> or - (stdin);
    \\                                  chunks are joined with a newline, and
    \\                                  the body must follow BODY (the first
    \\                                  invalid line is reported). The title
    \\                                  must start with one of the project's
    \\                                  prefixes. Prints `entry created: <gid>
    \\                                  (in <project>)`.
    \\  am entry append -g <gid> -c <chunk> [-c <chunk> ...]
    \\                                  Add top-level topics (upas) after the body
    \\  am entry append -g <gid> -l "<path>" -c <chunk> [-c ...]
    \\                                  Add under the line the path names. The
    \\                                  chunk starts with that line, unindented
    \\                                  (restate it or rename it, same kind); the
    \\                                  indented lines after it go after its
    \\                                  existing children, which are kept. For a
    \\                                  [sentence] the chunk is one line that
    \\                                  replaces it.
    \\  am entry rewrite -g <gid> -c <chunk> [-c <chunk> ...]
    \\                                  Replace the whole body (title kept)
    \\  am entry rewrite -g <gid> -l "<path>" -c <chunk> [-c ...]
    \\                                  Replace the line the path names and
    \\                                  everything under it with the chunk
    \\                                  (same chunk shape as append)
    \\                                  The whole new body is validated before
    \\                                  saving. Append and rewrite set the entry's
    \\                                  updated time.
    \\  am entry combine -p <project> -g <gid> [-g <gid> ...] -t "<new-title>"
    \\                                  Merge top-level nodes of one or more entries
    \\                                  (from any project) into a new entry in
    \\                                  <project> with <new-title>, then
    \\                                  soft-delete the sources. The title must
    \\                                  start with one of <project>'s prefixes.
    \\                                  With one -g this renames the entry
    \\                                  (and can move it to another project).
    \\  am entry delete -g <gid>        Soft-delete an entry
    \\
    \\  A gid names one entry in every project, so only create and combine
    \\  take -p. Options: -p/--project, -t/--title, -c/--content, -g/--gid,
    \\  -l/--path. -c may be repeated; -g only for combine. create, append,
    \\  rewrite, combine and delete take -n (--dry-run).
    \\
;

const PREFIXES =
    \\TITLE PREFIXES
    \\  am prefix list [-p <project>] [-i]
    \\                                  Show the global prefixes, or with -p the
    \\                                  project's (defaults marked; -i adds when
    \\                                  each was added).
    \\  am prefix add "<phrase>" [-p <project>] [-n]
    \\                                  Add a prefix
    \\  am prefix remove "<phrase>" [-p <project>] [-n]
    \\                                  Remove a prefix
    \\  am prefix reset [-p <project>] [-n]
    \\                                  Global: back to the list built into am.
    \\                                  With -p: the project's list becomes the
    \\                                  global prefixes again
    \\
    \\  An entry's title must start with one of its project's prefixes. The
    \\  global prefixes (project.default_prefixes in the config file in
    \\  force; see CONFIGURATION) are what a
    \\  new project starts with; changing them does not change existing
    \\  projects. The global list cannot be emptied.
    \\
;

const LOG =
    \\LOG (what happened, read-only)
    \\  am log [-lm <n>]                The latest TUI sessions (10 unless
    \\                                  -lm), newest first: id, start, end
    \\                                  (open: still running), size, and how
    \\                                  many events, trace and snapshot records
    \\  am log -y event [-s <id>]       A session's semantic events (log_event)
    \\  am log -y trace [-s <id>]       A session's screen output and key input
    \\                                  records (log_trace); the viewer replays
    \\                                  them
    \\  am log -y snapshot [-s <id>]    A session's stored screen copies
    \\                                  (log_snapshot, off by default)
    \\  am log -y find [-lm <n>]        The latest finds (10 unless -lm):
    \\                                  id, time, project, status, results,
    \\                                  corrected, string, error
    \\  am log -y embed [-lm <n>]       The latest embed runs (10 unless -lm):
    \\                                  id, time, what started it (embed,
    \\                                  find <id> or reset), project, status,
    \\                                  totals, error
    \\  am log [-y <type>] --id <id>    One of them in full, by the id the
    \\                                  list shows: without -y a session; with
    \\                                  -y event, snapshot, find or embed that
    \\                                  record (a find with every result, its
    \\                                  scores and its corrections; an embed run
    \\                                  with each project it changed and every
    \\                                  topic it embedded or removed); with -y trace
    \\                                  --id screen:<id> or key:<id>, its bytes
    \\                                  written escaped. Exit 2 if there is none
    \\
    \\  -y is --type, -s is --session, -lm is --limit; --id has no short
    \\  form. Without -s, the latest session that is not still running.
    \\  --id goes without -s and -lm.
    \\  Times are Unix milliseconds.
    \\
;

const FLOW =
    \\EMBED AND FIND (by meaning, or by exact text)
    \\  am embed [-p <project>] [-n]
    \\                                  Update the stored embeddings. Every topic
    \\                                  (upa) of an entry, at any depth, is
    \\                                  embedded on its own: each one that is new
    \\                                  or changed is embedded, those of deleted
    \\                                  topics and entries are dropped. Without
    \\                                  -p, every project. A stopped run
    \\                                  keeps what it did and continues next time.
    \\                                  Prints `embed: <id>` (`am log -y embed
    \\                                  --id <id>` shows the run), the totals,
    \\                                  then one line per project it changed:
    \\                                  embedded, removed, truncated. -n prints
    \\                                  how many entries are new or changed
    \\                                  since the last embed.
    \\  am embed reset [-n]
    \\                                  Delete every stored embedding, of every
    \\                                  project; entries are not changed. Always
    \\                                  asks first (g/n) and goes on only on g.
    \\                                  -n prints how many would be deleted.
    \\                                  Every embed run (these two and the embed
    \\                                  a find does first) is recorded in am.db.
    \\  am find "<string>" [-p <project>] [-dg <file>] [-n]
    \\                                  Print `find: <id>` (the id it is
    \\                                  recorded under; `am log -y find --id
    \\                                  <id>` shows it), then the 7 topics that best
    \\                                  match the string, best first: project,
    \\                                  entry path
    \\                                  (the gid, then the topic's path;
    \\                                  `am entry` takes it), entry title. The
    \\                                  embedder takes the 43 nearest topics,
    \\                                  the reranker scores them, and the order
    \\                                  is by reranker score plus 30 times the
    \\                                  similarity plus what corrections add.
    \\                                  Entries new or changed since the last
    \\                                  embed are embedded first. Every find is
    \\                                  recorded in am.db with its results.
    \\                                  Corrections confirmed in the TUI are
    \\                                  learned by the next find and change the
    \\                                  scores of later finds for similar
    \\                                  strings (`am find --help` says how).
    \\                                  -dg <file> (--diagnostics) also writes to
    \\                                  <file> every score: the results, each
    \\                                  with its embedder rank and similarity,
    \\                                  reranker score, what corrections add
    \\                                  and final score; the settings and times
    \\                                  of the run; a table of the topics sent
    \\                                  to the reranker with each step of their
    \\                                  final score; and what each correction
    \\                                  did (the search is the same).
    \\                                  -n (--dry-run) says how many entries
    \\                                  would be embedded first, and searches,
    \\                                  records and writes nothing.
    \\  am find "<text>" -e [-p <project>] [-b] [-cs]
    \\                                  -e (--exact): entries whose title
    \\                                  contains the text, newest first:
    \\                                  project, gid, title. -b (--body) looks
    \\                                  in the body too. Case-insensitive
    \\                                  (ASCII letters) unless -cs
    \\                                  (--case-sensitive). No model: nothing is
    \\                                  embedded or recorded, and the model
    \\                                  policy does not apply.
    \\  am find correct --id <find id> -cn <entry path> [-cn <entry path> ...] [-n]
    \\                                  Save the nodes find <find id> should
    \\                                  have returned, as `/correction` and
    \\                                  `/confirm` in the TUI do; the next find
    \\                                  learns from them. --id is the id `am
    \\                                  find` printed (`am log -y find` lists
    \\                                  them). Each -cn (--correct-nodes) is one
    \\                                  entry path, <gid>/<path>; its node is the
    \\                                  topic the line belongs to: one the find
    \\                                  returned as it was found, any other as
    \\                                  it is now (as in the TUI). ::np collects
    \\                                  paths in the nodepad.
    \\                                  The find must have finished; a node is
    \\                                  listed once. A find corrected before
    \\                                  gets these nodes instead, learned
    \\                                  again by the next find.
    \\  Without -p, every project; an unknown project is exit 2. A string
    \\  that starts with '-', or the word `correct`, goes after `--`:
    \\  am find -- "-x", am find -- correct.
    \\  am embed --help, am find --help  The same, with settings and exit codes
    \\
;

const CONFIGURATION =
    \\CONFIGURATION
    \\  The config file in force is applied over the built-in defaults: a
    \\  -cf <path> file (this run only), otherwise vin/am.json beside am when
    \\  there is one, otherwise the default: the shipped am.default.json, which
    \\  am never writes. Settings changes below change only that value, in
    \\  the -cf file, otherwise in vin/am.json; while there is none, the
    \\  default is copied to vin/am.json and the value changed there, in
    \\  force from then on. Every switch of the file in force is printed
    \\  (-n: what would switch).
    \\
    \\  am upaupa                       Show all config values
    \\  am upaupa config [<path> | --default] [-n]
    \\                                  Without <path>, show the file in force.
    \\                                  With <path>, validate the file and put a
    \\                                  copy of it into vin/ as vin/am.json: the
    \\                                  config from the next run on. A relative
    \\                                  <path> is taken from the current folder.
    \\                                  Relative paths in the file are read from
    \\                                  the am folder once copied; each is
    \\                                  warned about.
    \\                                  --default removes vin/am.json, so the
    \\                                  default is in force again. There is no
    \\                                  backup: replacing or removing an
    \\                                  existing vin/am.json asks first (g/n),
    \\                                  and only g goes on
    \\  am upaupa validate              Validate the effective configuration
    \\  am upaupa policy.model_enabled  Print the effective boolean model policy
    \\  am upaupa <key>                 Show a single config value
    \\  am upaupa <key> on|off [-n]     Set a config value
    \\  am upaupa nodepad [<file> [-n]] Show or set the nodepad file (paths.nodepad),
    \\                                  which ::np in the editor adds the cursor's
    \\                                  node path to (<gid>/<path>, as -cn takes
    \\                                  it). Kept absolute: a relative <file> is
    \\                                  taken from the current folder. "" unsets
    \\                                  it; unset, ::np does nothing
    \\
    \\  Config keys:
    \\    log_event     Event logging (semantic events to events table)
    \\    log_trace     Trace logging (raw ANSI + key bytes)
    \\    log_snapshot  Snapshot logging (cell-grid snapshots; off by
    \\                  default, the trace already rebuilds the screen)
    \\
;

const MAINTENANCE =
    \\INSTALL / MAINTENANCE
    \\  am prune [-n]                   Remove invalid body lines from every
    \\                                  active entry (repeating until none are
    \\                                  left) and store canonical form; entries
    \\                                  and their updated times are kept.
    \\                                  -n (--dry-run) lists the changes only.
    \\  am status                       Show am install status (runs the
    \\                                  amconfig beside am: amconfig status)
    \\  am uninstall [-a] [-n]          Uninstall am (runs amconfig
    \\                                  uninstall beside am): -a (--all) also wipes
    \\                                  vin/, after asking (g/n; any answer but
    \\                                  g keeps it, exit 1); -n
    \\                                  (--dry-run) says what it would remove
    \\                                  and removes nothing
    \\
;

const GLOBAL_FLAGS =
    \\GLOBAL OPTIONS
    \\  -h, --help                      Brief help. After a command, that
    \\                                  command's help only; nothing is read or
    \\                                  changed
    \\  -V, --version                   Print the version
    \\  -u, --upaupa                    This full help page
    \\  -cf, --config <path>            Use this config file for this run only
    \\                                  (nothing is copied); put before the
    \\                                  command. The path, and relative paths in
    \\                                  the file, are taken from the current
    \\                                  folder. A settings change in the run
    \\                                  changes only that value in this file;
    \\                                  the default and vin/am.json are not
    \\                                  touched.
    \\
;

const MODEL_POLICY =
    \\MODEL POLICY
    \\  policy.flow_enabled and policy.model_enabled (in the config) switch
    \\  `am embed` and `am find` (by meaning) off. Neither affects
    \\  `am find -e`, entry commands or the TUI.
    \\
;

const EXIT_CODES =
    \\EXIT CODES
    \\  0   success
    \\  1   usage or validation error (unknown command or option, bad name,
    \\      prefix violation, reserved name, ...)
    \\  2   not found (unknown project, gid, path step or session)
    \\  3   data error (DB corruption, DB unreachable, file not writable, ...)
    \\  4   embed/find: the model is switched off or its package cannot be used
    \\  5   embed/find: policy.flow_enabled is off
    \\  130 embed/find: stopped by a signal (what was embedded is kept)
    \\
;

/// Full `am -u` help text: every section, with a blank line between.
pub const FULL_HELP_TEXT: []const u8 = TITLE ++ "\n" ++ OVERVIEW ++ "\n" ++ USAGE ++ "\n" ++ BODY ++ "\n" ++
    PROJECTS ++ "\n" ++ ENTRIES ++ "\n" ++ PREFIXES ++ "\n" ++ FLOW ++ "\n" ++ LOG ++ "\n" ++
    CONFIGURATION ++ "\n" ++ MAINTENANCE ++ "\n" ++ GLOBAL_FLAGS ++ "\n" ++ MODEL_POLICY ++ "\n" ++ EXIT_CODES;

const SEE_FULL = "\nUse `am -u` for the full help page.\n";

const PROJECTS_HELP: []const u8 = PROJECTS ++ SEE_FULL;
const ENTRIES_HELP: []const u8 = ENTRIES ++ "\n" ++ BODY ++ SEE_FULL;
const PREFIXES_HELP: []const u8 = PREFIXES ++ SEE_FULL;
const LOG_HELP: []const u8 = LOG ++ SEE_FULL;
const CONFIGURATION_HELP: []const u8 = CONFIGURATION ++ "\n" ++ MODEL_POLICY ++ SEE_FULL;
const MAINTENANCE_HELP: []const u8 = MAINTENANCE ++ SEE_FULL;

fn isOneOf(word: []const u8, words: []const []const u8) bool {
    for (words) |w| {
        if (std.mem.eql(u8, word, w)) return true;
    }
    return false;
}

/// Help for one command: the sections of the full page that cover it;
/// null when `command` (the first word after `am`) is not a command, which
/// is then an unknown command like any other. `am embed` and `am find` are
/// not handled here: they print their own help.
pub fn forCommand(command: []const u8) ?[]const u8 {
    if (isOneOf(command, &.{"project"})) return PROJECTS_HELP;
    if (isOneOf(command, &.{"entry"})) return ENTRIES_HELP;
    if (isOneOf(command, &.{"prefix"})) return PREFIXES_HELP;
    if (isOneOf(command, &.{"log"})) return LOG_HELP;
    if (isOneOf(command, &.{"upaupa"})) return CONFIGURATION_HELP;
    if (isOneOf(command, &.{ "prune", "status", "uninstall" })) return MAINTENANCE_HELP;
    return null;
}

// ============================================================================
// Tests
// ============================================================================

const testing = std.testing;

fn has(text: []const u8, part: []const u8) bool {
    return std.mem.indexOf(u8, text, part) != null;
}

test "the full page holds every section once, in order" {
    const headings = [_][]const u8{
        "am — entry capture for projects\n\nRunning bare `am`",
        "\n\nUsage:\n",
        "\n\nBODY (gtext",
        "\n\nPROJECTS\n",
        "\n\nENTRIES\n",
        "\n\nTITLE PREFIXES\n",
        "\n\nEMBED AND FIND",
        "\n\nLOG (",
        "\n\nCONFIGURATION\n",
        "\n\nINSTALL / MAINTENANCE\n",
        "\n\nGLOBAL OPTIONS\n",
        "\n\nMODEL POLICY\n",
        "\n\nEXIT CODES\n",
    };
    var from: usize = 0;
    for (headings) |heading| {
        const at = std.mem.indexOfPos(u8, FULL_HELP_TEXT, from, heading) orelse return error.SectionMissing;
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, FULL_HELP_TEXT, heading));
        from = at + heading.len;
    }
    try testing.expect(std.mem.endsWith(u8, FULL_HELP_TEXT, "(what was embedded is kept)\n"));
    try testing.expect(!has(FULL_HELP_TEXT, "\n\n\n"));
}

test "each command gets the section that documents it" {
    try testing.expect(has(forCommand("project").?, "am project restore <name> [-n]"));
    try testing.expect(has(forCommand("project").?, "am project create <name> [-n]"));
    try testing.expect(has(forCommand("project").?, "active entries, newest first"));
    try testing.expect(has(forCommand("project").?, "am project [-i] [-d]"));
    try testing.expect(has(forCommand("entry").?, "am entry create -p <project> -t"));
    try testing.expect(has(forCommand("entry").?, "am entry append -g <gid> -l"));
    try testing.expect(has(forCommand("entry").?, "am entry combine -p <project> -g"));
    try testing.expect(has(forCommand("entry").?, "am entry delete -g <gid>"));
    try testing.expect(has(forCommand("entry").?, "Entry path:"));
    try testing.expect(has(forCommand("entry").?, "[<entry-path> ...] [-i]"));
    try testing.expect(has(forCommand("prefix").?, "am prefix reset [-p <project>] [-n]"));
    try testing.expect(has(forCommand("prefix").?, "am prefix add \"<phrase>\" [-p <project>] [-n]"));
    try testing.expect(has(forCommand("prefix").?, "am prefix list [-p <project>] [-i]"));
    try testing.expect(has(forCommand("log").?, "am log -y find [-lm <n>]"));
    try testing.expect(has(forCommand("log").?, "am log [-y <type>] --id <id>"));
    try testing.expect(has(FULL_HELP_TEXT, "am find \"<string>\" [-p <project>] [-dg <file>] [-n]"));
    try testing.expect(has(forCommand("upaupa").?, "am upaupa validate"));
    try testing.expect(has(forCommand("upaupa").?, "am upaupa <key> on|off [-n]"));
    try testing.expect(has(forCommand("upaupa").?, "am upaupa nodepad [<file> [-n]]"));
    try testing.expect(has(forCommand("prune").?, "am prune [-n]"));
    try testing.expect(has(forCommand("status").?, "am status"));
    try testing.expect(has(forCommand("uninstall").?, "am uninstall [-a] [-n]"));
    try testing.expect(has(FULL_HELP_TEXT, "am find \"<text>\" -e [-p <project>] [-b] [-cs]"));
    try testing.expect(has(FULL_HELP_TEXT, "am embed reset [-n]"));
    try testing.expect(has(FULL_HELP_TEXT, "am find correct --id <find id> -cn <entry path> [-cn <entry path> ...] [-n]"));

    // Any other word is no command: no help, so it is refused like any other.
    try testing.expect(forCommand("notes") == null);
    try testing.expect(forCommand("-p") == null);

    // Every one of them points to the full page and is part of it.
    for ([_][]const u8{ "project", "entry", "prefix", "log", "upaupa", "prune" }) |command| {
        const text = forCommand(command).?;
        try testing.expect(std.mem.endsWith(u8, text, SEE_FULL));
        const first_line = text[0..std.mem.indexOfScalar(u8, text, '\n').?];
        try testing.expect(has(FULL_HELP_TEXT, first_line));
    }
}

test "the brief help names every command" {
    for ([_][]const u8{ "project", "entry", "prefix", "find", "embed", "log", "prune", "upaupa", "status", "uninstall" }) |command| {
        const line = try std.fmt.allocPrint(testing.allocator, "\n  {s}", .{command});
        defer testing.allocator.free(line);
        try testing.expect(has(HELP_TEXT, line));
    }
}
