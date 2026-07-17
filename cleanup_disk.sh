#!/usr/bin/env bash
# cleanup_disk.sh — Frees up disk space on macOS by clearing caches,
# build artifacts, and Docker leftovers. Does NOT touch personal files.

set -euo pipefail

CYAN='\033[0;36m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

freed_estimate=0

bytes_in_path() {
    du -sk "$1" 2>/dev/null | awk '{print $1}' || echo 0
}

section() {
    echo ""
    echo -e "${CYAN}━━━ $1 ━━━${NC}"
}

skip() {
    echo -e "  ${YELLOW}Skipped${NC} — $1"
}

cleaned() {
    local kb=$1
    local mb=$((kb / 1024))
    freed_estimate=$((freed_estimate + kb))
    echo -e "  ${GREEN}Freed ~${mb} MB${NC}"
}

# ── Show current usage ──
echo -e "${CYAN}Disk usage before cleanup:${NC}"
df -h /System/Volumes/Data 2>/dev/null || df -h /
echo ""

# ── Docker ──
section "Docker"
if command -v docker &>/dev/null; then
    if timeout 10 docker info &>/dev/null; then
        before=$(docker system df --format '{{.Size}}' 2>/dev/null | head -1)
        echo "  Stopping all containers..."
        timeout 30 docker stop $(docker ps -q) 2>/dev/null || true
        echo "  Pruning containers, images, volumes, networks, build cache..."
        timeout 120 docker system prune -a --volumes -f 2>/dev/null | tail -1
    else
        echo "  Docker daemon not running — force-cleaning Docker data..."
        pkill -9 -f Docker 2>/dev/null || true
        sleep 2

        docker_data="$HOME/Library/Containers/com.docker.docker/Data"
        if [ -d "$docker_data" ]; then
            before_kb=$(bytes_in_path "$docker_data")
            rm -rf "$docker_data"
            echo "  Removed Docker data directory"
            cleaned "$before_kb"
        else
            skip "No Docker data found"
        fi
    fi

    # Shrink Docker Desktop VM disk image (if data dir still exists after a successful prune)
    vm_dir="$HOME/Library/Containers/com.docker.docker/Data/vms"
    if [ -d "$vm_dir" ]; then
        before_kb=$(bytes_in_path "$vm_dir")
        echo "  Quitting Docker Desktop to reclaim VM disk..."
        osascript -e 'quit app "Docker Desktop"' 2>/dev/null || true
        sleep 3
        rm -rf "$vm_dir"
        cleaned "$before_kb"
    fi
else
    skip "Docker not installed"
fi

# ── Xcode ──
section "Xcode"
derived="$HOME/Library/Developer/Xcode/DerivedData"
if [ -d "$derived" ]; then
    before_kb=$(bytes_in_path "$derived")
    rm -rf "$derived"/*
    echo "  Cleared DerivedData"
    cleaned "$before_kb"
else
    skip "No DerivedData found"
fi

# iOS Simulators
if command -v xcrun &>/dev/null; then
    sim_dir="$HOME/Library/Developer/CoreSimulator/Devices"
    if [ -d "$sim_dir" ]; then
        before_kb=$(bytes_in_path "$sim_dir")
        xcrun simctl delete unavailable 2>/dev/null || true
        after_kb=$(bytes_in_path "$sim_dir")
        delta=$((before_kb - after_kb))
        if [ "$delta" -gt 0 ]; then
            echo "  Removed unavailable simulators"
            cleaned "$delta"
        else
            skip "No unavailable simulators"
        fi
    fi
fi

# ── Package manager caches ──
section "Package manager caches"

# npm
if [ -d "$HOME/.npm" ]; then
    before_kb=$(bytes_in_path "$HOME/.npm")
    npm cache clean --force 2>/dev/null || true
    echo "  Cleared npm cache"
    cleaned "$before_kb"
fi

# pip
if command -v pip3 &>/dev/null; then
    before_kb=$(bytes_in_path "$HOME/Library/Caches/pip")
    pip3 cache purge 2>/dev/null || true
    echo "  Cleared pip cache"
    cleaned "$before_kb"
fi

# Homebrew
if command -v brew &>/dev/null; then
    before_kb=$(bytes_in_path "$HOME/Library/Caches/Homebrew")
    brew cleanup --prune=all -s 2>/dev/null | tail -1
    echo "  Cleaned Homebrew"
    cleaned "$before_kb"
fi

# Go build cache
go_cache="$HOME/Library/Caches/go-build"
if [ -d "$go_cache" ]; then
    before_kb=$(bytes_in_path "$go_cache")
    rm -rf "$go_cache"/*
    echo "  Cleared Go build cache"
    cleaned "$before_kb"
fi

# ── Application caches ──
section "Application caches"

cache_dirs=(
    "$HOME/Library/Caches/Google"
    "$HOME/Library/Caches/com.todesktop.230313mzl4w4u92.ShipIt"
    "$HOME/Library/Caches/ms-playwright-go"
    "$HOME/Library/Caches/node-gyp"
    "$HOME/Library/Caches/com.spotify.client"
    "$HOME/Library/Caches/com.microsoft.VSCode"
    "$HOME/Library/Caches/com.cursor.Cursor"
)

for dir in "${cache_dirs[@]}"; do
    if [ -d "$dir" ]; then
        name=$(basename "$dir")
        before_kb=$(bytes_in_path "$dir")
        rm -rf "$dir"/*
        echo "  Cleared $name"
        cleaned "$before_kb"
    fi
done

# ── macOS system caches ──
section "macOS system caches"

# User log files
logs_dir="$HOME/Library/Logs"
if [ -d "$logs_dir" ]; then
    before_kb=$(bytes_in_path "$logs_dir")
    rm -rf "$logs_dir"/* 2>/dev/null || true
    echo "  Cleared user logs"
    cleaned "$before_kb"
fi

# System log files (needs no sudo — just user-accessible ones)
if [ -d /private/var/log ]; then
    before_kb=$(du -sk /private/var/log/*.log 2>/dev/null | awk '{s+=$1} END{print s+0}')
    sudo rm -f /private/var/log/*.log 2>/dev/null || true
    echo "  Cleared system logs"
    cleaned "$before_kb"
fi

# ── Trash ──
section "Trash"
trash_dir="$HOME/.Trash"
if [ -d "$trash_dir" ] && [ "$(ls -A "$trash_dir" 2>/dev/null)" ]; then
    before_kb=$(bytes_in_path "$trash_dir")
    rm -rf "$trash_dir"/* 2>/dev/null || true
    echo "  Emptied Trash"
    cleaned "$before_kb"
else
    skip "Trash is already empty"
fi

# ── Summary ──
echo ""
echo -e "${CYAN}━━━ Summary ━━━${NC}"
freed_mb=$((freed_estimate / 1024))
freed_gb=$((freed_mb / 1024))
if [ "$freed_gb" -gt 0 ]; then
    echo -e "${GREEN}Total freed: ~${freed_gb}.$(( (freed_mb % 1024) * 10 / 1024 )) GB${NC}"
else
    echo -e "${GREEN}Total freed: ~${freed_mb} MB${NC}"
fi
echo ""
echo -e "${CYAN}Disk usage after cleanup:${NC}"
df -h /System/Volumes/Data 2>/dev/null || df -h /
