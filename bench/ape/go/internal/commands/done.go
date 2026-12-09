package commands

import (
	"flag"
	"strings"
)

const doneUsage = `ape done <id> "<summary>" [--code <sha>]`

// Done runs `ape done` with its arguments (after the subcommand name). See SPEC.md.
func Done(env Env, args []string) error {
	fs := flag.NewFlagSet("done", flag.ContinueOnError)
	code := fs.String("code", "", "")
	n, summary, err := numAndText(fs, args, doneUsage, "summary")
	if err != nil {
		return err
	}
	if hasCodeSuffix(summary) {
		return fail(ExitUsage, "summary ends in (code …); done adds it: give the sha as --code <sha>")
	}
	return withLock(env, func() error { return finish(env, "done", n, summary, false, *code) })
}

// numAndText parses `<id> "<text>"` plus fs's flags; text is made one line and must not be empty.
func numAndText(fs *flag.FlagSet, args []string, usage, what string) (int, string, error) {
	pos, err := parseArgs(fs, args, usage)
	if err != nil {
		return 0, "", err
	}
	if len(pos) != 2 {
		return 0, "", usageErr(usage, "want a task ID and a quoted %s, got %d arguments", what, len(pos))
	}
	n, err := parseNum(pos[0])
	if err != nil {
		return 0, "", err
	}
	text := oneLine(pos[1])
	if text == "" {
		return 0, "", usageErr(usage, "empty %s", what)
	}
	return n, text, nil
}

// hasCodeSuffix reports whether s ends in "(code …)", no parenthesis inside: the suffix done appends, which a
// summary ending in one would record twice.
func hasCodeSuffix(s string) bool {
	rest, ok := strings.CutSuffix(s, ")")
	if !ok {
		return false
	}
	i := strings.LastIndexAny(rest, "()")
	return i >= 0 && strings.HasPrefix(rest[i:], "(code ")
}
