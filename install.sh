#!/usr/bin/env zsh
set -euo pipefail

DOTFILES_DIR="$(cd "$(dirname "${(%):-%x}")" && pwd)"

# Every symlink below points into $DOTFILES_DIR. From a linked worktree (Orca,
# Conductor, `git worktree add`) that would leave ~/.zshrc, agent settings, etc.
# dangling once the worktree is removed, so only run from the main checkout.
GIT_DIR_ABS="$(git -C "$DOTFILES_DIR" rev-parse --absolute-git-dir 2>/dev/null || true)"
GIT_COMMON_DIR="$(git -C "$DOTFILES_DIR" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)"
if [[ -n "$GIT_DIR_ABS" && "$GIT_DIR_ABS" != "$GIT_COMMON_DIR" ]]; then
  echo "!! Refusing to run from a git worktree: $DOTFILES_DIR" >&2
  echo "   Run it from the main checkout instead: ${GIT_COMMON_DIR%/.git}/install.sh" >&2
  exit 1
fi

echo "==> Using dotfiles at $DOTFILES_DIR"

# This script is idempotent AND reconciling: re-running it on an already
# provisioned machine pulls in anything new (Brewfile entries, Cursor
# extensions) and repairs symlinks that an app has replaced with a real file.
# It ends with a summary of what it changed, skipped, and backed up.

CHANGED=()    # things this run created or repaired
SKIPPED=()    # things already in the desired state, or deliberately left alone
BACKED_UP=()  # pre-existing files moved aside to *.bak
WARNINGS=()   # things that need a human

# Ask for the sudo password once up front and keep it alive until the script
# exits, so brew's cask/mas steps don't each prompt for it.
sudo -v
while true; do sudo -n true; sleep 60; kill -0 "$$" 2>/dev/null || exit; done &

# 1. Xcode Command Line Tools
if ! xcode-select -p >/dev/null 2>&1; then
  echo "==> Installing Xcode Command Line Tools..."
  xcode-select --install
  echo "    Finish the Command Line Tools install, then re-run this script."
  exit 1
else
  echo "==> Xcode Command Line Tools already installed."
fi

# 2. Homebrew
if ! command -v brew >/dev/null 2>&1; then
  echo "==> Installing Homebrew..."
  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
  eval "$(/opt/homebrew/bin/brew shellenv)"
  CHANGED+=("Installed Homebrew")
else
  echo "==> Homebrew already installed."
  eval "$(/opt/homebrew/bin/brew shellenv)"
fi

# 3. Rosetta 2 (Apple Silicon only)
if [[ "$(uname -m)" == "arm64" ]]; then
  if ! /usr/bin/pgrep -q oahd; then
    echo "==> Installing Rosetta 2..."
    softwareupdate --install-rosetta --agree-to-license
    CHANGED+=("Installed Rosetta 2")
  else
    echo "==> Rosetta 2 already installed."
  fi
fi

# 4. Symlink config files
#
# link_file: point $dest at $DOTFILES_DIR/$1. If $dest is already the right
# symlink, do nothing. If it's a real file or a stale symlink (e.g. an app
# overwrote our link with its own copy), back it up to $dest.bak and relink.
link_file() {
  local src="$DOTFILES_DIR/$1"
  local dest="$2"

  if [[ -L "$dest" && "$(readlink "$dest")" == "$src" ]]; then
    echo "==> $dest already symlinked."
    SKIPPED+=("symlink $dest")
    return
  fi

  mkdir -p "$(dirname "$dest")"

  if [[ -e "$dest" || -L "$dest" ]]; then
    echo "==> Backing up existing $dest to $dest.bak"
    rm -f "$dest.bak"
    mv "$dest" "$dest.bak"
    BACKED_UP+=("$dest -> $dest.bak")
  fi

  echo "==> Symlinking $dest"
  ln -s "$src" "$dest"
  CHANGED+=("symlinked $dest")
}

# copy_if_absent: for config the owning app rewrites in place (so a symlink
# would fight it or get clobbered). Install our baseline only when there's no
# real file yet. If a *symlink into this repo* is found (from an older version
# of this script), convert it to a real copy so the app can manage it.
copy_if_absent() {
  local src="$DOTFILES_DIR/$1"
  local dest="$2"

  mkdir -p "$(dirname "$dest")"

  if [[ -L "$dest" && "$(readlink "$dest")" == "$src" ]]; then
    echo "==> $dest was a symlink into the repo; converting to a real copy."
    rm "$dest"
    cp "$src" "$dest"
    CHANGED+=("un-symlinked $dest (now a managed real file, baseline copied)")
    return
  fi

  if [[ -e "$dest" ]]; then
    echo "==> $dest already exists; leaving the machine's own copy untouched."
    SKIPPED+=("$dest (app-managed; baseline not copied)")
    return
  fi

  echo "==> Copying baseline $dest"
  cp "$src" "$dest"
  CHANGED+=("copied baseline $dest")
}

# Keep private autoMode.environment and Orca's generated hooks in
# ~/.claude/settings.json out of this public repo (see
# agents/claude/settings-filter.sh). Configure the filter before symlinking so
# git never sees the unfiltered file. The path must be absolute: git runs filters
# from the worktree root, and parallel checkout (Orca's worktree add) smudges
# settings.json before it has written the script there.
git -C "$DOTFILES_DIR" config --remove-section filter.claude-automode 2>/dev/null || true
git -C "$DOTFILES_DIR" config filter.claude-settings.clean "'$DOTFILES_DIR/agents/claude/settings-filter.sh' clean"
git -C "$DOTFILES_DIR" config filter.claude-settings.smudge "'$DOTFILES_DIR/agents/claude/settings-filter.sh' smudge"
git -C "$DOTFILES_DIR" config filter.claude-settings.required true
if [[ ! -s "$HOME/.claude/settings.private.json" ]]; then
  WARNINGS+=("Claude: restore ~/.claude/settings.private.json (auto mode environment; private, not in git), then run: git -C $DOTFILES_DIR checkout -- agents/claude/settings.json. Orca re-adds its hooks on launch.")
fi

# Shell + git
link_file ".zshenv" "$HOME/.zshenv"
link_file ".zshrc" "$HOME/.zshrc"
link_file ".gitconfig" "$HOME/.gitconfig"
link_file ".gitignore_global" "$HOME/.gitignore_global"

# Coding agents
link_file "agents/claude/settings.json" "$HOME/.claude/settings.json"
link_file "agents/claude/mcp.json" "$HOME/.claude/mcp.json"
link_file "agents/claude/CLAUDE.md" "$HOME/.claude/CLAUDE.md"
link_file "agents/codex/AGENTS.md" "$HOME/.codex/AGENTS.md"
# Codex rewrites config.toml constantly (project trust, generated MCP servers,
# app paths); track only a baseline and let Codex own the live file.
copy_if_absent "agents/codex/config.toml" "$HOME/.codex/config.toml"
link_file "agents/codex/AGENTS.md" "$HOME/.gemini/GEMINI.md"
link_file "agents/antigravity/mcp_config.json" "$HOME/.gemini/config/mcp_config.json"

# Editors
link_file "editors/cursor/settings.json" "$HOME/Library/Application Support/Cursor/User/settings.json"
link_file "editors/cursor/keybindings.json" "$HOME/Library/Application Support/Cursor/User/keybindings.json"
link_file "editors/cursor/mcp.json" "$HOME/.cursor/mcp.json"
link_file "editors/vscode/settings.json" "$HOME/Library/Application Support/Code/User/settings.json"
link_file "editors/vscode/keybindings.json" "$HOME/Library/Application Support/Code/User/keybindings.json"

# GitHub CLI (non-secret config only; auth/hosts.yml stay out of git)
link_file "config/gh/config.yml" "$HOME/.config/gh/config.yml"

# 5. Machine-local stubs (secrets + per-machine config live here, never in git)
if [[ ! -f "$HOME/.zshrc.local" ]]; then
  echo "==> Creating stub ~/.zshrc.local"
  cat > "$HOME/.zshrc.local" <<'STUB'
# Machine-local secrets and config — sourced by ~/.zshrc, NOT tracked in git.
# Expected keys:
#   export CURSOR_API_KEY="..."
#   export OBSIDIAN_API_KEY="..."   # used by the obsidian MCP server
# Plus any machine-specific aliases (e.g. gam).
STUB
  CHANGED+=("created stub ~/.zshrc.local")
fi
if [[ ! -f "$HOME/.gitconfig.local" ]]; then
  echo "==> Creating stub ~/.gitconfig.local"
  cat > "$HOME/.gitconfig.local" <<'STUB'
# Machine-local git config — included by ~/.gitconfig, NOT tracked in git.
# gh writes its credential helper blocks here (run: gh auth setup-git).
STUB
  CHANGED+=("created stub ~/.gitconfig.local")
fi

# 6. oh-my-zsh
if [[ ! -d "$HOME/.oh-my-zsh" ]]; then
  echo "==> Installing oh-my-zsh..."
  # KEEP_ZSHRC=yes stops the installer from backing up and replacing our
  # already-symlinked ~/.zshrc with its stock template.
  KEEP_ZSHRC=yes sh -c "$(curl -fsSL https://raw.github.com/ohmyzsh/ohmyzsh/master/tools/install.sh)" "" --unattended
  CHANGED+=("installed oh-my-zsh")
else
  echo "==> oh-my-zsh already installed."
fi

# 7. Homebrew packages
echo "==> Trusting third-party taps..."
brew trust --tap tidbyt/tidbyt >/dev/null 2>&1 || true
brew trust --tap stablyai/orca >/dev/null 2>&1 || true
# Orca is often installed from its DMG first; a plain cask install would then
# abort brew bundle on "App already exists", so adopt the existing app instead.
if [[ -d /Applications/Orca.app ]] && ! brew list --cask stablyai/orca/orca >/dev/null 2>&1; then
  echo "==> Adopting existing Orca.app into Homebrew..."
  brew install --cask --adopt stablyai/orca/orca \
    && CHANGED+=("adopted existing Orca.app into Homebrew") \
    || WARNINGS+=("Orca: 'brew install --cask --adopt stablyai/orca/orca' failed")
fi
echo "==> Running brew bundle..."
cd "$DOTFILES_DIR"
brew bundle
CHANGED+=("ran brew bundle (installs any new Brewfile entries)")

# Piumosso's worktrees share this server on 54320; 5432 is Opal's Docker
# Postgres. brew bundle above installs the formula, which creates the config,
# and keeps the service running; this only moves its port.
PG_CONF="$(brew --prefix)/var/postgresql@18/postgresql.conf"
if [[ ! -f "$PG_CONF" ]]; then
  WARNINGS+=("postgresql@18: $PG_CONF is missing, so its port wasn't set; run 'brew reinstall postgresql@18', then re-run install.sh")
elif ! grep -q '^port = 54320' "$PG_CONF"; then
  echo "==> Moving postgresql@18 to port 54320..."
  # The leading newline keeps the setting on its own line if the file lacks one.
  printf '\nport = 54320\n' >> "$PG_CONF"
  CHANGED+=("moved postgresql@18 to port 54320")
  brew services restart postgresql@18 \
    || WARNINGS+=("postgresql@18: restart failed; run 'brew services restart postgresql@18' to move it to port 54320")
else
  echo "==> postgresql@18 already on port 54320."
fi

# Report — but never act on — installed packages that are no longer in the
# Brewfile. Removal is deliberate and manual: `brew bundle cleanup --force`.
echo "==> Checking for packages not in the Brewfile (report only)..."
CLEANUP_OUT="$(brew bundle cleanup --file="$DOTFILES_DIR/Brewfile" 2>/dev/null || true)"
if [[ -n "$CLEANUP_OUT" ]]; then
  echo "$CLEANUP_OUT"
  WARNINGS+=("Packages installed but not in the Brewfile (see 'brew bundle cleanup' output above). Run 'brew bundle cleanup --force' to remove, or add them to the Brewfile.")
fi

# 8. nvm + Node
if [[ ! -d "$HOME/.nvm" ]]; then
  echo "==> Installing nvm..."
  curl -o- https://raw.githubusercontent.com/nvm-sh/nvm/v0.39.1/install.sh | bash
  CHANGED+=("installed nvm")
fi
export NVM_DIR="$HOME/.nvm"
[ -s "$NVM_DIR/nvm.sh" ] && \. "$NVM_DIR/nvm.sh"
if command -v nvm >/dev/null 2>&1; then
  echo "==> Installing latest Node via nvm..."
  nvm install node
  nvm alias default node
fi

# 9. Global npm CLIs (vercel only; railway + stripe come from steps 10 / brew)
if command -v npm >/dev/null 2>&1; then
  echo "==> Installing global npm CLIs..."
  npm install -g vercel
fi

# 10. Railway CLI (standalone installer — not npm, not brew)
if ! command -v railway >/dev/null 2>&1 && [[ ! -x "$HOME/.railway/bin/railway" ]]; then
  echo "==> Installing Railway CLI..."
  curl -fsSL https://railway.com/install.sh | sh && CHANGED+=("installed Railway CLI") \
    || WARNINGS+=("Railway CLI install failed; re-run: curl -fsSL https://railway.com/install.sh | sh")
else
  echo "==> Railway CLI already installed."
fi

# 11. Cursor extensions (brew bundle handles VS Code extensions, not Cursor's)
if command -v cursor >/dev/null 2>&1; then
  echo "==> Installing Cursor extensions..."
  for ext in anysphere.remote-containers anysphere.remote-ssh; do
    cursor --install-extension "$ext" >/dev/null 2>&1 \
      && echo "    $ext" \
      || WARNINGS+=("Failed to install Cursor extension: $ext")
  done
else
  WARNINGS+=("'cursor' CLI not on PATH; skipped Cursor extension install (Cursor > Shell Command: Install 'cursor' command)")
fi

# 12. Agent skills. The skills CLI rewrites the local lock in place, so the repo
# copy is only a fresh-machine baseline, not a mirror: seed it when there's no
# local lock and never overwrite one. Then let the CLI reconcile what's on disk.
copy_if_absent "agents/skill-lock.json" "$HOME/.agents/.skill-lock.json"
if command -v npx >/dev/null 2>&1; then
  echo "==> Restoring agent skills from lock file..."
  npx -y skills@latest update -g -y || WARNINGS+=("skills restore failed; re-run 'npx skills update -g -y'")
fi

# Factory skills hook
# Reuse Claude's hook so Claude, Codex, and Antigravity show the same user-visible warning.
if node --input-type=module - "$DOTFILES_DIR" <<'NODE'
import { readFileSync, writeFileSync, existsSync, mkdirSync } from 'node:fs';
import { homedir } from 'node:os';
const settings = JSON.parse(readFileSync(`${process.argv[2]}/agents/claude/settings.json`, 'utf8'));
const factory = settings.hooks.SessionStart.find(entry =>
  entry.hooks.some(hook => hook.command?.includes('/do-repo-setup/check-skills.ts')));
if (!factory) throw new Error('Factory skills hook missing from Claude settings');
const dir = `${homedir()}/.codex`;
const file = `${dir}/hooks.json`;
const config = existsSync(file) ? JSON.parse(readFileSync(file, 'utf8')) : {};
const before = JSON.stringify(config);
const entries = (config.hooks ??= {}).SessionStart ??= [];
const existing = entries.flatMap(entry => entry.hooks ?? [])
  .find(hook => hook.command === factory.hooks[0].command);
if (existing) existing.statusMessage = factory.hooks[0].statusMessage;
else entries.push(factory);
if (JSON.stringify(config) !== before) {
  mkdirSync(dir, { recursive: true });
  writeFileSync(file, JSON.stringify(config, null, 2) + '\n');
}

const agyDir = `${homedir()}/.gemini/config`;
const agyFile = `${agyDir}/hooks.json`;
const agyConfig = existsSync(agyFile) ? JSON.parse(readFileSync(agyFile, 'utf8')) : {};
const agyBefore = JSON.stringify(agyConfig);
const agyCommand = factory.hooks[0].command.replace(
  'jq -Rs "if length > 0 then {systemMessage: rtrimstr(\\"\\n\\")} else empty end"; fi;',
  'jq -Rs "if length > 0 then {injectSteps: [{systemMessage: {systemMessage: \\"\\", metadata: {user_markdown: rtrimstr(\\"\\n\\")}}}]} else {} end"; else printf "{}\\n"; fi;',
);
if (agyCommand === factory.hooks[0].command) {
  throw new Error('Factory skills hook command format changed; could not derive Antigravity hook');
}
agyConfig['factory-skills'] = {
  SessionStart: [
    {
      type: factory.hooks[0].type,
      command: agyCommand,
      timeout: factory.hooks[0].timeout,
    },
  ],
};
if (JSON.stringify(agyConfig) !== agyBefore) {
  mkdirSync(agyDir, { recursive: true });
  writeFileSync(agyFile, JSON.stringify(agyConfig, null, 2) + '\n');
}
NODE
then
  CHANGED+=("merged Factory skills SessionStart hook into ~/.codex/hooks.json and ~/.gemini/config/hooks.json")
  WARNINGS+=("Factory skills: in Codex, open /hooks and trust the new check-skills.ts hook (one-time per machine)")
else
  WARNINGS+=("Factory skills: hook merge failed; check ~/.codex/hooks.json and ~/.gemini/config/hooks.json and re-run install.sh")
fi
# End factory skills hook

# 13. Ponytail (github.com/DietrichGebert/ponytail), always-on in every agent.
# Ships as a plugin, not a bare skill: its lifecycle hooks inject the ruleset
# every session, which the skills CLI can't do. Claude Code is also declared in
# agents/claude/settings.json; the explicit install just makes it immediate.
echo "==> Installing Ponytail into coding agents..."
PONYTAIL_REPO="DietrichGebert/ponytail"
if command -v claude >/dev/null 2>&1; then
  claude plugin marketplace add "$PONYTAIL_REPO" >/dev/null 2>&1 || true
  claude plugin install ponytail@ponytail >/dev/null 2>&1 \
    || WARNINGS+=("Ponytail: 'claude plugin install ponytail@ponytail' failed")
fi
if command -v codex >/dev/null 2>&1; then
  codex plugin marketplace add "$PONYTAIL_REPO" >/dev/null 2>&1 || true
  codex plugin add ponytail@ponytail >/dev/null 2>&1 \
    || WARNINGS+=("Ponytail: 'codex plugin add ponytail@ponytail' failed")
  WARNINGS+=("Ponytail: in Codex, open /hooks and trust ponytail's hooks (one-time per machine)")
fi
if command -v copilot >/dev/null 2>&1; then
  copilot plugin marketplace add "$PONYTAIL_REPO" >/dev/null 2>&1 || true
  copilot plugin install ponytail@ponytail >/dev/null 2>&1 \
    || WARNINGS+=("Ponytail: 'copilot plugin install ponytail@ponytail' failed")
fi
if command -v opencode >/dev/null 2>&1; then
  opencode plugin @dietrichgebert/ponytail -g >/dev/null 2>&1 \
    || WARNINGS+=("Ponytail: 'opencode plugin @dietrichgebert/ponytail -g' failed")
fi
# Cursor hooks run node from a checkout, so keep one at a stable path. The
# installer merges into ~/.cursor/hooks.json and keeps other tools' hooks.
PONYTAIL_DIR="$HOME/.local/share/ponytail"
if [[ -d "$PONYTAIL_DIR/.git" ]]; then
  git -C "$PONYTAIL_DIR" pull -q --ff-only || WARNINGS+=("Ponytail: couldn't update $PONYTAIL_DIR")
else
  mkdir -p "$(dirname "$PONYTAIL_DIR")"
  git clone -q --depth 1 "https://github.com/$PONYTAIL_REPO.git" "$PONYTAIL_DIR"
fi
node "$PONYTAIL_DIR/scripts/cursor-hooks.js" install >/dev/null \
  && CHANGED+=("installed/updated Ponytail (Claude, Codex, Copilot, OpenCode, Cursor hooks)") \
  || WARNINGS+=("Ponytail: Cursor hooks install failed; run 'node $PONYTAIL_DIR/scripts/cursor-hooks.js install'")

# --- Summary -----------------------------------------------------------------
echo
echo "==================== install.sh summary ===================="
print_list() {
  # $1 = title, $2 = name of an array variable
  local title="$1" arr="$2"
  local -a items=("${(@P)arr}")
  (( ${#items[@]} )) || return 0
  echo "$title"
  local item
  for item in "${items[@]}"; do echo "  - $item"; done
}
print_list "Changed:"               CHANGED
print_list "Skipped (already set):" SKIPPED
print_list "Backed up:"             BACKED_UP
print_list "Needs attention:"       WARNINGS
(( ${#CHANGED[@]} + ${#BACKED_UP[@]} + ${#WARNINGS[@]} )) \
  || echo "Nothing to do — machine already matches the repo."
echo "==========================================================="

cat <<'EOF'

==> Automated setup done. Remaining manual steps:

  1. Set computer name (System Preferences > Sharing)
  2. Set up 1Password (mobile app camera/phone setup, Yubikey for MFA)
  3. Sign into iCloud
  4. Sign into Fastmail (App Password + profile install)
  5. Re-run `brew bundle` from this repo to install Mac App Store apps
     (needs iCloud sign-in first for `mas` to work)
  6. Set up the 1Password SSH Agent (1Password > Settings > Developer)
  7. Fill in ~/.zshrc.local (API keys) and run `gh auth login` + `gh auth setup-git`
  8. Work through macos-checklist.md (system settings + Spotlight)
  9. Set up Antigravity CLI (`agy` sign-in, Orca Agents, AI Provider Accounts, permission mode)

See README.md for details on each step.
EOF
