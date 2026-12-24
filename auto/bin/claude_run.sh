#!/bin/bash
# Run headless Claude Code with the same auth environment as the interactive shell.
# LaunchAgents do not source ~/.zshrc, so load only export ANTHROPIC_*/CLAUDE_* lines from ~/.zshrc
# (or auto/claude.env, mode 600, if present). Never prints the values.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
AUTO_DIR=$(cd "$HERE/.." && pwd)
ENVF="$AUTO_DIR/claude.env"
if [ -f "$ENVF" ]; then
    # shellcheck disable=SC1090
    set -a; source "$ENVF"; set +a
fi
if [ -z "${ANTHROPIC_AUTH_TOKEN:-}" ] && [ -f "$HOME/.zshrc" ]; then
    while IFS= read -r line; do
        case "$line" in
            export\ ANTHROPIC_*|export\ CLAUDE_*) eval "$line" 2>/dev/null || true ;;
        esac
    done < "$HOME/.zshrc"
fi
export PATH="$HOME/.npm-global/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin${PATH:+:$PATH}"
exec "${CLAUDE_BIN:-$HOME/.npm-global/bin/claude}" "$@"
