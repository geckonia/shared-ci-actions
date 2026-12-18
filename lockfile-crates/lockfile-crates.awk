# Crate list for the lockfile-refresh PR body, parsed from the
# `git diff` of Cargo.lock against the default branch — not from
# `cargo update` human output, whose format is unstable.
# Invoked by lockfile-crates.sh in this repository; tested by the
# co-located lockfile-crates-test.sh.
#
# Each `[[package]]` block contributes:
#   - <name> <old> -> <new>   (version changed)
#   - <name> <new> (new)      (package added)
#   - <name> <old> (removed)  (package dropped)
#   - <name> <version> (changed)  (source, checksum, or
#     dependencies changed at an unchanged version)
# A block with no change contributes nothing.
#
# Old and new name/version are tracked separately. When a package
# is removed and another added in the same place, git diffs the two
# blocks as one block with a changed name line (and a changed
# version line when the versions differ); separate tracking reports
# the removal and the addition instead of a version bump of the new
# name, and reports the swap when the versions are equal.
function flush() {
  if (old_name != "" && new_name != "" && old_name != new_name) {
    if (old_ver != "") printf "- %s %s (removed)\n", old_name, old_ver;
    if (new_ver != "") printf "- %s %s (new)\n", new_name, new_ver;
  } else {
    name = (new_name != "" ? new_name : old_name);
    if (name != "") {
      if (old_ver != "" && new_ver != "" && old_ver != new_ver)
        printf "- %s %s -> %s\n", name, old_ver, new_ver;
      else if (old_ver == "" && new_ver != "")
        printf "- %s %s (new)\n", name, new_ver;
      else if (new_ver == "" && old_ver != "")
        printf "- %s %s (removed)\n", name, old_ver;
      else if (changed && old_ver != "" && old_ver == new_ver)
        printf "- %s %s (changed)\n", name, old_ver;
    }
  }
  old_name = ""; new_name = ""; old_ver = ""; new_ver = "";
  changed = 0;
}
function value(line) {
  sub(/^[^"]*"/, "", line);
  sub(/"$/, "", line);
  return line;
}
# A CRLF lockfile diffs with carriage returns at line ends; the
# record parses without one.
{ sub(/\r$/, "") }
/^diff / { flush(); next }
/^@@/ { flush(); next }
/^[ +-]\[.*\]$/ { flush(); next }
/^-name = "/ { old_name = value($0); next }
/^\+name = "/ { new_name = value($0); next }
/^ name = "/ { old_name = value($0); new_name = old_name; next }
/^-version = "/ { old_ver = value($0); next }
/^\+version = "/ { new_ver = value($0); next }
/^ version = "/ { old_ver = value($0); new_ver = old_ver; next }
# Source, checksum, and dependencies lines: a change here at an
# unchanged name and version is a changed package. Diff headers
# for the file itself carry no package name at flush time.
(/^-/ && !/^--- / && $0 !~ /^- *$/) || \
  (/^\+/ && !/^\+\+\+ / && $0 !~ /^\+ *$/) { changed = 1 }
END { flush() }
