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
resolve to the command they run. An unrecognized command counts
as building: the check rejects only a command that recognizably
builds nothing, so a custom build script or tool passes.

Exit 0 when the command builds, 1 when it recognizably does not.
"""

import fnmatch
import os
import re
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
    "man", "info", "jq",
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
    __slots__ = ("text", "dynamic", "substitutions")

    def __init__(self, text="", dynamic=False, substitutions=None):
        self.text = text
        self.dynamic = dynamic
        self.substitutions = substitutions or []


class Token:
    __slots__ = ("kind", "value", "word", "heredoc")

    def __init__(self, kind, value=None, word=None):
        self.kind = kind
        self.value = value
        self.word = word
        self.heredoc = None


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
            scripts.append(text[index + 1:end])
            index = end + 1
        elif text[index] == "\\":
            index += 2
        else:
            index += 1
    return scripts


def balanced(text, start):
    """Content and end index of the parenthesized group at start.

    start indexes the opening parenthesis. Quotes, escapes, and
    nested groups are honored.
    """
    depth = 0
    index = start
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
            continue
        if char == "`":
            end = index + 1
            while end < len(text) and text[end] != "`":
                if text[end] == "\\":
                    end += 1
                end += 1
            index = end + 1
            continue
        if char == "(":
            depth += 1
        elif char == ")":
            depth -= 1
            if depth == 0:
                return text[start + 1:index], index + 1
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
            ";&", ";;&",
        ):
            self.command_position = True
        elif kind == "word" and word.text in (
            "then", "do", "else", "!", "time", "coproc",
        ) and not word.dynamic:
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
        )

    def word(self):
        text = []
        substitutions = []
        dynamic = False
        self.heredoc_quoted = False
        started = False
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
                    text.append("\0")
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
                text.append(following)
                self.index += 2
                started = True
                continue
            if char == "'":
                end = self.text.find("'", self.index + 1)
                if end < 0:
                    raise ParseError("unterminated quote")
                text.append(self.text[self.index + 1:end])
                self.heredoc_quoted = True
                self.index = end + 1
                started = True
                continue
            if char == '"':
                self.heredoc_quoted = True
                self.index += 1
                while True:
                    char = self.peek()
                    if char == "":
                        raise ParseError("unterminated quote")
                    if char == '"':
                        self.index += 1
                        break
                    if char == "\\" and self.peek(1) in '$`"\\\n':
                        if self.peek(1) != "\n":
                            text.append(self.peek(1))
                        self.index += 2
                        continue
                    if char in "$`":
                        chunk, subs, dyn = self.expansion()
                        text.append(chunk)
                        substitutions.extend(subs)
                        dynamic = dynamic or dyn
                        continue
                    text.append(char)
                    self.index += 1
                started = True
                continue
            if char == "$" and self.peek(1) == "'":
                end = self.index + 2
                decoded = []
                escapes = {
                    "n": "\n", "t": "\t", "r": "\r", "\\": "\\",
                    "'": "'", '"': '"', "a": "\a", "b": "\b",
                    "f": "\f", "v": "\v",
                }
                while end < len(self.text) and self.text[end] != "'":
                    if self.text[end] == "\\" and end + 1 < len(
                        self.text
                    ):
                        decoded.append(
                            escapes.get(
                                self.text[end + 1],
                                self.text[end + 1],
                            )
                        )
                        end += 2
                    else:
                        decoded.append(self.text[end])
                        end += 1
                if end >= len(self.text):
                    raise ParseError("unterminated quote")
                text.append("".join(decoded))
                self.heredoc_quoted = True
                self.index = end + 1
                started = True
                continue
            if char in "$`":
                chunk, subs, dyn = self.expansion()
                text.append(chunk)
                substitutions.extend(subs)
                dynamic = dynamic or dyn
                started = True
                continue
            if char in "*?[":
                dynamic = True
            if char == "(" and text and text[-1] in "?*+@!":
                inner, end = balanced(self.text, self.index)
                text.append("(" + inner + ")")
                substitutions.extend(extract_substitutions(inner))
                self.index = end
                started = True
                continue
            text.append(char)
            self.index += 1
            started = True
        if not started:
            return None
        return Word("".join(text), dynamic, substitutions)

    def expansion(self):
        char = self.peek()
        if char == "`":
            end = self.index + 1
            while end < len(self.text) and self.text[end] != "`":
                if self.text[end] == "\\":
                    end += 1
                end += 1
            if end >= len(self.text):
                raise ParseError("unterminated backquote")
            inner = self.text[self.index + 1:end]
            self.index = end + 1
            return "\0", [inner], True
        following = self.peek(1)
        if following == "(":
            if self.peek(2) == "(":
                # Arithmetic expansion: $(( ... )) with nested
                # parentheses. balanced() from the first '('
                # stops one short of the closing pair.
                inner, end = balanced(self.text, self.index + 1)
                if self.text[end:end + 1] == ")":
                    end += 1
                    inner = inner[1:] if inner.startswith(
                        "("
                    ) else inner
                self.index = end
                return (
                    "\0",
                    extract_substitutions(inner),
                    True,
                )
            inner, end = balanced(self.text, self.index + 1)
            self.index = end
            return "\0", [inner], True
        if following == "{":
            depth = 0
            end = self.index + 1
            while end < len(self.text):
                if self.text[end] == "{":
                    depth += 1
                elif self.text[end] == "}":
                    depth -= 1
                    if depth == 0:
                        break
                end += 1
            if end >= len(self.text):
                raise ParseError("unterminated expansion")
            inner = self.text[self.index + 2:end]
            self.index = end + 1
            return "\0", extract_substitutions(inner), True
        match = re.match(
            r"\$([A-Za-z_][A-Za-z0-9_]*|[0-9@*#?$!_-])",
            self.text[self.index:],
        )
        if match:
            self.index += len(match.group(0))
            return "\0", [], True
        self.index += 1
        return "$", [], False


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
                ("function", name.word.text, body)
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
            and NAME.match(self.peek().word.text)
            and self.peek(1).kind == "op"
            and self.peek(1).value == "("
            and self.peek(2).kind == "op"
            and self.peek(2).value == ")"
        ):
            name = self.take().word.text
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
    for directory in SYSTEM_DIRS:
        if text.startswith(directory):
            rest = text[len(directory):]
            if "/" not in rest:
                return rest
    return None


def plain(words):
    return [word.text for word in words]


class Evaluator:
    def __init__(self):
        self.functions = {}
        self.aliases = {}
        self.expand_aliases = False
        self.calling = set()
        self.depth = 0

    def scoped(self, node, live, definite):
        saved = (
            dict(self.functions),
            dict(self.aliases),
            self.expand_aliases,
        )
        try:
            return self.evaluate(node, live, definite)
        finally:
            (
                self.functions,
                self.aliases,
                self.expand_aliases,
            ) = saved

    def script_builds(self, script, fresh=False):
        if self.depth > 20:
            return True
        self.depth += 1
        saved = None
        if fresh:
            saved = (
                self.functions,
                self.aliases,
                self.expand_aliases,
            )
            self.functions = {}
            self.aliases = {}
            self.expand_aliases = False
        try:
            node = Parser(Lexer(script).run()).parse()
            return self.scoped(node, True, True).builds
        except ParseError:
            return fallback_builds(script)
        finally:
            if saved is not None:
                (
                    self.functions,
                    self.aliases,
                    self.expand_aliases,
                ) = saved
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

    def evaluate(self, node, live, definite):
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
        if kind == "subshell":
            result = self.scoped(node[1], live, definite)
            return Result(result.builds, result.status)
        if kind in ("group", "coproc"):
            return self.evaluate(node[1], live, definite)
        if kind == "redirected":
            result = self.evaluate(node[1], live, definite)
            builds = result.builds or (
                live
                and self.substitutions_build([], node[2])
            )
            return Result(builds, result.status, result.exits)
        if kind == "if":
            builds = False
            exits = None
            reachable = True
            for condition, body in node[1]:
                result = self.evaluate(
                    condition, live and reachable, definite
                )
                builds = builds or result.builds
                body_live = reachable and result.status != 1
                body_result = self.evaluate(
                    body, live and body_live, False
                )
                builds = builds or body_result.builds
                if result.status == 0:
                    exits = body_result.exits
                    reachable = False
                    break
                if result.status == 1:
                    continue
                reachable = True
            else:
                if node[2] is not None:
                    result = self.evaluate(
                        node[2], live and reachable, False
                    )
                    builds = builds or result.builds
            return Result(builds, None, exits)
        if kind in ("while", "until"):
            condition = self.evaluate(node[1], live, definite)
            if kind == "while":
                body_live = condition.status != 1
            else:
                body_live = condition.status != 0
            body = self.evaluate(
                node[2], live and body_live, False
            )
            return Result(
                condition.builds or body.builds, None
            )
        if kind in ("for", "select"):
            header = node[1]
            words = [
                token.word
                for token in header
                if token.kind == "word"
            ]
            builds = live and self.substitutions_build(words)
            empty = False
            texts = plain(words)
            if "in" in texts:
                empty = texts.index("in") == len(texts) - 1
            body = self.evaluate(
                node[2], live and not empty, False
            )
            return Result(builds or body.builds, None)
        if kind == "case":
            _, subject, branches = node
            builds = live and self.substitutions_build([subject])
            live_branches = list(range(len(branches)))
            if "\0" not in subject.text:
                live_branches = []
                fallthrough = False
                for index, (patterns, _, terminator) in enumerate(
                    branches
                ):
                    matched = fallthrough or any(
                        "\0" not in pattern.text
                        and fnmatch.fnmatchcase(
                            subject.text, pattern.text
                        )
                        for pattern in patterns
                    )
                    if matched:
                        live_branches.append(index)
                        fallthrough = terminator == ";&"
                        if terminator != ";&":
                            break
                    else:
                        fallthrough = False
            for index in live_branches:
                patterns, body, _ = branches[index]
                builds = builds or (
                    live and self.substitutions_build(patterns)
                )
                result = self.evaluate(body, live, False)
                builds = builds or result.builds
            return Result(builds, None)
        if kind == "function":
            if live:
                self.functions[node[1]] = node[2]
            return Result(False, 0)
        if kind == "simple":
            if not live:
                return Result(False, None)
            return self.classify(node[1], node[2])
        return Result(True, None)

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
            if background:
                result = self.scoped(
                    pipeline, item_live, item_definite
                )
            else:
                result = self.evaluate(
                    pipeline, item_live, item_definite
                )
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

    def classify(self, words, redirections):
        builds = self.substitutions_build(words, redirections)
        result = self.classify_words(words, redirections)
        result.builds = result.builds or builds
        return result

    def classify_words(
        self, words, redirections=(), external=False
    ):
        index = 0
        while index < len(words) and ASSIGNMENT.match(
            words[index].text
        ):
            index += 1
        words = words[index:]
        if not words:
            return Result(False, 0)
        first = words[0]
        if first.text.startswith("((") or first.text.startswith(
            "[["
        ):
            return Result(False, None)
        name = command_name(first)
        args = words[1:]
        texts = plain(args)
        if name is None:
            return Result(True, None)
        if not external and "/" not in first.text:
            if name in self.functions:
                if name in self.calling:
                    return Result(False, None)
                self.calling.add(name)
                try:
                    result = self.evaluate(
                        self.functions[name], True, True
                    )
                finally:
                    self.calling.discard(name)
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
                    script += " " + " ".join(texts)
                return Result(self.script_builds(script), None)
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
        if name in (
            "echo", "printf", "pwd", "dirs", "export",
            "readonly", "declare", "typeset", "local", "set",
            "unset", "umask", "times",
        ):
            return Result(False, 0)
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
            return handler(args, redirections)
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

    def wrap_command(self, args, redirections):
        texts = plain(args)
        if any(
            re.fullmatch(r"-[A-Za-z]*[vV][A-Za-z]*", text)
            for text in texts
            if text.startswith("-")
        ):
            return Result(False, None)
        return self.rest(
            self.skip_options(args, set()), redirections
        )

    def wrap_builtin(self, args, redirections):
        args = self.skip_options(args, set())
        if not args:
            return Result(False, 0)
        name = command_name(args[0])
        if name is not None and name not in BUILTINS:
            return Result(False, 1)
        return self.rest(args, redirections)

    def wrap_exec(self, args, redirections):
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

    def wrap_time(self, args, redirections):
        return self.rest(
            self.skip_options(args, set()), redirections
        )

    def wrap_env(self, args, redirections):
        index = 0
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
                script = args[index + 1]
                if script.dynamic:
                    return Result(True, None)
                rest = " ".join(
                    plain(args[index + 2:])
                )
                return Result(
                    self.script_builds(
                        script.text + " " + rest, fresh=True
                    ),
                    None,
                )
            if text.startswith("--split-string="):
                return Result(
                    self.script_builds(
                        text.split("=", 1)[1], fresh=True
                    ),
                    None,
                )
            if text.startswith("-") and text != "-":
                index += 1
                continue
            if ASSIGNMENT.match(text):
                index += 1
                continue
            break
        if index >= len(args):
            return Result(False, 0)
        return self.rest(args[index:], redirections)

    def wrap_eval(self, args, redirections):
        if not args:
            return Result(False, 0)
        if any(word.dynamic for word in args):
            return Result(True, None)
        return Result(
            self.script_builds(" ".join(plain(args))), None
        )

    def wrap_nice(self, args, redirections):
        rest = self.skip_options(
            args, {"-n", "--adjustment"}
        )
        if rest and re.fullmatch(r"-[0-9]+", rest[0].text):
            rest = rest[1:]
        if not rest:
            return Result(False, 0)
        return self.rest(rest, redirections)

    def wrap_nohup(self, args, redirections):
        return self.rest(
            self.skip_options(args, set()), redirections
        )

    def wrap_setsid(self, args, redirections):
        return self.rest(
            self.skip_options(args, set()), redirections
        )

    def wrap_stdbuf(self, args, redirections):
        return self.rest(
            self.skip_options(
                args,
                {"-i", "-o", "-e", "--input", "--output",
                 "--error"},
            ),
            redirections,
        )

    def wrap_timeout(self, args, redirections):
        rest = self.skip_options(
            args, {"-k", "--kill-after", "-s", "--signal"}
        )
        if len(rest) < 2:
            return Result(False, 1)
        return self.rest(rest[1:], redirections)

    def wrap_ionice(self, args, redirections):
        rest = self.skip_options(
            args, {"-c", "-n", "-p", "-P", "-u"}
        )
        if not rest:
            return Result(False, 0)
        return self.rest(rest, redirections)

    def wrap_chrt(self, args, redirections):
        rest = self.skip_options(args, {"-p"})
        if rest and re.fullmatch(r"[0-9]+", rest[0].text):
            rest = rest[1:]
        if not rest:
            return Result(False, 0)
        return self.rest(rest, redirections)

    def wrap_taskset(self, args, redirections):
        rest = self.skip_options(args, {"-c", "-p"})
        if rest and re.fullmatch(
            r"0x[0-9A-Fa-f]+|[0-9A-Fa-f]+", rest[0].text
        ) and len(rest) > 1:
            rest = rest[1:]
        if not rest:
            return Result(False, 0)
        return self.rest(rest, redirections)

    def wrap_flock(self, args, redirections):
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

    def wrap_xargs(self, args, redirections):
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

    def wrap_watch(self, args, redirections):
        rest = self.skip_options(
            args, {"-n", "--interval"}
        )
        return self.rest(rest, redirections)

    def wrap_sudo(self, args, redirections):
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

    def wrap_doas(self, args, redirections):
        rest = self.skip_options(args, {"-u", "-C"})
        return self.rest(rest, redirections)

    def wrap_runuser(self, args, redirections):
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

    def wrap_script(self, args, redirections):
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
                r"(print|puts|console\.log|echo)\s*"
                r"(\(.*\))?",
                statement,
                re.DOTALL,
            )
            if match:
                inner = match.group(2) or ""
                if not re.search(
                    r"[A-Za-z_]\w*\s*\(", inner[1:]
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
        rest = self.skip_options(
            args,
            {"--name", "-e", "--env", "-v", "--volume", "-w",
             "--workdir", "--network", "--platform", "-u",
             "--user", "--entrypoint", "-p", "--publish",
             "--mount", "--add-host", "--label", "--restart",
             "--cpus", "--memory", "-m", "--hostname", "--dns",
             "--env-file", "--cidfile", "--log-driver",
             "--pull", "--runtime", "--security-opt",
             "--cap-add", "--cap-drop", "--device",
             "--group-add", "--ip", "--mac-address",
             "--stop-timeout", "--health-cmd", "--detach-keys",
             "--expose", "--link", "--storage-opt", "--sysctl",
             "--tmpfs", "--ulimit", "--volume-driver",
             "--volumes-from", "--workdir"},
        )
        if len(rest) < 2:
            return Result(True, None)
        return self.rest(rest[1:])

    def wrap_unshare(self, args, redirections):
        rest = self.skip_options(
            args,
            {"--map-user", "--map-group", "--map-users",
             "--map-groups", "--setgroups", "--propagation",
             "--kill-child", "-S", "-G", "--mount-proc"},
        )
        return self.rest(rest, redirections)

    def wrap_nsenter(self, args, redirections):
        rest = self.skip_options(
            args,
            {"-t", "--target", "-p", "--pid", "-m", "--mount",
             "-u", "--uts", "-i", "--ipc", "-n", "--net",
             "-U", "--user", "-S", "--setuid", "-G",
             "--setgid", "--preserve-credentials"},
        )
        return self.rest(rest, redirections)

    def wrap_systemd_run(self, args, redirections):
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

    def wrap_chroot(self, args, redirections):
        rest = self.skip_options(
            args, {"--userspec", "--groups"}
        )
        if len(rest) < 2:
            return Result(False, 1)
        return self.rest(rest[1:], redirections)

    def wrap_fakeroot(self, args, redirections):
        rest = self.skip_options(
            args, {"-l", "--lib", "-f", "--load", "-s",
                   "--save", "-i", "--faked"}
        )
        return self.rest(rest, redirections)

    def wrap_eatmydata(self, args, redirections):
        return self.rest(
            self.skip_options(args, set()), redirections
        )

    def wrap_valgrind(self, args, redirections):
        rest = self.skip_options(
            args,
            {"--tool", "--log-file", "--xml-file",
             "--suppressions", "--gen-suppressions",
             "--vgdb-prefix"},
        )
        return self.rest(rest, redirections)

    def wrap_strace(self, args, redirections):
        rest = self.skip_options(
            args,
            {"-o", "-e", "-p", "-s", "-a", "-b", "-E", "-P",
             "-u", "-I", "--output", "--trace", "--pid"},
        )
        return self.rest(rest, redirections)

    def wrap_ltrace(self, args, redirections):
        rest = self.skip_options(
            args, {"-o", "-e", "-p", "-s", "-a", "-l", "-u",
                   "-x", "-D"}
        )
        return self.rest(rest, redirections)

    def wrap_perf(self, args, redirections):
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

    def wrap_hyperfine(self, args, redirections):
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

    def wrap_proot(self, args, redirections):
        rest = self.skip_options(
            args,
            {"-r", "--rootfs", "-w", "--pwd", "-b", "--bind",
             "-q", "--qemu", "-k", "--kernel-release",
             "-v", "--verbose", "--kill-on-exit"},
        )
        return self.rest(rest, redirections)

    def wrap_firejail(self, args, redirections):
        rest = self.skip_options(
            args,
            {"--profile", "--whitelist", "--blacklist",
             "--bind", "--env", "--net", "--dns", "--name",
             "--hostname", "--chroot", "--overlay-tmpfs"},
        )
        return self.rest(rest, redirections)

    def wrap_sandbox_exec(self, args, redirections):
        rest = self.skip_options(args, {"-p", "-f", "-D"})
        return self.rest(rest, redirections)

    def wrap_xvfb_run(self, args, redirections):
        rest = self.skip_options(
            args,
            {"-s", "--server-args", "-e", "--error-file",
             "-f", "--auth-file", "-n", "--server-num",
             "-p", "--xauth-protocol", "-w", "--wait",
             "--server-args"},
        )
        return self.rest(rest, redirections)

    def wrap_dbus_run_session(self, args, redirections):
        rest = self.skip_options(
            args, {"--config-file", "--dbus-daemon"}
        )
        if not rest:
            return Result(True, None)
        return self.rest(rest, redirections)

    def wrap_direnv(self, args, redirections):
        if args and args[0].text == "exec":
            rest = args[1:]
            if len(rest) < 2:
                return Result(True, None)
            return self.rest(rest[1:], redirections)
        return Result(True, None)

    def wrap_nix_shell(self, args, redirections):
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

    def wrap_nix(self, args, redirections):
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

    def wrap_busybox(self, args, redirections):
        return self.rest(args, redirections)

    def wrap_toybox(self, args, redirections):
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
            # A script file, or - reading standard input.
            return Result(True, None)
        for token in redirections:
            if token.heredoc:
                return Result(
                    self.script_builds(
                        token.heredoc["body"], fresh=True
                    ),
                    None,
                )
        return Result(True, None)

    def interpreter(self, name, args, redirections):
        code_flags = {
            "python": "-c", "python3": "-c", "perl": "-e",
            "ruby": "-e", "node": "-e", "php": "-r",
        }
        texts = plain(args)
        flag = code_flags[name]
        if flag in texts:
            at = texts.index(flag)
            if at + 1 >= len(args):
                return Result(False, 1)
            code = args[at + 1]
            if code.dynamic:
                return Result(True, None)
            return Result(
                not self.trivial_code(code.text), None
            )
        if texts and texts[0] == "-m":
            return Result(True, None)
        if args:
            return Result(True, None)
        for token in redirections:
            if token.heredoc:
                body = token.heredoc["body"].strip()
                return Result(bool(body), None)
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


def fallback_builds(script):
    words = re.findall(r"[A-Za-z0-9_./:+-]+", script)
    for word in words:
        name = word.rsplit("/", 1)[-1]
        if (
            name in NO_OP
            or name in KEYWORDS
            or ASSIGNMENT.match(word)
            or name in ("env", "command", "builtin", "exec",
                        "eval", "timeout", "nice", "nohup",
                        "xargs", "sudo")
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
        return 0 if fallback_builds(command) else 1
    return 0 if evaluator.evaluate(node, True, True).builds else 1


if __name__ == "__main__":
    sys.exit(main())
