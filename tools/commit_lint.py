"""Hold commit messages to the form docs/writing.md states under "Commit messages".

    commit_lint.py FILE   one message, as git hands it to the commit-msg hook
    commit_lint.py        each commit from the one that added this file, merges and bots aside

Exit 0 when every message keeps the form, and 1 when one does not. Exit 2 is a rig fault:
git refused, no commit adds this file, or a rule no longer finds the mistake it is for.
"""

import argparse
import re
import subprocess
import sys
from pathlib import Path

SUBJECT_WIDTH = 72
BODY_WIDTH = 80
TYPES = "build chore ci docs feat fix perf port refactor revert style sync test tools"

SUBJECT = re.compile(rf"(?:{TYPES.replace(' ', '|')})(?:\([^()\s][^()]*\))?!?: \S.*")
# A trailer that credits a person or a tool, and the line a tool signs its work with. Prose
# that says how a file was generated is neither: it names no tool in brackets.
CREDIT = re.compile(
    r"\W*(?:(?:co-authored|generated|assisted)-by\s*:|generated (?:by|with) \[)", re.I
)
# The commits git folds into another one, which no pushed branch keeps.
FOLDED = ("fixup! ", "squash! ", "amend! ")
SCISSORS = re.compile(r"^# -+ >8 -+$", re.M)


def too_wide(line: str) -> bool:
    """Tell a line past the width from one that only holds a word no wrapping can shorten."""
    if len(line) <= BODY_WIDTH:
        return False
    indent = len(line) - len(line.lstrip())
    return indent + max(map(len, line.split()), default=0) <= BODY_WIDTH


def problems(message: str) -> list[str]:
    """Name each way MESSAGE leaves the form."""
    subject, *rest = message.rstrip().split("\n")
    found = []
    if not SUBJECT.fullmatch(subject):
        found.append(f"the subject is not `type(scope): claim`, with a type of: {TYPES}")
    if len(subject) > SUBJECT_WIDTH:
        found.append(f"the subject has {len(subject)} characters, past {SUBJECT_WIDTH}")
    if not rest:
        found.append("there is no body, so nothing says why or on what evidence")
    elif rest[0].strip():
        found.append("no blank line parts the subject from the body")
    for number, line in enumerate(rest, start=2):
        if too_wide(line):
            found.append(f"line {number} has {len(line)} characters, past {BODY_WIDTH}")
        if CREDIT.match(line):
            found.append(f"line {number} is a credit line: {line.strip()}")
    return found


# One mistake a row, beside the words its report must hold; the first four rows are right.
FITS = "word " * 15 + "words"  # 80 characters
EXAMPLES = (
    ("fix(search): keep the clock\n\nWhy, and the gate.\n", ""),
    ("feat!: drop an option\n\n" + "https://example.org/" + "a" * 80 + "\n", ""),
    ("docs: say it\n\nThe goldens were\ngenerated with no resync.\n", ""),
    ("ci: " + "x" * 68 + "\n\n" + FITS + "\n", ""),
    ("Keep the clock\n\nWhy.\n", "type(scope)"),
    ("speed(nnue): add faster\n\nWhy.\n", "type(scope)"),
    ("fixup! fix: keep the clock\n\nWhy.\n", "type(scope)"),
    ("ci: " + "x" * 69 + "\n\nWhy.\n", "73 characters"),
    ("fix: keep the clock\n", "no body"),
    ("fix: keep the clock\nWhy.\n", "no blank line"),
    ("fix: keep the clock\n\n" + FITS + "s\n", "line 3 has"),
    ("fix: keep the clock\n\nWhy.\n\nCo-Authored-By: A <a@example.org>\n", "line 5 is a credit"),
    ("fix: keep the clock\n\nWhy.\n\n* Generated with [Tool](https://example.org)\n", "a credit"),
)


def broken_rules() -> list[str]:
    """Try every rule on a message that breaks it, and on some that break none."""
    broken = []
    for message, expected in EXAMPLES:
        found = problems(message)
        right = len(found) == 1 and expected in found[0] if expected else not found
        if not right:
            broken.append(f"{message.splitlines()[0]!r} reads as {found}, not {expected!r}")
    return broken


def git(*args: str) -> str:
    """Run git and return what it prints. Leave its refusal to the caller."""
    done = subprocess.run(["git", *args], check=True, capture_output=True, encoding="utf-8")
    return done.stdout


def edited(text: str) -> str:
    """Return the message in an editor's TEXT: no comment, and nothing past the scissors."""
    kept = SCISSORS.split(text, maxsplit=1)[0]
    return "\n".join(line for line in kept.split("\n") if not line.startswith("#"))


def commits_held() -> list[tuple[str, str]]:
    """Return a name and a message for each commit to read, the oldest first.

    The rule holds from the commit that added this file, found by asking git: a SHA written
    down would name nothing once a rewrite of the branch drops it. In a shallow clone the
    oldest commit adds every file, so the run reads all that such a clone holds.
    """
    added = ["log", "-1", "--diff-filter=A", "--format=%H", "--", str(Path(__file__).resolve())]
    first = git(*added).strip()
    if not first:
        return []
    revisions = ["HEAD", "--not", f"{first}^@", "--"]
    log = git("log", "-z", "--reverse", "--no-merges", "--format=%h%n%an%n%B", *revisions)
    found = []
    for record in filter(None, log.split("\0")):
        name, author, message = record.split("\n", 2)
        if not author.endswith("[bot]"):
            found.append((name, message))
    return found


def main() -> int:
    """Read the messages asked for and print what is wrong with each."""
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("file", nargs="?", type=Path, help="a message in a file")
    args = parser.parse_args()

    if broken := broken_rules():
        print("commit-lint: a rule does not hold on its own example", *broken, sep="\n  ")
        return 2
    if args.file:
        message = edited(args.file.read_text(encoding="utf-8"))
        read = [] if message.startswith(FOLDED) else [("this message", message)]
    else:
        try:
            read = commits_held()
        except subprocess.CalledProcessError as refusal:
            print(f"commit-lint: git refused: {refusal.stderr.strip()}")
            return 2
        if not read:
            print("commit-lint: no commit adds this file, so there is no message to read")
            return 2

    wrong = [(name, message, found) for name, message in read if (found := problems(message))]
    for name, message, found in wrong:
        print(f"{name}: {message.splitlines()[0] if message.strip() else '(empty)'}")
        print(*(f"  {problem}" for problem in found), sep="\n")
    if wrong:
        print(f"commit-lint: {len(wrong)} of {len(read)} message(s) off the form")
        return 1
    if not args.file:
        print(f"commit-lint: {len(read)} commit(s) keep the form, from {read[0][0]} on")
    return 0


if __name__ == "__main__":
    sys.exit(main())
