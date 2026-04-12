#!/usr/bin/env bash
#
# setup_terminal.sh - Replicate Anhat's zsh terminal setup on a fresh Mac or Linux box.
#
# What it installs:
#   - Homebrew (+ Linux prerequisites on Debian/Ubuntu/Fedora/RHEL/Arch)
#   - zsh (if missing) and sets it as the default login shell
#   - All the CLI tools: atuin, bat, eza, fzf, gh, git, git-delta, go, lazygit,
#     node, python, uv, wget, zoxide, ffmpeg, yt-dlp, tldr, awscli, gnupg, ...
#   - Oh My Zsh + Powerlevel10k
#   - Custom OMZ plugins: zsh-autosuggestions, zsh-syntax-highlighting,
#     zsh-completions, zsh-history-substring-search, zsh-autopair, fzf-tab,
#     forgit, auto-notify
#   - MesloLGS NF nerd font (required for Powerlevel10k)
#   - Dotfiles from ./dotfiles/: .zshrc, .zprofile, .zshenv, .p10k.zsh, .gitconfig
#
# Usage:
#   ./setup_terminal.sh                  # run full setup
#   ./setup_terminal.sh --dry-run        # show what would be done
#   ./setup_terminal.sh --skip-brew      # skip Homebrew + package install
#   ./setup_terminal.sh --skip-dotfiles  # skip copying dotfiles
#   ./setup_terminal.sh --skip-shell     # don't change default shell
#
# Safe to re-run: every step is idempotent.

set -euo pipefail

# ------------------------------------------------------------------------------
# Flags
# ------------------------------------------------------------------------------
DRY_RUN=false
SKIP_BREW=false
SKIP_DOTFILES=false
SKIP_SHELL=false

for arg in "$@"; do
    case "$arg" in
        --dry-run)       DRY_RUN=true ;;
        --skip-brew)     SKIP_BREW=true ;;
        --skip-dotfiles) SKIP_DOTFILES=true ;;
        --skip-shell)    SKIP_SHELL=true ;;
        -h|--help)
            sed -n '3,30p' "$0"
            exit 0
            ;;
        *)
            echo "Unknown option: $arg" >&2
            exit 1
            ;;
    esac
done

# ------------------------------------------------------------------------------
# Pretty logging
# ------------------------------------------------------------------------------
if [[ -t 1 ]]; then
    BOLD=$(tput bold || true)
    RED=$(tput setaf 1 || true)
    GREEN=$(tput setaf 2 || true)
    YELLOW=$(tput setaf 3 || true)
    BLUE=$(tput setaf 4 || true)
    CYAN=$(tput setaf 6 || true)
    RESET=$(tput sgr0 || true)
else
    BOLD=""; RED=""; GREEN=""; YELLOW=""; BLUE=""; CYAN=""; RESET=""
fi

info()    { echo "${BLUE}${BOLD}==>${RESET}${BOLD} $*${RESET}"; }
ok()      { echo "${GREEN}  ✓ $*${RESET}"; }
warn()    { echo "${YELLOW}  ! $*${RESET}"; }
err()     { echo "${RED}  ✗ $*${RESET}" >&2; }
step()    { echo; echo "${CYAN}${BOLD}==> $*${RESET}"; }

run() {
    if $DRY_RUN; then
        echo "  ${YELLOW}[dry-run]${RESET} $*"
    else
        eval "$@"
    fi
}

# ------------------------------------------------------------------------------
# Paths
# ------------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DOTFILES_DIR="$SCRIPT_DIR/dotfiles"
BACKUP_DIR="$HOME/.dotfiles-backup/$(date +%Y%m%d_%H%M%S)"

# ------------------------------------------------------------------------------
# OS / distro detection
# ------------------------------------------------------------------------------
detect_os() {
    case "$(uname -s)" in
        Darwin) OS="macos" ;;
        Linux)  OS="linux" ;;
        *)      err "Unsupported OS: $(uname -s)"; exit 1 ;;
    esac

    DISTRO=""
    PKG_MGR=""
    if [[ "$OS" == "linux" ]]; then
        if [[ -f /etc/os-release ]]; then
            # shellcheck disable=SC1091
            . /etc/os-release
            DISTRO="${ID:-unknown}"
        fi
        if   command -v apt-get >/dev/null 2>&1; then PKG_MGR="apt"
        elif command -v dnf     >/dev/null 2>&1; then PKG_MGR="dnf"
        elif command -v yum     >/dev/null 2>&1; then PKG_MGR="yum"
        elif command -v pacman  >/dev/null 2>&1; then PKG_MGR="pacman"
        fi
    fi
}

# ------------------------------------------------------------------------------
# Packages to install
# ------------------------------------------------------------------------------
# Cross-platform Homebrew formulas (run `brew leaves` on the source machine).
BREW_FORMULAS=(
    atuin
    awscli
    bat
    cloud-sql-proxy
    cmake
    eza
    ffmpeg
    fzf
    gcc
    gh
    git
    git-delta
    gnupg
    go
    lazygit
    node
    postgresql@14
    postgresql@18
    python@3.10
    tldr
    unixodbc
    uv
    wget
    yt-dlp
    zoxide
)

# macOS-only formulas (not available / not useful on Linux).
BREW_FORMULAS_MACOS_ONLY=(
    libomp
    mole
    terminal-notifier
)

# macOS-only casks (GUI apps + fonts).
BREW_CASKS_MACOS=(
    font-meslo-lg-nerd-font
    gcloud-cli
    ngrok
    # basictex   # huge LaTeX install, uncomment if you need it
    # claude-code
)

# Oh My Zsh custom plugins: "dir-name|git-url"
OMZ_CUSTOM_PLUGINS=(
    "zsh-autosuggestions|https://github.com/zsh-users/zsh-autosuggestions"
    "zsh-syntax-highlighting|https://github.com/zsh-users/zsh-syntax-highlighting"
    "zsh-completions|https://github.com/zsh-users/zsh-completions"
    "zsh-history-substring-search|https://github.com/zsh-users/zsh-history-substring-search"
    "zsh-autopair|https://github.com/hlissner/zsh-autopair"
    "fzf-tab|https://github.com/Aloxaf/fzf-tab"
    "forgit|https://github.com/wfxr/forgit"
    "auto-notify|https://github.com/MichaelAquilina/zsh-auto-notify"
)

# ------------------------------------------------------------------------------
# Linux prerequisites (needed to install Homebrew on Linux)
# ------------------------------------------------------------------------------
install_linux_prereqs() {
    [[ "$OS" != "linux" ]] && return 0
    step "Installing Linux prerequisites"
    case "$PKG_MGR" in
        apt)
            run "sudo apt-get update"
            run "sudo apt-get install -y build-essential procps curl file git zsh"
            ;;
        dnf|yum)
            run "sudo $PKG_MGR groupinstall -y 'Development Tools'"
            run "sudo $PKG_MGR install -y procps-ng curl file git zsh"
            ;;
        pacman)
            run "sudo pacman -Sy --needed --noconfirm base-devel procps-ng curl file git zsh"
            ;;
        *)
            warn "Unknown package manager - please ensure git, curl, zsh and build tools are installed"
            ;;
    esac
    ok "Linux prerequisites ready"
}

# ------------------------------------------------------------------------------
# Homebrew
# ------------------------------------------------------------------------------
install_homebrew() {
    step "Installing Homebrew"
    if command -v brew >/dev/null 2>&1; then
        ok "Homebrew already installed ($(brew --version | head -n1))"
    else
        run '/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"'
        ok "Homebrew installed"
    fi

    # Wire brew into the current shell so the rest of the script can use it.
    if ! $DRY_RUN; then
        if   [[ -x /opt/homebrew/bin/brew ]]; then eval "$(/opt/homebrew/bin/brew shellenv)"
        elif [[ -x /usr/local/bin/brew ]];   then eval "$(/usr/local/bin/brew shellenv)"
        elif [[ -x /home/linuxbrew/.linuxbrew/bin/brew ]]; then
            eval "$(/home/linuxbrew/.linuxbrew/bin/brew shellenv)"
        fi
    fi
}

install_brew_packages() {
    step "Installing Homebrew formulas"
    local formulas=("${BREW_FORMULAS[@]}")
    if [[ "$OS" == "macos" ]]; then
        formulas+=("${BREW_FORMULAS_MACOS_ONLY[@]}")
    fi

    # Already-installed formulas (batch query is much faster than one-per-check).
    local installed=""
    if ! $DRY_RUN && command -v brew >/dev/null 2>&1; then
        installed=$(brew list --formula 2>/dev/null || true)
    fi

    for pkg in "${formulas[@]}"; do
        if ! $DRY_RUN && grep -qx "${pkg%@*}" <<<"$installed"; then
            ok "$pkg already installed"
        elif ! $DRY_RUN && grep -qx "$pkg" <<<"$installed"; then
            ok "$pkg already installed"
        else
            info "brew install $pkg"
            run "brew install $pkg || true"
        fi
    done

    if [[ "$OS" == "macos" ]]; then
        step "Installing Homebrew casks (macOS)"
        local casks_installed=""
        if ! $DRY_RUN; then
            casks_installed=$(brew list --cask 2>/dev/null || true)
        fi
        for cask in "${BREW_CASKS_MACOS[@]}"; do
            if ! $DRY_RUN && grep -qx "$cask" <<<"$casks_installed"; then
                ok "$cask already installed"
            else
                info "brew install --cask $cask"
                run "brew install --cask $cask || true"
            fi
        done
    fi
}

# ------------------------------------------------------------------------------
# Fonts (MesloLGS NF - required for Powerlevel10k)
# ------------------------------------------------------------------------------
install_fonts() {
    step "Installing MesloLGS NF nerd font"

    if [[ "$OS" == "macos" ]]; then
        # Covered by the font-meslo-lg-nerd-font cask above.
        ok "Font installed via Homebrew cask (font-meslo-lg-nerd-font)"
        return 0
    fi

    local font_dir="$HOME/.local/share/fonts"
    run "mkdir -p '$font_dir'"
    local base="https://github.com/romkatv/powerlevel10k-media/raw/master"
    local files=(
        "MesloLGS%20NF%20Regular.ttf"
        "MesloLGS%20NF%20Bold.ttf"
        "MesloLGS%20NF%20Italic.ttf"
        "MesloLGS%20NF%20Bold%20Italic.ttf"
    )
    for f in "${files[@]}"; do
        local fname="${f//%20/ }"
        if [[ -f "$font_dir/$fname" ]]; then
            ok "$fname already installed"
        else
            info "Downloading $fname"
            run "curl -fsSL '$base/$f' -o '$font_dir/$fname'"
        fi
    done
    if command -v fc-cache >/dev/null 2>&1; then
        run "fc-cache -f '$font_dir' >/dev/null 2>&1 || true"
    fi
    ok "Nerd font ready"
}

# ------------------------------------------------------------------------------
# Oh My Zsh + Powerlevel10k + custom plugins
# ------------------------------------------------------------------------------
install_oh_my_zsh() {
    step "Installing Oh My Zsh"
    if [[ -d "$HOME/.oh-my-zsh" ]]; then
        ok "Oh My Zsh already installed"
    else
        # RUNZSH=no keeps the installer from dropping us into zsh.
        # KEEP_ZSHRC=yes prevents it from overwriting an existing .zshrc.
        run 'RUNZSH=no KEEP_ZSHRC=yes sh -c "$(curl -fsSL https://raw.githubusercontent.com/ohmyzsh/ohmyzsh/master/tools/install.sh)"'
        ok "Oh My Zsh installed"
    fi
}

install_powerlevel10k() {
    step "Installing Powerlevel10k"
    local p10k_dir="$HOME/.oh-my-zsh/custom/themes/powerlevel10k"
    if [[ -d "$p10k_dir" ]]; then
        ok "Powerlevel10k already installed"
    else
        run "git clone --depth=1 https://github.com/romkatv/powerlevel10k.git '$p10k_dir'"
        ok "Powerlevel10k installed"
    fi
}

install_custom_plugins() {
    step "Installing custom Oh My Zsh plugins"
    local custom_plugins_dir="$HOME/.oh-my-zsh/custom/plugins"
    run "mkdir -p '$custom_plugins_dir'"

    for entry in "${OMZ_CUSTOM_PLUGINS[@]}"; do
        local name="${entry%%|*}"
        local url="${entry##*|}"
        local dest="$custom_plugins_dir/$name"
        if [[ -d "$dest" ]]; then
            ok "$name already installed"
        else
            info "Cloning $name"
            run "git clone --depth=1 '$url' '$dest'"
        fi
    done
}

# ------------------------------------------------------------------------------
# Dotfiles
# ------------------------------------------------------------------------------
backup_file() {
    local file="$1"
    if [[ -e "$file" && ! -L "$file" ]]; then
        run "mkdir -p '$BACKUP_DIR'"
        info "Backing up existing $file -> $BACKUP_DIR/"
        run "cp -a '$file' '$BACKUP_DIR/'"
    fi
}

copy_dotfile() {
    local src="$1"
    local dest="$2"
    if [[ ! -f "$src" ]]; then
        warn "Source dotfile missing: $src - skipping"
        return 0
    fi
    backup_file "$dest"
    run "install -m 0644 '$src' '$dest'"
    ok "Installed $(basename "$dest")"
}

install_dotfiles() {
    step "Installing dotfiles from $DOTFILES_DIR"
    if [[ ! -d "$DOTFILES_DIR" ]]; then
        err "dotfiles/ directory not found at $DOTFILES_DIR"
        exit 1
    fi

    copy_dotfile "$DOTFILES_DIR/zshrc"    "$HOME/.zshrc"
    copy_dotfile "$DOTFILES_DIR/zprofile" "$HOME/.zprofile"
    copy_dotfile "$DOTFILES_DIR/zshenv"   "$HOME/.zshenv"
    copy_dotfile "$DOTFILES_DIR/p10k.zsh" "$HOME/.p10k.zsh"

    # Git config: capture any existing user.name/user.email first, then
    # install the template and re-apply them so we never wipe identity.
    if [[ -f "$DOTFILES_DIR/gitconfig" ]]; then
        local existing_name="" existing_email=""
        if ! $DRY_RUN; then
            existing_name="$(git config --global user.name  2>/dev/null || true)"
            existing_email="$(git config --global user.email 2>/dev/null || true)"
        fi
        copy_dotfile "$DOTFILES_DIR/gitconfig" "$HOME/.gitconfig"
        if ! $DRY_RUN; then
            [[ -n "$existing_name"  ]] && git config --global user.name  "$existing_name"
            [[ -n "$existing_email" ]] && git config --global user.email "$existing_email"
        fi
    fi
}

configure_git_user() {
    step "Configuring git user identity"
    local current_name current_email
    current_name="$(git config --global user.name  || true)"
    current_email="$(git config --global user.email || true)"

    if [[ -n "$current_name" && -n "$current_email" ]]; then
        ok "git user already set: $current_name <$current_email>"
        return 0
    fi

    if $DRY_RUN; then
        warn "[dry-run] would prompt for git user.name and user.email"
        return 0
    fi

    local name email
    read -rp "  Git user.name  : " name
    read -rp "  Git user.email : " email
    [[ -n "$name"  ]] && git config --global user.name  "$name"
    [[ -n "$email" ]] && git config --global user.email "$email"
    ok "git identity configured"
}

# ------------------------------------------------------------------------------
# Default shell
# ------------------------------------------------------------------------------
set_default_shell() {
    step "Setting zsh as default shell"
    local zsh_path
    zsh_path="$(command -v zsh || true)"
    if [[ -z "$zsh_path" ]]; then
        err "zsh not found on PATH - cannot set as default shell"
        return 1
    fi

    if [[ "${SHELL:-}" == "$zsh_path" ]]; then
        ok "zsh is already the default shell ($zsh_path)"
        return 0
    fi

    # Make sure the zsh binary is listed in /etc/shells.
    if ! grep -qx "$zsh_path" /etc/shells 2>/dev/null; then
        info "Adding $zsh_path to /etc/shells"
        run "echo '$zsh_path' | sudo tee -a /etc/shells >/dev/null"
    fi

    info "Running: chsh -s $zsh_path"
    run "chsh -s '$zsh_path' || true"
    ok "Default shell set to $zsh_path (takes effect on next login)"
}

# ------------------------------------------------------------------------------
# Main
# ------------------------------------------------------------------------------
main() {
    detect_os

    echo "${BOLD}Terminal setup${RESET}"
    echo "  OS        : $OS${DISTRO:+ ($DISTRO)}"
    echo "  Pkg mgr   : ${PKG_MGR:-n/a (macOS)}"
    echo "  Dotfiles  : $DOTFILES_DIR"
    echo "  Dry run   : $DRY_RUN"
    echo

    if ! $SKIP_BREW; then
        install_linux_prereqs
        install_homebrew
        install_brew_packages
        install_fonts
    else
        warn "Skipping brew + package install (--skip-brew)"
    fi

    install_oh_my_zsh
    install_powerlevel10k
    install_custom_plugins

    if ! $SKIP_DOTFILES; then
        install_dotfiles
        configure_git_user
    else
        warn "Skipping dotfiles install (--skip-dotfiles)"
    fi

    if ! $SKIP_SHELL; then
        set_default_shell
    else
        warn "Skipping default shell change (--skip-shell)"
    fi

    echo
    info "${GREEN}Setup complete!${RESET}"
    echo
    echo "Next steps:"
    echo "  1. Open a new terminal window (or run 'exec zsh')."
    if [[ "$OS" == "macos" ]]; then
        echo "  2. Set your terminal font to 'MesloLGS NF' (iTerm2 → Preferences → Profiles → Text → Font)."
    else
        echo "  2. Set your terminal font to 'MesloLGS NF'."
    fi
    echo "  3. If the prompt looks broken, run: p10k configure"
    echo "  4. Run 'atuin register' (or 'atuin login') if you want history sync."
    if [[ -d "$BACKUP_DIR" ]]; then
        echo
        echo "  Original dotfiles backed up to: $BACKUP_DIR"
    fi
}

main "$@"
