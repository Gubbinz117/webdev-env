# shellcheck shell=sh
# webdev-env: login-shell environment (SSH, tmux, runuser -l).
# Container env vars (tokens, PROJECT_NAME, ...) are snapshotted at start.
if [ -r /run/devenv/env ]; then . /run/devenv/env; fi
case ":$PATH:" in
  *":$HOME/.local/bin:"*) ;;
  *) PATH="$HOME/.local/bin:$HOME/.local/share/mise/shims:$PATH" ;;
esac
export PATH
export EDITOR="${EDITOR:-nano}"
export MISE_TRUSTED_CONFIG_PATHS=/workspace MISE_YES=1
