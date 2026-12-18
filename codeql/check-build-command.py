#!/usr/bin/env python3
"""Decide whether a codeql manual build command builds anything.

The command runs under bash between CodeQL init and analyze. A
command whose every segment only prints, sets shell state, waits,
or exits builds nothing, the same as no command, and fails
validation. Segments split on shell separators outside quotes,
comments, and heredoc bodies; pipelines, subshells, groups,
conditionals, loops, case branches, function definitions and
calls, command substitutions, assignments, redirections, and
wrapper commands (env, timeout, bash -c, eval, and their kin)
resolve to the command they run. Arithmetic and conditional
expressions evaluate where their value is known, and a command
name spelled through an assignment, a parameter expansion, or a
command substitution resolves to the command it names. An
unrecognized command counts as building: the check rejects only
a command that recognizably builds nothing, so a custom build
script or tool passes.

Exit 0 when the command builds, 1 when it recognizably does not.
"""

import base64
import fnmatch
import os
import posixpath
import re
import shlex
import sys

ASSIGNMENT = re.compile(
    r"^[A-Za-z_][A-Za-z0-9_]*(\[[^\]]*\])?\+?="
)
NAME = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*$")
SYSTEM_DIRS = ("/bin/", "/usr/bin/", "/sbin/", "/usr/sbin/")

# Commands that only print, set shell state, wait, or exit. A
# path-qualified spelling counts only in a system directory: a
# local ./true is a script nobody here has read.
NO_OP = {
    ":", "true", "false", "echo", "printf", "pwd", "cd", "pushd",
    "popd", "dirs", "export", "readonly", "declare", "typeset",
    "local", "alias", "unalias", "set", "unset", "shift",
    "umask", "ulimit", "getopts", "read", "mapfile",
    "readarray", "wait", "jobs", "fg", "bg", "disown", "kill",
    "hash", "type", "help", "history", "fc", "bind", "complete",
    "compgen", "compopt", "enable", "suspend", "logout", "exit",
    "return", "break", "continue", "test", "[", "let", "times",
    "caller", "cat", "tac", "head", "tail", "less", "more",
    "ls", "dir", "vdir", "stat", "file", "wc", "du", "df",
    "grep", "egrep", "fgrep", "sort", "uniq", "cut", "tr",
    "fold", "expand", "unexpand", "column", "nl", "od", "xxd",
    "hexdump", "strings", "md5sum", "sha1sum", "sha256sum",
    "sha512sum", "cksum", "sum", "basename", "dirname",
    "realpath", "readlink", "date", "whoami", "id", "groups",
    "hostname", "uname", "arch", "nproc", "printenv", "tty",
    "logname", "users", "who", "uptime", "free", "ps", "seq",
    "yes", "expr", "factor", "numfmt", "which", "whereis",
    "getent", "locale", "tput", "clear", "sleep", "usleep",
    "diff", "cmp", "comm", "join", "paste", "tee", "tree",
    "man", "info", "jq", "rev", "base64", "base32",
    "fmt", "pr", "shuf", "tac",
}
BUILTINS = {
    ":", ".", "[", "alias", "bg", "bind", "break", "builtin",
    "caller", "cd", "command", "compgen", "complete", "compopt",
    "continue", "declare", "dirs", "disown", "echo", "enable",
    "eval", "exec", "exit", "export", "false", "fc", "fg",
    "getopts", "hash", "help", "history", "jobs", "kill",
    "let", "local", "logout", "mapfile", "popd", "printf",
    "pushd", "pwd", "read", "readarray", "readonly", "return",
    "set", "shift", "shopt", "source", "suspend", "test",
    "times", "trap", "true", "type", "typeset", "ulimit",
    "umask", "unalias", "unset", "wait",
}
SHELLS = {"bash", "sh", "dash", "zsh", "ksh", "ash", "mksh", "yash"}
KEYWORDS = {
    "if", "then", "elif", "else", "fi", "while", "until", "do",
    "done", "for", "select", "in", "case", "esac", "function",
    "coproc", "time", "!",
}
SIGNALS = {
    "EXIT", "ERR", "DEBUG", "RETURN", "HUP", "INT", "QUIT",
    "TERM", "KILL", "USR1", "USR2", "PIPE", "ALRM", "CHLD",
    "CONT", "STOP", "TSTP", "TTIN", "TTOU",
}


class ParseError(Exception):
    pass


class Word:
    # parts: ("lit", text, quoted), ("var", name, quoted),
    # ("param", inner, quoted), ("subst", script, quoted),
    # ("arith", inner, quoted), ("procsub", script, quoted),
    # ("glob", text), ("arithcmd", inner), ("cond", inner).
    __slots__ = (
        "text", "dynamic", "substitutions", "parts",
        "array_elements",
    )

    def __init__(
        self, text="", dynamic=False, substitutions=None,
        parts=None,
    ):
        self.text = text
        self.dynamic = dynamic
        self.substitutions = substitutions or []
        if parts is None:
            parts = [("lit", text, True)] if text else []
        self.parts = parts
        self.array_elements = None


class Token:
    __slots__ = ("kind", "value", "word", "heredoc", "fd")

    def __init__(self, kind, value=None, word=None):
        self.kind = kind
        self.value = value
        self.word = word
        self.heredoc = None
        self.fd = None


def extract_substitutions(text):
    """Inner scripts of $(...) and `...` in a raw fragment."""
    scripts = []
    index = 0
    while index < len(text):
        if text.startswith("$(", index) and not text.startswith(
            "$((", index
        ):
            inner, index = balanced(text, index + 1)
            scripts.append(inner)
        elif text[index] == "`":
            end = index + 1
            while end < len(text) and text[end] != "`":
                if text[end] == "\\":
                    end += 1
                end += 1
            scripts.append(
                re.sub(
                    r"\\([$`\\])", r"\1",
                    text[index + 1:end],
                )
            )
            index = end + 1
        elif text[index] == "\\":
            index += 2
        else:
            index += 1
    return scripts


def balanced(text, start):
    """Content and end index of the parenthesized group at start.

    start indexes the opening parenthesis. Quotes, escapes,
    nested groups, arithmetic and conditional expressions,
    parameter expansions, heredoc bodies, comments, and case
    pattern parentheses are honored, so a command substitution
    holding a case statement ends at its own parenthesis.
    """
    depth = 0
    index = start
    command_position = True
    # Case stack entries: [mode, pattern_depth], where mode is
    # "subject", "pattern", or "body".
    cases = []
    heredocs = []
    while index < len(text):
        char = text[index]
        if char == "\\":
            index += 2
            continue
        if char == "'":
            end = text.find("'", index + 1)
            if end < 0:
                raise ParseError("unterminated quote")
            index = end + 1
            command_position = False
            continue
        if char == '"':
            index += 1
            while index < len(text) and text[index] != '"':
                if text[index] == "\\":
                    index += 1
                elif text.startswith("$(", index):
                    _, index = balanced(text, index + 1)
                    continue
                index += 1
            if index >= len(text):
                raise ParseError("unterminated quote")
            index += 1
            command_position = False
            continue
        if char == "`":
            end = index + 1
            while end < len(text) and text[end] != "`":
                if text[end] == "\\":
                    end += 1
                end += 1
            index = end + 1
            command_position = False
            continue
        if char == "#" and (
            index == start + 1
            or text[index - 1] in " \t\n;&|("
        ):
            end = text.find("\n", index)
            index = len(text) if end < 0 else end
            continue
        if text.startswith("<<", index) and not text.startswith(
            "<<<", index
        ):
            match = re.match(
                r"<<(-)?[ \t]*"
                r"(?:'([^']*)'|\"([^\"]*)\"|([A-Za-z_][\w-]*))",
                text[index:],
            )
            if match:
                delimiter = next(
                    group for group in match.groups()[1:]
                    if group is not None
                )
                heredocs.append(
                    (delimiter, bool(match.group(1)))
                )
                index += len(match.group(0))
                command_position = False
                continue
        if char == "\n":
            index += 1
            pending, heredocs = heredocs, []
            for delimiter, strip in pending:
                while index < len(text):
                    end = text.find("\n", index)
                    if end < 0:
                        end = len(text)
                    line = text[index:end]
                    index = min(end + 1, len(text))
                    check = line.lstrip("\t") if strip else line
                    if check == delimiter:
                        break
            command_position = True
            continue
        if text.startswith("((", index) and command_position \
                and index > start + 1:
            _, end = balanced(text, index + 1)
            if text[end:end + 1] == ")":
                end += 1
            index = end
            command_position = False
            continue
        if text.startswith("[[", index) and command_position:
            end = text.find("]]", index + 2)
            if end < 0:
                raise ParseError("unterminated conditional")
            index = end + 2
            command_position = False
            continue
        if text.startswith("${", index):
            depth_brace = 0
            end = index + 1
            while end < len(text):
                if text[end] == "{":
                    depth_brace += 1
                elif text[end] == "}":
                    depth_brace -= 1
                    if depth_brace == 0:
                        break
                end += 1
            index = end + 1
            command_position = False
            continue
        if cases and cases[-1][0] == "pattern":
            if char == "(":
                cases[-1][1] += 1
                index += 1
                continue
            if char == ")":
                if cases[-1][1] > 0:
                    cases[-1][1] -= 1
                else:
                    cases[-1][0] = "body"
                    command_position = True
                index += 1
                continue
        if char == "(":
            depth += 1
            index += 1
            command_position = True
            continue
        if char == ")":
            depth -= 1
            index += 1
            if depth == 0:
                return text[start + 1:index - 1], index
            command_position = False
            continue
        if text.startswith((";;&", ";;", ";&"), index):
            if cases and cases[-1][0] == "body":
                cases[-1][0] = "pattern"
                cases[-1][1] = 0
            index += 3 if text.startswith(";;&", index) else 2
            command_position = True
            continue
        if text.startswith(("&&", "||"), index):
            index += 2
            command_position = True
            continue
        if char in ";&|{":
            index += 1
            command_position = True
            continue
        match = re.match(r"[A-Za-z_][A-Za-z0-9_]*", text[index:])
        if match:
            word = match.group(0)
            following = text[index + len(word):index + len(word) + 1]
            if following in ("", " ", "\t", "\n", ";", "&",
                             "|", "(", ")"):
                if word == "case" and command_position:
                    cases.append(["subject", 0])
                elif word == "in" and cases and \
                        cases[-1][0] == "subject":
                    cases[-1][0] = "pattern"
                elif word == "esac" and cases and \
                        cases[-1][0] in ("pattern", "body"):
                    cases.pop()
                command_position = word in (
                    "then", "do", "else", "if", "elif",
                    "while", "until", "for", "!", "time",
                    "coproc",
                )
            else:
                command_position = False
            index += len(word)
            continue
        if char not in " \t\r":
            command_position = False
        index += 1
    raise ParseError("unterminated parenthesis")


class Lexer:
    def __init__(self, text):
        self.text = text
        self.index = 0
        self.tokens = []
        self.heredocs = []
        self.command_position = True

    def peek(self, offset=0):
        at = self.index + offset
        return self.text[at] if at < len(self.text) else ""

    def emit(self, kind, value=None, word=None):
        self.tokens.append(Token(kind, value, word))
        if kind == "op" and value in (
            ";", "&", "|", "&&", "||", "(", "{", "\n", ";;",
            ";&", ";;&", ")",
        ):
            # ")" also ends a case pattern and a function
            # definition header; a command follows both.
            self.command_position = True
        elif kind == "word" and word.text in (
            "then", "do", "else", "!", "time", "coproc",
            "if", "elif", "while", "until", "for",
        ) and not word.dynamic:
            # A condition or an arithmetic for header follows
            # these keywords, so (( and [[ open a command.
            self.command_position = True
        elif (
            kind == "word"
            and word.text == "-p"
            and len(self.tokens) >= 2
            and self.tokens[-2].kind == "word"
            and self.tokens[-2].word.text == "time"
        ):
            self.command_position = True
        elif (
            kind == "word"
            and len(self.tokens) >= 2
            and self.tokens[-2].kind == "word"
            and self.tokens[-2].word.text in (
                "function", "coproc",
            )
            and self.text[self.index:].lstrip(" \t").startswith(
                ("((", "[[")
            )
        ):
            # The body of a named function or coproc.
            self.command_position = True
        else:
            self.command_position = False
        return self.tokens[-1]

    def run(self):
        while self.index < len(self.text):
            char = self.peek()
            if char in " \t\r":
                self.index += 1
                continue
            if char == "\n":
                self.index += 1
                self.emit("op", "\n")
                self.read_heredocs()
                continue
            if char == "#":
                while self.peek() not in ("", "\n"):
                    self.index += 1
                continue
            if self.command_position and self.text.startswith(
                "((", self.index
            ):
                self.emit("word", word=self.arithmetic())
                continue
            if self.command_position and self.text.startswith(
                "[[", self.index
            ) and self.peek(2) in " \t\n":
                self.emit("word", word=self.conditional())
                continue
            operator = self.operator()
            if operator:
                continue
            if self.redirection():
                continue
            word = self.word()
            if word is None:
                raise ParseError(f"cannot lex at {self.index}")
            self.emit("word", word=word)
        self.read_heredocs()
        return self.tokens

    def operator(self):
        for op in (";;&", ";;", ";&", "&&", "||", "|&"):
            if self.text.startswith(op, self.index):
                self.index += len(op)
                self.emit("op", "|" if op == "|&" else op)
                return True
        char = self.peek()
        if char in ";&|()":
            self.index += 1
            self.emit("op", char)
            return True
        if char in "{}":
            following = self.peek(1)
            if following in " \t\n;&|()" or following == "":
                self.index += 1
                self.emit("op", char)
                return True
        return False

    def redirection(self):
        match = re.match(
            r"(\d*)(<<<|<<-|<<|>>|<>|>\||>&|<&|&>>|&>|>|<)",
            self.text[self.index:],
        )
        if not match:
            return False
        operator = match.group(2)
        following = self.peek(len(match.group(0)))
        if operator in ("<", ">") and following == "(":
            return False
        self.index += len(match.group(0))
        token = self.emit("redir", operator)
        token.fd = match.group(1) or None
        while self.peek() in " \t":
            self.index += 1
        if self.peek() in ("", "\n", ";", "&", "|", "(", ")"):
            raise ParseError("redirection without a target")
        target = self.word()
        token.word = target
        if operator in ("<<", "<<-"):
            token.heredoc = {
                "delimiter": target.text,
                "quoted": target.dynamic is False
                and self.heredoc_quoted,
                "strip": operator == "<<-",
                "body": "",
            }
            self.heredocs.append(token)
        return True

    def read_heredocs(self):
        pending, self.heredocs = self.heredocs, []
        for token in pending:
            delimiter = token.heredoc["delimiter"]
            lines = []
            while self.index < len(self.text):
                end = self.text.find("\n", self.index)
                if end < 0:
                    end = len(self.text)
                line = self.text[self.index:end]
                self.index = min(end + 1, len(self.text))
                check = line.lstrip("\t") if token.heredoc[
                    "strip"
                ] else line
                if check == delimiter:
                    break
                lines.append(line)
            token.heredoc["body"] = "\n".join(lines)

    def arithmetic(self):
        inner, end = balanced(self.text, self.index + 1)
        # balanced() stops at the first closing parenthesis of
        # the pair; the second one closes the arithmetic command.
        if self.text[end:end + 1] != ")":
            raise ParseError("unterminated arithmetic")
        self.index = end + 1
        return Word(
            "((" + inner + "))",
            substitutions=extract_substitutions(inner),
            parts=[("arithcmd", inner)],
        )

    def conditional(self):
        end = self.text.find("]]", self.index + 2)
        if end < 0:
            raise ParseError("unterminated conditional")
        inner = self.text[self.index + 2:end]
        self.index = end + 2
        return Word(
            "[[" + inner + "]]",
            substitutions=extract_substitutions(inner),
            parts=[("cond", inner)],
        )

    def word(self):
        text = []
        parts = []
        substitutions = []
        dynamic = False
        self.heredoc_quoted = False
        started = False

        def add_lit(chunk, quoted):
            if not chunk:
                return
            text.append(chunk)
            if (
                parts
                and parts[-1][0] == "lit"
                and parts[-1][2] == quoted
            ):
                parts[-1] = (
                    "lit", parts[-1][1] + chunk, quoted,
                )
            else:
                parts.append(("lit", chunk, quoted))

        def add_part(part):
            text.append("\0")
            parts.append(part)

        while self.index < len(self.text):
            char = self.peek()
            if char in " \t\r\n;&|<>()":
                if char in "<>" and self.peek(1) == "(" and (
                    not started or text[-1:] == ["="]
                ):
                    inner, end = balanced(
                        self.text, self.index + 1
                    )
                    substitutions.append(inner)
                    dynamic = True
                    add_part(("procsub", inner, False))
                    self.index = end
                    started = True
                    continue
                break
            if char == "\\":
                following = self.peek(1)
                if following == "\n":
                    self.index += 2
                    continue
                if following == "":
                    self.index += 1
                    break
                add_lit(following, True)
                self.index += 2
                started = True
                continue
            if char == "'":
                end = self.text.find("'", self.index + 1)
                if end < 0:
                    raise ParseError("unterminated quote")
                add_lit(self.text[self.index + 1:end], True)
                if end == self.index + 1:
                    parts.append(("lit", "", True))
                self.heredoc_quoted = True
                self.index = end + 1
                started = True
                continue
            if char == '"' or (
                char == "$" and self.peek(1) == '"'
            ):
                # A $"..." locale string reads as a plain
                # double-quoted string here.
                if char == "$":
                    self.index += 1
                self.heredoc_quoted = True
                self.index += 1
                quoted_any = False
                while True:
                    char = self.peek()
                    if char == "":
                        raise ParseError("unterminated quote")
                    if char == '"':
                        self.index += 1
                        break
                    quoted_any = True
                    if char == "\\" and self.peek(1) in '$`"\\\n':
                        if self.peek(1) != "\n":
                            add_lit(self.peek(1), True)
                        self.index += 2
                        continue
                    if char in "$`":
                        chunk, subs, dyn, part = (
                            self.expansion(True)
                        )
                        if part is None:
                            add_lit(chunk, True)
                        else:
                            add_part(part)
                        substitutions.extend(subs)
                        dynamic = dynamic or dyn
                        continue
                    add_lit(char, True)
                    self.index += 1
                if not quoted_any:
                    parts.append(("lit", "", True))
                started = True
                continue
            if char == "$" and self.peek(1) == "'":
                end = self.index + 2
                decoded = []
                escapes = {
                    "n": "\n", "t": "\t", "r": "\r", "\\": "\\",
                    "'": "'", '"': '"', "a": "\a", "b": "\b",
                    "f": "\f", "v": "\v", "e": "\x1b",
                }
                while end < len(self.text) and self.text[end] != "'":
                    if self.text[end] == "\\" and end + 1 < len(
                        self.text
                    ):
                        esc = self.text[end + 1]
                        rest = self.text[end + 2:]
                        if esc in "xX":
                            match = re.match(
                                r"[0-9A-Fa-f]{1,2}", rest
                            )
                            if match:
                                decoded.append(chr(int(
                                    match.group(0), 16
                                )))
                                end += 2 + len(match.group(0))
                                continue
                        if esc in "uU":
                            width = 4 if esc == "u" else 8
                            match = re.match(
                                r"[0-9A-Fa-f]{1,%d}" % width,
                                rest,
                            )
                            if match:
                                try:
                                    decoded.append(chr(int(
                                        match.group(0), 16
                                    )))
                                except ValueError:
                                    decoded.append("?")
                                end += 2 + len(match.group(0))
                                continue
                        if esc == "c" and rest:
                            decoded.append(chr(
                                ord(rest[0].upper()) & 31
                            ))
                            end += 3
                            continue
                        if esc in "01234567":
                            match = re.match(
                                r"[0-7]{1,3}",
                                self.text[end + 1:],
                            )
                            decoded.append(chr(int(
                                match.group(0), 8
                            ) & 255))
                            end += 1 + len(match.group(0))
                            continue
                        decoded.append(escapes.get(esc, esc))
                        end += 2
                    else:
                        decoded.append(self.text[end])
                        end += 1
                if end >= len(self.text):
                    raise ParseError("unterminated quote")
                add_lit("".join(decoded), True)
                if not decoded:
                    parts.append(("lit", "", True))
                self.heredoc_quoted = True
                self.index = end + 1
                started = True
                continue
            if char in "$`":
                chunk, subs, dyn, part = self.expansion(False)
                if part is None:
                    add_lit(chunk, False)
                else:
                    add_part(part)
                substitutions.extend(subs)
                dynamic = dynamic or dyn
                started = True
                continue
            if char in "*?[":
                dynamic = True
                text.append(char)
                parts.append(("glob", char))
                self.index += 1
                started = True
                continue
            if char == "(" and text and text[-1] in "?*+@!":
                inner, end = balanced(self.text, self.index)
                chunk = "(" + inner + ")"
                text.append(chunk)
                parts.append(("glob", chunk))
                dynamic = True
                substitutions.extend(extract_substitutions(inner))
                self.index = end
                started = True
                continue
            add_lit(char, False)
            self.index += 1
            started = True
        if not started:
            return None
        return Word(
            "".join(text), dynamic, substitutions, parts
        )

    def expansion(self, quoted):
        char = self.peek()
        if char == "`":
            end = self.index + 1
            while end < len(self.text) and self.text[end] != "`":
                if self.text[end] == "\\":
                    end += 1
                end += 1
            if end >= len(self.text):
                raise ParseError("unterminated backquote")
            inner = re.sub(
                r"\\([$`\\])", r"\1",
                self.text[self.index + 1:end],
            )
            self.index = end + 1
            return "\0", [inner], True, ("subst", inner, quoted)
        following = self.peek(1)
        if following == "(":
            if self.peek(2) == "(":
                # Arithmetic expansion: $(( ... )) with nested
                # parentheses. balanced() from the first '('
                # stops one short of the closing pair.
                inner, end = balanced(self.text, self.index + 1)
                if self.text[end:end + 1] == ")":
                    end += 1
                if inner.startswith("(") and inner.endswith(")"):
                    inner = inner[1:-1]
                self.index = end
                return (
                    "\0",
                    extract_substitutions(inner),
                    True,
                    ("arith", inner, quoted),
                )
            inner, end = balanced(self.text, self.index + 1)
            self.index = end
            return (
                "\0", [inner], True,
                ("subst", inner, quoted),
            )
        if following == "{":
            depth = 0
            end = self.index + 1
            quote = ""
            while end < len(self.text):
                char = self.text[end]
                if quote:
                    if char == quote:
                        quote = ""
                    elif char == "\\" and quote == '"':
                        end += 1
                elif char in "'\"":
                    quote = char
                elif char == "\\":
                    end += 1
                elif char == "{":
                    depth += 1
                elif char == "}":
                    depth -= 1
                    if depth == 0:
                        break
                end += 1
            if end >= len(self.text):
                raise ParseError("unterminated expansion")
            inner = self.text[self.index + 2:end]
            self.index = end + 1
            return (
                "\0",
                extract_substitutions(inner),
                True,
                ("param", inner, quoted),
            )
        match = re.match(
            r"\$([A-Za-z_][A-Za-z0-9_]*|[0-9@*#?$!_-])",
            self.text[self.index:],
        )
        if match:
            self.index += len(match.group(0))
            return (
                "\0", [], True,
                ("var", match.group(1), quoted),
            )
        self.index += 1
        return "$", [], False, None


class Parser:
    def __init__(self, tokens):
        self.tokens = tokens
        self.index = 0

    def peek(self, offset=0):
        at = self.index + offset
        if at < len(self.tokens):
            return self.tokens[at]
        return Token("eof")

    def take(self):
        token = self.peek()
        self.index += 1
        return token

    def at_op(self, *values):
        token = self.peek()
        return token.kind == "op" and token.value in values

    def at_word(self, *values):
        token = self.peek()
        return (
            token.kind == "word"
            and not token.word.dynamic
            and token.word.text in values
        )

    def expect_op(self, value):
        if not self.at_op(value):
            raise ParseError(f"want {value}")
        self.take()

    def expect_word(self, value):
        if not self.at_word(value):
            raise ParseError(f"want {value}")
        self.take()

    def skip_separators(self):
        while self.at_op(";", "\n"):
            self.take()

    def parse(self):
        node = self.parse_list(set(), set())
        if self.peek().kind != "eof":
            raise ParseError("trailing tokens")
        return node

    def parse_list(self, stop_words, stop_ops):
        items = []
        connector = ";"
        while True:
            self.skip_separators()
            if (
                self.peek().kind == "eof"
                or self.at_op(*stop_ops)
                or self.at_word(*stop_words)
            ):
                break
            pipeline = self.parse_pipeline(stop_words, stop_ops)
            background = self.at_op("&")
            items.append((connector, pipeline, background))
            if self.at_op("&&", "||"):
                connector = self.take().value
                self.skip_separators()
                continue
            if self.at_op("&"):
                self.take()
                connector = ";"
                continue
            if self.at_op(";", "\n"):
                connector = ";"
                continue
            if (
                self.peek().kind == "eof"
                or self.at_op(*stop_ops)
                or self.at_word(*stop_words)
            ):
                break
            raise ParseError("want a separator")
        return ("list", items)

    def parse_pipeline(self, stop_words, stop_ops):
        negate = False
        while self.at_word("!", "time"):
            if self.at_word("!"):
                negate = not negate
            self.take()
            if self.at_word("-p") and self.peek(1).kind == "word":
                self.take()
        stages = [self.parse_command(stop_words, stop_ops)]
        while self.at_op("|"):
            self.take()
            self.skip_separators()
            while self.at_word("!", "time"):
                self.take()
            stages.append(
                self.parse_command(stop_words, stop_ops)
            )
        return ("pipeline", negate, stages)

    def trailing_redirections(self, node):
        redirections = []
        while self.peek().kind == "redir":
            redirections.append(self.take())
        if redirections:
            return ("redirected", node, redirections)
        return node

    def parse_command(self, stop_words, stop_ops):
        if self.at_op("("):
            self.take()
            node = self.parse_list(set(), {")"})
            self.expect_op(")")
            return self.trailing_redirections(("subshell", node))
        if self.at_op("{"):
            self.take()
            node = self.parse_list(set(), {"}"})
            self.expect_op("}")
            return self.trailing_redirections(("group", node))
        if self.at_word("if"):
            self.take()
            branches = []
            condition = self.parse_list({"then"}, set())
            self.expect_word("then")
            body = self.parse_list({"elif", "else", "fi"}, set())
            branches.append((condition, body))
            while self.at_word("elif"):
                self.take()
                condition = self.parse_list({"then"}, set())
                self.expect_word("then")
                body = self.parse_list(
                    {"elif", "else", "fi"}, set()
                )
                branches.append((condition, body))
            otherwise = None
            if self.at_word("else"):
                self.take()
                otherwise = self.parse_list({"fi"}, set())
            self.expect_word("fi")
            return self.trailing_redirections(
                ("if", branches, otherwise)
            )
        if self.at_word("while", "until"):
            kind = self.take().word.text
            condition = self.parse_list({"do"}, set())
            self.expect_word("do")
            body = self.parse_list({"done"}, set())
            self.expect_word("done")
            return self.trailing_redirections(
                (kind, condition, body)
            )
        if self.at_word("for", "select"):
            kind = self.take().word.text
            header = []
            while not (
                self.peek().kind == "eof"
                or self.at_op(";", "\n")
                or self.at_word("do")
            ):
                header.append(self.take())
            self.skip_separators()
            self.expect_word("do")
            body = self.parse_list({"done"}, set())
            self.expect_word("done")
            if (
                kind == "for"
                and header
                and header[0].kind == "word"
                and header[0].word.parts
                and header[0].word.parts[0][0] == "arithcmd"
            ):
                return self.trailing_redirections(
                    ("forarith", header, body)
                )
            return self.trailing_redirections(
                (kind, header, body)
            )
        if self.at_word("case"):
            self.take()
            subject = self.take()
            if subject.kind != "word":
                raise ParseError("case without a subject")
            self.skip_separators()
            if self.at_word("in"):
                self.take()
            branches = []
            while True:
                self.skip_separators()
                if self.at_word("esac"):
                    self.take()
                    break
                if self.at_op("("):
                    self.take()
                patterns = []
                while not self.at_op(")"):
                    token = self.take()
                    if token.kind == "eof":
                        raise ParseError("unterminated case")
                    if token.kind == "word":
                        patterns.append(token.word)
                self.expect_op(")")
                body = self.parse_list(
                    {"esac"}, {";;", ";&", ";;&"}
                )
                terminator = None
                if self.at_op(";;", ";&", ";;&"):
                    terminator = self.take().value
                branches.append((patterns, body, terminator))
            return self.trailing_redirections(
                ("case", subject.word, branches)
            )
        if self.at_word("function"):
            self.take()
            name = self.take()
            if name.kind != "word":
                raise ParseError("function without a name")
            if self.at_op("("):
                self.take()
                self.expect_op(")")
            self.skip_separators()
            body = self.parse_command(stop_words, stop_ops)
            return self.trailing_redirections(
                ("function", name.word, body)
            )
        if self.at_word("coproc"):
            self.take()
            if (
                self.peek().kind == "word"
                and NAME.match(self.peek().word.text)
                and self.peek(1).kind == "op"
                and self.peek(1).value in ("{", "(")
            ):
                self.take()
            body = self.parse_command(stop_words, stop_ops)
            return self.trailing_redirections(("coproc", body))
        if (
            self.peek().kind == "word"
            and (
                NAME.match(self.peek().word.text)
                or self.peek().word.dynamic
            )
            and self.peek(1).kind == "op"
            and self.peek(1).value == "("
            and self.peek(2).kind == "op"
            and self.peek(2).value == ")"
        ):
            name = self.take().word
            self.take()
            self.take()
            self.skip_separators()
            body = self.parse_command(stop_words, stop_ops)
            return self.trailing_redirections(
                ("function", name, body)
            )
        return self.parse_simple(stop_words, stop_ops)

    def parse_simple(self, stop_words, stop_ops):
        words = []
        redirections = []
        while True:
            token = self.peek()
            if token.kind == "redir":
                redirections.append(self.take())
                continue
            if token.kind != "word":
                break
            if not words and self.at_word(*stop_words):
                break
            word = self.take().word
            words.append(word)
            if ASSIGNMENT.match(word.text) and self.at_op("("):
                # An array assignment: elements are words, and
                # their substitutions still run.
                self.take()
                word.array_elements = []
                depth = 1
                while depth:
                    inner = self.take()
                    if inner.kind == "eof":
                        raise ParseError("unterminated array")
                    if inner.kind == "op" and inner.value == "(":
                        depth += 1
                    elif inner.kind == "op" and inner.value == ")":
                        depth -= 1
                    elif inner.kind == "word":
                        word.substitutions.extend(
                            inner.word.substitutions
                        )
                        if depth == 1:
                            word.array_elements.append(
                                inner.word
                            )
        if not words and not redirections:
            raise ParseError("empty command")
        return ("simple", words, redirections)


class Result:
    __slots__ = ("builds", "status", "exits")

    def __init__(self, builds=False, status=None, exits=None):
        self.builds = builds
        # status: 0, 1 for a known non-zero, or None.
        self.status = status
        # exits: None, "exit", "return", or "exec".
        self.exits = exits


def command_name(word):
    """The bare name of a command word, or None when unknown.

    A bare name and a system-directory path name the system
    command; any other path is a script whose contents are
    unknown here.
    """
    text = word.text
    if text == "[":
        return text
    if word.dynamic:
        return None
    if "/" not in text:
        return text
    normalized = posixpath.normpath(text)
    if normalized.startswith("//"):
        normalized = "/" + normalized.lstrip("/")
    for directory in SYSTEM_DIRS:
        if normalized.startswith(directory):
            rest = normalized[len(directory):]
            if "/" not in rest:
                return rest
    return None


def plain(words):
    return [word.text for word in words]


UNKNOWN = object()


class ExpansionError(Exception):
    pass


def cap_values(values):
    """A frozenset of possible values, or None when unknown."""
    if values is None:
        return None
    values = frozenset(values)
    if len(values) > 8:
        return None
    return values


def wrap_int64(value):
    value %= 1 << 64
    if value >= 1 << 63:
        value -= 1 << 64
    return value


POSIX_CLASSES = {
    "alpha": "A-Za-z",
    "digit": "0-9",
    "alnum": "A-Za-z0-9",
    "upper": "A-Z",
    "lower": "a-z",
    "space": r"\s",
    "blank": " \t",
    "punct": r"!-/:-@\[-`{-~",
    "xdigit": "A-Fa-f0-9",
    "cntrl": r"\x00-\x1f\x7f",
    "print": r"\x20-\x7e",
    "graph": r"\x21-\x7e",
}


def pattern_to_regex(pattern):
    """Regex for a shell glob pattern, extglob included."""
    out = []
    index = 0
    while index < len(pattern):
        char = pattern[index]
        if char == "\\" and index + 1 < len(pattern):
            out.append(re.escape(pattern[index + 1]))
            index += 2
            continue
        if char in "?*+@!" and pattern[index + 1:index + 2] == "(":
            end = index + 2
            depth = 1
            while end < len(pattern) and depth:
                if pattern[end] == "(":
                    depth += 1
                elif pattern[end] == ")":
                    depth -= 1
                end += 1
            if depth:
                out.append(re.escape(char))
                index += 1
                continue
            inner = pattern[index + 2:end - 1]
            alternatives = []
            depth = 0
            start = 0
            for at, piece in enumerate(inner):
                if piece == "(":
                    depth += 1
                elif piece == ")":
                    depth -= 1
                elif piece == "|" and depth == 0:
                    alternatives.append(inner[start:at])
                    start = at + 1
            alternatives.append(inner[start:])
            group = "(?:%s)" % "|".join(
                pattern_to_regex(alt) for alt in alternatives
            )
            if char == "?":
                out.append(group + "?")
            elif char == "*":
                out.append(group + "*")
            elif char == "+":
                out.append(group + "+")
            elif char == "@":
                out.append(group)
            else:
                out.append("(?!(?:%s)$).*" % group[3:-1])
            index = end
            continue
        if char == "*":
            out.append(".*")
        elif char == "?":
            out.append(".")
        elif char == "[":
            end = index + 1
            if pattern[end:end + 1] in ("!", "^"):
                end += 1
            if pattern[end:end + 1] == "]":
                end += 1
            while end < len(pattern) and pattern[end] != "]":
                end += 1
            if end >= len(pattern):
                out.append(re.escape(char))
                index += 1
                continue
            body = pattern[index + 1:end]
            negated = body.startswith(("!", "^"))
            if negated:
                body = body[1:]
            for name, replacement in POSIX_CLASSES.items():
                body = body.replace(
                    "[:%s:]" % name, replacement
                )
            body = body.replace("\\", "\\\\")
            out.append(
                "[%s%s]" % ("^" if negated else "", body)
            )
            index = end + 1
            continue
        else:
            out.append(re.escape(char))
        index += 1
    return "".join(out)


def pattern_match(pattern, text):
    try:
        return re.fullmatch(
            pattern_to_regex(pattern), text, re.DOTALL
        ) is not None
    except re.error:
        return fnmatch.fnmatchcase(text, pattern)


def decode_escapes(text, ansi_c=False):
    """Backslash escapes in echo -e, printf, and $'...' text."""
    escapes = {
        "n": "\n", "t": "\t", "r": "\r", "\\": "\\",
        "a": "\a", "b": "\b", "f": "\f", "v": "\v",
        "e": "\x1b", "'": "'", '"': '"',
    }
    out = []
    index = 0
    while index < len(text):
        if text[index] != "\\" or index + 1 >= len(text):
            out.append(text[index])
            index += 1
            continue
        esc = text[index + 1]
        rest = text[index + 2:]
        if esc == "c" and not ansi_c:
            break
        if esc in "xX":
            match = re.match(r"[0-9A-Fa-f]{1,2}", rest)
            if match:
                out.append(chr(int(match.group(0), 16)))
                index += 2 + len(match.group(0))
                continue
        if esc in "uU" and ansi_c:
            width = 4 if esc == "u" else 8
            match = re.match(
                r"[0-9A-Fa-f]{1,%d}" % width, rest
            )
            if match:
                try:
                    out.append(chr(int(match.group(0), 16)))
                except ValueError:
                    out.append("?")
                index += 2 + len(match.group(0))
                continue
        if esc == "0" or (ansi_c and esc in "01234567"):
            match = re.match(
                r"[0-7]{1,3}", text[index + 1:]
            )
            if match:
                out.append(chr(int(match.group(0), 8) & 255))
                index += 1 + len(match.group(0))
                continue
        if esc in escapes:
            out.append(escapes[esc])
        else:
            out.append(esc if ansi_c else "\\" + esc)
        index += 2
    return "".join(out)


class Evaluator:
    def __init__(self):
        self.functions = {}
        self.aliases = {}
        self.expand_aliases = False
        self.calling = set()
        self.depth = 0
        self.output_depth = 0
        self.arith_depth = 0
        self.loop_evals = 0
        # variables: name -> frozenset of possible values, or
        # None for known unset; absent means unknown (the
        # environment may set it). Arrays and associative
        # arrays follow the same convention.
        self.variables = {}
        self.arrays = {}
        self.assoc = {}
        self.exported = set()
        self.readonly = set()
        self.integer = set()
        self.namerefs = {}
        self.hashes = {}
        self.positional = None
        self.nounset = True
        self.errexit = True
        self.pipefail = True
        self.locals_stack = []
        self.stdin_source = None

    def snapshot(self):
        return (
            dict(self.functions),
            dict(self.aliases),
            self.expand_aliases,
            dict(self.variables),
            dict(self.arrays),
            {k: dict(v) if v is not None else None
             for k, v in self.assoc.items()},
            set(self.exported),
            set(self.readonly),
            set(self.integer),
            dict(self.namerefs),
            dict(self.hashes),
            list(self.positional)
            if self.positional is not None else None,
            self.nounset,
            self.errexit,
            self.pipefail,
            self.stdin_source,
        )

    def restore(self, snap):
        (
            self.functions,
            self.aliases,
            self.expand_aliases,
            self.variables,
            self.arrays,
            self.assoc,
            self.exported,
            self.readonly,
            self.integer,
            self.namerefs,
            self.hashes,
            self.positional,
            self.nounset,
            self.errexit,
            self.pipefail,
            self.stdin_source,
        ) = (
            dict(snap[0]), dict(snap[1]), snap[2],
            dict(snap[3]), dict(snap[4]),
            {k: dict(v) if v is not None else None
             for k, v in snap[5].items()},
            set(snap[6]), set(snap[7]), set(snap[8]),
            dict(snap[9]), dict(snap[10]),
            list(snap[11]) if snap[11] is not None else None,
            snap[12], snap[13], snap[14], snap[15],
        )

    def merge(self, snaps):
        """State after one of several possible paths ran."""
        if not snaps:
            return
        if len(snaps) == 1:
            self.restore(snaps[0])
            return
        merged = []
        for index in range(len(snaps[0])):
            values = [snap[index] for snap in snaps]
            if index in (3, 4, 5, 9, 10):
                # Mappings: a key keeps its value only when
                # every path agrees; variable possibilities
                # union instead of vanishing.
                keys = set()
                for value in values:
                    keys.update(value)
                result = {}
                for key in keys:
                    entries = [
                        value.get(key, UNKNOWN)
                        for value in values
                    ]
                    if all(
                        entry is entries[0]
                        or entry == entries[0]
                        for entry in entries
                    ):
                        if entries[0] is not UNKNOWN:
                            result[key] = entries[0]
                    elif index == 3 and all(
                        isinstance(entry, frozenset)
                        for entry in entries
                    ):
                        union = cap_values(
                            set().union(*entries)
                        )
                        if union is not None:
                            result[key] = union
                merged.append(result)
            elif index in (6, 7, 8):
                merged.append(set.intersection(*values))
            elif index in (11, 15):
                if all(value == values[0] for value in values):
                    merged.append(values[0])
                else:
                    merged.append(None)
            elif index == 2:
                merged.append(all(values))
            elif index in (12, 13, 14):
                merged.append(
                    values[0]
                    if all(v == values[0] for v in values)
                    else False
                )
            else:
                merged.append(
                    values[0]
                    if all(v == values[0] for v in values)
                    else {}
                )
        self.restore(tuple(merged))

    def scoped(self, node, live, definite):
        snap = self.snapshot()
        try:
            return self.evaluate(node, live, definite)
        finally:
            self.restore(snap)

    def script_builds(self, script, fresh=False, persist=False):
        if self.depth > 20:
            return True
        self.depth += 1
        snap = self.snapshot()
        if fresh:
            self.variables = {
                name: value
                for name, value in self.variables.items()
                if name in self.exported and value is not None
            }
            self.arrays = {}
            self.assoc = {}
            self.functions = {}
            self.aliases = {}
            self.expand_aliases = False
            self.hashes = {}
            self.namerefs = {}
            self.readonly = set()
            self.integer = set()
            self.positional = None
            self.nounset = False
            self.errexit = False
            self.pipefail = False
        try:
            node = Parser(Lexer(script).run()).parse()
            result = self.evaluate(node, True, True)
            return result.builds
        except ParseError:
            return fallback_builds(script, self)
        except ExpansionError:
            return False
        finally:
            if not persist or fresh:
                self.restore(snap)
            self.depth -= 1

    def substitutions_build(self, words, redirections=()):
        scripts = []
        for word in words:
            scripts.extend(word.substitutions)
        for token in redirections:
            if token.word:
                scripts.extend(token.word.substitutions)
            if token.heredoc and not token.heredoc["quoted"]:
                scripts.extend(
                    extract_substitutions(token.heredoc["body"])
                )
        return any(self.script_builds(script) for script in scripts)

    # -- variable state -------------------------------------

    def deref(self, name):
        seen = set()
        while name in self.namerefs and name not in seen:
            seen.add(name)
            name = self.namerefs[name]
        return name

    def get_var(self, name):
        name = self.deref(name)
        if name in self.variables:
            return self.variables[name]
        if name in self.arrays:
            array = self.arrays[name]
            if array is None:
                return None
            if not array:
                return frozenset({""})
            return array[0]
        if name in self.assoc:
            return None if self.assoc[name] is None else UNKNOWN
        return UNKNOWN

    def set_var(self, name, values, append=False):
        """values: frozenset, None (unset), or UNKNOWN."""
        name = self.deref(name)
        if name in self.readonly:
            current = self.get_var(name)
            if values is UNKNOWN or current != values:
                return False
        if values is UNKNOWN:
            self.variables.pop(name, None)
            self.arrays.pop(name, None)
            self.assoc.pop(name, None)
            return True
        if append and values is not None:
            current = self.get_var(name)
            if isinstance(current, frozenset):
                values = cap_values(
                    old + new
                    for old in current for new in values
                )
                if values is None:
                    return self.set_var(name, UNKNOWN)
            elif current is UNKNOWN:
                return self.set_var(name, UNKNOWN)
        if name in self.integer and values is not None:
            converted = set()
            for value in values:
                numbers = self.arith_values(value)
                if numbers is None:
                    return self.set_var(name, UNKNOWN)
                converted.update(str(n) for n in numbers)
            values = cap_values(converted)
            if values is None:
                return self.set_var(name, UNKNOWN)
        self.variables[name] = values
        if values is not None:
            self.arrays.pop(name, None)
            self.assoc.pop(name, None)
        return True

    def unset_var(self, name):
        name = self.deref(name)
        self.variables[name] = None
        self.arrays[name] = None
        self.assoc[name] = None
        self.exported.discard(name)
        self.readonly.discard(name)
        self.integer.discard(name)

    def mark_unknown(self, name):
        name = self.deref(name)
        self.variables.pop(name, None)
        self.arrays.pop(name, None)
        self.assoc.pop(name, None)

    def set_array(self, name, elements, append=False):
        name = self.deref(name)
        if name in self.readonly:
            return False
        if elements is UNKNOWN:
            self.mark_unknown(name)
            return True
        if append:
            current = self.arrays.get(name, UNKNOWN)
            if isinstance(current, tuple):
                elements = list(current) + list(elements)
            elif current is not None:
                self.mark_unknown(name)
                return True
        self.arrays[name] = tuple(elements)
        self.variables.pop(name, None)
        self.assoc.pop(name, None)
        return True

    def positional_values(self, index):
        if self.positional is None:
            return UNKNOWN
        if index == 0 or index > len(self.positional):
            return None
        return self.positional[index - 1]

    # -- word resolution ------------------------------------

    def resolve_fragment(self, text):
        """Possible values of a raw expansion fragment.

        The fragment is the inside of a parameter operand, a
        conditional word, or a heredoc body: quotes and
        expansions resolve, whitespace stays.
        """
        values = {""}
        index = 0
        while index < len(text):
            char = text[index]
            chunk = None
            if char == "'":
                end = text.find("'", index + 1)
                if end < 0:
                    return None
                chunk = {text[index + 1:end]}
                index = end + 1
            elif char == "\\" and index + 1 < len(text):
                chunk = {text[index + 1]}
                index += 2
            elif char == '"':
                end = index + 1
                inner = []
                while end < len(text) and text[end] != '"':
                    if text[end] == "\\" and end + 1 < len(text) \
                            and text[end + 1] in '$`"\\\n':
                        if text[end + 1] != "\n":
                            inner.append(text[end + 1])
                        end += 2
                    else:
                        inner.append(text[end])
                        end += 1
                if end >= len(text):
                    return None
                chunk = self.resolve_fragment("".join(inner)) \
                    if "$" in "".join(inner) or "`" in "".join(inner) \
                    else {"".join(inner)}
                # The inner text kept its expansions verbatim
                # apart from the escapes handled above, except
                # that a backslash before $ was consumed; that
                # shape resolves as unknown rather than wrong.
                if "\\$" in text[index:end] or "\\`" in text[index:end]:
                    return None
                index = end + 1
            elif char in "$`":
                chunk, index = self.resolve_expansion_at(
                    text, index
                )
                if chunk is None:
                    return None
            else:
                end = index
                while end < len(text) and text[end] not in "'\"\\$`":
                    end += 1
                chunk = {text[index:end]}
                index = end
            if chunk is None:
                return None
            values = cap_values(
                old + new for old in values for new in chunk
            )
            if values is None:
                return None
        return frozenset(values)

    def resolve_expansion_at(self, text, index):
        """Value set and end index of the expansion at index."""
        if text[index] == "`":
            end = index + 1
            while end < len(text) and text[end] != "`":
                if text[end] == "\\":
                    end += 1
                end += 1
            if end >= len(text):
                return None, index
            inner = re.sub(
                r"\\([$`\\])", r"\1", text[index + 1:end]
            )
            return self.script_output(inner), end + 1
        following = text[index + 1:index + 2]
        if following == "'":
            end = index + 2
            while end < len(text) and text[end] != "'":
                if text[end] == "\\":
                    end += 1
                end += 1
            if end >= len(text):
                return None, index
            return {
                decode_escapes(text[index + 2:end], ansi_c=True)
            }, end + 1
        if following == '"':
            # Locale string: resolve as a quoted fragment by
            # scanning to the closing quote.
            end = index + 2
            while end < len(text) and text[end] != '"':
                if text[end] == "\\":
                    end += 1
                end += 1
            if end >= len(text):
                return None, index
            return self.resolve_fragment(
                text[index + 1:end + 1]
            ), end + 1
        if following == "(":
            try:
                inner, end = balanced(text, index + 1)
            except ParseError:
                return None, index
            if text[index + 2:index + 3] == "(":
                if text[end:end + 1] == ")":
                    end += 1
                if inner.startswith("(") and inner.endswith(")"):
                    inner = inner[1:-1]
                numbers = self.arith_values(inner)
                if numbers is None:
                    return None, end
                return {str(n) for n in numbers}, end
            return self.script_output(inner), end
        if following == "{":
            depth = 0
            end = index + 1
            quote = ""
            while end < len(text):
                char = text[end]
                if quote:
                    if char == quote:
                        quote = ""
                    elif char == "\\" and quote == '"':
                        end += 1
                elif char in "'\"":
                    quote = char
                elif char == "\\":
                    end += 1
                elif char == "{":
                    depth += 1
                elif char == "}":
                    depth -= 1
                    if depth == 0:
                        break
                end += 1
            if end >= len(text):
                return None, index
            return self.resolve_param(
                text[index + 2:end]
            ), end + 1
        match = re.match(
            r"\$([A-Za-z_][A-Za-z0-9_]*|[0-9@*#?$!_-])",
            text[index:],
        )
        if match:
            return self.var_values(match.group(1)), \
                index + len(match.group(0))
        return {"$"}, index + 1

    def var_values(self, name):
        """Possible values of $name, or None when unknown."""
        if name in ("@", "*"):
            if self.positional is None:
                return None
            if any(v is None for v in self.positional):
                return None
            choices = [""]
            for values in self.positional:
                choices = [
                    old + (" " if old else "") + new
                    for old in choices for new in values
                ]
            return cap_values(choices)
        if name == "#":
            if self.positional is None:
                return None
            return {str(len(self.positional))}
        if name.isdigit():
            values = self.positional_values(int(name))
            if values is UNKNOWN:
                return None
            if values is None:
                if self.nounset and name != "0":
                    raise ExpansionError(name)
                return {""} if name != "0" else None
            return values
        if not NAME.match(name):
            return None
        values = self.get_var(name)
        if values is UNKNOWN:
            return None
        if values is None:
            if self.nounset:
                raise ExpansionError(name)
            return {""}
        return values

    def resolve_param(self, inner):
        # Length: ${#name}, ${#name[@]}, ${#@}.
        if inner.startswith("#") and len(inner) > 1:
            rest = inner[1:]
            match = re.fullmatch(
                r"([A-Za-z_][A-Za-z0-9_]*|[0-9@*])"
                r"(\[([^\]]*)\])?",
                rest,
            )
            if match:
                name, subscript = match.group(1), match.group(3)
                if subscript in ("@", "*") or name in ("@", "*"):
                    array = self.array_values(name)
                    if array is UNKNOWN:
                        return None
                    return {str(len(array or ()))}
                values = self.base_values(name, subscript)
                if values is None:
                    return None
                return {str(len(value)) for value in values}
        # Indirect: ${!name}, ${!name[@]} (indices).
        if inner.startswith("!") and len(inner) > 1:
            match = re.fullmatch(
                r"([A-Za-z_][A-Za-z0-9_]*)(\[([^\]]*)\])?",
                inner[1:],
            )
            if match:
                name, subscript = match.group(1), match.group(3)
                if subscript in ("@", "*"):
                    array = self.array_values(name)
                    if array is UNKNOWN:
                        return None
                    return {" ".join(
                        str(i) for i in range(len(array or ()))
                    )}
                targets = self.get_var(name)
                if not isinstance(targets, frozenset):
                    return None
                out = set()
                for target in targets:
                    if not NAME.match(target):
                        return None
                    values = self.var_values(target)
                    if values is None:
                        return None
                    out.update(values)
                return cap_values(out)
            return None
        match = re.match(
            r"([A-Za-z_][A-Za-z0-9_]*|[0-9]+|[0-9@*#?$!_-])",
            inner,
        )
        if not match:
            return None
        name = match.group(1)
        rest = inner[match.end():]
        subscript = None
        if rest.startswith("["):
            end = rest.find("]")
            if end < 0:
                return None
            subscript = rest[1:end]
            rest = rest[end + 1:]
        if not rest:
            if subscript in ("@", "*"):
                array = self.array_values(name)
                if array is UNKNOWN:
                    return None
                choices = {""}
                for element in array or ():
                    if not isinstance(element, frozenset):
                        return None
                    choices = cap_values(
                        (old + " " + new).strip()
                        for old in choices for new in element
                    )
                    if choices is None:
                        return None
                return choices
            values = self.base_values(name, subscript)
            if values is None:
                # A known-unset base under nounset errors;
                # base_values already raised for that.
                return None
            return values
        operator = None
        for candidate in (
            ":-", ":=", ":+", ":?", "-", "=", "+", "?",
            "##", "#", "%%", "%", "//", "/#", "/%", "/",
            "^^", "^", ",,", ",", "@",
        ):
            if rest.startswith(candidate):
                operator = candidate
                break
        if operator is None and rest.startswith(":"):
            return self.param_substring(name, subscript, rest[1:])
        if operator is None:
            return None
        operand = rest[len(operator):]
        if operator in ("#", "##", "%", "%%"):
            return self.param_trim(
                name, subscript, operator, operand
            )
        if operator in ("/", "//", "/#", "/%"):
            return self.param_substitute(
                name, subscript, operator, operand
            )
        if operator in ("^", "^^", ",", ",,"):
            return self.param_case(
                name, subscript, operator, operand
            )
        if operator == "@":
            return self.param_transform(name, subscript, operand)
        return self.param_default(
            name, subscript, operator, operand
        )

    def array_values(self, name):
        name = self.deref(name)
        if name in self.arrays:
            return self.arrays[name]
        if name in self.variables:
            value = self.variables[name]
            if value is None:
                return None
            return (value,)
        if name in self.assoc:
            assoc = self.assoc[name]
            if assoc is None:
                return None
            return tuple(assoc.values())
        return UNKNOWN

    def base_values(self, name, subscript):
        """Values of a parameter base, None when unknown."""
        if subscript is not None and subscript not in ("@", "*"):
            if name in self.assoc and self.assoc[name] is not None:
                keys = self.resolve_fragment(subscript)
                if keys is None:
                    return None
                out = set()
                for key in keys:
                    value = self.assoc[name].get(key, UNKNOWN)
                    if value is UNKNOWN:
                        return None
                    if value is None:
                        if self.nounset:
                            raise ExpansionError(name)
                        out.add("")
                    else:
                        out.update(value)
                return cap_values(out)
            indices = self.arith_values(subscript)
            array = self.array_values(name)
            if indices is None or array is UNKNOWN:
                return None
            out = set()
            for index in indices:
                if array is None or not (
                    -len(array) <= index < len(array)
                ):
                    if self.nounset:
                        raise ExpansionError(name)
                    out.add("")
                    continue
                element = array[index]
                if element is UNKNOWN:
                    return None
                if element is None:
                    if self.nounset:
                        raise ExpansionError(name)
                    out.add("")
                else:
                    out.update(element)
            return cap_values(out)
        if NAME.match(name):
            values = self.get_var(name)
            if values is UNKNOWN:
                return None
            if values is None:
                if self.nounset:
                    raise ExpansionError(name)
                return {""}
            return values
        return self.var_values(name)

    def param_default(self, name, subscript, operator, operand):
        colon = operator.startswith(":")
        kind = operator[-1]
        if NAME.match(name) and subscript is None:
            base = self.get_var(name)
        else:
            try:
                base = self.base_values(name, subscript)
            except ExpansionError:
                base = None
            if base is not None:
                base = frozenset(base)
        if base is UNKNOWN:
            if kind in ("-", "="):
                # The default is the spelling in the command;
                # it resolves as the value.
                values = self.resolve_fragment(operand)
                if values is not None and kind == "=" \
                        and NAME.match(name) \
                        and subscript is None:
                    self.set_var(name, frozenset(values))
                return values
            if kind == "+":
                values = self.resolve_fragment(operand)
                if values is None:
                    return None
                return cap_values(set(values) | {""})
            return None
        # Known base: a set of values, or None for unset.
        states = [None] if base is None else list(base)
        out = set()
        assign = set()
        error = False
        for value in states:
            satisfied = value is not None and (
                value != "" or not colon
            )
            if kind == "-":
                if satisfied:
                    out.add(value)
                else:
                    values = self.resolve_fragment(operand)
                    if values is None:
                        return None
                    out.update(values)
            elif kind == "=":
                if satisfied:
                    out.add(value)
                else:
                    values = self.resolve_fragment(operand)
                    if values is None:
                        return None
                    out.update(values)
                    assign.update(values)
            elif kind == "+":
                if satisfied:
                    values = self.resolve_fragment(operand)
                    if values is None:
                        return None
                    out.update(values)
                else:
                    out.add("")
            elif kind == "?":
                if satisfied:
                    out.add(value)
                else:
                    error = True
        if assign and NAME.match(name) and subscript is None:
            kept = {
                value for value in states
                if value is not None
                and (value != "" or not colon)
            }
            self.set_var(
                name, cap_values(kept | assign) or UNKNOWN
            )
        if error and not out:
            raise ExpansionError(name)
        return cap_values(out)

    def param_trim(self, name, subscript, operator, operand):
        try:
            base = self.base_values(name, subscript)
        except ExpansionError:
            base = {""}
        patterns = self.resolve_pattern(operand)
        if base is None or patterns is None:
            return None
        out = set()
        for value in base:
            for pattern in patterns:
                cuts = range(len(value) + 1)
                if operator in ("##", "%%"):
                    cuts = reversed(list(cuts))
                result = value
                for cut in cuts:
                    if operator in ("#", "##"):
                        piece, rest = value[:cut], value[cut:]
                    else:
                        piece = value[len(value) - cut:]
                        rest = value[:len(value) - cut]
                    if pattern_match(pattern, piece):
                        result = rest
                        break
                out.add(result)
        return cap_values(out)

    def param_substitute(self, name, subscript, operator, operand):
        # Split pattern/replacement at an unescaped slash
        # outside expansions and quotes.
        depth = 0
        quote = ""
        split = None
        index = 0
        while index < len(operand):
            char = operand[index]
            if quote:
                if char == quote:
                    quote = ""
            elif char in "'\"":
                quote = char
            elif char == "\\":
                index += 1
            elif char == "{":
                depth += 1
            elif char == "}":
                depth -= 1
            elif char == "/" and depth == 0:
                split = index
                break
            index += 1
        if split is None:
            pattern_text, replacement_text = operand, ""
        else:
            pattern_text = operand[:split]
            replacement_text = operand[split + 1:]
        try:
            base = self.base_values(name, subscript)
        except ExpansionError:
            base = {""}
        patterns = self.resolve_pattern(pattern_text)
        replacements = self.resolve_fragment(replacement_text)
        if base is None or patterns is None \
                or replacements is None:
            return None
        out = set()
        for value in base:
            for pattern in patterns:
                regex = pattern_to_regex(pattern)
                if operator == "/#":
                    regex = "^(?:%s)" % regex
                elif operator == "/%":
                    regex = "(?:%s)$" % regex
                for replacement in replacements:
                    def expand(match, replacement=replacement):
                        return replacement.replace(
                            "&", match.group(0)
                        )
                    try:
                        if operator == "//":
                            out.add(re.sub(
                                regex, expand, value,
                                flags=re.DOTALL,
                            ))
                        else:
                            out.add(re.sub(
                                regex, expand, value, count=1,
                                flags=re.DOTALL,
                            ))
                    except re.error:
                        return None
        return cap_values(out)

    def param_case(self, name, subscript, operator, operand):
        try:
            base = self.base_values(name, subscript)
        except ExpansionError:
            base = {""}
        patterns = self.resolve_pattern(operand or "?")
        if base is None or patterns is None:
            return None
        out = set()
        for value in base:
            for pattern in patterns:
                chars = list(value)
                indices = range(len(chars))
                if len(operator) == 1:
                    indices = list(indices)[:1]
                for at in indices:
                    if pattern_match(pattern, chars[at]):
                        if operator.startswith("^"):
                            chars[at] = chars[at].upper()
                        else:
                            chars[at] = chars[at].lower()
                out.add("".join(chars))
        return cap_values(out)

    def param_transform(self, name, subscript, operand):
        try:
            base = self.base_values(name, subscript)
        except ExpansionError:
            base = {""}
        if base is None:
            return None
        if operand == "Q":
            return {shlex.quote(value) for value in base}
        if operand == "U":
            return {value.upper() for value in base}
        if operand == "L":
            return {value.lower() for value in base}
        if operand == "u":
            return {value[:1].upper() + value[1:]
                    for value in base}
        if operand == "l":
            return {value[:1].lower() + value[1:]
                    for value in base}
        if operand == "E":
            return {decode_escapes(value, ansi_c=True)
                    for value in base}
        return None

    def param_substring(self, name, subscript, operand):
        # offset[:length]; a negative offset needs a space or
        # parentheses so it is not read as :- .
        parts = []
        depth = 0
        start = 0
        for index, char in enumerate(operand):
            if char == "(":
                depth += 1
            elif char == ")":
                depth -= 1
            elif char == ":" and depth == 0:
                parts.append(operand[start:index])
                start = index + 1
        parts.append(operand[start:])
        if len(parts) > 2:
            return None
        try:
            base = self.base_values(name, subscript)
        except ExpansionError:
            base = {""}
        offsets = self.arith_values(parts[0].strip() or "0")
        lengths = None
        if len(parts) == 2:
            lengths = self.arith_values(parts[1].strip())
        if base is None or offsets is None or (
            len(parts) == 2 and lengths is None
        ):
            return None
        out = set()
        for value in base:
            for offset in offsets:
                begin = offset if offset >= 0 else max(
                    len(value) + offset, 0
                )
                if lengths is None:
                    out.add(value[begin:])
                else:
                    for length in lengths:
                        if length >= 0:
                            out.add(value[begin:begin + length])
                        else:
                            out.add(value[begin:length])
        return cap_values(out)

    def resolve_pattern(self, text):
        """Glob patterns from a raw fragment.

        Quoted and expanded pieces match literally; unquoted
        glob characters stay pattern characters.
        """
        values = {""}
        index = 0
        while index < len(text):
            char = text[index]
            if char in "?*+@!" and text[index + 1:index + 2] == "(":
                try:
                    inner, end = balanced(text, index + 1)
                except ParseError:
                    return None
                chunk = {text[index:end]}
                index = end
            elif char in "*?[":
                chunk = {char}
                index += 1
                if char == "[":
                    end = index
                    if text[end:end + 1] in ("!", "^"):
                        end += 1
                    if text[end:end + 1] == "]":
                        end += 1
                    while end < len(text) and text[end] != "]":
                        end += 1
                    if end < len(text):
                        chunk = {text[index - 1:end + 1]}
                        index = end + 1
            elif char == "\\" and index + 1 < len(text):
                chunk = {re.escape(text[index + 1])}
                index += 2
            elif char in "'\"":
                end = text.find(char, index + 1)
                if end < 0:
                    return None
                inner = text[index + 1:end]
                if char == '"' and ("$" in inner or "`" in inner):
                    resolved = self.resolve_fragment(
                        text[index:end + 1]
                    )
                    if resolved is None:
                        return None
                    chunk = {
                        re.escape(value) for value in resolved
                    }
                else:
                    chunk = {re.escape(inner)}
                index = end + 1
            elif char in "$`":
                resolved, index = self.resolve_expansion_at(
                    text, index
                )
                if resolved is None:
                    return None
                chunk = {
                    re.escape(value) for value in resolved
                }
            else:
                chunk = {re.escape(char)}
                index += 1
            values = cap_values(
                old + new for old in values for new in chunk
            )
            if values is None:
                return None
        return frozenset(values)

    def part_segments(self, part):
        """Possible segment lists for one word part.

        A segment is (text, splittable); None marks a part
        whose value is unknown.
        """
        kind = part[0]
        if kind == "lit":
            return [[(part[1], False)]]
        if kind in ("glob", "procsub", "arithcmd", "cond"):
            return [None]
        if kind == "var":
            name, quoted = part[1], part[2]
            if name in ("@", "*"):
                if self.positional is None or any(
                    values is None for values in self.positional
                ):
                    return [None]
                if name == "*" and quoted:
                    values = self.var_values("*")
                    if values is None:
                        return [None]
                    return [[(value, False)] for value in values]
                possibilities = [[]]
                for at, values in enumerate(self.positional):
                    possibilities = [
                        old
                        + ([(None, False)] if at else [])
                        + [(value, not quoted)]
                        for old in possibilities
                        for value in values
                    ][:16]
                return possibilities
            values = self.var_values(name)
            if values is None:
                return [None]
            return [[(value, not quoted)] for value in values]
        if kind == "param":
            inner, quoted = part[1], part[2]
            match = re.fullmatch(
                r"([A-Za-z_][A-Za-z0-9_]*)\[([@*])\]",
                inner,
            )
            if match:
                array = self.array_values(match.group(1))
                if array is UNKNOWN or (
                    array and any(
                        not isinstance(element, frozenset)
                        for element in array
                    )
                ):
                    return [None]
                possibilities = [[]]
                for at, element in enumerate(array or ()):
                    possibilities = [
                        old
                        + ([(None, False)] if at else [])
                        + [(value, not quoted)]
                        for old in possibilities
                        for value in element
                    ][:16]
                return possibilities
            values = self.resolve_param(inner)
            if values is None:
                return [None]
            return [[(value, not quoted)] for value in values]
        if kind == "subst":
            values = self.script_output(part[1])
            if values is None:
                return [None]
            return [[(value, not quoted)]
                    for value in values
                    for quoted in (part[2],)]
        if kind == "arith":
            numbers = self.arith_values(part[1])
            if numbers is None:
                return [None]
            return [[(str(number), not part[2])]
                    for number in numbers]
        return [None]

    def brace_expand_parts(self, parts):
        """Part sequences after brace expansion."""
        for at, part in enumerate(parts):
            if part[0] != "lit" or part[2]:
                continue
            text = part[1]
            start = 0
            while True:
                opening = text.find("{", start)
                if opening < 0:
                    break
                depth = 0
                closing = None
                commas = []
                for index in range(opening, len(text)):
                    if text[index] == "{":
                        depth += 1
                    elif text[index] == "}":
                        depth -= 1
                        if depth == 0:
                            closing = index
                            break
                    elif text[index] == "," and depth == 1:
                        commas.append(index)
                if closing is None:
                    break
                inner = text[opening + 1:closing]
                alternatives = None
                if commas:
                    alternatives = []
                    bounds = [opening] + commas + [closing]
                    for low, high in zip(bounds, bounds[1:]):
                        alternatives.append(
                            text[low + 1:high]
                        )
                else:
                    match = re.fullmatch(
                        r"(-?\d+|[A-Za-z])\.\.(-?\d+|[A-Za-z])"
                        r"(?:\.\.(-?\d+))?",
                        inner,
                    )
                    if match:
                        first, last, step = match.groups()
                        step = abs(int(step)) if step else 1
                        if first.lstrip("-").isdigit() and \
                                last.lstrip("-").isdigit():
                            low, high = int(first), int(last)
                            width = max(
                                len(first.lstrip("-")),
                                len(last.lstrip("-")),
                            ) if (
                                first.lstrip("-").startswith("0")
                                or last.lstrip("-").startswith("0")
                            ) else 0
                            step = step if high >= low else -step
                            numbers = list(range(
                                low, high + (1 if step > 0 else -1),
                                step,
                            ))[:64]
                            alternatives = [
                                str(number).zfill(width)
                                if number >= 0 else str(number)
                                for number in numbers
                            ]
                        elif first.isalpha() and last.isalpha():
                            low, high = ord(first), ord(last)
                            step = step if high >= low else -step
                            alternatives = [
                                chr(code)
                                for code in range(
                                    low,
                                    high + (1 if step > 0 else -1),
                                    step,
                                )
                            ][:64]
                if alternatives is None:
                    start = opening + 1
                    continue
                results = []
                for alternative in alternatives:
                    sequence = (
                        parts[:at]
                        + [("lit",
                            text[:opening] + alternative
                            + text[closing + 1:],
                            False)]
                        + parts[at + 1:]
                    )
                    results.extend(
                        self.brace_expand_parts(sequence)
                    )
                    if len(results) > 64:
                        return results[:64]
                return results
        return [parts]

    def expand_word(self, word):
        """Possible field lists for one word.

        Each field is a string, or the original word when its
        value cannot resolve here. Brace expansion yields
        every alternative as a field of the same expansion:
        {true,make} is the command true with argument make.
        """
        if word.parts and word.parts[0][0] in (
            "arithcmd", "cond",
        ):
            return [[word]]
        possibilities = [[]]
        for parts in self.brace_expand_parts(word.parts):
            segment_options = [[]]
            unknown = False
            for part in parts:
                options = self.part_segments(part)
                if options == [None]:
                    unknown = True
                    break
                segment_options = [
                    old + option
                    for old in segment_options
                    for option in options
                ][:64]
            if unknown:
                return [[word]]
            field_options = []
            for segments in segment_options:
                fields = []
                current = None
                for text, splittable in segments:
                    if text is None:
                        # A field boundary from "$@" or
                        # "${name[@]}".
                        if current is not None:
                            fields.append(current)
                            current = None
                        continue
                    if not splittable:
                        current = (current or "") + text
                        continue
                    for piece in re.split(
                        r"([ \t\n]+)", text
                    ):
                        if not piece:
                            continue
                        if piece.strip(" \t\n") == "":
                            if current is not None:
                                fields.append(current)
                                current = None
                        else:
                            current = (current or "") + piece
                if current is not None:
                    fields.append(current)
                if fields not in field_options:
                    field_options.append(fields)
            possibilities = [
                old + fields
                for old in possibilities
                for fields in field_options
            ][:64]
        unique = []
        for fields in possibilities:
            if fields not in unique:
                unique.append(fields)
        return unique[:64]

    def expand_words(self, words):
        """Possible expanded word lists."""
        possibilities = [[]]
        for word in words:
            options = self.expand_word(word)
            expanded = []
            for old in possibilities:
                for fields in options:
                    converted = []
                    for field in fields:
                        if isinstance(field, Word):
                            converted.append(field)
                            continue
                        converted_word = Word(
                            field,
                            parts=[("lit", field, True)],
                        )
                        if word.array_elements is not None \
                                and len(fields) == 1:
                            converted_word.array_elements = \
                                word.array_elements
                        converted.append(converted_word)
                    expanded.append(old + converted)
            possibilities = expanded[:64]
        return possibilities

    def word_values(self, word):
        """Possible single-field values, or None."""
        values = set()
        for fields in self.expand_word(word):
            if len(fields) != 1 or isinstance(fields[0], Word):
                return None
            values.add(fields[0])
        return cap_values(values)

    def parts_values(self, parts):
        """Possible concatenated values of word parts."""
        values = {""}
        for part in parts:
            options = self.part_segments(part)
            if options == [None]:
                return None
            chunks = set()
            for segments in options:
                chunks.add(" ".join(
                    text if text is not None else ""
                    for text, _ in segments
                ).strip() if any(
                    text is None for text, _ in segments
                ) else "".join(
                    text for text, _ in segments
                ))
            values = cap_values(
                old + new for old in values for new in chunks
            )
            if values is None:
                return None
        return frozenset(values)

    def assignment_parts(self, word, allow_quoted=False):
        """(name, subscript, append, value parts) or None."""
        if not word.parts or word.parts[0][0] != "lit" \
                or (word.parts[0][2] and not allow_quoted):
            return None
        match = re.match(
            r"^([A-Za-z_][A-Za-z0-9_]*)"
            r"(?:\[([^\]]*)\])?(\+?=)(.*)$",
            word.parts[0][1],
            re.DOTALL,
        )
        if not match:
            return None
        name, subscript, operator, rest = match.groups()
        value_parts = []
        if rest:
            value_parts.append(("lit", rest, False))
        value_parts.extend(word.parts[1:])
        return name, subscript, operator == "+=", value_parts

    def apply_assignment(self, word, allow_quoted=False):
        """Apply one assignment word; False on a readonly hit."""
        parsed = self.assignment_parts(word, allow_quoted)
        if parsed is None:
            return True
        name, subscript, append, value_parts = parsed
        if word.array_elements is not None:
            return self.apply_array_assignment(
                name, append, word.array_elements
            )
        values = self.parts_values(value_parts)
        if subscript is not None:
            return self.apply_element_assignment(
                name, subscript, append, values
            )
        if values is None:
            if append:
                self.mark_unknown(name)
                return True
            return self.set_var(name, UNKNOWN)
        return self.set_var(
            name, frozenset(values), append=append
        )

    def apply_array_assignment(self, name, append, elements):
        # Associative elements carry [key]=value spellings.
        assoc = {}
        indexed = []
        is_assoc = name in self.assoc and \
            self.assoc[name] is not None
        for element in elements:
            parsed = None
            match = re.match(
                r"^\[([^\]]*)\](\+?=)(.*)$",
                element.text,
                re.DOTALL,
            )
            if match and "\0" not in match.group(1):
                # Value parts follow the first = in the parts.
                value_parts = []
                seen_equals = False
                for part in element.parts:
                    if seen_equals:
                        value_parts.append(part)
                    elif part[0] == "lit" and "=" in part[1]:
                        seen_equals = True
                        rest = part[1].split("=", 1)[1]
                        if rest:
                            value_parts.append(
                                ("lit", rest, part[2])
                            )
                parsed = (
                    match.group(1), match.group(2), value_parts,
                )
            if parsed is not None:
                is_assoc = True
                key_text, operator, value_parts = parsed
                keys = self.resolve_fragment(key_text)
                values = self.parts_values(value_parts)
                if keys is None or len(keys) != 1:
                    self.mark_unknown(name)
                    return True
                key = next(iter(keys))
                # A numeric key in a plain array assignment is
                # an index, not an associative key, unless the
                # array is already associative.
                if key.isdigit() and not (
                    name in self.assoc
                    and self.assoc[name] is not None
                ):
                    is_assoc = bool(assoc)
                    index = int(key)
                    while len(indexed) <= index:
                        indexed.append(None)
                    if operator == "+=" and isinstance(
                        indexed[index], frozenset
                    ) and values is not None:
                        values = cap_values(
                            old + new
                            for old in indexed[index]
                            for new in values
                        )
                    indexed[index] = (
                        frozenset(values)
                        if values is not None else UNKNOWN
                    )
                    continue
                if operator == "+=" and key in assoc \
                        and isinstance(assoc[key], frozenset) \
                        and values is not None:
                    values = cap_values(
                        old + new
                        for old in assoc[key]
                        for new in values
                    )
                assoc[key] = (
                    frozenset(values)
                    if values is not None else UNKNOWN
                )
                continue
            options = self.expand_word(element)
            if len(options) != 1:
                self.mark_unknown(name)
                return True
            for field in options[0]:
                if isinstance(field, Word):
                    indexed.append(UNKNOWN)
                else:
                    indexed.append(frozenset({field}))
        if is_assoc:
            if name in self.readonly:
                return False
            if append and isinstance(
                self.assoc.get(name), dict
            ):
                merged = dict(self.assoc[name])
                merged.update(assoc)
                assoc = merged
            self.assoc[name] = assoc
            self.variables.pop(name, None)
            self.arrays.pop(name, None)
            return True
        return self.set_array(name, indexed, append=append)

    def apply_element_assignment(
        self, name, subscript, append, values
    ):
        if name in self.assoc and self.assoc[name] is not None:
            keys = self.resolve_fragment(subscript)
            if keys is None or len(keys) != 1:
                self.mark_unknown(name)
                return True
            key = next(iter(keys))
            if append and values is not None:
                current = self.assoc[name].get(key)
                if isinstance(current, frozenset):
                    values = cap_values(
                        old + new
                        for old in current for new in values
                    )
            self.assoc[name][key] = (
                frozenset(values)
                if values is not None else UNKNOWN
            )
            return True
        indices = self.arith_values(subscript)
        if indices is None or len(indices) != 1:
            self.mark_unknown(name)
            return True
        index = next(iter(indices))
        array = self.array_values(name)
        if array is UNKNOWN:
            if index < 0 or index > 100:
                self.mark_unknown(name)
                return True
            elements = [None] * (index + 1)
        elif array is None:
            elements = []
            if index >= len(elements):
                elements.extend(
                    [None] * (index - len(elements) + 1)
                )
        else:
            elements = list(array)
            if index < 0:
                index += len(elements)
            if index < 0:
                return True
            if index >= len(elements):
                elements.extend(
                    [None] * (index - len(elements) + 1)
                )
        if append and values is not None \
                and isinstance(elements[index], frozenset):
            values = cap_values(
                old + new
                for old in elements[index] for new in values
            )
        elements[index] = (
            frozenset(values) if values is not None else UNKNOWN
        )
        return self.set_array(name, elements)

    # -- arithmetic -----------------------------------------

    def arith_values(self, text):
        """Possible integer values of an arithmetic expression.

        None means unknown; ExpansionError means every path
        errors (division by zero, an unbound variable under
        nounset, or a malformed expression).
        """
        if self.arith_depth > 20:
            return None
        self.arith_depth += 1
        try:
            parser = ArithParser(self, text)
            values = parser.parse()
            if parser.error and not values:
                raise ExpansionError(text)
            return values
        finally:
            self.arith_depth -= 1

    def arith_status(self, text):
        try:
            values = self.arith_values(text)
        except ExpansionError:
            return 1
        if values is None:
            return None
        if all(value != 0 for value in values):
            return 0
        if all(value == 0 for value in values):
            return 1
        return None

    def arith_var_values(self, name, subscript=None):
        if subscript is not None:
            values = self.base_values(name, subscript)
            if values is None:
                return None
        else:
            base = self.get_var(name)
            if base is UNKNOWN:
                return None
            if base is None:
                if self.nounset:
                    raise ExpansionError(name)
                return {0}
            values = base
        out = set()
        errors = 0
        for value in values:
            if value.strip() == "":
                out.add(0)
                continue
            try:
                numbers = self.arith_values(value)
            except ExpansionError:
                errors += 1
                continue
            if numbers is None:
                return None
            out.update(numbers)
        if not out and errors:
            raise ExpansionError(name)
        return cap_values(out)

    def arith_assign(self, name, subscript, operator, values):
        """Apply an arithmetic assignment, return its values."""
        if operator != "=":
            current = self.arith_var_values(name, subscript)
            if current is None or values is None:
                self.mark_unknown(name)
                return None
            values = arith_combine(
                operator[:-1], current, values
            )
            if values is None:
                self.mark_unknown(name)
                return None
        if subscript is not None:
            stored = (
                frozenset(str(value) for value in values)
                if values is not None else None
            )
            self.apply_element_assignment(
                name, subscript, False, stored
            )
        elif values is None:
            self.set_var(name, UNKNOWN)
        else:
            self.set_var(
                name,
                frozenset(str(value) for value in values),
            )
        return values


    # -- conditionals ---------------------------------------

    def conditional_status(self, inner):
        parser = CondParser(self, inner)
        result = parser.parse()
        if result is None:
            return None
        if result == {True}:
            return 0
        if result == {False}:
            return 1
        return None

    def test_status(self, args):
        """Status of a test/[ argument list, or None."""
        if not args:
            return 1
        parser = TestParser(self, args)
        result = parser.parse()
        if result is None:
            return None
        if result == {True}:
            return 0
        if result == {False}:
            return 1
        return None


    # -- command substitution output ------------------------

    def script_output(self, script):
        """Possible stdout of a script, or None when unknown.

        Trailing newlines are stripped, as command
        substitution strips them. State changes inside the
        substitution do not persist.
        """
        if self.output_depth > 10 or self.depth > 20:
            return None
        self.output_depth += 1
        snap = self.snapshot()
        try:
            node = Parser(Lexer(script).run()).parse()
            outputs, _, _ = self.output_node(node)
            if outputs is None:
                return None
            return cap_values(
                output.rstrip("\n") for output in outputs
            )
        except (ParseError, ExpansionError):
            return None
        finally:
            self.restore(snap)
            self.output_depth -= 1

    def output_node(self, node):
        """(outputs, status, exits) applying state changes."""
        kind = node[0]
        if kind == "list":
            return self.output_list(node[1])
        if kind == "pipeline":
            _, negate, stages = node
            if len(stages) == 1:
                outputs, status, exits = self.output_node(
                    stages[0]
                )
                if negate and status is not None:
                    status = 1 if status == 0 else 0
                return outputs, status, exits
            outputs = None
            statuses = []
            for at, stage in enumerate(stages):
                snap = self.snapshot()
                if at == 0:
                    stage_outputs, status, _ = \
                        self.output_node(stage)
                else:
                    stage_outputs, status = self.output_stage(
                        stage, outputs
                    )
                self.restore(snap)
                outputs = stage_outputs
                statuses.append(status)
            if all(status == 0 for status in statuses):
                status = 0
            elif any(status == 1 for status in statuses):
                status = 1
            else:
                status = None
            if negate and status is not None:
                status = 1 if status == 0 else 0
            return outputs, status, None
        if kind == "subshell" or kind == "coproc":
            snap = self.snapshot()
            outputs, status, _ = self.output_node(node[1])
            self.restore(snap)
            return outputs, status, None
        if kind == "group":
            return self.output_node(node[1])
        if kind == "redirected":
            saved_stdin = self.stdin_source
            source = self.redirection_input(node[2])
            if source is not None:
                self.stdin_source = source
            try:
                outputs, status, exits = self.output_node(node[1])
            finally:
                self.stdin_source = saved_stdin
            for token in node[2]:
                if token.value in (
                    ">", ">>", ">|", "&>", "&>>",
                ) and token.fd in (None, "1"):
                    target = token.word.text if token.word else ""
                    if target not in (
                        "/dev/stdout", "/dev/fd/1", "&1",
                    ):
                        outputs = {""}
                if token.value == ">&" and token.fd in (
                    None, "1",
                ):
                    outputs = {""}
            return outputs, status, exits
        if kind == "simple":
            snap = self.snapshot()
            try:
                outputs = self.simple_output(node[1], node[2])
            except ExpansionError:
                outputs = {""}
            self.restore(snap)
            result = self.classify(node[1], node[2])
            return outputs, result.status, result.exits
        if kind == "function":
            result = self.evaluate(node, True, True)
            return {""}, result.status, None
        # Compound commands: evaluate for state and status,
        # and take the output from a snapshot evaluation so
        # state changes apply once.
        snap = self.snapshot()
        outputs = self.compound_output(node)
        self.restore(snap)
        result = self.evaluate(node, True, True)
        return outputs, result.status, result.exits

    def output_list(self, items):
        outputs = {""}
        status = 0
        exits = None
        stopped = False
        for connector, pipeline, background in items:
            if stopped:
                break
            if connector == "&&" and status == 1:
                continue
            if connector == "||" and status == 0:
                continue
            conditional = connector in ("&&", "||") \
                and status is None
            snap = self.snapshot()
            item_outputs, item_status, item_exits = \
                self.output_node(pipeline)
            if background:
                item_status = 0
                item_exits = None
            if conditional:
                state = self.snapshot()
                self.merge([snap, state])
                if outputs is not None and \
                        item_outputs is not None:
                    outputs = cap_values(
                        set(outputs) | {
                            old + new
                            for old in outputs
                            for new in item_outputs
                        }
                    )
                else:
                    outputs = None
                status = None
            else:
                if outputs is not None and \
                        item_outputs is not None:
                    outputs = cap_values(
                        old + new
                        for old in outputs
                        for new in item_outputs
                    )
                else:
                    outputs = None
                status = item_status
            if item_exits and not conditional:
                exits = item_exits
                stopped = True
        return outputs, status, exits

    def compound_output(self, node):
        kind = node[0]
        if kind == "if":
            snap = self.snapshot()
            outputs = set()
            reachable = True
            for condition, body in node[1]:
                self.restore(snap)
                result = self.evaluate(condition, True, True)
                if result.status == 1:
                    snap = self.snapshot()
                    continue
                after_condition = self.snapshot()
                body_outputs, _, _ = self.output_node(body)
                if body_outputs is None:
                    return None
                outputs.update(body_outputs)
                if result.status == 0:
                    reachable = False
                    break
                # The next condition runs from the state after
                # this condition, not after the body.
                snap = after_condition
            if reachable:
                self.restore(snap)
                if node[2] is not None:
                    else_outputs, _, _ = self.output_node(
                        node[2]
                    )
                    if else_outputs is None:
                        return None
                    outputs.update(else_outputs)
                else:
                    outputs.add("")
            return cap_values(outputs)
        if kind in ("while", "until"):
            result = self.evaluate(node[1], True, True)
            body_live = result.status != 1 \
                if kind == "while" else result.status != 0
            if not body_live:
                return {""}
            body_outputs, _, _ = self.output_node(node[2])
            if body_outputs == {""}:
                return {""}
            return None
        if kind == "forarith":
            return self.forarith_output(node)
        if kind in ("for", "select"):
            header = node[1]
            words = [
                token.word for token in header
                if token.kind == "word"
            ]
            texts = plain(words)
            if kind == "select" or "in" not in texts:
                body_outputs, _, _ = self.output_node(node[2])
                return {""} if body_outputs == {""} else None
            at = texts.index("in")
            if at == 0:
                return None
            variable = texts[0]
            values = []
            for word in words[at + 1:]:
                options = self.expand_word(word)
                if len(options) != 1 or any(
                    isinstance(field, Word)
                    for field in options[0]
                ):
                    body_outputs, _, _ = self.output_node(
                        node[2]
                    )
                    return {""} if body_outputs == {""} \
                        else None
                values.extend(options[0])
            outputs = {""}
            for value in values[:20]:
                self.set_var(variable, frozenset({value}))
                body_outputs, _, _ = self.output_node(node[2])
                if body_outputs is None:
                    return None
                outputs = cap_values(
                    old + new
                    for old in outputs
                    for new in body_outputs
                )
                if outputs is None:
                    return None
            if len(values) > 20:
                return None
            return outputs
        if kind == "case":
            _, subject, branches = node
            values = self.word_values(subject)
            outputs = set()
            matched_possible = False
            for patterns, body, terminator in branches:
                if values is not None:
                    pattern_values = []
                    for pattern in patterns:
                        resolved = self.pattern_word(pattern)
                        if resolved is None:
                            pattern_values = None
                            break
                        pattern_values.extend(resolved)
                    if pattern_values is not None and not any(
                        pattern_match(pattern, value)
                        for value in values
                        for pattern in pattern_values
                    ):
                        continue
                    matched_possible = True
                body_outputs, _, _ = self.output_node(body)
                if body_outputs is None:
                    return None
                outputs.update(body_outputs)
                if values is not None and terminator != ";&":
                    # A known subject takes one branch; the
                    # first matching branch above may not be
                    # the only possibility when several values
                    # are possible, so keep scanning only
                    # while values remain unmatched. The
                    # simple bound: stop when every value
                    # matched this branch.
                    if pattern_values is not None and all(
                        any(
                            pattern_match(pattern, value)
                            for pattern in pattern_values
                        )
                        for value in values
                    ):
                        return cap_values(outputs)
            if values is None or not matched_possible:
                outputs.add("")
            return cap_values(outputs)
        return None

    def forarith_output(self, node):
        header, body = node[1], node[2]
        arith = header[0].word.parts[0][1]
        pieces = split_arith_header(arith)
        if pieces is None:
            return None
        init, condition, step = pieces
        try:
            if init.strip():
                self.arith_values(init)
            outputs = {""}
            for _ in range(20):
                if condition.strip():
                    status = self.arith_status(condition)
                    if status == 1:
                        return outputs
                    if status is None:
                        body_outputs, _, _ = self.output_node(
                            body
                        )
                        return {""} if body_outputs == {""} \
                            else None
                body_outputs, _, exits = self.output_node(body)
                if body_outputs is None:
                    return None
                outputs = cap_values(
                    old + new
                    for old in outputs
                    for new in body_outputs
                )
                if outputs is None or exits == "break":
                    return outputs
                if step.strip():
                    self.arith_values(step)
            return None
        except ExpansionError:
            return {""}

    def pattern_word(self, word):
        """Glob patterns spelled by a case pattern word."""
        values = {""}
        for part in word.parts:
            if part[0] == "lit":
                chunk = {
                    part[1] if not part[2]
                    else re.escape(part[1])
                }
            elif part[0] == "glob":
                chunk = {part[1]}
            else:
                options = self.part_segments(part)
                if options == [None]:
                    return None
                chunk = {
                    re.escape("".join(
                        text for text, _ in segments
                    ))
                    for segments in options
                }
            values = cap_values(
                old + new for old in values for new in chunk
            )
            if values is None:
                return None
        return values

    def output_stage(self, stage, inputs):
        """Output of a pipeline stage fed known input."""
        if stage[0] != "simple":
            outputs, status, _ = self.output_node(stage)
            return outputs, status
        words, redirections = stage[1], stage[2]
        snap = self.snapshot()
        try:
            outputs = self.simple_output(
                words, redirections, inputs
            )
        except ExpansionError:
            outputs = {""}
        self.restore(snap)
        result = self.classify(words, redirections)
        return outputs, result.status

    def simple_output(self, words, redirections, inputs=None):
        """Possible stdout of a simple command, or None."""
        index = 0
        while index < len(words) and \
                self.assignment_parts(words[index]) is not None:
            index += 1
        if index == len(words):
            return {""}
        words = words[index:]
        possibilities = self.expand_words(words)
        outputs = set()
        for expanded in possibilities:
            snap = self.snapshot()
            result = self.simple_output_expanded(
                expanded, redirections, inputs
            )
            self.restore(snap)
            if result is None:
                return None
            outputs.update(result)
        return cap_values(outputs)

    def simple_output_expanded(
        self, words, redirections, inputs
    ):
        if not words:
            return {""}
        first = words[0]
        if first.parts and first.parts[0][0] in (
            "arithcmd", "cond",
        ):
            return {""}
        if any(
            char in first.text for char in " \t\n"
        ) and not first.dynamic:
            split = [
                Word(piece, parts=[("lit", piece, True)])
                for piece in first.text.split()
            ]
            return self.simple_output_expanded(
                split + words[1:], redirections, inputs
            )
        name = command_name(first)
        if name is None:
            return None
        if "/" not in first.text and name in self.functions:
            if name in self.calling:
                return None
            snap = self.snapshot()
            self.calling.add(name)
            saved_positional = self.positional
            self.positional = [
                None if word.dynamic
                else frozenset({word.text})
                for word in words[1:]
            ]
            self.locals_stack.append({})
            try:
                outputs, _, _ = self.output_node(
                    self.functions[name]
                )
            finally:
                self.locals_stack.pop()
                self.positional = saved_positional
                self.calling.discard(name)
                self.restore(snap)
            return outputs
        args = words[1:]
        texts = plain(args)
        if any(word.dynamic for word in args):
            # An unresolved argument can still leave the
            # output known for commands that ignore it.
            if name not in (
                "true", "false", ":", "pwd",
            ):
                return None
        if name in (
            "true", "false", ":", "export", "readonly",
            "declare", "typeset", "local", "alias", "unalias",
            "set", "unset", "shift", "umask", "ulimit",
            "cd", "wait", "kill", "hash", "exit", "return",
            "break", "continue", "test", "[", "let",
            "getopts", "read", "mapfile", "readarray",
            "trap", "shopt", "enable", "suspend", "logout",
            "times", "caller", "disown", "fg", "bg",
        ):
            if name == "alias" and not texts:
                return None if self.aliases else {""}
            if name == "umask" and not texts:
                return None
            if name == "times":
                return None
            return {""}
        if name == "echo":
            return self.echo_output(texts)
        if name == "printf":
            if "-v" in texts:
                return {""}
            return self.printf_output(texts)
        if name in ("cat", "tac", "rev", "base64", "base32",
                    "head", "tail", "cut", "sort", "uniq",
                    "tr", "grep", "egrep", "fgrep", "tee",
                    "wc", "nl", "fold", "expand", "unexpand",
                    "column", "paste", "join", "comm",
                    "diff", "cmp", "shuf", "fmt", "pr"):
            return self.filter_output(
                name, args, texts, redirections, inputs
            )
        if name in ("basename", "dirname"):
            operands = [
                text for text in texts
                if not text.startswith("-")
            ]
            if not operands:
                return None
            value = operands[0]
            if name == "basename":
                value = value.rstrip("/")
                value = value.rsplit("/", 1)[-1] or "/"
                if len(operands) > 1 and value.endswith(
                    operands[1]
                ) and value != operands[1]:
                    value = value[:-len(operands[1])]
            else:
                value = posixpath.dirname(value) or "."
            return {value + "\n"}
        if name == "seq":
            operands = [
                text for text in texts
                if not text.startswith("-")
                or re.fullmatch(r"-\d+", text)
            ]
            try:
                numbers = [int(text) for text in operands]
            except ValueError:
                return None
            if len(numbers) == 1:
                first_n, step, last = 1, 1, numbers[0]
            elif len(numbers) == 2:
                first_n, step, last = numbers[0], 1, numbers[1]
            elif len(numbers) == 3:
                first_n, step, last = numbers
            else:
                return None
            if step == 0 or abs(last - first_n) > 1000:
                return None
            values = list(range(
                first_n, last + (1 if step > 0 else -1), step
            ))
            return {"".join("%d\n" % v for v in values)}
        if name == "expr":
            return self.expr_output(texts)
        if name == "compgen":
            if "-W" in texts:
                at = texts.index("-W")
                if at + 1 >= len(texts):
                    return None
                words_list = texts[at + 1].split()
                prefix = texts[-1] if len(texts) > at + 2 \
                    else ""
                return {"".join(
                    word + "\n" for word in words_list
                    if word.startswith(prefix)
                )}
            return None
        if name in ("env", "command", "builtin", "exec",
                    "nice", "nohup", "setsid", "timeout",
                    "sudo", "doas", "xargs", "watch",
                    "stdbuf", "ionice", "chrt", "taskset",
                    "unshare", "nsenter", "systemd-run",
                    "fakeroot", "eatmydata", "valgrind",
                    "strace", "ltrace", "proot", "firejail",
                    "xvfb-run", "busybox", "toybox"):
            if name == "command" and any(
                re.fullmatch(r"-[A-Za-z]*[vV][A-Za-z]*", text)
                for text in texts
                if text.startswith("-")
            ):
                return None
            if name == "xargs" and inputs and inputs != {""}:
                return None
            if name == "watch":
                return None
            rest = self.wrapper_rest(name, args, redirections)
            if rest is None:
                return None
            if not rest:
                return {""} if name in (
                    "exec", "command", "builtin",
                ) else None
            outputs, _, _ = self.output_node(
                ("simple", rest, redirections)
            )
            return outputs
        if name == "eval":
            if any(word.dynamic for word in args):
                return None
            return self.script_output(" ".join(texts))
        if name in SHELLS:
            script = self.shell_script(args, redirections)
            if script is None:
                return None
            snap = self.snapshot()
            self.variables = {
                key: value
                for key, value in self.variables.items()
                if key in self.exported and value is not None
            }
            self.functions = {}
            self.aliases = {}
            self.nounset = False
            try:
                return self.script_output(script)
            finally:
                self.restore(snap)
        if name in (".", "source"):
            operands = [
                word for word in args
                if not word.text.startswith("-")
            ]
            if not operands:
                return None
            target = operands[0]
            if target.text == "/dev/null":
                return {""}
            for part in target.parts:
                if part[0] == "procsub":
                    scripts = self.script_output(part[1])
                    if scripts is None:
                        return None
                    outputs = set()
                    for script in scripts:
                        result = self.script_output(script)
                        if result is None:
                            return None
                        outputs.update(result)
                    return cap_values(outputs)
            return None
        if name in NO_OP:
            return None
        return None

    def wrapper_rest(self, name, args, redirections):
        """Words a wrapper runs, mirroring classify handlers."""
        if name == "env":
            index = 0
            while index < len(args):
                text = args[index].text
                if text == "--":
                    index += 1
                    break
                if text in ("-u", "--unset", "-C", "--chdir",
                            "-P"):
                    index += 2
                    continue
                if text.startswith("-") and text != "-":
                    index += 1
                    continue
                if ASSIGNMENT.match(text):
                    parsed = self.assignment_parts(args[index])
                    if parsed is not None:
                        var, _, _, value_parts = parsed
                        values = self.parts_values(value_parts)
                        if values is not None:
                            self.set_var(var, frozenset(values))
                            self.exported.add(var)
                    index += 1
                    continue
                break
            return args[index:]
        if name == "timeout":
            rest = self.skip_options(
                args, {"-k", "--kill-after", "-s", "--signal"}
            )
            return rest[1:] if len(rest) >= 2 else []
        if name == "xargs":
            rest = self.skip_options(
                args,
                {"-a", "--arg-file", "-d", "--delimiter",
                 "-E", "--eof", "-I", "--replace", "-J",
                 "-L", "--max-lines", "-n", "--max-args",
                 "-P", "--max-procs", "-s", "--max-chars"},
            )
            return rest or [
                Word("echo", parts=[("lit", "echo", True)])
            ]
        if name == "sudo":
            return self.skip_options(
                args,
                {"-u", "--user", "-g", "--group", "-h",
                 "--host", "-p", "--prompt", "-C",
                 "--close-from", "-T", "--command-timeout",
                 "-t", "--type", "-U", "--other-user",
                 "-D", "--chdir", "-R", "--chroot"},
            )
        if name == "stdbuf":
            return self.skip_options(
                args,
                {"-i", "-o", "-e", "--input", "--output",
                 "--error"},
            )
        if name == "watch":
            return self.skip_options(args, {"-n", "--interval"})
        return self.skip_options(args, set())

    def shell_script(self, args, redirections):
        index = 0
        while index < len(args):
            text = args[index].text
            if text == "--":
                index += 1
                break
            if text in ("-o", "+o", "-O", "+O", "--rcfile",
                        "--init-file"):
                index += 2
                continue
            if re.fullmatch(r"[-+][A-Za-z]+", text):
                if "c" in text[1:]:
                    if index + 1 >= len(args) or \
                            args[index + 1].dynamic:
                        return None
                    return args[index + 1].text
                index += 1
                continue
            break
        if index < len(args):
            target = args[index]
            if target.text == "/dev/null":
                return ""
            for part in target.parts:
                if part[0] == "procsub":
                    scripts = self.script_output(part[1])
                    if scripts is None or len(scripts) != 1:
                        return None
                    return next(iter(scripts))
            return None
        for token in redirections:
            if token.heredoc:
                body = token.heredoc["body"]
                if token.heredoc["quoted"]:
                    return body
                values = self.resolve_fragment(body)
                if values is None or len(values) != 1:
                    return None
                return next(iter(values))
        return None

    def echo_output(self, texts):
        newline = True
        escapes = False
        index = 0
        while index < len(texts) and re.fullmatch(
            r"-[neE]+", texts[index]
        ):
            for flag in texts[index][1:]:
                if flag == "n":
                    newline = False
                elif flag == "e":
                    escapes = True
                elif flag == "E":
                    escapes = False
            index += 1
        if index < len(texts) and texts[index] == "--":
            index += 1
        output = " ".join(texts[index:])
        if escapes:
            if "\\c" in output:
                output = decode_escapes(
                    output.split("\\c", 1)[0]
                )
                newline = False
            else:
                output = decode_escapes(output)
        return {output + ("\n" if newline else "")}

    def printf_output(self, texts):
        if not texts:
            return None
        if texts[0] == "--":
            texts = texts[1:]
            if not texts:
                return None
        if texts[0].startswith("-") and texts[0] != "-":
            return None
        format_text = texts[0]
        args = list(texts[1:])
        output = []
        first = True
        while first or args:
            first = False
            index = 0
            consumed = 0
            while index < len(format_text):
                char = format_text[index]
                if char == "\\" and index + 1 < len(format_text):
                    if format_text[index + 1] == "c":
                        return {"".join(output)}
                    match = re.match(
                        r"\\(?:[0-7]{1,3}|x[0-9A-Fa-f]{1,2}|.)",
                        format_text[index:],
                        re.DOTALL,
                    )
                    piece = match.group(0)
                    if re.fullmatch(r"\\[0-7]{1,3}", piece):
                        output.append(chr(
                            int(piece[1:], 8) & 255
                        ))
                    else:
                        output.append(decode_escapes(piece))
                    index += len(piece)
                    continue
                if char != "%":
                    output.append(char)
                    index += 1
                    continue
                match = re.match(
                    r"%([-+ 0#]*)(\d+)?(?:\.(\d+))?"
                    r"([sbdioxXucq%])",
                    format_text[index:],
                )
                if not match:
                    return None
                flags, width, precision, conversion = \
                    match.groups()
                index += len(match.group(0))
                if conversion == "%":
                    output.append("%")
                    continue
                value = args.pop(0) if args else ""
                consumed += 1
                if conversion == "s":
                    piece = value
                    if precision is not None:
                        piece = piece[:int(precision)]
                elif conversion == "b":
                    if "\\c" in value:
                        output.append(decode_escapes(
                            value.split("\\c", 1)[0]
                        ))
                        return {"".join(output)}
                    piece = decode_escapes(value, ansi_c=True)
                elif conversion == "q":
                    piece = shlex.quote(value)
                elif conversion == "c":
                    piece = value[:1]
                else:
                    try:
                        number = int(value, 0) if value else 0
                    except ValueError:
                        number = ord(value[0]) if value[:1] in (
                            "'", '"',
                        ) and len(value) > 1 else 0
                    if conversion in "di":
                        piece = str(number)
                    elif conversion == "u":
                        piece = str(number % (1 << 64))
                    elif conversion == "o":
                        piece = format(number % (1 << 64), "o")
                    elif conversion == "x":
                        piece = format(number % (1 << 64), "x")
                    else:
                        piece = format(number % (1 << 64), "X")
                    if precision is not None:
                        piece = piece.rjust(int(precision), "0")
                if width is not None:
                    width = int(width)
                    if "-" in flags:
                        piece = piece.ljust(width)
                    elif "0" in flags and conversion in "dioxXu":
                        sign = ""
                        if piece[:1] in "+-":
                            sign, piece = piece[0], piece[1:]
                        piece = sign + piece.rjust(
                            width - len(sign), "0"
                        )
                    else:
                        piece = piece.rjust(width)
                output.append(piece)
            if consumed == 0:
                break
        return {"".join(output)}

    def expr_output(self, texts):
        if len(texts) == 1:
            return {texts[0] + "\n"}
        if len(texts) == 3 and texts[1] in (
            "+", "-", "*", "/", "%", "=", "!=", "<",
            ">", "<=", ">=",
        ):
            operator = texts[1]
            if operator in ("=", "!=", "<", ">", "<=", ">="):
                try:
                    a, b = int(texts[0]), int(texts[2])
                except ValueError:
                    a, b = texts[0], texts[2]
                result = {
                    "=": a == b, "!=": a != b, "<": a < b,
                    ">": a > b, "<=": a <= b, ">=": a >= b,
                }[operator]
                return {("1" if result else "0") + "\n"}
            try:
                values = arith_combine(
                    operator, {int(texts[0])}, {int(texts[2])}
                )
            except (ValueError, ExpansionError):
                return None
            if values is None:
                return None
            return {str(value) + "\n" for value in values}
        if len(texts) >= 2 and texts[0] == "length":
            return {str(len(texts[1])) + "\n"}
        if len(texts) >= 4 and texts[0] == "substr":
            try:
                start = int(texts[2]) - 1
                length = int(texts[3])
            except ValueError:
                return None
            return {texts[1][start:start + length] + "\n"}
        return None

    def filter_input(self, name, args, texts, redirections, inputs):
        """Known stdin text for a filter command, or None."""
        for token in redirections:
            if token.value == "<<<":
                if token.word is None:
                    return None
                values = self.word_values(token.word)
                if values is None:
                    return None
                return {value + "\n" for value in values}
            if token.heredoc:
                body = token.heredoc["body"]
                if token.heredoc["quoted"]:
                    return {body + "\n" if body else ""}
                values = self.resolve_fragment(body)
                if values is None:
                    return None
                return {
                    value + "\n" if value else ""
                    for value in values
                }
            if token.value == "<" and token.word is not None:
                if token.word.text == "/dev/null":
                    return {""}
                for part in token.word.parts:
                    if part[0] == "procsub":
                        outputs = self.script_output(part[1])
                        if outputs is None:
                            return None
                        return {
                            output + "\n" if output else ""
                            for output in outputs
                        }
                return None
        # File operands by command; pattern and set operands
        # are not files.
        option_values = {
            "head": {"-n", "-c", "--lines", "--bytes"},
            "tail": {"-n", "-c", "--lines", "--bytes"},
            "grep": {"-e", "-f", "-m", "-A", "-B", "-C",
                     "--regexp", "--file", "--max-count"},
            "egrep": {"-e", "-f", "-m", "-A", "-B", "-C"},
            "fgrep": {"-e", "-f", "-m", "-A", "-B", "-C"},
            "cut": {"-c", "-f", "-b", "-d", "--delimiter",
                    "--fields", "--characters", "--bytes"},
            "sort": {"-k", "-t", "-o", "--key",
                     "--field-separator", "--output"},
            "base64": {"-w", "--wrap"},
            "fold": {"-w", "--width"},
        }.get(name, set())
        operands = []
        index = 0
        while index < len(args):
            text = texts[index]
            if text in option_values:
                index += 2
                continue
            if text.startswith("-") and text != "-":
                index += 1
                continue
            operands.append(args[index])
            index += 1
        if name in ("grep", "egrep", "fgrep"):
            operands = operands[1:]
        elif name in ("tr", "tee"):
            operands = []
        for word in operands:
            for part in word.parts:
                if part[0] == "procsub":
                    outputs = self.script_output(part[1])
                    if outputs is None:
                        return None
                    return {
                        output + "\n" if output else ""
                        for output in outputs
                    }
            if word.text == "/dev/null":
                return {""}
            if word.text == "-":
                return inputs if inputs is not None else \
                    self.stdin_source \
                    if isinstance(self.stdin_source, frozenset) \
                    else None
            return None
        if inputs is not None:
            return inputs
        return self.stdin_source \
            if isinstance(self.stdin_source, frozenset) else None

    def filter_output(
        self, name, args, texts, redirections, inputs
    ):
        source = self.filter_input(
            name, args, texts, redirections, inputs
        )
        if source is None:
            return None
        out = set()
        for text in source:
            result = self.filter_transform(
                name, texts, text
            )
            if result is None:
                return None
            out.add(result)
        return cap_values(out)

    def filter_transform(self, name, texts, text):
        lines = text.splitlines(keepends=True)
        if name == "cat":
            if any(
                text_arg.startswith("-") and text_arg != "-"
                for text_arg in texts
            ):
                return None
            return text
        if name == "tac":
            return "".join(reversed(lines))
        if name == "rev":
            return "".join(
                line.rstrip("\n")[::-1]
                + ("\n" if line.endswith("\n") else "")
                for line in lines
            )
        if name in ("base64", "base32"):
            decode = any(
                arg in ("-d", "--decode")
                or re.fullmatch(r"-[A-Za-z]*d[A-Za-z]*", arg)
                for arg in texts
            )
            module = base64.b64decode if name == "base64" \
                else base64.b32decode
            encoder = base64.b64encode if name == "base64" \
                else base64.b32encode
            try:
                if decode:
                    compact = re.sub(r"\s+", "", text)
                    return module(compact).decode(
                        "utf-8", "surrogateescape"
                    )
                return encoder(text.encode()).decode() + "\n"
            except Exception:
                return None
        if name in ("head", "tail"):
            count = 10
            unit = "lines"
            index = 0
            while index < len(texts):
                arg = texts[index]
                match = re.fullmatch(r"-n\s*(-?\d+)", arg) or \
                    re.fullmatch(r"-(\d+)", arg)
                if arg in ("-n", "--lines") and \
                        index + 1 < len(texts):
                    try:
                        count = int(texts[index + 1])
                    except ValueError:
                        return None
                    index += 2
                    continue
                if arg in ("-c", "--bytes") and \
                        index + 1 < len(texts):
                    try:
                        count = int(texts[index + 1])
                    except ValueError:
                        return None
                    unit = "bytes"
                    index += 2
                    continue
                match_c = re.fullmatch(r"-c\s*(-?\d+)", arg)
                if match_c:
                    count = int(match_c.group(1))
                    unit = "bytes"
                elif match:
                    count = int(match.group(1))
                elif arg.startswith("-") and arg != "-":
                    return None
                index += 1
            if unit == "bytes":
                if name == "head":
                    return text[:count] if count >= 0 \
                        else text[:count]
                return text[-count:] if count > 0 else (
                    text[count:] if count < 0 else ""
                )
            if name == "head":
                return "".join(
                    lines[:count] if count >= 0
                    else lines[:count]
                )
            if count >= 0:
                return "".join(lines[-count:]) if count else ""
            return "".join(lines[-count - 1:])
        if name == "sort":
            if any(arg.startswith("-") for arg in texts):
                if set(texts) <= {"-r", "--reverse", "-u",
                                  "--unique"}:
                    result = sorted(set(lines)) \
                        if "-u" in texts or "--unique" in texts \
                        else sorted(lines)
                    if "-r" in texts or "--reverse" in texts:
                        result.reverse()
                    return "".join(result)
                return None
            return "".join(sorted(lines))
        if name == "uniq":
            result = []
            for line in lines:
                if not result or result[-1] != line:
                    result.append(line)
            return "".join(result)
        if name == "tee":
            return text
        if name == "wc":
            flags = "".join(
                arg[1:] for arg in texts
                if arg.startswith("-")
            )
            counts = []
            if not flags or "l" in flags:
                counts.append(str(len(lines)))
            if not flags or "w" in flags:
                counts.append(str(len(text.split())))
            if not flags or "c" in flags:
                counts.append(str(len(text.encode())))
            if "m" in flags:
                counts.append(str(len(text)))
            return " ".join(counts) + "\n"
        if name in ("grep", "egrep", "fgrep"):
            operands = [
                arg for arg in texts
                if not arg.startswith("-")
            ]
            if len(operands) != 1:
                return None
            pattern = operands[0]
            invert = any(
                re.fullmatch(r"-[A-Za-z]*v[A-Za-z]*", arg)
                for arg in texts
            )
            quiet = any(
                re.fullmatch(r"-[A-Za-z]*[qcl][A-Za-z]*", arg)
                for arg in texts
            )
            if quiet:
                return ""
            matched = []
            for line in lines:
                try:
                    hit = pattern in line if name == "fgrep" \
                        else re.search(pattern, line) is not None
                except re.error:
                    return None
                if hit != invert:
                    matched.append(line)
            return "".join(matched)
        if name == "tr":
            return self.tr_transform(texts, text)
        if name == "cut":
            return self.cut_transform(texts, text)
        if name == "nl":
            return "".join(
                "%6d\t%s" % (at + 1, line)
                for at, line in enumerate(lines)
            )
        if name == "fold":
            width = 80
            for at, arg in enumerate(texts):
                if arg in ("-w", "--width") and \
                        at + 1 < len(texts):
                    try:
                        width = int(texts[at + 1])
                    except ValueError:
                        return None
            out = []
            for line in lines:
                body = line.rstrip("\n")
                for start in range(0, max(len(body), 1), width):
                    out.append(body[start:start + width] + "\n")
            return "".join(out)
        if name in ("expand", "unexpand", "column", "paste",
                    "join", "comm", "diff", "cmp", "shuf",
                    "fmt", "pr"):
            return None
        return None

    def tr_transform(self, texts, text):
        flags = ""
        operands = []
        for arg in texts:
            if arg.startswith("-") and arg != "-" and \
                    not operands:
                flags += arg[1:]
            else:
                operands.append(arg)
        if not operands:
            return None

        def expand_set(spec):
            chars = []
            index = 0
            while index < len(spec):
                if spec.startswith("[:", index):
                    end = spec.find(":]", index)
                    if end < 0:
                        return None
                    class_name = spec[index + 2:end]
                    ranges = {
                        "upper": "ABCDEFGHIJKLMNOPQRSTUVWXYZ",
                        "lower": "abcdefghijklmnopqrstuvwxyz",
                        "digit": "0123456789",
                        "alpha": "ABCDEFGHIJKLMNOPQRSTUVWXYZ"
                                 "abcdefghijklmnopqrstuvwxyz",
                        "alnum": "ABCDEFGHIJKLMNOPQRSTUVWXYZ"
                                 "abcdefghijklmnopqrstuvwxyz"
                                 "0123456789",
                        "space": " \t\n\r\v\f",
                        "blank": " \t",
                    }
                    if class_name not in ranges:
                        return None
                    chars.extend(ranges[class_name])
                    index = end + 2
                    continue
                if spec[index] == "\\" and index + 1 < len(spec):
                    chars.append(decode_escapes(
                        spec[index:index + 2]
                    ))
                    index += 2
                    continue
                if index + 2 < len(spec) \
                        and spec[index + 1] == "-":
                    low, high = ord(spec[index]), ord(spec[index + 2])
                    if high < low or high - low > 256:
                        return None
                    chars.extend(
                        chr(code) for code in range(low, high + 1)
                    )
                    index += 3
                    continue
                chars.append(spec[index])
                index += 1
            return chars

        source = expand_set(operands[0])
        if source is None:
            return None
        if "d" in flags:
            delete = set(source)
            if "c" in flags or "C" in flags:
                return "".join(
                    char for char in text if char in delete
                )
            return "".join(
                char for char in text if char not in delete
            )
        if len(operands) < 2:
            if "s" in flags:
                squeeze = set(source)
                out = []
                for char in text:
                    if char in squeeze and out \
                            and out[-1] == char:
                        continue
                    out.append(char)
                return "".join(out)
            return None
        target = expand_set(operands[1])
        if target is None or not target:
            return None
        mapping = {}
        for at, char in enumerate(source):
            mapping[char] = target[min(at, len(target) - 1)]
        if "c" in flags or "C" in flags:
            keep = set(source)
            return "".join(
                char if char in keep else target[-1]
                for char in text
            )
        result = "".join(mapping.get(char, char) for char in text)
        if "s" in flags:
            squeeze = set(target)
            out = []
            for char in result:
                if char in squeeze and out and out[-1] == char:
                    continue
                out.append(char)
            result = "".join(out)
        return result

    def cut_transform(self, texts, text):
        mode = None
        spec = None
        delimiter = "\t"
        index = 0
        while index < len(texts):
            arg = texts[index]
            if arg in ("-c", "-f", "-b") and index + 1 < len(texts):
                mode, spec = arg[1], texts[index + 1]
                index += 2
                continue
            match = re.fullmatch(r"-([cfb])(.+)", arg)
            if match:
                mode, spec = match.group(1), match.group(2)
            elif arg in ("-d", "--delimiter") and \
                    index + 1 < len(texts):
                delimiter = texts[index + 1][:1]
                index += 1
            elif arg.startswith("-d"):
                delimiter = arg[2:3]
            elif arg.startswith("-"):
                return None
            index += 1
        if mode is None or spec is None:
            return None
        positions = set()
        for piece in spec.split(","):
            match = re.fullmatch(r"(\d+)?-(\d+)?", piece)
            if match:
                low = int(match.group(1) or 1)
                high = int(match.group(2) or 100000)
                positions.update(range(low, high + 1))
            elif piece.isdigit():
                positions.add(int(piece))
            else:
                return None
        out = []
        for line in text.splitlines(keepends=True):
            body = line.rstrip("\n")
            newline = "\n" if line.endswith("\n") else ""
            if mode == "f":
                fields = body.split(delimiter)
                picked = [
                    fields[at - 1]
                    for at in sorted(positions)
                    if 1 <= at <= len(fields)
                ]
                out.append(delimiter.join(picked) + newline)
            else:
                out.append("".join(
                    body[at - 1]
                    for at in sorted(positions)
                    if 1 <= at <= len(body)
                ) + newline)
        return "".join(out)


    # -- evaluation -----------------------------------------

    def redirection_input(self, redirections):
        """Known stdin text from input redirections."""
        source = None
        for token in redirections:
            if token.value == "<<<":
                if token.word is None:
                    source = UNKNOWN
                    continue
                values = self.word_values(token.word)
                source = frozenset(
                    value + "\n" for value in values
                ) if values is not None else UNKNOWN
            elif token.heredoc:
                body = token.heredoc["body"]
                if token.heredoc["quoted"]:
                    source = frozenset({
                        body + "\n" if body else ""
                    })
                else:
                    values = self.resolve_fragment(body)
                    source = frozenset(
                        value + "\n" if value else ""
                        for value in values
                    ) if values is not None else UNKNOWN
            elif token.value == "<" and token.word is not None:
                if token.word.text == "/dev/null":
                    source = frozenset({""})
                else:
                    source = UNKNOWN
                    for part in token.word.parts:
                        if part[0] == "procsub":
                            outputs = self.script_output(part[1])
                            source = frozenset(
                                output + "\n" if output else ""
                                for output in outputs
                            ) if outputs is not None else UNKNOWN
        return source

    def evaluate(self, node, live, definite):
        if not live:
            return Result(False, None)
        kind = node[0]
        if kind == "list":
            return self.evaluate_list(node[1], live, definite)
        if kind == "pipeline":
            _, negate, stages = node
            builds = False
            statuses = []
            exits = None
            for stage in stages:
                if len(stages) > 1:
                    result = self.scoped(stage, live, definite)
                else:
                    result = self.evaluate(
                        stage, live, definite
                    )
                builds = builds or result.builds
                statuses.append(result.status)
                if len(stages) == 1:
                    exits = result.exits
            if all(status == 0 for status in statuses):
                status = 0
            elif any(status == 1 for status in statuses):
                # The build step runs with pipefail.
                status = 1
            else:
                status = None
            if negate and status is not None:
                status = 1 if status == 0 else 0
            return Result(builds, status, exits)
        if kind == "subshell" or kind == "coproc":
            result = self.scoped(node[1], live, definite)
            return Result(result.builds, result.status)
        if kind == "group":
            return self.evaluate(node[1], live, definite)
        if kind == "redirected":
            saved_stdin = self.stdin_source
            source = self.redirection_input(node[2])
            if source is not None:
                self.stdin_source = source
            try:
                result = self.evaluate(node[1], live, definite)
            finally:
                self.stdin_source = saved_stdin
            builds = result.builds or (
                live
                and self.substitutions_build([], node[2])
            )
            return Result(builds, result.status, result.exits)
        if kind == "if":
            return self.evaluate_if(node, live, definite)
        if kind in ("while", "until"):
            return self.evaluate_while(node, live, definite)
        if kind == "forarith":
            return self.evaluate_forarith(node, live)
        if kind in ("for", "select"):
            return self.evaluate_for(node, live)
        if kind == "case":
            return self.evaluate_case(node, live)
        if kind == "function":
            names = self.word_values(node[1])
            if names is not None:
                for name in names:
                    if NAME.match(name):
                        self.functions[name] = node[2]
            return Result(False, 0)
        if kind == "simple":
            return self.classify(node[1], node[2])
        return Result(True, None)

    def body_has_control(self, node):
        stack = [node]
        while stack:
            item = stack.pop()
            if isinstance(item, list):
                stack.extend(item)
                continue
            if not isinstance(item, tuple) or not item:
                continue
            if item[0] == "simple":
                if item[1] and item[1][0].text in (
                    "break", "continue", "exit", "return",
                    "exec",
                ):
                    return True
                continue
            if item[0] == "function":
                continue
            stack.extend(item[1:])
        return False

    def evaluate_while(self, node, live, definite):
        kind, condition_node, body = node
        builds = False
        simulate = not self.body_has_control(body)
        snap = self.snapshot()
        for _ in range(20 if simulate else 1):
            condition = self.evaluate(
                condition_node, live, definite
            )
            builds = builds or condition.builds
            body_live = condition.status != 1 \
                if kind == "while" else condition.status != 0
            if not body_live:
                return Result(builds, None)
            after_condition = self.snapshot()
            result = self.evaluate(body, live, False)
            builds = builds or result.builds
            if condition.status is None:
                self.merge([after_condition, self.snapshot()])
                return Result(builds, None)
        self.merge([snap, self.snapshot()])
        return Result(builds, None)

    def evaluate_if(self, node, live, definite):
        builds = False
        outcomes = []
        reachable = self.snapshot()
        for condition, body in node[1]:
            self.restore(reachable)
            result = self.evaluate(condition, live, definite)
            builds = builds or result.builds
            after_condition = self.snapshot()
            if result.status == 1:
                reachable = after_condition
                continue
            body_result = self.evaluate(body, live, False)
            builds = builds or body_result.builds
            if result.status == 0:
                return Result(
                    builds, None, body_result.exits
                )
            outcomes.append(self.snapshot())
            reachable = after_condition
        else:
            self.restore(reachable)
            if node[2] is not None:
                result = self.evaluate(node[2], live, False)
                builds = builds or result.builds
                outcomes.append(self.snapshot())
            else:
                outcomes.append(reachable)
        self.merge(outcomes)
        return Result(builds, None)

    def evaluate_forarith(self, node, live):
        header, body = node[1], node[2]
        words = [
            token.word for token in header
            if token.kind == "word"
        ]
        builds = live and self.substitutions_build(words)
        arith = header[0].word.parts[0][1]
        pieces = split_arith_header(arith)
        if pieces is None:
            result = self.evaluate(body, live, False)
            return Result(builds or result.builds, None)
        init, condition, step = pieces
        try:
            if init.strip():
                self.arith_values(init)
        except ExpansionError:
            return Result(builds, None)
        simulate = not self.body_has_control(body)
        snap = self.snapshot()
        for _ in range(20 if simulate else 1):
            try:
                status = self.arith_status(condition) \
                    if condition.strip() else 0
            except ExpansionError:
                return Result(builds, None)
            if status == 1:
                return Result(builds, None)
            after_init = self.snapshot()
            result = self.evaluate(body, live, False)
            builds = builds or result.builds
            if status is None:
                self.merge([after_init, self.snapshot()])
                return Result(builds, None)
            try:
                if step.strip():
                    self.arith_values(step)
            except ExpansionError:
                return Result(builds, None)
        self.merge([snap, self.snapshot()])
        return Result(builds, None)

    def evaluate_for(self, node, live):
        kind, header, body = node
        words = [
            token.word for token in header
            if token.kind == "word"
        ]
        builds = live and self.substitutions_build(words)
        texts = plain(words)
        variable = texts[0] if texts and NAME.match(texts[0]) \
            else None
        if kind == "select" or "in" not in texts:
            if variable:
                self.mark_unknown(variable)
            snap = self.snapshot()
            result = self.evaluate(body, live, False)
            self.merge([snap, self.snapshot()])
            return Result(builds or result.builds, None)
        at = texts.index("in")
        if at == 0:
            result = self.evaluate(body, live, False)
            return Result(builds or result.builds, None)
        values = []
        known = True
        for word in words[at + 1:]:
            options = self.expand_word(word)
            if len(options) != 1 or any(
                isinstance(field, Word) for field in options[0]
            ):
                known = False
                break
            values.extend(options[0])
        if not known:
            if variable:
                self.mark_unknown(variable)
            snap = self.snapshot()
            result = self.evaluate(body, live, False)
            self.merge([snap, self.snapshot()])
            return Result(builds or result.builds, None)
        if not values:
            return Result(builds, None)
        for value in values[:20]:
            self.loop_evals += 1
            if variable:
                self.set_var(variable, frozenset({value}))
            result = self.evaluate(body, live, False)
            builds = builds or result.builds
            if self.loop_evals > 200:
                break
        if len(values) > 20 and variable:
            self.set_var(
                variable, frozenset({values[-1]})
            )
        return Result(builds, None)

    def evaluate_case(self, node, live):
        _, subject, branches = node
        builds = live and self.substitutions_build([subject])
        try:
            values = self.word_values(subject)
        except ExpansionError:
            return Result(builds, None)
        snap = self.snapshot()
        outcomes = []
        fallthrough = False
        matched_all = False
        for patterns, body, terminator in branches:
            pattern_values = []
            for pattern in patterns:
                resolved = self.pattern_word(pattern)
                if resolved is None:
                    pattern_values = None
                    break
                pattern_values.extend(resolved)
            if values is not None and pattern_values is not None:
                matching = {
                    value for value in values
                    if any(
                        pattern_match(pattern, value)
                        for pattern in pattern_values
                    )
                }
                if not matching and not fallthrough:
                    continue
                if matching == set(values) and not outcomes \
                        and not fallthrough:
                    # The one branch a known subject takes.
                    result = self.evaluate(body, live, False)
                    builds = builds or result.builds
                    if terminator != ";&":
                        return Result(builds, None)
                    fallthrough = True
                    continue
            self.restore(snap)
            result = self.evaluate(body, live, False)
            builds = builds or result.builds
            outcomes.append(self.snapshot())
            if pattern_values is not None and any(
                pattern in ("*", "**")
                for pattern in pattern_values
            ):
                matched_all = True
                break
            fallthrough = terminator == ";&"
        if not matched_all:
            outcomes.append(snap)
        self.merge(outcomes)
        return Result(builds, None)

    def evaluate_list(self, items, live, definite):
        builds = False
        status = 0
        exits = None
        stopped = False
        for connector, pipeline, background in items:
            if stopped:
                item_live = False
                item_definite = False
            elif connector == "&&":
                item_live = live and status != 1
                item_definite = definite and status == 0
            elif connector == "||":
                item_live = live and status != 0
                item_definite = definite and status == 1
            else:
                item_live = live
                item_definite = definite
            conditional = item_live and not background \
                and connector in ("&&", "||") \
                and status is None
            snap = self.snapshot()
            if background:
                result = self.scoped(
                    pipeline, item_live, item_definite
                )
            else:
                result = self.evaluate(
                    pipeline, item_live, item_definite
                )
            if conditional:
                self.merge([snap, self.snapshot()])
            builds = builds or result.builds
            if background:
                status = 0
            elif item_live:
                status = result.status
            # An unconditional exit, return, break, or exec
            # stops the rest of this list whenever the list
            # runs, even when the list itself is conditional.
            if (
                item_live
                and not background
                and result.exits
                and (
                    connector == ";"
                    or item_definite
                )
            ):
                stopped = True
                if item_definite:
                    exits = result.exits
        return Result(builds, status, exits)

    # -- classification -------------------------------------

    def classify(self, words, redirections):
        builds = self.substitutions_build(words, redirections)
        try:
            result = self.classify_words(words, redirections)
        except ExpansionError:
            result = Result(False, 1)
        result.builds = result.builds or builds
        return result

    def classify_words(
        self, words, redirections=(), external=False
    ):
        assignments = []
        index = 0
        while index < len(words) and \
                self.assignment_parts(words[index]) is not None:
            assignments.append(words[index])
            index += 1
        rest = words[index:]
        if not rest:
            if external:
                return Result(False, 0)
            status = 0
            for word in assignments:
                if not self.apply_assignment(word, True):
                    status = 1
            return Result(False, status)
        # Prefix assignment values expand before the command
        # words; the assignments themselves apply only to the
        # command environment.
        prefix = []
        for word in assignments:
            name, subscript, append, value_parts = \
                self.assignment_parts(word)
            if word.array_elements is not None:
                prefix.append((word, None))
                continue
            values = self.parts_values(value_parts)
            prefix.append((
                word,
                (name, subscript, append, values),
            ))
        possibilities = self.expand_words(rest)
        if len(possibilities) == 1:
            return self.classify_single(
                possibilities[0], redirections, external,
                prefix,
            )
        builds = False
        statuses = set()
        exits = set()
        outcomes = []
        snap = self.snapshot()
        for expanded in possibilities:
            self.restore(snap)
            result = self.classify_single(
                expanded, redirections, external, prefix
            )
            builds = builds or result.builds
            statuses.add(result.status)
            exits.add(result.exits)
            outcomes.append(self.snapshot())
        self.merge(outcomes)
        return Result(
            builds,
            statuses.pop() if len(statuses) == 1 else None,
            exits.pop() if len(exits) == 1 else None,
        )

    def apply_prefix(self, prefix):
        """Apply prefix assignments, return a restore snap."""
        if not prefix:
            return None
        snap = self.snapshot()
        for word, parsed in prefix:
            if parsed is None:
                self.apply_assignment(word)
                continue
            name, subscript, append, values = parsed
            if subscript is not None:
                self.apply_element_assignment(
                    name, subscript, append, values
                )
            elif values is None:
                self.mark_unknown(name)
            else:
                self.set_var(
                    name, frozenset(values), append=append
                )
        return snap

    def classify_single(
        self, words, redirections=(), external=False,
        prefix=(),
    ):
        if not words:
            return Result(False, 0)
        first = words[0]
        if first.parts and first.parts[0][0] == "arithcmd":
            return Result(
                False,
                self.arith_status(first.parts[0][1]),
            )
        if first.parts and first.parts[0][0] == "cond":
            return Result(
                False,
                self.conditional_status(first.parts[0][1]),
            )
        if not first.dynamic and any(
            char in first.text for char in " \t\n"
        ):
            # A name with whitespace in it, however spelled,
            # resolves by its first word: echo\ hi and
            # 'echo hi' name no build.
            split = [
                Word(piece, parts=[("lit", piece, True)])
                for piece in first.text.split()
            ]
            if not split:
                return Result(False, 1)
            return self.classify_single(
                split + words[1:], redirections, external,
                prefix,
            )
        if first.text == "" and not first.dynamic:
            return Result(False, 1)
        name = command_name(first)
        args = words[1:]
        texts = plain(args)
        if name is None:
            return Result(True, None)
        if not external and "/" not in first.text:
            if name in self.functions:
                if name in self.calling:
                    return Result(False, None)
                snap = self.apply_prefix(prefix)
                saved_positional = self.positional
                self.positional = [
                    None if word.dynamic
                    else frozenset({word.text})
                    for word in args
                ]
                self.locals_stack.append({})
                self.calling.add(name)
                try:
                    result = self.evaluate(
                        self.functions[name], True, True
                    )
                finally:
                    self.calling.discard(name)
                    frame = self.locals_stack.pop()
                    for var, saved in frame.items():
                        if saved is UNKNOWN:
                            self.mark_unknown(var)
                            self.exported.discard(var)
                        else:
                            self.variables[var] = saved[0]
                            if saved[1]:
                                self.exported.add(var)
                            else:
                                self.exported.discard(var)
                    self.positional = saved_positional
                    if snap is not None:
                        # Prefix assignments end with the call;
                        # other state changes in the body stay.
                        current = self.snapshot()
                        self.restore(snap)
                        for at in range(len(current)):
                            if at not in (3, 4, 5):
                                pass
                        merged = list(current)
                        for var, _, _, _ in (
                            parsed for _, parsed in prefix
                            if parsed is not None
                        ):
                            if var in snap[3]:
                                merged[3][var] = snap[3][var]
                            else:
                                merged[3].pop(var, None)
                        self.restore(tuple(merged))
                exits = result.exits
                if exits == "return":
                    exits = None
                return Result(
                    result.builds, result.status, exits
                )
            if name in self.aliases:
                if not self.expand_aliases:
                    return Result(False, 1)
                script = self.aliases[name]
                if texts:
                    script += " " + " ".join(
                        shlex.quote(text) for text in texts
                    )
                snap = self.apply_prefix(prefix)
                try:
                    return Result(
                        self.script_builds(
                            script, persist=True
                        ),
                        None,
                    )
                finally:
                    if snap is not None:
                        current = self.snapshot()
                        merged = list(current)
                        for var, _, _, _ in (
                            parsed for _, parsed in prefix
                            if parsed is not None
                        ):
                            if var in snap[3]:
                                merged[3][var] = snap[3][var]
                            else:
                                merged[3].pop(var, None)
                        self.restore(tuple(merged))
            if name in self.hashes and name not in BUILTINS:
                mapped = Word(
                    self.hashes[name],
                    parts=[("lit", self.hashes[name], True)],
                )
                return self.classify_single(
                    [mapped] + args, redirections,
                    external=True, prefix=prefix,
                )
        if name in ("exit", "return", "logout"):
            status = None
            if texts and re.fullmatch(r"[0-9]+", texts[0]):
                status = 0 if int(texts[0]) == 0 else 1
            return Result(
                False,
                status,
                "return" if name == "return" else "exit",
            )
        if name in ("true", ":"):
            return Result(False, 0)
        if name == "false":
            return Result(False, 1)
        if name in ("break", "continue"):
            return Result(False, 0, name)
        if name == "let":
            status = 0
            for text in texts:
                status = self.arith_status(text)
            return Result(False, status)
        if name in ("test", "["):
            operands = texts
            if name == "[":
                if not operands or operands[-1] != "]":
                    return Result(False, 1)
                operands = operands[:-1]
            if any(word.dynamic for word in args):
                return Result(False, None)
            return Result(False, self.test_status(operands))
        if name in ("echo", "pwd", "dirs", "times"):
            return Result(False, 0)
        if name == "printf":
            return self.printf_command(args, texts)
        if name in (
            "export", "readonly", "declare", "typeset",
            "local",
        ):
            return self.declare_command(name, args, texts)
        if name == "alias":
            for text in texts:
                if "=" in text and NAME.match(
                    text.split("=", 1)[0]
                ):
                    key, value = text.split("=", 1)
                    self.aliases[key] = value
            return Result(False, 0)
        if name == "unalias":
            if "-a" in texts:
                self.aliases.clear()
            for text in texts:
                self.aliases.pop(text, None)
            return Result(False, 0)
        if name == "unset":
            return self.unset_command(texts)
        if name == "set":
            return self.set_command(args, texts)
        if name == "shift":
            count = 1
            if texts and texts[0].isdigit():
                count = int(texts[0])
            if self.positional is not None:
                if count > len(self.positional):
                    return Result(False, 1)
                self.positional = self.positional[count:]
            return Result(False, 0)
        if name == "hash":
            return self.hash_command(texts)
        if name == "read":
            return self.read_command(args, texts, redirections)
        if name in ("mapfile", "readarray"):
            return self.mapfile_command(
                args, texts, redirections
            )
        if name == "getopts":
            if len(texts) >= 2 and NAME.match(texts[1]):
                self.mark_unknown(texts[1])
            return Result(False, None)
        if name in (".", "source"):
            return self.source_command(args, texts, redirections, prefix)
        if name == "shopt":
            if "expand_aliases" in texts:
                if "-s" in texts:
                    self.expand_aliases = True
                elif "-u" in texts:
                    self.expand_aliases = False
            return Result(False, None)
        if texts in (
            ["--help"], ["--version"], ["-version"], ["-h"],
            ["-V"], ["--usage"],
        ):
            return Result(False, 0)
        if name in (
            "go", "cargo", "dotnet", "rustc", "docker",
            "podman", "kubectl", "helm", "terraform", "pulumi",
        ) and texts in (
            ["version"], ["--info"],
        ):
            return Result(False, 0)
        if name == "git":
            return self.git_command(args)
        if name in (
            "poetry", "pipenv", "uv", "hatch", "conda", "mamba",
            "micromamba", "pdm", "rye",
        ) and texts[:1] == ["run"]:
            return self.rest(
                self.skip_options(
                    args[1:],
                    {"--with", "--python", "-p", "--env", "-n",
                     "--name", "--extras", "-E", "--group",
                     "--only", "--no"},
                ),
                redirections,
            )
        if name in ("docker", "podman") and texts[:1] in (
            ["run"], ["exec"], ["create"],
        ):
            return self.container_command(args[1:])
        handler = getattr(
            self, "wrap_" + name.replace("-", "_"), None
        )
        if handler is not None:
            return handler(args, redirections, prefix)
        if name in SHELLS:
            return self.shell_command(args, redirections)
        if name in (
            "python", "python3", "perl", "ruby", "node", "php"
        ):
            return self.interpreter(name, args, redirections)
        if name in ("make", "gmake", "ninja"):
            if any(
                arg in (
                    "-n", "--dry-run", "--just-print", "--recon"
                )
                or re.fullmatch(r"-[A-Za-z]*n[A-Za-z]*", arg)
                for arg in texts
            ):
                return Result(False, None)
            return Result(True, None)
        if name == "find":
            return self.find_command(args)
        if name == "trap":
            return self.trap_command(args)
        if name in NO_OP:
            return Result(False, None)
        return Result(True, None)

    def printf_command(self, args, texts):
        if "-v" in texts:
            at = texts.index("-v")
            if at + 1 < len(texts) and NAME.match(texts[at + 1]):
                variable = texts[at + 1]
                rest = texts[at + 2:]
                if any(word.dynamic for word in args[at + 2:]):
                    self.mark_unknown(variable)
                else:
                    output = self.printf_output(rest)
                    if output is None:
                        self.mark_unknown(variable)
                    else:
                        self.set_var(
                            variable, frozenset(output)
                        )
            return Result(False, 0)
        return Result(False, 0)

    def declare_command(self, name, args, texts):
        options = ""
        operands = []
        for word, text in zip(args, texts):
            if not operands and re.fullmatch(r"[-+][A-Za-z]+", text):
                options += text
                continue
            operands.append(word)
        if name == "local" and not self.locals_stack:
            return Result(False, 1)
        print_only = "p" in options and not any(
            self.assignment_parts(word, True) is not None
            for word in operands
        )
        if print_only:
            return Result(False, 0)
        status = 0
        for word in operands:
            parsed = self.assignment_parts(word, True)
            if parsed is not None:
                var, subscript, append, value_parts = parsed
                if name == "local":
                    self.remember_local(var)
                if "n" in options and subscript is None:
                    values = self.parts_values(value_parts)
                    if values is not None and len(values) == 1:
                        self.namerefs[var] = next(iter(values))
                    continue
                if "A" in options and var not in self.assoc:
                    self.assoc[var] = {}
                if "a" in options and var not in self.arrays:
                    self.arrays[var] = ()
                if "i" in options:
                    self.integer.add(var)
                if "r" in options:
                    # The assignment itself still applies.
                    self.readonly.discard(var)
                if not self.apply_assignment(word, True):
                    status = 1
                if "l" in options or "u" in options:
                    values = self.get_var(var)
                    if isinstance(values, frozenset):
                        convert = str.lower if "l" in options \
                            else str.upper
                        self.set_var(var, frozenset(
                            convert(value) for value in values
                        ))
                if "r" in options or name == "readonly":
                    self.readonly.add(var)
                if "x" in options or name == "export":
                    self.exported.add(var)
                continue
            if NAME.match(word.text) and not word.dynamic:
                var = word.text
                if name == "local":
                    self.remember_local(var)
                if "n" in options:
                    continue
                if "A" in options:
                    self.assoc.setdefault(var, {})
                    self.variables.pop(var, None)
                elif "a" in options:
                    self.arrays.setdefault(var, ())
                    self.variables.pop(var, None)
                elif name in ("declare", "typeset", "local") \
                        and var not in self.variables \
                        and var not in self.arrays:
                    self.variables[var] = None
                if "i" in options:
                    self.integer.add(var)
                if "r" in options or name == "readonly":
                    self.readonly.add(var)
                if "x" in options or name == "export":
                    self.exported.add(var)
                if name == "export" and "-" in options \
                        and "n" in options:
                    self.exported.discard(var)
        return Result(False, status)

    def remember_local(self, var):
        frame = self.locals_stack[-1]
        if var not in frame:
            if var in self.variables:
                frame[var] = (
                    self.variables[var],
                    var in self.exported,
                )
            else:
                frame[var] = UNKNOWN

    def unset_command(self, texts):
        mode = "var"
        status = 0
        for text in texts:
            if text in ("-v", "-f", "-n"):
                mode = {"-v": "var", "-f": "function",
                        "-n": "nameref"}[text]
                continue
            if text.startswith("-"):
                continue
            if mode == "function":
                self.functions.pop(text, None)
            elif mode == "nameref":
                self.namerefs.pop(text, None)
            elif NAME.match(text):
                self.unset_var(text)
        return Result(False, status)

    def set_command(self, args, texts):
        index = 0
        while index < len(texts):
            text = texts[index]
            if text == "--":
                index += 1
                break
            if text in ("-o", "+o") and index + 1 < len(texts):
                option = texts[index + 1]
                enabled = text == "-o"
                if option == "nounset":
                    self.nounset = enabled
                elif option == "errexit":
                    self.errexit = enabled
                elif option == "pipefail":
                    self.pipefail = enabled
                index += 2
                continue
            if re.fullmatch(r"[-+][A-Za-z]+", text):
                enabled = text.startswith("-")
                for flag in text[1:]:
                    if flag == "u":
                        self.nounset = enabled
                    elif flag == "e":
                        self.errexit = enabled
                index += 1
                continue
            break
        if index < len(texts) or (
            texts and texts[-1] == "--"
        ):
            self.positional = [
                None if word.dynamic
                else frozenset({word.text})
                for word in args[index:]
            ]
        return Result(False, 0)

    def hash_command(self, texts):
        index = 0
        while index < len(texts):
            text = texts[index]
            if text == "-r":
                self.hashes.clear()
            elif text == "-d" and index + 1 < len(texts):
                self.hashes.pop(texts[index + 1], None)
                index += 1
            elif text == "-p" and index + 2 < len(texts):
                self.hashes[texts[index + 2]] = texts[index + 1]
                index += 2
            index += 1
        return Result(False, 0)

    def read_command(self, args, texts, redirections):
        variables = []
        array = None
        prompt = False
        index = 0
        while index < len(texts):
            text = texts[index]
            if text in ("-p", "-d", "-n", "-N", "-t", "-u"):
                index += 2
                continue
            if text == "-a" and index + 1 < len(texts):
                array = texts[index + 1]
                index += 2
                continue
            if re.fullmatch(r"-[A-Za-z]+", text):
                index += 1
                continue
            if NAME.match(text):
                variables.append(text)
            index += 1
        if not variables and array is None:
            variables = ["REPLY"]
        source = self.filter_input(
            "read", [], [], redirections, None
        )
        if source is None:
            for var in variables:
                self.mark_unknown(var)
            if array:
                self.mark_unknown(array)
            return Result(False, None)
        outcomes = []
        snap = self.snapshot()
        for text in source:
            self.restore(snap)
            line = text.split("\n", 1)[0]
            if array:
                self.set_array(array, [
                    frozenset({field})
                    for field in line.split()
                ])
            else:
                fields = line.split()
                for at, var in enumerate(variables):
                    if at < len(variables) - 1:
                        value = fields[at] \
                            if at < len(fields) else ""
                    else:
                        value = " ".join(fields[at:])
                    self.set_var(var, frozenset({value}))
            outcomes.append(self.snapshot())
        self.merge(outcomes)
        return Result(False, 0 if source != {""} else 1)

    def mapfile_command(self, args, texts, redirections):
        array = "MAPFILE"
        delimiter = "\n"
        strip = False
        count = None
        skip = 0
        origin = 0
        index = 0
        while index < len(texts):
            text = texts[index]
            if text == "-t":
                strip = True
            elif text in ("-d", "-n", "-O", "-s", "-u",
                          "-C", "-c") and index + 1 < len(texts):
                value = texts[index + 1]
                if text == "-d":
                    delimiter = value[:1] or "\0"
                elif text == "-n" and value.isdigit():
                    count = int(value)
                elif text == "-s" and value.isdigit():
                    skip = int(value)
                elif text == "-O" and value.isdigit():
                    origin = int(value)
                index += 1
            elif re.fullmatch(r"-[A-Za-z]+", text):
                if "t" in text:
                    strip = True
            elif NAME.match(text):
                array = text
            index += 1
        source = self.filter_input(
            "mapfile", [], [], redirections, None
        )
        if source is None:
            self.mark_unknown(array)
            return Result(False, None)
        outcomes = []
        snap = self.snapshot()
        for text in source:
            self.restore(snap)
            if delimiter == "\n":
                lines = text.splitlines(keepends=True)
            elif text:
                pieces = text.split(delimiter)
                lines = [
                    piece + delimiter
                    for piece in pieces[:-1]
                ]
                if pieces[-1]:
                    lines.append(pieces[-1])
            else:
                lines = []
            lines = lines[skip:]
            if count:
                lines = lines[:count]
            elements = [None] * origin
            for line in lines:
                if strip and delimiter and \
                        line.endswith(delimiter):
                    line = line[:-len(delimiter)]
                elements.append(frozenset({line}))
            self.set_array(array, elements)
            outcomes.append(self.snapshot())
        self.merge(outcomes)
        return Result(False, 0)

    def source_command(self, args, texts, redirections, prefix):
        operands = [
            word for word in args
            if not word.text.startswith("-")
        ]
        if not operands:
            return Result(False, 1)
        target = operands[0]
        if target.text == "/dev/null" and not target.dynamic:
            return Result(False, 0)
        script = None
        for part in target.parts:
            if part[0] == "procsub":
                return Result(
                    self.procsub_script_builds(
                        part[1], persist=True
                    ),
                    None,
                )
        if script is None and target.text in (
            "/dev/stdin", "-", "/dev/fd/0",
        ):
            for token in redirections:
                if token.heredoc:
                    body = token.heredoc["body"]
                    if token.heredoc["quoted"]:
                        script = body
                    else:
                        values = self.resolve_fragment(body)
                        if values is not None \
                                and len(values) == 1:
                            script = next(iter(values))
        if script is None:
            return Result(True, None)
        snap = self.apply_prefix(prefix)
        saved_positional = self.positional
        if len(operands) > 1:
            self.positional = [
                None if word.dynamic
                else frozenset({word.text})
                for word in operands[1:]
            ]
        try:
            builds = self.script_builds(script, persist=True)
        finally:
            self.positional = saved_positional
            if snap is not None:
                current = self.snapshot()
                merged = list(current)
                for var, _, _, _ in (
                    parsed for _, parsed in prefix
                    if parsed is not None
                ):
                    if var in snap[3]:
                        merged[3][var] = snap[3][var]
                    else:
                        merged[3].pop(var, None)
                self.restore(tuple(merged))
        return Result(builds, None)

    def rest(self, args, redirections=()):
        if not args:
            return Result(False, None)
        return self.classify_words(
            args, redirections, external=True
        )

    def skip_options(self, args, with_value, flags=()):
        index = 0
        while index < len(args):
            text = args[index].text
            if text == "--":
                return args[index + 1:]
            if text in with_value:
                index += 2
                continue
            if any(
                text.startswith(option + "=")
                for option in with_value
                if option.startswith("--")
            ):
                index += 1
                continue
            if text.startswith("-") and text != "-":
                index += 1
                continue
            break
        return args[index:]

    def wrap_command(self, args, redirections, prefix=()):
        index = 0
        while index < len(args) and re.fullmatch(
            r"-[A-Za-z]+", args[index].text
        ):
            if re.search(r"[vV]", args[index].text):
                return Result(False, None)
            index += 1
        return self.rest(args[index:], redirections)

    def wrap_builtin(self, args, redirections, prefix=()):
        args = self.skip_options(args, set())
        if not args:
            return Result(False, 0)
        name = command_name(args[0])
        if name is not None and name not in BUILTINS:
            return Result(False, 1)
        return self.rest(args, redirections)

    def wrap_exec(self, args, redirections, prefix=()):
        index = 0
        while index < len(args):
            text = args[index].text
            if text == "-a":
                index += 2
            elif text in ("-c", "-l", "--"):
                index += 1
                if text == "--":
                    break
            elif re.fullmatch(r"-[cl]+", text):
                index += 1
            else:
                break
        if index >= len(args):
            return Result(False, 0)
        result = self.rest(args[index:], redirections)
        result.exits = "exec"
        return result

    def wrap_time(self, args, redirections, prefix=()):
        return self.rest(
            self.skip_options(args, set()), redirections
        )

    def wrap_env(self, args, redirections, prefix=()):
        index = 0
        assignments = []
        split_script = None
        while index < len(args):
            text = args[index].text
            if text == "--":
                index += 1
                break
            if text in ("-u", "--unset", "-C", "--chdir", "-P"):
                index += 2
                continue
            if text in ("-S", "--split-string"):
                if index + 1 >= len(args):
                    return Result(False, 1)
                split_script = args[index + 1]
                index += 2
                break
            if text.startswith("--split-string="):
                split_script = Word(
                    text.split("=", 1)[1],
                    parts=[("lit", text.split("=", 1)[1], True)],
                )
                index += 1
                break
            if text.startswith("-S") and len(text) > 2:
                split_script = Word(
                    text[2:],
                    parts=[("lit", text[2:], True)],
                )
                index += 1
                break
            if text.startswith("-") and text != "-":
                index += 1
                continue
            if ASSIGNMENT.match(text):
                assignments.append(args[index])
                index += 1
                continue
            break
        snap = self.snapshot()
        try:
            self.apply_prefix(prefix)
            for _, parsed in prefix:
                if parsed is not None:
                    self.exported.add(parsed[0])
            for word in assignments:
                parsed = self.assignment_parts(word, True)
                if parsed is not None:
                    var, _, append, value_parts = parsed
                    values = self.parts_values(value_parts)
                    if values is None:
                        self.mark_unknown(var)
                    else:
                        self.set_var(
                            var, frozenset(values),
                            append=append,
                        )
                    self.exported.add(var)
            if split_script is not None:
                if split_script.dynamic:
                    return Result(True, None)
                rest = " ".join(
                    shlex.quote(text)
                    for text in plain(args[index:])
                )
                return Result(
                    self.script_builds(
                        split_script.text + " " + rest,
                        fresh=True,
                    ),
                    None,
                )
            if index >= len(args):
                return Result(False, 0)
            return self.rest(args[index:], redirections)
        finally:
            self.restore(snap)

    def wrap_eval(self, args, redirections, prefix=()):
        if not args:
            return Result(False, 0)
        if any(word.dynamic for word in args):
            return Result(True, None)
        snap = self.apply_prefix(prefix)
        try:
            builds = self.script_builds(
                " ".join(plain(args)), persist=True
            )
        finally:
            if snap is not None:
                current = self.snapshot()
                merged = list(current)
                for var, _, _, _ in (
                    parsed for _, parsed in prefix
                    if parsed is not None
                ):
                    if var in snap[3]:
                        merged[3][var] = snap[3][var]
                    else:
                        merged[3].pop(var, None)
                self.restore(tuple(merged))
        return Result(builds, None)

    def wrap_nice(self, args, redirections, prefix=()):
        rest = self.skip_options(
            args, {"-n", "--adjustment"}
        )
        if rest and re.fullmatch(r"-[0-9]+", rest[0].text):
            rest = rest[1:]
        if not rest:
            return Result(False, 0)
        return self.rest(rest, redirections)

    def wrap_nohup(self, args, redirections, prefix=()):
        return self.rest(
            self.skip_options(args, set()), redirections
        )

    def wrap_setsid(self, args, redirections, prefix=()):
        return self.rest(
            self.skip_options(args, set()), redirections
        )

    def wrap_stdbuf(self, args, redirections, prefix=()):
        return self.rest(
            self.skip_options(
                args,
                {"-i", "-o", "-e", "--input", "--output",
                 "--error"},
            ),
            redirections,
        )

    def wrap_timeout(self, args, redirections, prefix=()):
        rest = self.skip_options(
            args, {"-k", "--kill-after", "-s", "--signal"}
        )
        if len(rest) < 2:
            return Result(False, 1)
        return self.rest(rest[1:], redirections)

    def wrap_ionice(self, args, redirections, prefix=()):
        rest = self.skip_options(
            args, {"-c", "-n", "-p", "-P", "-u"}
        )
        if not rest:
            return Result(False, 0)
        return self.rest(rest, redirections)

    def wrap_chrt(self, args, redirections, prefix=()):
        rest = self.skip_options(args, {"-p"})
        if rest and re.fullmatch(r"[0-9]+", rest[0].text):
            rest = rest[1:]
        if not rest:
            return Result(False, 0)
        return self.rest(rest, redirections)

    def wrap_taskset(self, args, redirections, prefix=()):
        rest = self.skip_options(args, {"-c", "-p"})
        if rest and re.fullmatch(
            r"0x[0-9A-Fa-f]+|[0-9A-Fa-f]+", rest[0].text
        ) and len(rest) > 1:
            rest = rest[1:]
        if not rest:
            return Result(False, 0)
        return self.rest(rest, redirections)

    def wrap_flock(self, args, redirections, prefix=()):
        index = 0
        while index < len(args):
            text = args[index].text
            if text in ("-c", "--command"):
                if index + 1 >= len(args):
                    return Result(False, 1)
                script = args[index + 1]
                if script.dynamic:
                    return Result(True, None)
                return Result(
                    self.script_builds(script.text, fresh=True), None
                )
            if text in ("-w", "--timeout", "-E",
                        "--conflict-exit-code"):
                index += 2
                continue
            if text.startswith("-") and text != "-":
                index += 1
                continue
            break
        rest = args[index:]
        if len(rest) < 2:
            return Result(False, None)
        if rest[1].text in ("-c", "--command"):
            if len(rest) < 3 or rest[2].dynamic:
                return Result(len(rest) >= 3, None)
            return Result(
                self.script_builds(rest[2].text), None
            )
        return self.rest(rest[1:], redirections)

    def wrap_xargs(self, args, redirections, prefix=()):
        rest = self.skip_options(
            args,
            {"-a", "--arg-file", "-d", "--delimiter", "-E",
             "--eof", "-I", "--replace", "-J", "-L",
             "--max-lines", "-n", "--max-args", "-P",
             "--max-procs", "-s", "--max-chars"},
        )
        if not rest:
            return Result(False, None)
        return self.rest(rest, redirections)

    def wrap_watch(self, args, redirections, prefix=()):
        rest = self.skip_options(
            args, {"-n", "--interval"}
        )
        return self.rest(rest, redirections)

    def wrap_sudo(self, args, redirections, prefix=()):
        texts = plain(args)
        if any(
            text in ("-l", "--list", "-v", "--validate", "-V",
                     "--version", "-h", "--help")
            for text in texts
        ):
            return Result(False, None)
        rest = self.skip_options(
            args,
            {"-u", "--user", "-g", "--group", "-h", "--host",
             "-p", "--prompt", "-C", "--close-from", "-T",
             "--command-timeout", "-t", "--type", "-U",
             "--other-user", "-D", "--chdir", "-R",
             "--chroot"},
        )
        return self.rest(rest, redirections)

    def wrap_doas(self, args, redirections, prefix=()):
        rest = self.skip_options(args, {"-u", "-C"})
        return self.rest(rest, redirections)

    def wrap_runuser(self, args, redirections, prefix=()):
        index = 0
        named_user = False
        while index < len(args):
            text = args[index].text
            if text in ("-c", "--command"):
                if index + 1 >= len(args):
                    return Result(False, 1)
                script = args[index + 1]
                if script.dynamic:
                    return Result(True, None)
                return Result(
                    self.script_builds(script.text, fresh=True), None
                )
            if text in ("-u", "--user"):
                named_user = True
                index += 2
                continue
            if text in ("-g", "--group", "-G", "--supp-group",
                        "-s", "--shell"):
                index += 2
                continue
            if text == "--":
                index += 1
                break
            if text.startswith("-") and text != "-":
                index += 1
                continue
            break
        rest = args[index:]
        if named_user:
            return self.rest(rest, redirections)
        # runuser user command; a bare user name runs a shell.
        if rest and rest[0].text not in ("-",):
            if len(rest) == 1:
                return Result(True, None)
            return self.rest(rest[1:], redirections)
        return self.rest(rest, redirections)

    def wrap_script(self, args, redirections, prefix=()):
        index = 0
        while index < len(args):
            text = args[index].text
            if text in ("-c", "--command") or re.fullmatch(
                r"-[A-Za-z]*c[A-Za-z]*", text
            ):
                if index + 1 >= len(args):
                    return Result(False, 1)
                script = args[index + 1]
                if script.dynamic:
                    return Result(True, None)
                return Result(
                    self.script_builds(
                        script.text, fresh=True
                    ),
                    None,
                )
            if text in ("-O", "-I", "-T", "--log-out",
                        "--log-in", "--log-timing"):
                index += 2
                continue
            if text.startswith("-") and text != "-":
                index += 1
                continue
            break
        return Result(True, None)

    def trivial_code(self, code):
        if re.search(
            r"\b(import|require|system|exec|eval|open|"
            r"subprocess|child_process|__import__)\b"
            r"|\b(os|sys|process|File|Dir)\.",
            code,
        ):
            return False
        statements = [
            statement.strip()
            for statement in re.split(r"[;\n]", code)
        ]
        for statement in statements:
            if not statement or statement.startswith(("#", "//")):
                continue
            if re.fullmatch(
                r"(pass|true|false|True|False|1|0|"
                r"exit(\(\s*[0-9]*\s*\))?)",
                statement,
            ):
                continue
            match = re.fullmatch(
                r"(print|puts|console\.log|echo)\b(.*)",
                statement,
                re.DOTALL,
            )
            if match:
                inner = match.group(2) or ""
                if "`" not in inner and not re.search(
                    r"[A-Za-z_]\w*\s*\(",
                    inner.lstrip()[1:]
                    if inner.lstrip().startswith("(")
                    else inner,
                ):
                    continue
            return False
        return True

    def git_command(self, args):
        index = 0
        while index < len(args):
            text = args[index].text
            if text in ("-C", "-c", "--git-dir", "--work-tree",
                        "--namespace", "--exec-path"):
                index += 2
                continue
            if text.startswith("-") and text != "-":
                index += 1
                continue
            break
        if index >= len(args):
            return Result(False, None)
        if args[index].text in (
            "status", "diff", "log", "show", "rev-parse",
            "describe", "ls-files", "ls-tree", "cat-file",
            "rev-list", "name-rev", "blame", "grep",
            "shortlog", "whatchanged",
        ):
            return Result(False, None)
        return Result(True, None)

    def container_command(self, args):
        entrypoint = None
        index = 0
        with_value = {
            "--name", "-e", "--env", "-v", "--volume", "-w",
            "--workdir", "--network", "--platform", "-u",
            "--user", "-p", "--publish", "--mount",
            "--add-host", "--label", "--restart", "--cpus",
            "--memory", "-m", "--hostname", "--dns",
            "--env-file", "--cidfile", "--log-driver",
            "--pull", "--runtime", "--security-opt",
            "--cap-add", "--cap-drop", "--device",
            "--group-add", "--ip", "--mac-address",
            "--stop-timeout", "--health-cmd", "--detach-keys",
            "--expose", "--link", "--storage-opt", "--sysctl",
            "--tmpfs", "--ulimit", "--volume-driver",
            "--volumes-from",
        }
        while index < len(args):
            text = args[index].text
            if text == "--entrypoint" and index + 1 < len(args):
                entrypoint = args[index + 1]
                index += 2
                continue
            if text.startswith("--entrypoint="):
                entrypoint = Word(
                    text.split("=", 1)[1],
                    parts=[("lit", text.split("=", 1)[1], True)],
                )
                index += 1
                continue
            if text in with_value:
                index += 2
                continue
            if any(
                text.startswith(option + "=")
                for option in with_value
                if option.startswith("--")
            ):
                index += 1
                continue
            if text.startswith("-") and text != "-":
                index += 1
                continue
            break
        rest = args[index:]
        if entrypoint is not None:
            if entrypoint.dynamic:
                return Result(True, None)
            command = [entrypoint] + rest[1:]
            return self.rest(command)
        if len(rest) < 2:
            return Result(True, None)
        return self.rest(rest[1:])

    def wrap_unshare(self, args, redirections, prefix=()):
        rest = self.skip_options(
            args,
            {"--map-user", "--map-group", "--map-users",
             "--map-groups", "--setgroups", "--propagation",
             "--kill-child", "-S", "-G", "--mount-proc"},
        )
        return self.rest(rest, redirections)

    def wrap_nsenter(self, args, redirections, prefix=()):
        rest = self.skip_options(
            args,
            {"-t", "--target", "-p", "--pid", "-m", "--mount",
             "-u", "--uts", "-i", "--ipc", "-n", "--net",
             "-U", "--user", "-S", "--setuid", "-G",
             "--setgid", "--preserve-credentials"},
        )
        return self.rest(rest, redirections)

    def wrap_systemd_run(self, args, redirections, prefix=()):
        rest = self.skip_options(
            args,
            {"--unit", "-p", "--property", "--description",
             "--slice", "--machine", "-M", "--host", "-H",
             "--setenv", "-E", "--working-directory",
             "--on-active", "--on-boot", "--on-startup",
             "--on-unit-active", "--on-unit-inactive",
             "--on-calendar", "--timer-property",
             "--service-type", "--uid", "--gid"},
        )
        return self.rest(rest, redirections)

    def wrap_chroot(self, args, redirections, prefix=()):
        rest = self.skip_options(
            args, {"--userspec", "--groups"}
        )
        if len(rest) < 2:
            return Result(False, 1)
        return self.rest(rest[1:], redirections)

    def wrap_fakeroot(self, args, redirections, prefix=()):
        rest = self.skip_options(
            args, {"-l", "--lib", "-f", "--load", "-s",
                   "--save", "-i", "--faked"}
        )
        return self.rest(rest, redirections)

    def wrap_eatmydata(self, args, redirections, prefix=()):
        return self.rest(
            self.skip_options(args, set()), redirections
        )

    def wrap_valgrind(self, args, redirections, prefix=()):
        rest = self.skip_options(
            args,
            {"--tool", "--log-file", "--xml-file",
             "--suppressions", "--gen-suppressions",
             "--vgdb-prefix"},
        )
        return self.rest(rest, redirections)

    def wrap_strace(self, args, redirections, prefix=()):
        rest = self.skip_options(
            args,
            {"-o", "-e", "-p", "-s", "-a", "-b", "-E", "-P",
             "-u", "-I", "--output", "--trace", "--pid"},
        )
        return self.rest(rest, redirections)

    def wrap_ltrace(self, args, redirections, prefix=()):
        rest = self.skip_options(
            args, {"-o", "-e", "-p", "-s", "-a", "-l", "-u",
                   "-x", "-D"}
        )
        return self.rest(rest, redirections)

    def wrap_perf(self, args, redirections, prefix=()):
        if not args:
            return Result(False, None)
        if args[0].text in ("stat", "record", "trace"):
            rest = self.skip_options(
                args[1:],
                {"-o", "--output", "-e", "--event", "-p",
                 "--pid", "-t", "--tid", "-u", "--uid",
                 "-C", "--cpu", "-I", "--interval-print",
                 "-F", "--freq", "-c", "--count"},
            )
            if rest and rest[0].text == "--":
                rest = rest[1:]
            return self.rest(rest, redirections)
        return Result(True, None)

    def wrap_hyperfine(self, args, redirections, prefix=()):
        rest = self.skip_options(
            args,
            {"--warmup", "-w", "--runs", "-r", "--min-runs",
             "--max-runs", "--prepare", "-p", "--cleanup",
             "--parameter-scan", "-P", "--parameter-list",
             "-L", "--export-json", "--export-markdown",
             "--export-csv", "--export-asciidoc", "--shell",
             "-S", "--time-unit", "-u", "--style", "-s",
             "--output", "--input", "-i"},
        )
        if not rest:
            return Result(False, None)
        if rest[0].dynamic:
            return Result(True, None)
        return Result(
            self.script_builds(rest[0].text, fresh=True), None
        )

    def wrap_proot(self, args, redirections, prefix=()):
        rest = self.skip_options(
            args,
            {"-r", "--rootfs", "-w", "--pwd", "-b", "--bind",
             "-q", "--qemu", "-k", "--kernel-release",
             "-v", "--verbose", "--kill-on-exit"},
        )
        return self.rest(rest, redirections)

    def wrap_firejail(self, args, redirections, prefix=()):
        rest = self.skip_options(
            args,
            {"--profile", "--whitelist", "--blacklist",
             "--bind", "--env", "--net", "--dns", "--name",
             "--hostname", "--chroot", "--overlay-tmpfs"},
        )
        return self.rest(rest, redirections)

    def wrap_sandbox_exec(self, args, redirections, prefix=()):
        rest = self.skip_options(args, {"-p", "-f", "-D"})
        return self.rest(rest, redirections)

    def wrap_xvfb_run(self, args, redirections, prefix=()):
        rest = self.skip_options(
            args,
            {"-s", "--server-args", "-e", "--error-file",
             "-f", "--auth-file", "-n", "--server-num",
             "-p", "--xauth-protocol", "-w", "--wait",
             "--server-args"},
        )
        return self.rest(rest, redirections)

    def wrap_dbus_run_session(self, args, redirections, prefix=()):
        rest = self.skip_options(
            args, {"--config-file", "--dbus-daemon"}
        )
        if not rest:
            return Result(True, None)
        return self.rest(rest, redirections)

    def wrap_direnv(self, args, redirections, prefix=()):
        if args and args[0].text == "exec":
            rest = args[1:]
            if len(rest) < 2:
                return Result(True, None)
            return self.rest(rest[1:], redirections)
        return Result(True, None)

    def wrap_nix_shell(self, args, redirections, prefix=()):
        index = 0
        while index < len(args):
            text = args[index].text
            if text in ("--run", "--command"):
                if index + 1 >= len(args):
                    return Result(False, 1)
                script = args[index + 1]
                if script.dynamic:
                    return Result(True, None)
                return Result(
                    self.script_builds(
                        script.text, fresh=True
                    ),
                    None,
                )
            index += 1
        return Result(True, None)

    def wrap_nix(self, args, redirections, prefix=()):
        texts = plain(args)
        if texts[:1] == ["develop"]:
            for flag in ("-c", "--command"):
                if flag in texts:
                    at = texts.index(flag)
                    return self.rest(args[at + 1:])
            return Result(True, None)
        if texts[:1] == ["shell"]:
            for flag in ("-c", "--command"):
                if flag in texts:
                    at = texts.index(flag)
                    return self.rest(args[at + 1:])
            return Result(True, None)
        return Result(True, None)

    def wrap_busybox(self, args, redirections, prefix=()):
        return self.rest(args, redirections)

    def wrap_toybox(self, args, redirections, prefix=()):
        return self.rest(args, redirections)

    def shell_command(self, args, redirections):
        index = 0
        noexec = False
        while index < len(args):
            text = args[index].text
            if text == "--":
                index += 1
                break
            if text in ("-o", "+o", "-O", "+O", "--rcfile",
                        "--init-file"):
                index += 2
                continue
            if re.fullmatch(r"[-+][A-Za-z]+", text):
                cluster = text[1:]
                consumed_next = False
                for position, flag in enumerate(cluster):
                    if flag == "n":
                        noexec = True
                    elif flag in ("o", "O"):
                        consumed_next = (
                            position == len(cluster) - 1
                        )
                        break
                    elif flag == "c":
                        if index + 1 >= len(args):
                            return Result(False, 1)
                        script = args[index + 1]
                        if noexec:
                            return Result(False, None)
                        if script.dynamic:
                            return Result(True, None)
                        return Result(
                            self.script_builds(
                                script.text, fresh=True
                            ),
                            None,
                        )
                index += 2 if consumed_next else 1
                continue
            if text.startswith("--"):
                index += 1
                continue
            break
        if noexec:
            return Result(False, None)
        if index < len(args):
            target = args[index]
            if target.text == "/dev/null" and not target.dynamic:
                return Result(False, 0)
            for part in target.parts:
                if part[0] == "procsub":
                    return Result(
                        self.procsub_script_builds(
                            part[1], fresh=True
                        ),
                        None,
                    )
            if target.text in ("/dev/stdin", "-"):
                script = self.heredoc_script(redirections)
                if script is not None:
                    return Result(
                        self.script_builds(
                            script, fresh=True
                        ),
                        None,
                    )
            # A script file, or - reading standard input.
            return Result(True, None)
        script = self.heredoc_script(redirections)
        if script is not None:
            return Result(
                self.script_builds(script, fresh=True), None
            )
        return Result(True, None)

    def heredoc_script(self, redirections):
        for token in redirections:
            if token.heredoc:
                body = token.heredoc["body"]
                if token.heredoc["quoted"]:
                    return body
                values = self.resolve_fragment(body)
                if values is None or len(values) != 1:
                    return None
                return next(iter(values))
        return None

    def procsub_script_builds(
        self, inner, fresh=False, persist=False
    ):
        """Whether running a process substitution output builds.

        bash <(echo make) runs the output of the inner
        script, not the inner script itself.
        """
        outputs = self.script_output(inner)
        if outputs is None:
            return True
        return any(
            self.script_builds(
                output, fresh=fresh, persist=persist
            )
            for output in outputs
        )

    def interpreter(self, name, args, redirections):
        code_flags = {
            "python": "-c", "python3": "-c", "perl": "-e",
            "ruby": "-e", "node": "-e", "php": "-r",
        }
        texts = plain(args)
        flag = code_flags[name]
        for at, text in enumerate(texts):
            if text == flag:
                if at + 1 >= len(args):
                    return Result(False, 1)
                code = args[at + 1]
                if code.dynamic:
                    return Result(True, None)
                return Result(
                    not self.trivial_code(code.text), None
                )
            if text.startswith(flag) and len(text) > len(flag) \
                    and not args[at].dynamic:
                return Result(
                    not self.trivial_code(text[len(flag):]),
                    None,
                )
        if texts and texts[0] == "-m":
            return Result(True, None)
        if args:
            operands = [
                word for word in args
                if not word.text.startswith("-")
            ]
            if operands and operands[0].text == "/dev/null":
                return Result(False, 0)
            if operands:
                for part in operands[0].parts:
                    if part[0] == "procsub":
                        outputs = self.script_output(part[1])
                        if outputs is None:
                            return Result(True, None)
                        return Result(
                            any(
                                not self.trivial_code(output)
                                for output in outputs
                            ),
                            None,
                        )
            return Result(True, None)
        for token in redirections:
            if token.heredoc:
                body = token.heredoc["body"].strip()
                if not body:
                    return Result(False, None)
                return Result(
                    not self.trivial_code(body), None
                )
        return Result(True, None)

    def find_command(self, args):
        texts = plain(args)
        for flag in ("-exec", "-execdir", "-ok", "-okdir"):
            if flag in texts:
                at = texts.index(flag)
                command = []
                for word in args[at + 1:]:
                    if word.text in (";", "+"):
                        break
                    command.append(word)
                if command:
                    return self.classify_words(command, external=True)
        return Result(False, None)

    def trap_command(self, args):
        texts = plain(args)
        if not texts or texts[0] in ("-p", "-l"):
            return Result(False, 0)
        if texts[0] == "--":
            texts = texts[1:]
            args = args[1:]
        if not texts or texts[0] in ("-", ""):
            return Result(False, 0)
        if len(texts) == 1 and (
            texts[0].upper() in SIGNALS
            or re.fullmatch(r"[0-9]+", texts[0])
        ):
            return Result(False, 0)
        action = args[0]
        if action.dynamic:
            return Result(True, None)
        return Result(self.script_builds(action.text), None)



def arith_combine(operator, left, right):
    """Integer results of a binary arithmetic operator."""
    if left is None or right is None:
        if operator == "*" and (
            left == {0} or right == {0}
        ):
            return {0}
        if operator == "&" and (
            left == {0} or right == {0}
        ):
            return {0}
        if operator in (
            "==", "!=", "<", ">", "<=", ">=", "&&", "||",
        ):
            return {0, 1}
        return None
    out = set()
    for a in left:
        for b in right:
            try:
                if operator == "+":
                    value = a + b
                elif operator == "-":
                    value = a - b
                elif operator == "*":
                    value = a * b
                elif operator == "/":
                    if b == 0:
                        continue
                    value = abs(a) // abs(b)
                    if (a < 0) != (b < 0):
                        value = -value
                elif operator == "%":
                    if b == 0:
                        continue
                    value = abs(a) % abs(b)
                    if a < 0:
                        value = -value
                elif operator == "**":
                    if b < 0:
                        continue
                    value = pow(a, b, 1 << 64)
                elif operator == "<<":
                    if b < 0:
                        continue
                    value = a << b if b < 64 else 0
                elif operator == ">>":
                    if b < 0:
                        continue
                    value = a >> b if b < 64 else (
                        -1 if a < 0 else 0
                    )
                elif operator == "&":
                    value = a & b
                elif operator == "|":
                    value = a | b
                elif operator == "^":
                    value = a ^ b
                elif operator == "==":
                    value = int(a == b)
                elif operator == "!=":
                    value = int(a != b)
                elif operator == "<":
                    value = int(a < b)
                elif operator == ">":
                    value = int(a > b)
                elif operator == "<=":
                    value = int(a <= b)
                elif operator == ">=":
                    value = int(a >= b)
                elif operator == "&&":
                    value = int(bool(a) and bool(b))
                elif operator == "||":
                    value = int(bool(a) or bool(b))
                else:
                    return None
            except (OverflowError, ValueError):
                continue
            out.add(wrap_int64(value))
    if not out:
        raise ExpansionError(operator)
    return cap_values(out)


class ArithParser:
    OPERATORS = (
        "<<=", ">>=", "**", "<<", ">>", "<=", ">=", "==",
        "!=", "&&", "||", "++", "--", "+=", "-=", "*=",
        "/=", "%=", "&=", "^=", "|=",
    )
    ASSIGNMENTS = {
        "=", "+=", "-=", "*=", "/=", "%=", "&=", "^=", "|=",
        "<<=", ">>=",
    }

    def __init__(self, evaluator, text):
        self.evaluator = evaluator
        self.tokens = self.tokenize(text)
        self.index = 0
        self.suppress = 0
        self.error = False
        self.last_var = None

    def tokenize(self, text):
        tokens = []
        index = 0
        while index < len(text):
            char = text[index]
            if char in " \t\n":
                index += 1
                continue
            if char == "$":
                # An expansion inside arithmetic: keep its raw
                # spelling; primary() resolves it.
                end = index + 1
                if text[end:end + 1] in ("(", "{"):
                    try:
                        _, end = balanced(text, end)
                        if text[index + 2:index + 3] == "(" \
                                and text[end:end + 1] == ")":
                            end += 1
                    except ParseError:
                        end = len(text)
                else:
                    match = re.match(
                        r"[A-Za-z_][A-Za-z0-9_]*"
                        r"|[0-9@*#?$!_-]",
                        text[end:],
                    )
                    if match:
                        end += len(match.group(0))
                tokens.append(("expansion", text[index:end]))
                index = end
                continue
            if char in "'\"":
                end = text.find(char, index + 1)
                if end < 0:
                    end = len(text) - 1
                tokens.append((
                    "string", text[index + 1:end],
                ))
                index = end + 1
                continue
            matched = False
            for operator in self.OPERATORS:
                if text.startswith(operator, index):
                    tokens.append(("op", operator))
                    index += len(operator)
                    matched = True
                    break
            if matched:
                continue
            if char.isdigit():
                match = re.match(
                    r"(?:[0-9]+#[0-9A-Za-z@_]+"
                    r"|0[xX][0-9A-Fa-f]+|[0-9]+)",
                    text[index:],
                )
                tokens.append(("number", match.group(0)))
                index += len(match.group(0))
                continue
            match = re.match(
                r"[A-Za-z_][A-Za-z0-9_]*", text[index:]
            )
            if match:
                tokens.append(("name", match.group(0)))
                index += len(match.group(0))
                continue
            if char in "+-*/%<>&|^~!?:(),=[]":
                tokens.append(("op", char))
                index += 1
                continue
            # A stray character makes the expression malformed.
            tokens.append(("bad", char))
            index += 1
        tokens.append(("eof", ""))
        return tokens

    def peek(self, offset=0):
        at = min(self.index + offset, len(self.tokens) - 1)
        return self.tokens[at]

    def take(self):
        token = self.peek()
        self.index += 1
        return token

    def at_op(self, *values):
        kind, value = self.peek()
        return kind == "op" and value in values

    def expect(self, value):
        if self.at_op(value):
            self.take()
        else:
            self.error = True

    def parse(self):
        if self.peek()[0] == "eof":
            return {0}
        values = self.parse_comma()
        if self.peek()[0] != "eof":
            self.error = True
            return None
        return values

    def parse_comma(self):
        values = self.parse_assignment()
        while self.at_op(","):
            self.take()
            values = self.parse_assignment()
        return values

    def parse_assignment(self):
        # name[op]= or name= ahead?
        if self.peek()[0] == "name":
            offset = 1
            subscript = None
            if self.peek(1) == ("op", "["):
                depth = 0
                offset = 1
                pieces = []
                while True:
                    kind, value = self.peek(offset)
                    if kind == "eof":
                        break
                    if (kind, value) == ("op", "["):
                        depth += 1
                        if depth > 1:
                            pieces.append(value)
                    elif (kind, value) == ("op", "]"):
                        depth -= 1
                        if depth == 0:
                            offset += 1
                            break
                        pieces.append(value)
                    else:
                        pieces.append(value)
                    offset += 1
                subscript = "".join(pieces)
            kind, value = self.peek(offset)
            if kind == "op" and value in self.ASSIGNMENTS:
                name = self.take()[1]
                for _ in range(offset - 1):
                    self.take()
                operator = self.take()[1]
                values = self.parse_assignment()
                if self.suppress:
                    return {0}
                try:
                    return self.evaluator.arith_assign(
                        name, subscript, operator, values
                    )
                except ExpansionError:
                    self.error = True
                    return None
        return self.parse_ternary()

    def parse_ternary(self):
        values = self.parse_binary(0)
        if not self.at_op("?"):
            return values
        self.take()
        if values is not None and all(v != 0 for v in values):
            result = self.parse_comma()
            self.expect(":")
            self.suppress += 1
            self.parse_ternary()
            self.suppress -= 1
            return result
        if values is not None and all(v == 0 for v in values):
            self.suppress += 1
            self.parse_comma()
            self.suppress -= 1
            self.expect(":")
            return self.parse_ternary()
        snap = self.evaluator.snapshot()
        first = self.parse_comma()
        state_first = self.evaluator.snapshot()
        self.evaluator.restore(snap)
        self.expect(":")
        second = self.parse_ternary()
        state_second = self.evaluator.snapshot()
        if not self.suppress:
            self.evaluator.merge([state_first, state_second])
        if first is None or second is None:
            return None
        return cap_values(set(first) | set(second))

    LEVELS = (
        ("||",),
        ("&&",),
        ("|",),
        ("^",),
        ("&",),
        ("==", "!="),
        ("<", ">", "<=", ">="),
        ("<<", ">>"),
        ("+", "-"),
        ("*", "/", "%"),
    )

    def parse_binary(self, level):
        if level >= len(self.LEVELS):
            return self.parse_power()
        values = self.parse_binary(level + 1)
        while self.peek()[0] == "op" \
                and self.peek()[1] in self.LEVELS[level]:
            operator = self.take()[1]
            if operator in ("&&", "||") and values is not None:
                if operator == "&&" and all(
                    v == 0 for v in values
                ):
                    self.suppress += 1
                    self.parse_binary(level + 1)
                    self.suppress -= 1
                    values = {0}
                    continue
                if operator == "||" and all(
                    v != 0 for v in values
                ):
                    self.suppress += 1
                    self.parse_binary(level + 1)
                    self.suppress -= 1
                    values = {1}
                    continue
                if operator == "&&" and all(
                    v != 0 for v in values
                ):
                    right = self.parse_binary(level + 1)
                    values = (
                        {0, 1} if right is None else
                        {int(v != 0) for v in right}
                    )
                    continue
                if operator == "||" and all(
                    v == 0 for v in values
                ):
                    right = self.parse_binary(level + 1)
                    values = (
                        {0, 1} if right is None else
                        {int(v != 0) for v in right}
                    )
                    continue
            if operator in ("&&", "||"):
                snap = self.evaluator.snapshot()
                right = self.parse_binary(level + 1)
                state = self.evaluator.snapshot()
                if not self.suppress:
                    self.evaluator.merge([snap, state])
                values = {0, 1}
                continue
            right = self.parse_binary(level + 1)
            if self.suppress:
                values = {0}
                continue
            try:
                values = arith_combine(operator, values, right)
            except ExpansionError:
                self.error = True
                values = None
        return values

    def parse_power(self):
        values = self.parse_unary()
        if self.at_op("**"):
            self.take()
            exponent = self.parse_power()
            if self.suppress:
                return {0}
            try:
                return arith_combine("**", values, exponent)
            except ExpansionError:
                self.error = True
                return None
        return values

    def parse_unary(self):
        if self.at_op("++", "--"):
            operator = self.take()[1]
            if self.peek()[0] != "name":
                self.error = True
                self.parse_unary()
                return None
            name = self.take()[1]
            subscript = self.parse_subscript()
            if self.suppress:
                return {0}
            current = self.evaluator.arith_var_values(
                name, subscript
            )
            if current is None:
                self.evaluator.mark_unknown(name)
                return None
            delta = 1 if operator == "++" else -1
            values = {wrap_int64(v + delta) for v in current}
            return self.evaluator.arith_assign(
                name, subscript, "=", values
            )
        if self.at_op("+", "-", "!", "~"):
            operator = self.take()[1]
            values = self.parse_unary()
            if self.suppress:
                return {0}
            if values is None:
                return {0, 1} if operator == "!" else None
            if operator == "+":
                return values
            if operator == "-":
                return {wrap_int64(-v) for v in values}
            if operator == "!":
                return {int(v == 0) for v in values}
            return {wrap_int64(~v) for v in values}
        return self.parse_postfix()

    def parse_subscript(self):
        if not self.at_op("["):
            return None
        self.take()
        pieces = []
        depth = 1
        while depth:
            kind, value = self.take()
            if kind == "eof":
                self.error = True
                break
            if (kind, value) == ("op", "["):
                depth += 1
            elif (kind, value) == ("op", "]"):
                depth -= 1
                if depth == 0:
                    break
            pieces.append(value)
        return "".join(pieces)

    def parse_postfix(self):
        values = self.parse_primary()
        if self.at_op("++", "--"):
            operator = self.take()[1]
            if self.last_var is None:
                self.error = True
                return None
            name, subscript = self.last_var
            if self.suppress:
                return {0}
            if values is None:
                self.evaluator.mark_unknown(name)
                return None
            delta = 1 if operator == "++" else -1
            self.evaluator.arith_assign(
                name, subscript, "=",
                {wrap_int64(v + delta) for v in values},
            )
            return values
        return values

    def parse_primary(self):
        kind, value = self.take()
        self.last_var = None
        if kind == "number":
            return {self.number_value(value)}
        if kind == "name":
            subscript = self.parse_subscript()
            self.last_var = (value, subscript)
            if self.suppress:
                return {0}
            try:
                return self.evaluator.arith_var_values(
                    value, subscript
                )
            except ExpansionError:
                self.error = True
                return None
        if kind == "expansion":
            if self.suppress:
                return {0}
            resolved = self.evaluator.resolve_fragment(value)
            if resolved is None:
                return None
            out = set()
            for text in resolved:
                numbers = self.evaluator.arith_values(
                    text.strip() or "0"
                )
                if numbers is None:
                    return None
                out.update(numbers)
            return cap_values(out)
        if kind == "string":
            if self.suppress:
                return {0}
            resolved = self.evaluator.resolve_fragment(
                '"%s"' % value
            )
            if resolved is None:
                return None
            out = set()
            for text in resolved:
                numbers = self.evaluator.arith_values(
                    text.strip() or "0"
                )
                if numbers is None:
                    return None
                out.update(numbers)
            return cap_values(out)
        if (kind, value) == ("op", "("):
            values = self.parse_comma()
            self.expect(")")
            return values
        self.error = True
        return None

    def number_value(self, text):
        try:
            if "#" in text:
                base, digits = text.split("#", 1)
                return wrap_int64(int(digits, int(base)))
            if text.lower().startswith("0x"):
                return wrap_int64(int(text, 16))
            if len(text) > 1 and text.startswith("0"):
                return wrap_int64(int(text, 8))
            return wrap_int64(int(text, 10))
        except ValueError:
            self.error = True
            return 0


class CondParser:
    UNARY = {
        "-a", "-e", "-f", "-d", "-s", "-r", "-w", "-x",
        "-z", "-n", "-v", "-o", "-R", "-t", "-L", "-h",
        "-p", "-S", "-b", "-c", "-g", "-u", "-k", "-O",
        "-G", "-N",
    }
    BINARY = {
        "==", "=", "!=", "=~", "<", ">", "<=", ">=",
        "-eq", "-ne", "-lt", "-le", "-gt", "-ge",
    }

    def __init__(self, evaluator, inner):
        self.evaluator = evaluator
        self.tokens = self.tokenize(inner)
        self.index = 0
        self.suppress = 0

    def tokenize(self, inner):
        tokens = []
        index = 0
        while index < len(inner):
            if inner[index] in " \t\n":
                index += 1
                continue
            if inner.startswith(("&&", "||"), index):
                tokens.append(inner[index:index + 2])
                index += 2
                continue
            if inner[index] in "()":
                tokens.append(inner[index])
                index += 1
                continue
            end = index
            quote = ""
            while end < len(inner):
                char = inner[end]
                if quote:
                    if char == quote:
                        quote = ""
                    elif char == "\\" and quote == '"':
                        end += 1
                elif char in "'\"":
                    quote = char
                elif char == "\\":
                    end += 1
                elif char == "$" and inner[end + 1:end + 2] in (
                    "(", "{",
                ):
                    try:
                        _, end = balanced(inner, end + 1)
                        continue
                    except ParseError:
                        pass
                elif char in "?*+@!" and \
                        inner[end + 1:end + 2] == "(":
                    try:
                        _, end = balanced(inner, end + 1)
                        continue
                    except ParseError:
                        pass
                elif char in " \t\n":
                    break
                elif inner.startswith(("&&", "||"), end):
                    break
                elif char == ")" and end > index:
                    break
                end += 1
            tokens.append(inner[index:end])
            index = end
        return tokens

    def peek(self, offset=0):
        at = self.index + offset
        return self.tokens[at] if at < len(self.tokens) else None

    def take(self):
        token = self.peek()
        self.index += 1
        return token

    def parse(self):
        if not self.tokens:
            return {False}
        result = self.parse_or()
        if self.index != len(self.tokens):
            return None
        return result

    def parse_or(self):
        result = self.parse_and()
        while self.peek() == "||":
            self.take()
            if result == {True}:
                self.suppress += 1
                self.parse_and()
                self.suppress -= 1
                continue
            if result == {False}:
                result = self.parse_and()
                continue
            snap = self.evaluator.snapshot()
            right = self.parse_and()
            state = self.evaluator.snapshot()
            if not self.suppress:
                self.evaluator.merge([snap, state])
            result = {True, False} if right is None else \
                {True} | right
            if result == {True}:
                result = {True}
        return result

    def parse_and(self):
        result = self.parse_not()
        while self.peek() == "&&":
            self.take()
            if result == {False}:
                self.suppress += 1
                self.parse_not()
                self.suppress -= 1
                continue
            if result == {True}:
                result = self.parse_not()
                continue
            snap = self.evaluator.snapshot()
            right = self.parse_not()
            state = self.evaluator.snapshot()
            if not self.suppress:
                self.evaluator.merge([snap, state])
            result = {True, False} if right is None else \
                {False} | right
        return result

    def parse_not(self):
        if self.peek() == "!":
            self.take()
            result = self.parse_not()
            if result is None:
                return None
            return {not value for value in result}
        return self.parse_primary()

    def parse_primary(self):
        token = self.peek()
        if token is None:
            return None
        if token == "(":
            self.take()
            result = self.parse_or()
            if self.peek() == ")":
                self.take()
            else:
                return None
            return result
        if token in self.UNARY and self.peek(1) is not None \
                and self.peek(2) in (None, "&&", "||", ")"):
            self.take()
            operand = self.take()
            return self.unary(token, operand)
        if self.peek(1) in self.BINARY and \
                self.peek(2) is not None:
            left = self.take()
            operator = self.take()
            right = self.take()
            return self.binary(left, operator, right)
        self.take()
        values = self.evaluator.resolve_fragment(token)
        if values is None:
            return None
        return {value != "" for value in values}

    def unary(self, operator, operand):
        evaluator = self.evaluator
        if operator == "-v":
            name = operand.strip("'\"")
            match = re.fullmatch(
                r"([A-Za-z_][A-Za-z0-9_]*)(\[([^\]]*)\])?",
                name,
            )
            if not match:
                return None
            base, subscript = match.group(1), match.group(3)
            if subscript is not None:
                array = evaluator.array_values(base)
                if array is UNKNOWN:
                    return None
                if array is None:
                    return {False}
                indices = evaluator.arith_values(subscript) \
                    if subscript not in ("@", "*") else None
                if subscript in ("@", "*"):
                    return {bool(array)}
                if indices is None:
                    return None
                return {
                    0 <= index < len(array)
                    and array[index] is not None
                    for index in indices
                }
            values = evaluator.get_var(base)
            if values is UNKNOWN:
                return None
            return {values is not None}
        if operator == "-o":
            values = evaluator.resolve_fragment(operand)
            if values is None or len(values) != 1:
                return None
            option = next(iter(values))
            flags = {
                "nounset": evaluator.nounset,
                "errexit": evaluator.errexit,
                "pipefail": evaluator.pipefail,
            }
            if option in flags:
                return {flags[option]}
            return None
        if operator in ("-z", "-n"):
            values = evaluator.resolve_fragment(operand)
            if values is None:
                return None
            if operator == "-z":
                return {value == "" for value in values}
            return {value != "" for value in values}
        if operator == "-R":
            name = operand.strip("'\"")
            return {name in evaluator.namerefs}
        # File tests read the filesystem.
        return None

    def binary(self, left, operator, right):
        evaluator = self.evaluator
        if operator.startswith("-"):
            left_values = evaluator.resolve_fragment(left)
            right_values = evaluator.resolve_fragment(right)
            if left_values is None or right_values is None:
                return None
            out = set()
            for a in left_values:
                for b in right_values:
                    numbers_a = evaluator.arith_values(
                        a.strip() or "0"
                    )
                    numbers_b = evaluator.arith_values(
                        b.strip() or "0"
                    )
                    if numbers_a is None or numbers_b is None:
                        return None
                    for x in numbers_a:
                        for y in numbers_b:
                            out.add({
                                "-eq": x == y, "-ne": x != y,
                                "-lt": x < y, "-le": x <= y,
                                "-gt": x > y, "-ge": x >= y,
                            }[operator])
            return out
        left_values = evaluator.resolve_fragment(left)
        if left_values is None:
            return None
        if operator in ("==", "=", "!="):
            patterns = evaluator.resolve_pattern(right)
            if patterns is None:
                return None
            out = {
                pattern_match(pattern, value)
                for value in left_values for pattern in patterns
            }
            if operator == "!=":
                out = {not value for value in out}
            return out
        if operator == "=~":
            if right[:1] in ("'", '"'):
                resolved = evaluator.resolve_fragment(right)
                if resolved is None:
                    return None
                regexes = {
                    re.escape(value) for value in resolved
                }
            else:
                resolved = evaluator.resolve_fragment(right)
                if resolved is None:
                    return None
                regexes = set()
                for value in resolved:
                    for name, replacement in \
                            POSIX_CLASSES.items():
                        value = value.replace(
                            "[:%s:]" % name,
                            "[%s]" % replacement,
                        )
                    regexes.add(value)
            out = set()
            for value in left_values:
                for regex in regexes:
                    try:
                        out.add(
                            re.search(regex, value) is not None
                        )
                    except re.error:
                        return {False}
            return out
        right_values = evaluator.resolve_fragment(right)
        if right_values is None:
            return None
        return {
            {
                "<": a < b, ">": a > b,
                "<=": a <= b, ">=": a >= b,
            }[operator]
            for a in left_values for b in right_values
        }


class TestParser:
    UNARY = CondParser.UNARY - {"-v", "-o", "-R"}
    BINARY = {
        "=", "==", "!=", "-eq", "-ne", "-lt", "-le",
        "-gt", "-ge",
    }

    def __init__(self, evaluator, args):
        self.evaluator = evaluator
        self.args = args
        self.index = 0

    def peek(self, offset=0):
        at = self.index + offset
        return self.args[at] if at < len(self.args) else None

    def take(self):
        token = self.peek()
        self.index += 1
        return token

    def parse(self):
        result = self.parse_or()
        if self.index != len(self.args):
            return None
        return result

    def parse_or(self):
        result = self.parse_and()
        while self.peek() == "-o":
            self.take()
            right = self.parse_and()
            if result is None or right is None:
                result = None
            else:
                result = {a or b for a in result for b in right}
        return result

    def parse_and(self):
        result = self.parse_not()
        while self.peek() == "-a":
            self.take()
            right = self.parse_not()
            if result is None or right is None:
                result = None
            else:
                result = {a and b for a in result for b in right}
        return result

    def parse_not(self):
        if self.peek() == "!":
            self.take()
            result = self.parse_not()
            if result is None:
                return None
            return {not value for value in result}
        return self.parse_primary()

    def parse_primary(self):
        token = self.peek()
        if token is None:
            return None
        if token == "(":
            self.take()
            result = self.parse_or()
            if self.peek() == ")":
                self.take()
            else:
                return None
            return result
        if token in self.UNARY and self.peek(1) is not None:
            self.take()
            operand = self.take()
            if token == "-z":
                return {operand == ""}
            if token == "-n":
                return {operand != ""}
            if token == "-t":
                return None
            return None
        if self.peek(1) in self.BINARY and \
                self.peek(2) is not None:
            left = self.take()
            operator = self.take()
            right = self.take()
            if operator in ("=", "=="):
                return {pattern_match(right, left)}
            if operator == "!=":
                return {not pattern_match(right, left)}
            if operator.startswith("-"):
                try:
                    numbers_a = self.evaluator.arith_values(
                        left.strip() or "0"
                    )
                    numbers_b = self.evaluator.arith_values(
                        right.strip() or "0"
                    )
                except ExpansionError:
                    return {False}
                if numbers_a is None or numbers_b is None:
                    return None
                return {
                    {
                        "-eq": x == y, "-ne": x != y,
                        "-lt": x < y, "-le": x <= y,
                        "-gt": x > y, "-ge": x >= y,
                    }[operator]
                    for x in numbers_a for y in numbers_b
                }
            return None
        self.take()
        return {token != ""}


def split_arith_header(text):
    """Init, condition, and step of a for ((...)) header."""
    pieces = []
    depth = 0
    start = 0
    for index, char in enumerate(text):
        if char == "(":
            depth += 1
        elif char == ")":
            depth -= 1
        elif char == ";" and depth == 0:
            pieces.append(text[start:index])
            start = index + 1
    pieces.append(text[start:])
    if len(pieces) == 1:
        return pieces[0], "", ""
    if len(pieces) != 3:
        return None
    return tuple(pieces)


def fallback_builds(script, evaluator=None):
    """Word scan for a script the parser cannot read.

    Arithmetic and conditional expressions, command
    substitutions, parameter defaults, and variables assigned
    a literal in the script resolve first, so their
    identifiers do not count as building on their own.
    """
    text = script
    # Command substitutions resolve to the script they run;
    # arithmetic and conditional expressions only test.
    for _ in range(10):
        changed = False
        index = 0
        out = []
        while index < len(text):
            if text.startswith("$((", index):
                try:
                    _, end = balanced(text, index + 1)
                except ParseError:
                    break
                if text[end:end + 1] == ")":
                    end += 1
                out.append(" true ")
                index = end
                changed = True
                continue
            if text.startswith("((", index):
                try:
                    _, end = balanced(text, index + 1)
                except ParseError:
                    break
                if text[end:end + 1] == ")":
                    end += 1
                out.append(" true ")
                index = end
                changed = True
                continue
            if text.startswith("[[", index):
                end = text.find("]]", index + 2)
                if end < 0:
                    break
                out.append(" true ")
                index = end + 2
                changed = True
                continue
            if text.startswith("$(", index):
                try:
                    inner, end = balanced(text, index + 1)
                except ParseError:
                    break
                out.append(" " + inner + " ")
                index = end
                changed = True
                continue
            if text[index] == "`":
                end = text.find("`", index + 1)
                if end < 0:
                    break
                out.append(" " + text[index + 1:end] + " ")
                index = end + 1
                changed = True
                continue
            out.append(text[index])
            index += 1
        text = "".join(out)
        if not changed:
            break
    # Parameter defaults resolve to the default spelling;
    # other expansions of unassigned variables stay unknown.
    def parameter(match):
        inner = match.group(1)
        default = re.match(
            r"[A-Za-z_][A-Za-z0-9_]*:?-+(.*)$", inner, re.DOTALL
        ) or re.match(
            r"[A-Za-z_][A-Za-z0-9_]*:?=(.*)$", inner, re.DOTALL
        )
        if default:
            return " " + default.group(1) + " "
        return " unknowncmd "
    text = re.sub(r"\$\{([^{}]*)\}", parameter, text)
    # Literal assignments resolve later variable spellings.
    assignments = {}
    for match in re.finditer(
        r"(?:^|[;\n&|])\s*([A-Za-z_][A-Za-z0-9_]*)="
        r"([A-Za-z0-9_./:+-]+)",
        text,
    ):
        assignments[match.group(1)] = match.group(2)
    if evaluator is not None:
        for name, value in evaluator.variables.items():
            if isinstance(value, frozenset) and len(value) == 1:
                assignments.setdefault(
                    name, next(iter(value))
                )
    def variable(match):
        name = match.group(1)
        if name in assignments:
            return " " + assignments[name] + " "
        return " unknowncmd "
    text = re.sub(
        r"\$([A-Za-z_][A-Za-z0-9_]*)", variable, text
    )
    words = re.findall(r"[A-Za-z0-9_./:+=-]+", text)
    for word in words:
        name = word.rsplit("/", 1)[-1]
        if (
            name in NO_OP
            or name in KEYWORDS
            or ASSIGNMENT.match(word)
            or re.fullmatch(r"[0-9]+", name)
            or name in ("env", "command", "builtin", "exec",
                        "eval", "timeout", "nice", "nohup",
                        "xargs", "sudo", "let", "read",
                        "unset", "export", "declare",
                        "readonly", "local", "typeset",
                        "shift", "hash", "source")
            or name in SHELLS
        ):
            continue
        return True
    return False

def main():
    command = os.environ.get("INPUT_BUILD_COMMAND", "")
    if not command.strip():
        return 1
    evaluator = Evaluator()
    try:
        node = Parser(Lexer(command).run()).parse()
    except ParseError:
        return 0 if fallback_builds(command, evaluator) else 1
    return 0 if evaluator.evaluate(node, True, True).builds else 1


if __name__ == "__main__":
    sys.exit(main())
