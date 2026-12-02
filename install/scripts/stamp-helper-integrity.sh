#!/usr/bin/env bash
#
# Stamp release pin + SHA-256 integrity constants into the installed helpers.
#
# The helpers self-refresh from a pinned router-v* tag (matching
# install/npm/package.json) and refuse to replace themselves unless the
# download's content hash matches the constant shipped in the installed copy.
# WEAVE_SELF_SHA256 is blanked before hashing so the constant can live in the
# file without a circular dependency. Run after editing a helper, and from
# npm prepack, so published packages never ship an empty pin.
#
# Usage: bash install/scripts/stamp-helper-integrity.sh

set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
install_dir="$script_dir/.."
npm_dir="$install_dir/npm"
pkg_version="$(node -p "require('$npm_dir/package.json').version")"
helper_ref="router-v${pkg_version}"

sha256_stream() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum | awk '{print $1}'
  else
    shasum -a 256 | awk '{print $1}'
  fi
}

sha256_file() {
  sha256_stream <"$1"
}

# Normalized helper hash: blank WEAVE_SELF_SHA256 and the command-integrity
# block so those stamped fields are not part of the digest.
normalized_helper_sha256() {
  local file="$1"
  if grep -q '^# >>> weave-command-integrity >>>$' "$file"; then
    awk '
      /^WEAVE_SELF_SHA256=/ { print "WEAVE_SELF_SHA256="; next }
      /^# >>> weave-command-integrity >>>$/ {
        print
        print "# <<< weave-command-integrity <<<"
        skip = 1
        next
      }
      skip && /^# <<< weave-command-integrity <<<$/ { skip = 0; next }
      skip { next }
      { print }
    ' "$file" | sha256_stream
  else
    sed 's/^WEAVE_SELF_SHA256=.*/WEAVE_SELF_SHA256=/' "$file" | sha256_stream
  fi
}

command_integrity_block() {
  local name hash
  printf '# >>> weave-command-integrity >>>\n'
  # Comment-prefixed name<TAB>sha256 so bash never executes the block.
  # looked up by weave_sync_commands before replacing a wrapper.
  for name in "$install_dir"/commands/*.md; do
    [ -f "$name" ] || continue
    hash="$(sha256_file "$name")"
    printf '# %s\t%s\n' "$(basename "$name")" "$hash"
  done | sort
  printf '# <<< weave-command-integrity <<<\n'
}

stamp_file() {
  local file="$1" include_commands="${2:-0}"
  local tmp normalized commands_block
  [ -f "$file" ] || { echo "missing $file" >&2; exit 1; }

  tmp="$(mktemp -t weave-stamp.XXXXXX)"
  # Ensure the pin + integrity fields exist before we hash/normalize.
  awk -v ref="$helper_ref" -v cmds="$include_commands" '
    BEGIN { saw_ref = 0; saw_sha = 0; saw_cmds = 0 }
    /^WEAVE_HELPER_REF=/ {
      print "WEAVE_HELPER_REF=\"" ref "\""
      saw_ref = 1
      next
    }
    /^WEAVE_SELF_SHA256=/ {
      print "WEAVE_SELF_SHA256="
      saw_sha = 1
      next
    }
    /^# >>> weave-command-integrity >>>$/ {
      # Drop the previous block; the next pass rewrites it from commands/*.md.
      print "# >>> weave-command-integrity >>>"
      print "# <<< weave-command-integrity <<<"
      saw_cmds = 1
      skip_cmds = 1
      next
    }
    skip_cmds && /^# <<< weave-command-integrity <<<$/ { skip_cmds = 0; next }
    skip_cmds { next }
    /^# ---------- background self-refresh ----------$/ && !saw_ref {
      print "WEAVE_HELPER_REF=\"" ref "\""
      print "WEAVE_SELF_SHA256="
      saw_ref = 1
      saw_sha = 1
      if (cmds == "1") {
        print "# >>> weave-command-integrity >>>"
        print "# <<< weave-command-integrity <<<"
        saw_cmds = 1
      }
      print
      next
    }
    { print }
    END {
      if (!saw_ref || !saw_sha) {
        print "stamp-helper-integrity: missing insertion point in " FILENAME >"/dev/stderr"
        exit 1
      }
      if (cmds == "1" && !saw_cmds) {
        print "stamp-helper-integrity: missing command integrity markers in " FILENAME >"/dev/stderr"
        exit 1
      }
    }
  ' "$file" >"$tmp"

  if [ "$include_commands" = "1" ]; then
    commands_block="$(command_integrity_block)"
    COMMANDS_BLOCK="$commands_block" awk '
      /^# >>> weave-command-integrity >>>$/ {
        print ENVIRON["COMMANDS_BLOCK"]
        skip = 1
        next
      }
      skip && /^# <<< weave-command-integrity <<<$/ { skip = 0; next }
      skip { next }
      { print }
    ' "$tmp" >"${tmp}.2"
    mv "${tmp}.2" "$tmp"
  fi

  normalized="$(normalized_helper_sha256 "$tmp")"
  sed "s/^WEAVE_SELF_SHA256=.*/WEAVE_SELF_SHA256=\"$normalized\"/" "$tmp" >"${tmp}.2"
  mv "${tmp}.2" "$tmp"

  bash -n "$tmp" || { echo "stamped $file does not parse; leaving the original alone" >&2; rm -f "$tmp"; exit 1; }

  if cmp -s "$tmp" "$file"; then
    echo "$(basename "$file") already stamped for $helper_ref."
  else
    cat "$tmp" >"$file"
    echo "Stamped $(basename "$file") for $helper_ref (sha256 $normalized)."
  fi
  rm -f "$tmp"
}

stamp_file "$install_dir/cc-statusline.sh" 1
stamp_file "$install_dir/codex-status.sh" 0

# install.sh embeds both helpers as heredocs for curl|sh; keep them byte-identical.
embed_helper() {
  local marker="$1" source="$2" installer="$install_dir/install.sh" tmp
  tmp="$(mktemp -t weave-embed-helper.XXXXXX)"
  MARKER="$marker" SOURCE="$source" awk '
    BEGIN { marker = ENVIRON["MARKER"]; source = ENVIRON["SOURCE"] }
    index($0, "<<" "\047" marker "\047") || index($0, "<< \047" marker "\047") {
      print
      while ((getline line < source) > 0) print line
      close(source)
      skip = 1
      next
    }
    skip && $0 == marker { skip = 0; print; next }
    skip { next }
    { print }
  ' "$installer" >"$tmp"
  bash -n "$tmp" || { echo "re-embedded install.sh does not parse" >&2; rm -f "$tmp"; exit 1; }
  if cmp -s "$tmp" "$installer"; then
    echo "install.sh ${marker} heredoc already up to date."
  else
    cat "$tmp" >"$installer"
    echo "Re-embedded $(basename "$source") into install.sh (${marker})."
  fi
  rm -f "$tmp"
}

embed_helper STATUSLINE_EOF "$install_dir/cc-statusline.sh"
embed_helper CODEX_STATUS_EOF "$install_dir/codex-status.sh"
