#!/usr/bin/env python3
"""Decide whether a codeql manual build command builds anything.

Bounded heuristic, not a shell interpreter. It rejects a command
only when every segment recognizably builds nothing: empty or
comment-only input, common no-op, print, shell-state, wait, and
exit commands, literal assignments, the common wrappers named in
WRAPPERS and SHELLS below (env, timeout, bash -c, eval, and their
kin), a shell fed a literal no-op through a heredoc, herestring,
pipe, or process substitution, and simple conditionals, loops,
case branches, and function definitions whose taken path is
known. Malformed input, a trailing redirection, and nesting or
expansion past the caps below fail closed with a named error.

Everything else counts as building: an unrecognized command, an
unlisted tool subcommand or wrapper, a name that does not resolve
from a literal assignment in the command, and non-trivial
interpreter code all pass. Review owns those shapes; the tables
here do not grow to chase adversarial spellings.

Exit 0 when the command builds, 1 when it recognizably does not,
2 when it is malformed or past a cap.
"""

import fnmatch
import os
import shlex
import re
import sys

MAX_LENGTH = 100000
MAX_TOKENS = 10000
MAX_DEPTH = 32
MAX_BRACE_GROUPS = 6

NAME = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")
ASSIGN = re.compile(
    r"^([A-Za-z_][A-Za-z0-9_]*)(?:\[([^\]]*)\])?(\+)?=(.*)$",
    re.S,
)
SPECIAL_NAME = re.compile(
    r"^\$(?:\$|!|#|\?|-|0|RANDOM|LINENO|SECONDS|PPID|UID|EUID|"
    r"BASH_VERSION|BASHPID|FUNCNAME|PIPESTATUS|HOSTNAME|OSTYPE|"
    r"MACHTYPE|BASH|SHELLOPTS|BASHOPTS)$"
)
SYSTEM_DIRS = ("/bin/", "/usr/bin/", "/sbin/", "/usr/sbin/")
SHELLS = {"bash", "sh", "dash", "zsh", "ksh", "ash"}
BUILTINS = {
    ":", "true", "false", "echo", "printf", "pwd", "cd", "export",
    "readonly", "declare", "typeset", "local", "alias", "unalias",
    "set", "unset", "shift", "umask", "read", "mapfile",
    "readarray", "wait", "jobs", "fg", "bg", "kill", "hash",
    "type", "help", "history", "test", "[", "let", "exit",
    "return", "break", "continue", "eval", "exec", "command",
    "builtin", "source", ".", "trap", "getopts", "pushd", "popd",
    "dirs", "times", "ulimit", "enable", "compgen", "complete",
}
# Commands that only print, set shell state, wait, or exit, plus
# the common read-only inspection commands a placeholder build
# command is spelled with. Status is known-true unless noted in
# the evaluation below.
NO_OP = BUILTINS | {
    "cat", "head", "tail", "ls", "grep", "egrep", "fgrep", "find",
    "jq", "wc", "sleep", "whoami", "hostname", "uname", "date",
    "printenv", "basename", "dirname", "realpath", "readlink",
    "which", "seq", "expr", "stat", "file", "du", "df", "ps",
}
UNKNOWN_STATUS = {
    "cat", "head", "tail", "ls", "grep", "egrep", "fgrep", "find",
    "jq", "wc", "stat", "file", "du", "df", "ps", "kill", "wait",
    "jobs", "fg", "bg", "read", "getopts", "type", "hash",
}
# No-op commands whose stdout is known empty. Other no-op
# commands print a value the check does not know: uname, pwd,
# date, and their kin resolve to an unknown value, so a branch
# on their output can run.
SILENT = {
    ":", "true", "false", "cd", "export", "readonly", "unset",
    "shift", "read", "mapfile", "readarray", "wait", "fg", "bg",
    "kill", "test", "[", "let", "exit", "return", "break",
    "continue", "getopts", "sleep",
}
# Reserved words in command position are a syntax error, not an
# unrecognized command.
RESERVED = {
    "done", "fi", "esac", "then", "else", "do", "elif", "}",
    "in", "]]", "[[",
}
GIT_NO_OP = {
    "status", "log", "diff", "show", "rev-parse", "branch",
    "remote", "describe", "ls-files", "cat-file",
}
WRAPPERS = {
    "env", "command", "builtin", "exec", "eval", "timeout",
    "nice", "nohup", "stdbuf", "sudo", "doas", "xargs",
    "xvfb-run", "nsenter", "unshare", "docker", "podman", "uv",
}

# env long options, for the unique-prefix spellings getopt_long
# accepts; classify_env gives split-string, unset, and chdir
# their values and treats the rest as flags.
ENV_LONG_OPTIONS = (
    "ignore-environment", "null", "unset", "chdir",
    "split-string", "block-signal", "default-signal",
    "ignore-signal", "list-signal-handling", "debug", "help",
    "version",
)

# Generic wrappers: name -> (options taking a value, options
# taking an optional value, words skipped before the command,
# status when no command follows). An optional-value option
# never consumes the next word: its value is attached or given
# with = only, so nsenter -m make and unshare --mount-proc make
# run make. env, command, builtin, exec, eval, docker, and uv
# have their own shapes below.
GENERIC_WRAPPERS = {
    "timeout": ({"k", "kill-after", "s", "signal"}, set(), 1,
                None),
    "nice": ({"n"}, set(), 0, True),
    "nohup": (set(), set(), 0, None),
    "stdbuf": ({"i", "o", "e"}, set(), 0, None),
    "sudo": ({"u", "user", "g", "group", "h", "host", "p",
              "prompt", "C", "close-from", "T",
              "command-timeout", "D", "chdir", "R", "chroot"},
             set(), 0, None),
    "doas": ({"u", "C"}, set(), 0, None),
    "xargs": ({"I", "L", "n", "P", "s", "d", "E", "a", "J",
               "replace", "max-lines", "max-args", "max-procs",
               "max-chars", "delimiter", "eof", "arg-file"},
              set(), 0, True),  # bare xargs runs echo
    "xvfb-run": ({"s", "server-args", "n", "server-num", "f",
                  "auth-file", "e", "error-file", "w", "wait"},
                 set(), 0, None),
    "nsenter": ({"t", "target", "S", "setuid", "G", "setgid"},
                {"m", "u", "i", "n", "p", "U", "C", "r", "w",
                 "mount", "uts", "ipc", "net", "pid", "user",
                 "cgroup", "mount-proc", "preserve-credentials"},
                0, None),
    "unshare": ({"S", "setuid", "G", "setgid", "map-user",
                 "map-group", "map-users", "map-groups",
                 "propagation", "R", "root", "wd"},
                {"m", "u", "i", "n", "p", "U", "C", "r", "w",
                 "mount", "uts", "ipc", "net", "pid", "user",
                 "cgroup", "mount-proc", "kill-child",
                 "map-root-user", "fork", "time"},
                0, None),
}


class CheckError(Exception):
    pass


class Token:
    __slots__ = ("kind", "value", "body")

    def __init__(self, kind, value, body=None):
        self.kind = kind  # word, op, redir, newline
        self.value = value
        self.body = body  # heredoc body for a << redir

    def __repr__(self):
        return f"Token({self.kind}, {self.value!r})"


class Lexer:
    def __init__(self, text):
        if len(text) > MAX_LENGTH:
            raise CheckError("build command is too long")
        self.text = text
        self.pos = 0
        self.tokens = []
        self.heredocs = []  # (delimiter, strip_tabs, token)

    def error(self, message):
        raise CheckError(message)

    def peek(self, offset=0):
        index = self.pos + offset
        return self.text[index] if index < len(self.text) else ""

    def run(self):
        while self.pos < len(self.text):
            char = self.peek()
            if char in " \t\r":
                self.pos += 1
            elif char == "\\" and self.peek(1) == "\n":
                self.pos += 2
            elif char == "#":
                while self.peek() not in ("", "\n"):
                    self.pos += 1
            elif char == "\n":
                self.pos += 1
                self.tokens.append(Token("newline", "\n"))
                self.read_heredoc_bodies()
            elif self.text.startswith("((", self.pos):
                self.read_word()
            elif self.text.startswith(("<(", ">("), self.pos):
                # A standalone process substitution is a word:
                # bash <(cmd), done < <(cmd), make > >(cmd).
                self.read_word()
            elif char in ";|&()<>":
                self.read_operator()
            else:
                self.read_word()
            if len(self.tokens) > MAX_TOKENS:
                self.error("build command has too many words")
        if self.heredocs:
            self.read_heredoc_bodies()
        return self.tokens

    def read_heredoc_bodies(self):
        pending, self.heredocs = self.heredocs, []
        for delimiter, strip_tabs, token in pending:
            lines = []
            while True:
                end = self.text.find("\n", self.pos)
                if end == -1:
                    line = self.text[self.pos:]
                    self.pos = len(self.text)
                else:
                    line = self.text[self.pos:end]
                    self.pos = end + 1
                check = line.lstrip("\t") if strip_tabs else line
                if check == delimiter:
                    break
                if end == -1:
                    self.error(f"unterminated heredoc: {delimiter}")
                lines.append(
                    line.lstrip("\t") if strip_tabs else line)
            token.body = "".join(line + "\n" for line in lines)

    def read_operator(self):
        text, pos = self.text, self.pos
        for op in (
            "<<<", "<<-", ";;&", ";&", ";;", "&&", "||", "|&",
            ">>", ">|", ">&", "<&", "<>", "&>>", "&>", "<<",
        ):
            if text.startswith(op, pos):
                self.pos += len(op)
                if op in ("<<", "<<-"):
                    self.read_heredoc(op)
                elif op in (">>", ">|", ">&", "<&", "<>", "&>>",
                            "&>", "<<<"):
                    self.read_redir_target(op)
                else:
                    self.tokens.append(Token("op", op))
                return
        char = text[pos]
        self.pos += 1
        if char in "<>":
            self.read_redir_target(char)
        else:
            self.tokens.append(Token("op", char))

    def read_redir_target(self, op):
        # >&1 and <&- carry their target; any other target is
        # the next word, which the parser requires to exist.
        token = Token("redir", op)
        self.tokens.append(token)
        if op in (">&", "<&"):
            match = re.match(r"[0-9]+|-", self.text[self.pos:])
            if match:
                token.body = match.group(0)
                self.pos += match.end()

    def read_heredoc(self, op):
        while self.peek() and self.peek() in " \t":
            self.pos += 1
        if self.peek() in ("", "\n", ";", "&", "|", "(", ")",
                           "<", ">"):
            self.error("redirection with no target")
        self.read_word()
        raw = self.tokens.pop().value
        delimiter = raw.replace("'", "").replace('"', "")
        delimiter = delimiter.replace("\\", "")
        token = Token("redir", op)
        self.tokens.append(token)
        self.heredocs.append((delimiter, op == "<<-", token))

    def read_word(self):
        start = self.pos
        text = self.text
        # [[ ... ]] and (( ... )) are single words here.
        if text.startswith("[[", start) and self.peek(2) in (" ", "\t"):
            end = text.find("]]", start + 2)
            if end == -1:
                self.error("unterminated [[ ... ]]")
            self.pos = end + 2
            self.tokens.append(Token("word", text[start:self.pos]))
            return
        if text.startswith("((", start):
            self.scan_balanced("((", "))")
            self.tokens.append(Token("word", text[start:self.pos]))
            return
        while self.pos < len(text):
            char = text[self.pos]
            if char == "\\":
                if self.pos + 1 >= len(text):
                    self.error("trailing backslash")
                self.pos += 2
            elif char == "'":
                end = text.find("'", self.pos + 1)
                if end == -1:
                    self.error("unterminated single quote")
                self.pos = end + 1
            elif char == '"':
                self.scan_double_quote()
            elif char == "`":
                end = text.find("`", self.pos + 1)
                if end == -1:
                    self.error("unterminated backquote")
                self.pos = end + 1
            elif char == "$" and self.peek(1) == "(":
                if self.peek(2) == "(":
                    self.scan_balanced("$((", "))")
                else:
                    self.scan_balanced("$(", ")")
            elif char == "$" and self.peek(1) == "{":
                self.scan_balanced("${", "}")
            elif char in "<>" and self.peek(1) == "(":
                self.scan_balanced(char + "(", ")")
            elif char in " \t\r\n;|&()<>":
                break
            else:
                self.pos += 1
        word = text[start:self.pos]
        if not word:
            self.error(f"unexpected character: {self.peek()!r}")
        # An array assignment a=(...) keeps its parentheses.
        if word.endswith("=") and self.peek() == "(" and \
                ASSIGN.match(word + "x"):
            self.scan_balanced("(", ")")
            word = text[start:self.pos]
        # A digit fd prefix belongs to the redirection: 2>file.
        if word.isdigit() and self.peek() in ("<", ">"):
            self.read_operator()
            return
        if word.count("{") > MAX_BRACE_GROUPS:
            self.error("too many brace expansions in one word")
        self.tokens.append(Token("word", word))

    def scan_double_quote(self):
        self.pos += 1
        while self.pos < len(self.text):
            char = self.peek()
            if char == "\\":
                self.pos += 2
            elif char == '"':
                self.pos += 1
                return
            elif char == "`":
                end = self.text.find("`", self.pos + 1)
                if end == -1:
                    self.error("unterminated backquote")
                self.pos = end + 1
            elif char == "$" and self.peek(1) == "(":
                if self.peek(2) == "(":
                    self.scan_balanced("$((", "))")
                else:
                    self.scan_balanced("$(", ")")
            elif char == "$" and self.peek(1) == "{":
                self.scan_balanced("${", "}")
            else:
                self.pos += 1
        self.error("unterminated double quote")

    def scan_balanced(self, opener, closer):
        # Consume opener ... closer, honouring quotes and nested
        # substitutions, with a hard nesting cap.
        depth = 0
        text = self.text
        while self.pos < len(text):
            if opener != "(" and text.startswith(opener, self.pos):
                depth += 1
                if depth > MAX_DEPTH:
                    self.error("nesting is too deep")
                self.pos += len(opener)
            elif opener == "(" and text[self.pos] == "(":
                depth += 1
                if depth > MAX_DEPTH:
                    self.error("nesting is too deep")
                self.pos += 1
            elif closer != ")" and depth == 1 and \
                    text.startswith(closer, self.pos):
                self.pos += len(closer)
                return
            elif closer == ")" and text[self.pos] == ")":
                depth -= 1
                self.pos += 1
                if depth == 0:
                    return
            elif text[self.pos] == "'":
                end = text.find("'", self.pos + 1)
                if end == -1:
                    self.error("unterminated single quote")
                self.pos = end + 1
            elif text[self.pos] == '"':
                self.scan_double_quote()
            elif text[self.pos] == "\\":
                self.pos += 2
            elif text[self.pos] == "$" and self.peek(1) == "(":
                if self.peek(2) == "(":
                    self.scan_balanced("$((", "))")
                else:
                    self.scan_balanced("$(", ")")
            elif text[self.pos] == "$" and self.peek(1) == "{":
                self.scan_balanced("${", "}")
            elif text[self.pos] in "<>" and self.peek(1) == "(":
                self.scan_balanced(self.peek() + "(", ")")
            else:
                self.pos += 1
        self.error(f"unterminated {opener} ... {closer}")


class Result:
    __slots__ = ("builds", "status", "output", "bare_shell",
                 "exempt")

    def __init__(self, builds=False, status=None, output=None,
                 bare_shell=False, exempt=False):
        self.builds = builds
        self.status = status  # True, False, or None (unknown)
        self.output = output  # literal stdout, when known
        self.bare_shell = bare_shell
        # A short-circuited && or || list does not trigger
        # errexit, whatever its status.
        self.exempt = exempt


class Checker:
    def __init__(self):
        self.env = {}        # name -> literal value or None
        self.arrays = {}     # name -> list of literal or None
        self.functions = {}  # name -> token slice
        self.aliases = set()
        self.positional = None  # None: unknown
        self.errexit = False
        self.dead = 0        # >0: parse only, nothing runs
        self.depth = 0
        self.exited = False
        self.last_read_names = None

    # -- token stream helpers ------------------------------------
    def peek(self, tokens, index):
        return tokens[index] if index < len(tokens) else None

    def at_stop(self, tokens, index, stop_words, stop_ops):
        token = self.peek(tokens, index)
        if token is None:
            return True
        if token.kind == "word" and token.value in stop_words:
            return True
        return token.kind == "op" and token.value in stop_ops

    def skip_separators(self, tokens, index):
        while index < len(tokens) and (
            tokens[index].kind == "newline"
            or (tokens[index].kind == "op"
                and tokens[index].value in (";", "&"))
        ):
            index += 1
        return index

    def expect_word(self, tokens, index, word):
        token = self.peek(tokens, index)
        if token is None or token.kind != "word" \
                or token.value != word:
            raise CheckError(f"expected {word}")
        return index + 1

    # -- grammar --------------------------------------------------
    def parse_list(self, tokens, index, stop_words=(),
                   stop_ops=()):
        builds = False
        status = True
        output = None
        dead_rest = False
        index = self.skip_separators(tokens, index)
        while not self.at_stop(tokens, index, stop_words,
                               stop_ops):
            token = tokens[index]
            if token.kind == "op" and token.value in (
                    "&&", "||", "|", ";;", ";&", ";;&", ")"):
                raise CheckError(f"unexpected {token.value}")
            if dead_rest:
                self.dead += 1
            try:
                result, index = self.parse_and_or(tokens, index)
            finally:
                if dead_rest:
                    self.dead -= 1
            if not dead_rest:
                builds = builds or result.builds
                status = result.status
                output = result.output
                if self.errexit and status is False \
                        and not result.exempt:
                    dead_rest = True
                if self.exited:
                    dead_rest = True
                    self.exited = False
            # One separator, then the next command. A second &
            # or ; with no command between is malformed; blank
            # lines are not.
            separator = self.peek(tokens, index)
            if separator is not None and separator.kind == "op" \
                    and separator.value in (";", "&"):
                index += 1
                following = self.peek(tokens, index)
                if following is not None \
                        and following.kind == "op" \
                        and following.value in (";", "&", "&&",
                                                "||", "|"):
                    raise CheckError(
                        f"unexpected {following.value}")
            elif separator is not None \
                    and separator.kind != "newline" \
                    and not self.at_stop(tokens, index,
                                         stop_words, stop_ops):
                # Two commands with no separator between them,
                # as in true (make), are malformed.
                raise CheckError(
                    f"unexpected {separator.value}")
            index = self.skip_separators(tokens, index)
        return Result(builds, status, output), index

    def parse_and_or(self, tokens, index):
        result, index = self.parse_pipeline(tokens, index)
        while True:
            token = self.peek(tokens, index)
            if token is None or token.kind != "op" \
                    or token.value not in ("&&", "||"):
                return result, index
            index += 1
            index = self.skip_separators(tokens, index)
            if self.at_stop(tokens, index, (), ()):
                raise CheckError(
                    f"{token.value} with no command after it")
            reachable = not (
                (token.value == "&&" and result.status is False)
                or (token.value == "||" and result.status is True)
            )
            if not reachable:
                self.dead += 1
            try:
                following, index = self.parse_pipeline(tokens, index)
            finally:
                if not reachable:
                    self.dead -= 1
            if reachable:
                result = Result(
                    result.builds or following.builds,
                    following.status, following.output)
            else:
                result = Result(result.builds, result.status,
                                result.output, exempt=True)

    def parse_pipeline(self, tokens, index):
        result, index = self.parse_command(tokens, index)
        while True:
            token = self.peek(tokens, index)
            if token is None or token.kind != "op" \
                    or token.value not in ("|", "|&"):
                return result, index
            index += 1
            index = self.skip_separators(tokens, index)
            if self.at_stop(tokens, index, (), ()):
                raise CheckError("pipe with no command after it")
            following, index = self.parse_command(tokens, index)
            builds = result.builds or following.builds
            # A shell at the end of a pipe runs what the
            # producer prints, when that output is literal.
            if following.bare_shell and result.output is not None \
                    and not self.dead:
                builds = builds or self.eval_script(
                    result.output).builds
            result = Result(builds, following.status,
                            following.output)

    def parse_command(self, tokens, index):
        if self.depth > MAX_DEPTH:
            raise CheckError("nesting is too deep")
        token = self.peek(tokens, index)
        if token is None:
            raise CheckError("expected a command")
        if token.kind == "op" and token.value == "(":
            return self.parse_subshell(tokens, index)
        if token.kind == "word":
            word = token.value
            if word in RESERVED:
                raise CheckError(f"unexpected {word}")
            compound = {
                "if": self.parse_if,
                "while": self.parse_while,
                "until": self.parse_while,
                "for": self.parse_for,
                "select": self.parse_for,
                "case": self.parse_case,
                "{": self.parse_group,
            }.get(word)
            if compound is not None:
                # Compound nesting counts against the depth cap:
                # body capture re-parses, so uncapped nesting is
                # exponential, not just deep.
                self.depth += 1
                if self.depth > MAX_DEPTH:
                    self.depth -= 1
                    raise CheckError("nesting is too deep")
                try:
                    return compound(tokens, index)
                finally:
                    self.depth -= 1
            if word == "function":
                return self.parse_function(tokens, index,
                                           keyword=True)
            if word in ("!", "time"):
                return self.parse_prefix(tokens, index)
            following = self.peek(tokens, index + 1)
            after = self.peek(tokens, index + 2)
            if NAME.match(word) and following is not None \
                    and following.kind == "op" \
                    and following.value == "(" \
                    and after is not None and after.kind == "op" \
                    and after.value == ")":
                return self.parse_function(tokens, index)
        return self.parse_simple(tokens, index)

    def parse_prefix(self, tokens, index):
        word = tokens[index].value
        index += 1
        if word == "time":
            token = self.peek(tokens, index)
            if token is not None and token.kind == "word" \
                    and token.value == "-p":
                index += 1
        if word == "!":
            index = self.skip_separators(tokens, index)
        result, index = self.parse_command(tokens, index)
        if word == "!" and result.status is not None:
            result = Result(result.builds, not result.status,
                            result.output)
        return result, index

    def trailing_redirs(self, tokens, index):
        builds = False
        stdin = None
        while True:
            token = self.peek(tokens, index)
            if token is None or token.kind != "redir":
                return builds, stdin, index
            redir, index = token, index + 1
            if redir.value in ("<<", "<<-"):
                stdin = redir.body
                continue
            if redir.body is not None:
                continue
            target = self.peek(tokens, index)
            if target is None or target.kind != "word":
                raise CheckError("redirection with no target")
            index += 1
            if self.dead:
                continue
            literal, sub = self.resolve_word(target.value)
            builds = builds or sub
            if redir.value == "<<<":
                stdin = literal + "\n" if literal is not None \
                    else None
            elif redir.value == "<":
                stdin = self.process_sub_output(target.value)

    def parse_subshell(self, tokens, index):
        self.depth += 1
        saved = (dict(self.env),
                 {k: list(v) for k, v in self.arrays.items()},
                 self.errexit)
        try:
            result, index = self.parse_list(
                tokens, index + 1, stop_ops=(")",))
            token = self.peek(tokens, index)
            if token is None or token.value != ")":
                raise CheckError("unterminated ( ... )")
            index += 1
        finally:
            self.depth -= 1
            self.env, self.arrays, self.errexit = saved
        builds, _, index = self.trailing_redirs(tokens, index)
        return Result(result.builds or builds, result.status,
                      result.output), index

    def parse_group(self, tokens, index):
        self.depth += 1
        try:
            result, index = self.parse_list(
                tokens, index + 1, stop_words=("}",))
            index = self.expect_word(tokens, index, "}")
        finally:
            self.depth -= 1
        builds, _, index = self.trailing_redirs(tokens, index)
        return Result(result.builds or builds, result.status,
                      result.output), index

    def parse_if(self, tokens, index):
        builds = False
        status = None
        # possible: the branch may run; decided: a known-true
        # condition already selected its branch.
        possible = True
        decided = False
        while True:
            cond, index = self.parse_list(
                tokens, index + 1, stop_words=("then",))
            index = self.expect_word(tokens, index, "then")
            builds = builds or cond.builds
            branch_runs = possible and cond.status is not False
            if not branch_runs:
                self.dead += 1
            try:
                branch, index = self.parse_list(
                    tokens, index,
                    stop_words=("elif", "else", "fi"))
            finally:
                if not branch_runs:
                    self.dead -= 1
            if branch_runs:
                builds = builds or branch.builds
                status = branch.status
                if cond.status is True:
                    decided = True
                    possible = False
            token = self.peek(tokens, index)
            if token is not None and token.value == "elif" \
                    and not decided:
                continue
            if token is not None and token.value == "elif":
                self.dead += 1
                try:
                    index = self.parse_if_tail(tokens, index)
                finally:
                    self.dead -= 1
                break
            if token is not None and token.value == "else":
                if not possible:
                    self.dead += 1
                try:
                    branch, index = self.parse_list(
                        tokens, index + 1, stop_words=("fi",))
                finally:
                    if not possible:
                        self.dead -= 1
                if possible:
                    builds = builds or branch.builds
                    status = branch.status
            break
        index = self.expect_word(tokens, index, "fi")
        redir_builds, _, index = self.trailing_redirs(tokens, index)
        return Result(builds or redir_builds, status), index

    def parse_if_tail(self, tokens, index):
        # elif ... fi, already counted dead by the caller.
        while True:
            _, index = self.parse_list(
                tokens, index + 1, stop_words=("then",))
            index = self.expect_word(tokens, index, "then")
            _, index = self.parse_list(
                tokens, index, stop_words=("elif", "else", "fi"))
            token = self.peek(tokens, index)
            if token is not None and token.value == "elif":
                continue
            if token is not None and token.value == "else":
                _, index = self.parse_list(
                    tokens, index + 1, stop_words=("fi",))
            return index

    def capture_body(self, tokens, index, stop_words):
        """Token slice of a compound body, parsed dead once."""
        start = index
        self.dead += 1
        try:
            _, end = self.parse_list(tokens, index,
                                     stop_words=stop_words)
        finally:
            self.dead -= 1
        return tokens[start:end], end

    def eval_slice(self, slice_tokens):
        if not slice_tokens:
            return Result(False, True)
        self.depth += 1
        if self.depth > MAX_DEPTH:
            self.depth -= 1
            raise CheckError("nesting is too deep")
        try:
            result, _ = self.parse_list(slice_tokens, 0)
            return result
        finally:
            self.depth -= 1

    def parse_while(self, tokens, index):
        keyword = tokens[index].value
        cond, index = self.parse_list(
            tokens, index + 1, stop_words=("do",))
        index = self.expect_word(tokens, index, "do")
        body, index = self.capture_body(tokens, index, ("done",))
        index = self.expect_word(tokens, index, "done")
        redir_builds, stdin, index = self.trailing_redirs(
            tokens, index)
        builds = cond.builds or redir_builds
        runs = not (
            (keyword == "while" and cond.status is False)
            or (keyword == "until" and cond.status is True)
        )
        # while read -r x; do ...; done <<< literal feeds x.
        if runs and stdin is not None and not self.dead:
            self.feed_read(stdin)
        if runs:
            result = self.eval_slice(body)
            builds = builds or result.builds
            return Result(builds, result.status), index
        return Result(builds, True), index

    def feed_read(self, stdin):
        names = self.last_read_names
        if names:
            words = stdin.strip().split()
            for position, name in enumerate(names):
                if position == len(names) - 1:
                    self.env[name] = " ".join(words[position:])
                elif position < len(words):
                    self.env[name] = words[position]
                else:
                    self.env[name] = ""

    def parse_for(self, tokens, index):
        keyword = tokens[index].value
        index += 1
        token = self.peek(tokens, index)
        if token is None or token.kind != "word":
            raise CheckError(f"expected a variable after {keyword}")
        if token.value.startswith("(("):
            return self.parse_for_arith(tokens, index)
        var = token.value
        if not NAME.match(var):
            raise CheckError(f"invalid {keyword} variable: {var}")
        index += 1
        values = None  # None: positional parameters, unknown
        token = self.peek(tokens, index)
        if token is not None and token.kind == "word" \
                and token.value == "in":
            index += 1
            values = []
            while True:
                token = self.peek(tokens, index)
                if token is None or token.kind != "word":
                    break
                values.append(token.value)
                index += 1
        index = self.skip_separators(tokens, index)
        index = self.expect_word(tokens, index, "do")
        body, index = self.capture_body(tokens, index, ("done",))
        index = self.expect_word(tokens, index, "done")
        redir_builds, _, index = self.trailing_redirs(tokens, index)
        if values is not None and not values:
            return Result(redir_builds, True), index
        builds = redir_builds
        status = True
        if values is None:
            if not self.dead:
                self.env[var] = None
            result = self.eval_slice(body)
            builds = builds or result.builds
            status = result.status
        else:
            for raw in values[:16]:
                if not self.dead:
                    literal, sub = self.resolve_word(raw)
                    builds = builds or sub
                    self.env[var] = literal
                result = self.eval_slice(body)
                builds = builds or result.builds
                status = result.status
        return Result(builds, status), index

    def parse_for_arith(self, tokens, index):
        header = tokens[index].value[2:-2]
        index += 1
        index = self.skip_separators(tokens, index)
        index = self.expect_word(tokens, index, "do")
        body, index = self.capture_body(tokens, index, ("done",))
        index = self.expect_word(tokens, index, "done")
        redir_builds, _, index = self.trailing_redirs(tokens, index)
        parts = header.split(";")
        runs = True
        if len(parts) == 3 and not self.dead:
            self.eval_arith(parts[0])
            value = self.eval_arith(parts[1]) \
                if parts[1].strip() else 1
            runs = value is None or value != 0
        if not runs:
            return Result(redir_builds, True), index
        result = self.eval_slice(body)
        return Result(redir_builds or result.builds,
                      result.status), index

    def parse_case(self, tokens, index):
        index += 1
        token = self.peek(tokens, index)
        if token is None or token.kind != "word":
            raise CheckError("expected a word after case")
        subject_raw = token.value
        index += 1
        token = self.peek(tokens, index)
        if token is not None and token.kind == "word" \
                and token.value == "in":
            index += 1
        index = self.skip_separators(tokens, index)
        subject, builds = None, False
        if not self.dead:
            subject, builds = self.resolve_word(subject_raw)
        status = True
        matched = False
        while True:
            token = self.peek(tokens, index)
            if token is None:
                raise CheckError("unterminated case")
            if token.kind == "word" and token.value == "esac":
                index += 1
                break
            if token.kind == "op" and token.value == "(":
                index += 1
            patterns = []
            while True:
                token = self.peek(tokens, index)
                if token is None or token.kind != "word":
                    raise CheckError("expected a case pattern")
                patterns.append(token.value)
                index += 1
                token = self.peek(tokens, index)
                if token is not None and token.kind == "op" \
                        and token.value == "|":
                    index += 1
                    continue
                break
            token = self.peek(tokens, index)
            if token is None or token.kind != "op" \
                    or token.value != ")":
                raise CheckError("expected ) after case pattern")
            index += 1
            resolved_patterns = [
                self.resolve_word(pattern)[0]
                for pattern in patterns
            ] if not self.dead else []
            known_match = subject is not None and any(
                pattern is not None
                and fnmatch.fnmatchcase(subject, pattern)
                for pattern in resolved_patterns
            )
            # An unknown subject or pattern makes the branch
            # possible; only a known match closes later ones.
            runs = not matched and (
                subject is None or known_match
                or any(pattern is None
                       for pattern in resolved_patterns)
            )
            if known_match:
                matched = True
            if not runs:
                self.dead += 1
            try:
                branch, index = self.parse_list(
                    tokens, index, stop_words=("esac",),
                    stop_ops=(";;", ";&", ";;&"))
            finally:
                if not runs:
                    self.dead -= 1
            if runs:
                builds = builds or branch.builds
                status = branch.status
            token = self.peek(tokens, index)
            if token is not None and token.kind == "op" \
                    and token.value in (";;", ";&", ";;&"):
                index += 1
                index = self.skip_separators(tokens, index)
        redir_builds, _, index = self.trailing_redirs(tokens, index)
        return Result(builds or redir_builds, status), index

    def parse_function(self, tokens, index, keyword=False):
        if keyword:
            index += 1
        token = self.peek(tokens, index)
        if token is None or token.kind != "word" \
                or not NAME.match(token.value):
            raise CheckError("expected a function name")
        name = token.value
        index += 1
        token = self.peek(tokens, index)
        if token is not None and token.kind == "op" \
                and token.value == "(":
            following = self.peek(tokens, index + 1)
            if following is None or following.value != ")":
                raise CheckError(
                    "expected () in function definition")
            index += 2
        index = self.skip_separators(tokens, index)
        start = index
        self.dead += 1
        try:
            _, end = self.parse_command(tokens, index)
        finally:
            self.dead -= 1
        if not self.dead:
            self.functions[name] = tokens[start:end]
        builds, _, index = self.trailing_redirs(tokens, end)
        return Result(builds, True), index

    def parse_simple(self, tokens, index):
        words = []
        redirs = []
        while index < len(tokens):
            token = tokens[index]
            if token.kind == "word":
                words.append(token.value)
                index += 1
            elif token.kind == "redir":
                index += 1
                if token.value in ("<<", "<<-"):
                    redirs.append((token.value, None, token.body))
                elif token.body is not None:
                    redirs.append((token.value, None, None))
                else:
                    target = self.peek(tokens, index)
                    if target is None or target.kind != "word":
                        raise CheckError(
                            "redirection with no target")
                    redirs.append((token.value, target.value,
                                   None))
                    index += 1
            else:
                break
        if not words and not redirs:
            token = self.peek(tokens, index)
            raise CheckError(
                "expected a command"
                + (f", found {token.value}" if token else ""))
        if self.dead:
            return Result(False, None), index
        return self.eval_simple(words, redirs), index

    # -- word resolution ------------------------------------------
    def eval_script(self, script):
        self.depth += 1
        if self.depth > MAX_DEPTH:
            self.depth -= 1
            raise CheckError("nesting is too deep")
        saved = (dict(self.env),
                 {k: list(v) for k, v in self.arrays.items()},
                 self.errexit,
                 list(self.positional)
                 if self.positional is not None else None)
        try:
            tokens = Lexer(script).run()
            result, index = self.parse_list(tokens, 0)
            if index < len(tokens):
                raise CheckError(
                    f"unexpected {tokens[index].value}")
            return result
        finally:
            self.depth -= 1
            (self.env, self.arrays, self.errexit,
             self.positional) = saved

    def substitution(self, inner):
        """(literal output or None, builds) for $(inner)."""
        result = self.eval_script(inner)
        output = result.output
        if output is not None:
            output = output.rstrip("\n")
        return output, result.builds

    def process_sub_output(self, raw):
        match = re.fullmatch(r"<\((.*)\)", raw, re.S)
        if not match:
            return None
        output, _ = self.substitution(match.group(1))
        return output

    def resolve_word(self, raw, start=0, double=False):
        """(literal value or None, builds in substitutions).

        With double=True, raw[start] is the opening quote and
        the scan stops at its closing quote; the return gains
        the index past it.
        """
        builds = False
        out = []
        pos = start + 1 if double else start
        literal = True
        while pos < len(raw) and not (double and raw[pos] == '"'):
            char = raw[pos]
            if char == "'" and not double:
                end = raw.find("'", pos + 1)
                out.append(raw[pos + 1:end])
                pos = end + 1
            elif char == '"' and not double:
                value, sub, pos = self.resolve_word(
                    raw, start=pos, double=True)
                builds = builds or sub
                if value is None:
                    literal = False
                else:
                    out.append(value)
            elif char == "\\":
                following = raw[pos + 1:pos + 2]
                if double and following not in '$`"\\\n':
                    out.append(char)
                    pos += 1
                else:
                    if following != "\n":
                        out.append(following)
                    pos += 2
            elif char == "`":
                end = raw.find("`", pos + 1)
                value, sub = self.substitution(raw[pos + 1:end])
                builds = builds or sub
                if value is None:
                    literal = False
                else:
                    out.append(value)
                pos = end + 1
            elif char == "$" and raw[pos + 1:pos + 2] == "(":
                inner, pos = self.balanced_inner(raw, pos + 1)
                if inner.startswith("(") and inner.endswith(")"):
                    value = self.eval_arith(inner[1:-1])
                    if value is None:
                        literal = False
                    else:
                        out.append(str(value))
                else:
                    value, sub = self.substitution(inner)
                    builds = builds or sub
                    if value is None:
                        literal = False
                    else:
                        out.append(value)
            elif char == "$" and raw[pos + 1:pos + 2] == "{":
                inner, pos = self.balanced_inner(raw, pos + 1)
                value, sub = self.resolve_braced(inner)
                builds = builds or sub
                if value is None:
                    literal = False
                else:
                    out.append(value)
            elif char == "$":
                match = re.match(
                    r"\$([A-Za-z_][A-Za-z0-9_]*|[0-9]|[@*#?$!_-])",
                    raw[pos:])
                if not match:
                    out.append("$")
                    pos += 1
                    continue
                value = self.parameter(match.group(1))
                if value is None:
                    literal = False
                else:
                    out.append(value)
                pos += match.end()
            elif char in "<>" and not double \
                    and raw[pos + 1:pos + 2] == "(":
                inner, pos = self.balanced_inner(raw, pos + 1)
                _, sub = self.substitution(inner)
                builds = builds or sub
                literal = False
            else:
                out.append(char)
                pos += 1
        value = "".join(out) if literal else None
        if double:
            return value, builds, pos + 1
        return value, builds

    def balanced_inner(self, raw, pos):
        """raw[pos] is ( or {; return (inner, index past close)."""
        opener = raw[pos]
        closer = ")" if opener == "(" else "}"
        depth = 0
        index = pos
        while index < len(raw):
            char = raw[index]
            if char == "'":
                end = raw.find("'", index + 1)
                index = len(raw) if end == -1 else end + 1
                continue
            if char == '"':
                index += 1
                while index < len(raw) and raw[index] != '"':
                    index += 2 if raw[index] == "\\" else 1
                index += 1
                continue
            if char == "\\":
                index += 2
                continue
            if char == opener:
                depth += 1
            elif char == closer:
                depth -= 1
                if depth == 0:
                    return raw[pos + 1:index], index + 1
            index += 1
        raise CheckError(f"unterminated {opener} ... {closer}")

    def parameter(self, name):
        if name.isdigit():
            position = int(name)
            if position == 0:
                return "bash"
            if self.positional is None:
                return None
            if position <= len(self.positional):
                return self.positional[position - 1]
            return ""
        if name in ("@", "*"):
            if self.positional is not None and all(
                    value is not None
                    for value in self.positional):
                return " ".join(self.positional)
            return None
        if name == "#":
            if self.positional is None:
                return None
            return str(len(self.positional))
        if name in ("?", "$", "!", "-", "_"):
            return None
        return self.env.get(name)

    def resolve_braced(self, inner):
        # ${#name} is a length: a number, never a command.
        if inner.startswith("#") and NAME.match(inner[1:]):
            value = self.env.get(inner[1:])
            return (str(len(value)) if value is not None
                    else None), False
        match = re.match(
            r"^([A-Za-z_][A-Za-z0-9_]*|[0-9]+|[@*#?$!_-])"
            r"(?:\[([^\]]*)\])?(.*)$", inner, re.S)
        if not match:
            return None, False
        name, subscript, rest = match.groups()
        if subscript is not None:
            elements = self.arrays.get(name)
            if subscript in ("@", "*"):
                if elements is None or any(
                        value is None for value in elements):
                    return None, False
                return " ".join(elements), False
            if elements is None:
                return None, False
            try:
                position = int(subscript)
            except ValueError:
                position = self.eval_arith(subscript)
                if position is None:
                    return None, False
            value = elements[position] \
                if 0 <= position < len(elements) else ""
        else:
            value = self.parameter(name)
        if not rest:
            return value, False
        default = re.match(r"^(:[-+=?]|[-+=?])(.*)$", rest, re.S)
        if default:
            operator, word = default.groups()
            use_default = value is None or (
                operator.startswith(":") and value == "")
            if use_default:
                return self.resolve_word(word)
            return value, False
        if value is not None and rest[:1] in ("#", "%"):
            pattern = rest.lstrip("#%")
            literal, sub = self.resolve_word(pattern)
            if literal is None:
                return None, sub
            for cut in range(len(value) + 1):
                piece = value[:cut] if rest.startswith("#") \
                    else value[len(value) - cut:]
                if fnmatch.fnmatchcase(piece, literal):
                    trimmed = value[cut:] \
                        if rest.startswith("#") \
                        else value[:len(value) - cut]
                    return trimmed, sub
            return value, sub
        return None, False

    def eval_arith(self, expr):
        expr = expr.strip()
        if not expr:
            return None
        assign = re.fullmatch(
            r"([A-Za-z_][A-Za-z0-9_]*)\s*(\+\+|--|\+=|-=|\*=|/=|=(?!=))"
            r"\s*(.*)", expr, re.S)
        if assign:
            name, operator, rest = assign.groups()
            current = self.env.get(name)
            current = int(current) if current is not None \
                and re.fullmatch(r"-?[0-9]+", current) else None
            if operator in ("++", "--"):
                if current is None:
                    return None
                self.env[name] = str(
                    current + (1 if operator == "++" else -1))
                return current
            value = self.eval_arith(rest)
            if value is None:
                return None
            if operator == "=":
                result = value
            elif current is None:
                return None
            elif operator == "+=":
                result = current + value
            elif operator == "-=":
                result = current - value
            elif operator == "*=":
                result = current * value
            else:
                if value == 0:
                    return None
                result = int(current / value)
            self.env[name] = str(result)
            return result
        increment = re.fullmatch(
            r"(\+\+|--)([A-Za-z_][A-Za-z0-9_]*)", expr)
        if increment:
            operator, name = increment.groups()
            current = self.env.get(name)
            if current is None or not re.fullmatch(
                    r"-?[0-9]+", current):
                return None
            result = int(current) + (1 if operator == "++" else -1)
            self.env[name] = str(result)
            return result

        def replace(match):
            value = self.env.get(match.group(0))
            if value is not None and re.fullmatch(
                    r"-?[0-9]+", value):
                return f"({value})"
            return "(0/0)"  # unknown: evaluation fails below

        substituted = re.sub(
            r"[A-Za-z_][A-Za-z0-9_]*", replace, expr)
        substituted = substituted.replace("&&", " and ") \
            .replace("||", " or ").replace("!", " not ")
        # Only digits, operators, and the boolean words above
        # survive; anything else is unknown, not evaluated.
        if len(substituted) > 200 or "**" in substituted or re.search(r"<<\s*\(?[0-9]{4,}", substituted) \
                or not re.fullmatch(r"[0-9+\-*/%()<>=&|^~ a-z]+",
                                    substituted):
            return None
        try:
            value = eval(substituted, {"__builtins__": {}}, {})
        except (SyntaxError, ZeroDivisionError, OverflowError,
                ValueError):
            return None
        if isinstance(value, bool):
            return int(value)
        return value if isinstance(value, int) else None

    # -- simple commands ------------------------------------------
    def expand_words(self, words):
        expanded = []
        for raw in words:
            array = re.fullmatch(
                r'"?\$\{([A-Za-z_][A-Za-z0-9_]*)\[[@*]\]\}"?',
                raw)
            if array and array.group(1) in self.arrays:
                expanded.extend(
                    value if value is not None else "\0dynamic"
                    for value in self.arrays[array.group(1)])
                continue
            brace = re.fullmatch(
                r"([^{}'\"]*)\{([^{}]*,[^{}]*)\}([^{}'\"]*)", raw)
            if brace and "$" not in raw:
                prefix, alternatives, suffix = brace.groups()
                expanded.extend(
                    prefix + alt + suffix
                    for alt in alternatives.split(","))
                continue
            expanded.append(raw)
        return expanded

    def apply_assignment(self, raw):
        match = ASSIGN.match(raw)
        name, subscript, append, value = match.groups()
        builds = False
        if value.startswith("(") and value.endswith(")"):
            elements = []
            inner = value[1:-1].strip()
            if inner:
                for token in Lexer(inner).run():
                    if token.kind == "word":
                        literal, sub = self.resolve_word(token.value)
                        builds = builds or sub
                        elements.append(literal)
            if append:
                self.arrays.setdefault(name, []).extend(elements)
            else:
                self.arrays[name] = elements
            return builds
        literal, builds = self.resolve_word(value)
        if subscript is not None:
            elements = self.arrays.setdefault(name, [])
            try:
                position = int(subscript)
            except ValueError:
                position = self.eval_arith(subscript)
            if position is None or position < 0:
                self.arrays[name] = [None]
                return builds
            while len(elements) <= position:
                elements.append("")
            if append and elements[position] is not None \
                    and literal is not None:
                literal = elements[position] + literal
            elements[position] = literal
            return builds
        if append:
            current = self.env.get(name)
            literal = current + literal if current is not None \
                and literal is not None else None
        self.env[name] = literal
        return builds

    def stdin_literal(self, redirs):
        stdin = None
        builds = False
        for operator, target, body in redirs:
            if operator in ("<<", "<<-"):
                stdin = body
            elif operator == "<<<":
                literal, sub = self.resolve_word(target)
                builds = builds or sub
                stdin = literal + "\n" if literal is not None \
                    else None
            elif operator == "<":
                literal, sub = self.resolve_word(target)
                builds = builds or sub
                stdin = self.process_sub_output(target)
                if literal == "/dev/null":
                    stdin = ""
            elif target is not None:
                _, sub = self.resolve_word(target)
                builds = builds or sub
        return stdin, builds

    def eval_simple(self, words, redirs):
        stdin, builds = self.stdin_literal(redirs)
        words = self.expand_words(words)
        # Leading assignments: alone they set shell state; before
        # a command they do not persist past it.
        assignments = []
        while words and ASSIGN.match(words[0]):
            assignments.append(words.pop(0))
        if not words:
            for raw in assignments:
                builds = builds or self.apply_assignment(raw)
            return Result(builds, True)
        saved_env = dict(self.env)
        for raw in assignments:
            builds = builds or self.apply_assignment(raw)
        try:
            result = self.classify(words, stdin)
        finally:
            if assignments:
                self.env = saved_env
        return Result(builds or result.builds, result.status,
                      result.output, result.bare_shell)

    def resolve_args(self, words):
        resolved = []
        builds = False
        for raw in words:
            literal, sub = self.resolve_word(raw)
            builds = builds or sub
            resolved.append(literal)
        return resolved, builds

    def classify(self, words, stdin):
        """words: raw words with the command first."""
        raw_name = words[0]
        if SPECIAL_NAME.match(raw_name) \
                or re.fullmatch(r"\$\{#[^}]*\}", raw_name) \
                or re.fullmatch(r"\$\(\(.*\)\)", raw_name, re.S):
            return Result(False, None)
        if raw_name.startswith("((") and raw_name.endswith("))"):
            value = self.eval_arith(raw_name[2:-2])
            return Result(False,
                          None if value is None else value != 0)
        if raw_name.startswith("[["):
            resolved, sub = self.resolve_args(
                raw_name[2:-2].split())
            return Result(sub, self.eval_test(resolved))
        name, name_builds = self.resolve_word(raw_name)
        if name is None:
            if raw_name.startswith(("<(", ">(")):
                # The substitution runs; its path is not a
                # command that builds on its own.
                return Result(name_builds, None)
            return Result(True, None)
        if name == "" or any(char.isspace() for char in name):
            # An empty or space-bearing name runs no command.
            return Result(name_builds, None)
        if "/" in name:
            if name.startswith(SYSTEM_DIRS):
                name = name.rsplit("/", 1)[1]
            else:
                return Result(True, None)
        args = words[1:]
        if name in self.functions:
            return self.call_function(name, args, name_builds)
        if name in self.aliases:
            return Result(name_builds, None)
        if name in SHELLS:
            return self.classify_shell(args, stdin, name_builds)
        if name in ("source", "."):
            return self.classify_source(args, stdin, name_builds)
        if name in WRAPPERS:
            return self.classify_wrapper(name, args, stdin,
                                         name_builds)
        if name in ("make", "gmake"):
            resolved, sub = self.resolve_args(args)
            if any(arg in ("-n", "--dry-run", "--version",
                           "--help", "-v", "-q", "--question")
                   for arg in resolved):
                return Result(name_builds or sub, None)
            return Result(True, None)
        if name == "git":
            resolved, sub = self.resolve_args(args)
            subcommand = next(
                (arg for arg in resolved
                 if arg and not arg.startswith("-")), None)
            if subcommand in GIT_NO_OP:
                return Result(name_builds or sub, None)
            return Result(True, None)
        if re.fullmatch(r"python[0-9.]*", name) or name in (
                "perl", "ruby", "node"):
            return self.classify_interpreter(name, args, stdin,
                                             name_builds)
        if name == "find":
            return self.classify_find(args, name_builds)
        if name in NO_OP:
            return self.classify_no_op(name, args, stdin,
                                       name_builds)
        return Result(True, None)

    def call_function(self, name, args, builds):
        resolved, sub = self.resolve_args(args)
        saved = self.positional
        self.positional = resolved
        try:
            result = self.eval_slice(self.functions[name])
        finally:
            self.positional = saved
        return Result(builds or sub or result.builds,
                      result.status, result.output)

    def classify_shell(self, args, stdin, builds):
        resolved, sub = self.resolve_args(args)
        builds = builds or sub
        errexit = False
        reads_stdin = False
        index = 0
        while index < len(args):
            arg = resolved[index]
            if arg is None:
                if args[index].startswith("<("):
                    break
                return Result(True, None)
            if arg == "--":
                index += 1
                break
            if arg.startswith("-") and arg != "-":
                letters = arg[1:]
                if "c" in letters:
                    if index + 1 >= len(args):
                        return Result(builds, None)
                    script = resolved[index + 1]
                    if script is None:
                        return Result(True, None)
                    saved = self.errexit
                    self.errexit = errexit or "e" in letters
                    saved_positional = self.positional
                    # Words after the script: the first names
                    # $0, the rest are $1 and on.
                    self.positional = resolved[index + 3:]
                    try:
                        result = self.eval_script(script)
                    finally:
                        self.errexit = saved
                        self.positional = saved_positional
                    return Result(builds or result.builds,
                                  result.status, result.output)
                if "e" in letters:
                    errexit = True
                if "s" in letters:
                    reads_stdin = True
                if letters.endswith("o"):
                    index += 1  # -o takes the next word
                index += 1
                continue
            if arg.startswith("+"):
                index += 2 if arg.endswith("o") else 1
                continue
            break
        if reads_stdin and stdin is not None:
            result = self.eval_script(stdin)
            return Result(builds or result.builds, result.status,
                          result.output)
        if index < len(args):
            # A script file, a process substitution, or stdin.
            output = self.process_sub_output(args[index])
            if output is not None:
                result = self.eval_script(output)
                return Result(builds or result.builds,
                              result.status, result.output)
            if resolved[index] in ("/dev/stdin", "-") \
                    and stdin is not None:
                result = self.eval_script(stdin)
                return Result(builds or result.builds,
                              result.status, result.output)
            return Result(True, None)
        if stdin is not None:
            result = self.eval_script(stdin)
            return Result(builds or result.builds, result.status,
                          result.output)
        return Result(builds, None, bare_shell=True)

    def classify_source(self, args, stdin, builds):
        if not args:
            return Result(builds, None)
        output = self.process_sub_output(args[0])
        if output is not None:
            result = self.eval_script(output)
            return Result(builds or result.builds, result.status,
                          result.output)
        resolved, sub = self.resolve_args(args[:1])
        if resolved[0] in ("/dev/stdin", "-") \
                and stdin is not None:
            result = self.eval_script(stdin)
            return Result(builds or sub or result.builds,
                          result.status, result.output)
        return Result(True, None)

    def skip_options(self, args, resolved, value_options,
                     optional_options=()):
        """Index of the first non-option word.

        value_options consume the next word (or =value, or an
        attached short value); optional_options never consume
        the next word: an optional argument is attached or
        given with = only.
        """
        index = 0
        while index < len(args):
            arg = resolved[index]
            if arg is None or not arg.startswith("-") \
                    or arg == "-":
                break
            if arg == "--":
                return index + 1
            if arg.startswith("--"):
                opt = arg[2:].split("=", 1)[0]
                if opt in value_options and "=" not in arg:
                    index += 1
                index += 1
                continue
            letters = arg[1:]
            consumed_next = False
            for position, letter in enumerate(letters):
                if letter in value_options:
                    consumed_next = position == len(letters) - 1
                    break
                if letter in optional_options:
                    break
            index += 2 if consumed_next else 1
        return index

    def classify_wrapper(self, name, args, stdin, builds):
        resolved, sub = self.resolve_args(args)
        builds = builds or sub
        rest = args
        if name == "env":
            return self.classify_env(args, resolved, stdin,
                                     builds)
        elif name == "command":
            if any(arg in ("-v", "-V") for arg in resolved):
                return Result(builds, None)
            rest = args[self.skip_options(args, resolved, set()):]
            if not rest:
                return Result(builds, None)
        elif name == "builtin":
            if not args:
                return Result(builds, None)
            inner, _ = self.resolve_word(args[0])
            if inner not in BUILTINS:
                return Result(builds, None)
            rest = args
        elif name == "exec":
            rest = args[self.skip_options(
                args, resolved, {"a"}):]
            if not rest:
                return Result(builds, True)
            result = self.classify(rest, stdin)
            self.exited = True
            return Result(builds or result.builds, result.status,
                          result.output)
        elif name == "eval":
            if not args:
                return Result(builds, True)
            if any(arg is None for arg in resolved):
                return Result(True, None)
            result = self.eval_script(" ".join(resolved))
            return Result(builds or result.builds, result.status,
                          result.output)
        elif name in GENERIC_WRAPPERS:
            value_opts, optional_opts, skip, empty = \
                GENERIC_WRAPPERS[name]
            index = self.skip_options(
                args, resolved, value_opts, optional_opts)
            index += skip
            if name in ("sudo", "doas"):
                while index < len(args) and resolved[index] \
                        and ASSIGN.match(resolved[index]):
                    index += 1
            rest = args[index:] if index <= len(args) else []
            if not rest:
                return Result(builds, empty)
        elif name in ("docker", "podman"):
            if not resolved or resolved[0] != "run":
                return Result(True, None)
            index = 1 + self.skip_options(
                args[1:], resolved[1:],
                {"v", "volume", "e", "env", "name", "network",
                 "w", "workdir", "entrypoint", "platform", "u",
                 "user", "p", "publish", "mount", "label", "l",
                 "hostname", "add-host", "dns", "memory", "cpus",
                 "pull", "runtime", "security-opt", "cap-add",
                 "cap-drop", "device", "group-add", "ip",
                 "mac-address", "restart", "stop-timeout",
                 "tmpfs", "ulimit", "log-driver", "cidfile",
                 "env-file", "expose", "health-cmd"})
            # args[index] is the image; the command follows it.
            rest = args[index + 1:] if index < len(args) else []
            if not rest:
                return Result(True, None)
        elif name == "uv":
            if not resolved or resolved[0] != "run":
                return Result(True, None)
            index = 1 + self.skip_options(
                args[1:], resolved[1:],
                {"p", "python", "with", "project", "directory",
                 "extra", "group", "package", "index",
                 "index-url", "extra-index-url", "find-links",
                 "config-file", "cache-dir", "python-platform",
                 "python-version", "resolution", "prerelease",
                 "exclude-newer", "env-file", "overrides",
                 "constraints", "build-constraints", "sources"})
            rest = args[index:]
            if not rest:
                return Result(builds, None)
        result = self.classify(rest, stdin)
        return Result(builds or result.builds, result.status,
                      result.output, result.bare_shell)

    def classify_env(self, args, resolved, stdin, builds):
        # Options run until the first assignment or command word,
        # and -S/--split-string may follow any of them. Its words
        # are env arguments ahead of the words after its value.
        # A lone "-" is the ignore-environment spelling and ends
        # the options, like "--".
        index = 0
        while index < len(args):
            arg = resolved[index]
            if arg is None:
                return Result(True, None)
            if arg in ("--", "-"):
                index += 1
                break
            if not arg.startswith("-"):
                break
            split = None
            if arg.startswith("--"):
                opt, eq, value = arg[2:].partition("=")
                # getopt_long accepts a unique prefix.
                matches = [name for name in ENV_LONG_OPTIONS
                           if name.startswith(opt)]
                if len(matches) == 1:
                    opt = matches[0]
                if opt == "split-string":
                    if eq:
                        split = value
                        index += 1
                    elif index + 1 < len(args):
                        split = resolved[index + 1]
                        index += 2
                        if split is None:
                            return Result(True, None)
                    else:
                        return Result(builds, None)
                elif opt in ("unset", "chdir") and not eq:
                    index += 2
                else:
                    index += 1
            else:
                index += 1
                for position, letter in enumerate(arg[1:]):
                    if letter in "i0v":
                        continue
                    if letter in "uC":
                        if position == len(arg) - 2:
                            index += 1
                        break
                    if letter == "S":
                        attached = arg[position + 2:]
                        if attached:
                            split = attached
                        elif index < len(args):
                            split = resolved[index]
                            index += 1
                            if split is None:
                                return Result(True, None)
                        else:
                            return Result(builds, None)
                    break
            if split is not None:
                try:
                    words = shlex.split(split)
                except ValueError:
                    return Result(True, None)
                rest = words + args[index:]
                rest_resolved, sub = self.resolve_args(rest)
                return self.classify_env(
                    rest, rest_resolved, stdin, builds or sub)
        while index < len(args) and resolved[index] \
                and ASSIGN.match(resolved[index]):
            index += 1
        rest = args[index:]
        if not rest:
            return Result(builds, True)
        result = self.classify(rest, stdin)
        return Result(builds or result.builds, result.status,
                      result.output, result.bare_shell)

    def classify_interpreter(self, name, args, stdin, builds):
        resolved, sub = self.resolve_args(args)
        builds = builds or sub
        code = None
        index = 0
        while index < len(args):
            arg = resolved[index]
            if arg in ("-c", "-e"):
                if index + 1 < len(args):
                    code = resolved[index + 1]
                break
            if arg is None or not arg.startswith("-") \
                    or arg == "-":
                break
            index += 1
        if code is None and stdin is not None and not args:
            code = stdin
        if code is None:
            return Result(True, None)
        lines = [line.strip() for line in code.splitlines()
                 if line.strip()
                 and not line.strip().startswith("#")]
        if all(line == "pass" or line.startswith(
                ("print(", "print ", "puts ", "console.log("))
               for line in lines):
            return Result(builds, True)
        return Result(True, None)

    def classify_find(self, args, builds):
        resolved, sub = self.resolve_args(args)
        builds = builds or sub
        index = 0
        while index < len(args):
            arg = resolved[index]
            if arg == "-delete":
                # Deleting is not a read-only inspection.
                return Result(True, None)
            if arg in ("-exec", "-execdir", "-ok", "-okdir"):
                command = []
                index += 1
                while index < len(args) and resolved[index] \
                        not in (";", "+"):
                    command.append(args[index])
                    index += 1
                if command:
                    result = self.classify(command, None)
                    builds = builds or result.builds
            index += 1
        return Result(builds, None)

    def classify_no_op(self, name, args, stdin, builds):
        resolved, sub = self.resolve_args(args)
        builds = builds or sub
        status = None if name in UNKNOWN_STATUS else True
        output = "" if name in SILENT else None
        if name == "false":
            status = False
        elif name == "echo":
            words = [arg for arg in resolved
                     if arg not in ("-n", "-e", "-E")]
            output = None
            if all(word is not None for word in words):
                newline = "" if "-n" in resolved else "\n"
                output = " ".join(words) + newline
        elif name == "printf":
            output, status = self.printf_output(resolved)
        elif name == "cat":
            if not args or all(
                    arg in ("-", "/dev/stdin") for arg in resolved):
                output = stdin
            elif resolved == ["/dev/null"]:
                output = ""
        elif name in ("grep", "egrep", "fgrep"):
            if "/dev/null" in resolved:
                status = False
        elif name in ("test", "["):
            words = resolved[:-1] if name == "[" \
                and resolved and resolved[-1] == "]" else resolved
            status = self.eval_test(words)
        elif name == "let":
            value = None
            for arg in resolved:
                if arg is not None:
                    value = self.eval_arith(arg)
            status = None if value is None else value != 0
        elif name == "set":
            status = self.apply_set(resolved)
        elif name in ("export", "declare", "readonly", "local",
                      "typeset"):
            for raw, literal in zip(args, resolved):
                if literal and ASSIGN.match(literal) \
                        and not literal.startswith("-"):
                    builds = builds or self.apply_assignment(raw)
        elif name == "alias":
            for literal in resolved:
                if literal and "=" in literal \
                        and not literal.startswith("-"):
                    self.aliases.add(literal.split("=", 1)[0])
        elif name == "unset":
            for literal in resolved:
                if literal and NAME.match(literal):
                    self.env.pop(literal, None)
                    self.arrays.pop(literal, None)
        elif name == "shift":
            if self.positional:
                self.positional.pop(0)
        elif name == "read":
            names = [arg for arg in resolved
                     if arg and NAME.match(arg)]
            self.last_read_names = names
            if stdin is not None:
                self.feed_read(stdin)
                status = bool(stdin.strip())
        elif name in ("mapfile", "readarray"):
            names = [arg for arg in resolved
                     if arg and NAME.match(arg)]
            if names and stdin is not None:
                self.arrays[names[-1]] = stdin.splitlines()
        elif name == "exit":
            self.exited = True
        elif name == "trap":
            return self.classify_trap(resolved, builds)
        return Result(builds, status, output)

    def printf_output(self, resolved):
        # printf -v name format args assigns instead of printing.
        if resolved[:1] == ["-v"] and len(resolved) >= 3:
            value = self.format_printf(resolved[2], resolved[3:])
            if NAME.match(resolved[1] or ""):
                self.env[resolved[1]] = value
            return None, True
        words = [arg for arg in resolved if arg != "--"]
        if not words or words[0] is None:
            return None, True
        return self.format_printf(words[0], words[1:]), True

    def format_printf(self, format_string, values):
        if format_string is None or any(
                value is None for value in values):
            return None
        out = []
        index = 0
        value_index = 0
        text = format_string.replace("\\n", "\n") \
            .replace("\\t", "\t")
        while index < len(text):
            if text[index] == "%" and index + 1 < len(text):
                spec = text[index + 1]
                if spec == "%":
                    out.append("%")
                elif spec in "sdixXofFeEgGc":
                    out.append(values[value_index]
                               if value_index < len(values)
                               else "")
                    value_index += 1
                else:
                    out.append(text[index:index + 2])
                index += 2
            else:
                out.append(text[index])
                index += 1
        return "".join(out)

    def classify_trap(self, resolved, builds):
        words = [arg for arg in resolved if arg is not None]
        if not words or words[0] in ("-", "-p", "-l", ""):
            return Result(builds, True)
        result = self.eval_script(words[0])
        return Result(builds or result.builds, True)

    def apply_set(self, resolved):
        index = 0
        while index < len(resolved):
            arg = resolved[index]
            if arg is None:
                return True
            if arg == "--":
                self.positional = resolved[index + 1:]
                return True
            if arg in ("-o", "+o"):
                if index + 1 < len(resolved) \
                        and resolved[index + 1] == "errexit":
                    self.errexit = arg == "-o"
                index += 2
                continue
            if re.fullmatch(r"[-+][A-Za-z]+", arg):
                if "e" in arg[1:]:
                    self.errexit = arg[0] == "-"
                index += 1
                continue
            index += 1
        return True

    def eval_test(self, words):
        if any(word is None for word in words):
            return None
        if words[:1] == ["!"]:
            inner = self.eval_test(words[1:])
            return None if inner is None else not inner
        if len(words) == 1:
            return words[0] != ""
        if len(words) == 2:
            operator, operand = words
            if operator == "-z":
                return operand == ""
            if operator == "-n":
                return operand != ""
            if operator in ("-e", "-f", "-d", "-r", "-w", "-x",
                            "-s", "-L", "-h"):
                if operand == "/dev/null":
                    return operator in ("-e", "-r", "-w")
                if operand.startswith("/"):
                    if not os.path.lexists(operand):
                        return False
                    if operator == "-f":
                        return os.path.isfile(operand)
                    if operator == "-d":
                        return os.path.isdir(operand)
                    return True
                return None
            return None
        if len(words) == 3:
            left, operator, right = words
            if operator in ("=", "=="):
                return fnmatch.fnmatchcase(left, right) \
                    if any(char in right for char in "*?[") \
                    else left == right
            if operator == "!=":
                return left != right
            if operator in ("-eq", "-ne", "-lt", "-le", "-gt",
                            "-ge"):
                try:
                    left, right = int(left), int(right)
                except ValueError:
                    return None
                return {
                    "-eq": left == right, "-ne": left != right,
                    "-lt": left < right, "-le": left <= right,
                    "-gt": left > right, "-ge": left >= right,
                }[operator]
        return None


def main():
    command = os.environ.get("INPUT_BUILD_COMMAND", "")
    if not command.strip():
        return 1
    checker = Checker()
    try:
        tokens = Lexer(command).run()
        result, index = checker.parse_list(tokens, 0)
        if index < len(tokens):
            raise CheckError(f"unexpected {tokens[index].value}")
    except CheckError as error:
        print(f"invalid build-command: {error}", file=sys.stderr)
        return 2
    except RecursionError:
        print("invalid build-command: nesting is too deep",
              file=sys.stderr)
        return 2
    return 0 if result.builds else 1


if __name__ == "__main__":
    sys.exit(main())
