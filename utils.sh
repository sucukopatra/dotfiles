#!/bin/bash

prompt_yn() {
  local msg="$1" default="${2:-y}"
  if [[ "${YES_ALL:-0}" == "1" ]]; then
    echo "$msg [auto: $default]"
    [[ "$default" == "y" ]]
    return
  fi
  local indicator
  [[ "$default" == "y" ]] && indicator="[Y/n]" || indicator="[y/N]"
  read -r -p "$msg $indicator: " ans
  ans="${ans:-$default}"
  [[ "$ans" =~ ^[Yy] ]]
}

enable_services() {
    local service

    for service; do
        sudo systemctl enable --now "$service" \
            || echo "WARNING: could not start $service; continuing without it." >&2
    done
}

enable_user_services() {
    local service

    for service; do
        systemctl --user enable --now "$service" \
            || echo "WARNING: could not start $service; continuing without it." >&2
    done
}

is_installed() { pacman -Qi "$1" &>/dev/null
}

is_group_installed() {
  pacman -Qg "$1" &>/dev/null
}

system_upgrade() {
  local -a args=(-Syu)
  [[ "${YES_ALL:-0}" == "1" ]] && args+=(--noconfirm)
  sudo pacman "${args[@]}"
}

install_packages() {
  local packages=("$@")
  local to_install=()

  for pkg in "${packages[@]}"; do
    if ! is_installed "$pkg" && ! is_group_installed "$pkg"; then
      to_install+=("$pkg")
    fi
  done

  if [ ${#to_install[@]} -ne 0 ]; then
    echo "installing: ${to_install[*]}"
    if ! yay -S --needed --noconfirm "${to_install[@]}"; then
      echo "WARNING: group install failed; trying each package alone." >&2
      for pkg in "${to_install[@]}"; do
        yay -S --needed --noconfirm "$pkg" \
          || echo "WARNING: could not install $pkg; continuing without it." >&2
      done
    fi
  fi
}

install_yay() {
  if ! is_installed "yay"; then
    local tmpdir
    tmpdir="$(mktemp -d)"

    sudo pacman -S --needed --noconfirm base-devel git
    git clone https://aur.archlinux.org/yay.git "$tmpdir/yay"
    (
      cd "$tmpdir/yay"
      makepkg -si --noconfirm
    )
    rm -rf "$tmpdir"
  fi
}

write_rule() {
  local path="$1" content="$2"
  if [[ -f "$path" ]] && [[ "$(cat "$path")" == "$content" ]]; then
    echo "  unchanged: $path"
  else
    printf '%s\n' "$content" | sudo tee "$path" >/dev/null
    echo "  written:   $path"
  fi
}

# Detect Intel/NVIDIA display controllers by PCI vendor and write stable udev
# symlinks (/dev/dri/intel-igpu, /dev/dri/nvidia-dgpu) pinned to PCI addresses
# so they survive card0/card1 renumbering between boots.
setup_gpu_udev() {
  local intel_bdf nvidia_bdf intel_pci nvidia_pci
  intel_bdf="$(lspci -d ::03xx | grep -i 'intel' | head -1 | cut -f1 -d' ' || true)"
  nvidia_bdf="$(lspci -d ::03xx | grep -i 'nvidia' | head -1 | cut -f1 -d' ' || true)"

  if [[ -z "$intel_bdf" || -z "$nvidia_bdf" ]]; then
    echo "  WARNING: could not detect both Intel and NVIDIA display controllers; skipping." >&2
    return 0
  fi

  intel_pci="0000:$intel_bdf"
  nvidia_pci="0000:$nvidia_bdf"
  echo "  iGPU $intel_pci -> /dev/dri/intel-igpu"
  echo "  dGPU $nvidia_pci -> /dev/dri/nvidia-dgpu"

  write_rule /etc/udev/rules.d/intel-igpu-dev-path.rules \
    "KERNEL==\"card*\", KERNELS==\"$intel_pci\", SUBSYSTEM==\"drm\", SUBSYSTEMS==\"pci\", SYMLINK+=\"dri/intel-igpu\""
  write_rule /etc/udev/rules.d/nvidia-dgpu-dev-path.rules \
    "KERNEL==\"card*\", KERNELS==\"$nvidia_pci\", SUBSYSTEM==\"drm\", SUBSYSTEMS==\"pci\", SYMLINK+=\"dri/nvidia-dgpu\""

  sudo udevadm control --reload
  sudo udevadm trigger --subsystem-match=drm
}

# Microsoft's Visual Studio Tools for Unity debug adapter, used by nvim-dap to
# attach to a running Unity Editor. Not on Mason, so it is pulled straight from
# the marketplace. It also ships the Microsoft.Unity.Analyzers.dll that
# assets/unity/Directory.Build.props feeds to Roslyn. `dir` must match VSTUC_DIR
# in stow/nvim/.config/nvim/lua/plugins/dap.lua and the path in that props
# file; change all three together.
install_vstuc() {
  local dir=~/.local/share/vstuc
  local dll
  mkdir -p "$dir"
  dll="$(find "$dir" -type f -name UnityDebugAdapter.dll -print -quit 2>/dev/null)"
  if [[ -n "$dll" ]]; then
    echo "  unchanged: $dll"
    return 0
  fi

  # ~8 MB from the VS Marketplace, which can be slow: show a progress bar so it
  # doesn't look hung, and abort only if the transfer actually stalls (under
  # 1 KB/s for 30 s) rather than capping the total time.
  local tmp
  tmp="$(mktemp -d)"
  echo "  downloading vstuc (~8 MB) from the VS Marketplace..."
  if ! curl -fL --progress-bar --compressed \
    --connect-timeout 20 --speed-limit 1024 --speed-time 30 \
    -o "$tmp/vstuc.vsix" \
    "https://marketplace.visualstudio.com/_apis/public/gallery/publishers/visualstudiotoolsforunity/vsextensions/vstuc/latest/vspackage"; then
    echo "  WARNING: vstuc download failed; Unity attach will be unavailable." >&2
    rm -rf "$tmp"
    return 0
  fi

  unzip -qo "$tmp/vstuc.vsix" -d "$dir" || true
  rm -rf "$tmp"

  dll="$(find "$dir" -type f -name UnityDebugAdapter.dll -print -quit 2>/dev/null)"
  if [[ -n "$dll" ]]; then
    echo "  installed:  $dll"
  else
    echo "  WARNING: vstuc extracted but UnityDebugAdapter.dll not found." >&2
  fi
}

# Set Unity's External Script Editor (a global EditorPref, so once per machine)
# to the Neovim shim in stow/nvim/.config/nvim/bin/unity-code. Unity's Visual
# Studio package takes it for VS Code and generates .sln/.csproj for Roslyn.
#
# Unity rewrites this file wholesale when it exits, so any edit made while the
# Editor is running would be silently discarded. Refuse in that case.
configure_unity_prefs() {
  # EditorPrefs live under the XDG *data* dir, not ~/.config/unity3d (which
  # holds Hub state and PlayerPrefs).
  local prefs="$HOME/.local/share/unity3d/prefs"

  if pgrep -x "Unity(\.bin)?|unityhub-unity-" >/dev/null 2>&1; then
    echo "  WARNING: Unity Editor is running. Quit it and re-run, or Unity will" >&2
    echo "           overwrite these settings on exit. Skipping." >&2
    return 0
  fi

  mkdir -p "$(dirname "$prefs")"
  UNITY_PREFS="$prefs" python3 - <<'PY'
import base64, os, sys, xml.etree.ElementTree as ET

prefs = os.environ["UNITY_PREFS"]
key = "kScriptsDefaultApp"

payload = os.path.expanduser("~/.config/nvim/bin/unity-code")
encoded = base64.b64encode(payload.encode("utf-8")).decode("ascii")

if os.path.exists(prefs) and os.path.getsize(prefs) > 0:
    try:
        tree = ET.parse(prefs)
    except ET.ParseError as err:
        print(f"  WARNING: {prefs} is malformed ({err}); skipping.", file=sys.stderr)
        raise SystemExit(0)
    root = tree.getroot()
else:
    root = ET.Element("unity_prefs", {"version_major": "1", "version_minor": "1"})
    tree = ET.ElementTree(root)

node = next((p for p in root.findall("pref") if p.get("name") == key), None)
if node is None:
    node = ET.SubElement(root, "pref", {"name": key, "type": "string"})
    action = "written"
elif node.text == encoded:
    print(f"  unchanged: {key}")
    raise SystemExit(0)
else:
    action = "updated"

node.set("type", "string")
node.text = encoded
tree.write(prefs, encoding="utf-8", xml_declaration=False)
print(f"  {action}:   {key} in {prefs}")
PY
}

# Point unity-cli at ~/dev/personal/unity/editor so a hand-installed Editor lands there
# rather than in Unity's ~/Unity/Hub/Editor default. Must be set before any
# `unity install`, which is left manual.
set_unity_install_path() {
  if ! command -v unity >/dev/null 2>&1; then
    echo "  WARNING: unity-cli not installed (unity-cli-bin); skipping." >&2
    return 0
  fi

  if unity install-path --set ~/dev/personal/unity/editor --no-banner >/dev/null 2>&1; then
    echo "  install path: ~/dev/personal/unity/editor"
  else
    echo "  WARNING: could not set Unity install path." >&2
  fi
}

# Everything a machine needs to edit Unity C# in Neovim, beyond the packages in
# GAME_DEV: the debug adapter, the Unity-aware analyzers, and the External
# Script Editor setting. The Editor itself is installed by hand. Nothing is
# needed per project: every Unity template includes com.unity.ide.visualstudio,
# which generates the .sln/.csproj.
setup_unity_dev() {
  local repo_dir="$1"

  mkdir -p ~/dev/personal/unity/{editor,projects}
  echo "  vstuc debug adapter:"
  install_vstuc
  # The generated .csproj files are SDK-style, so MSBuild picks this up from any
  # parent directory and hands the analyzers to Roslyn for every project here.
  cp "$repo_dir/assets/unity/Directory.Build.props" ~/dev/personal/unity/
  echo "  Unity Roslyn analyzers: ~/dev/personal/unity/Directory.Build.props"
  echo "  Unity Editor install path:"
  set_unity_install_path
  echo "  External Script Editor:"
  configure_unity_prefs

  cat <<'EOF'
  Manual steps:
    1. Install a Unity Editor (install path is already set):
         unity auth login && unity license activate --personal
         unity install <version>
EOF
}

setup_cs50() {
  install_packages "libcs50"

  local tool
  for tool in check50 style50 submit50; do
    if pipx list --short 2>/dev/null | grep -q "^$tool "; then
      echo "  unchanged: $tool"
    elif pipx install "$tool" >/dev/null; then
      echo "  installed: $tool"
    else
      echo "  WARNING: pipx install $tool failed." >&2
    fi
  done

  cat <<'EOF'
  Manual steps:
    1. Authorize your GitHub account for submissions once, in a browser.
    2. The first `submit50` run then does the GitHub login interactively;
       there is nothing to configure ahead of time.
  Usage:
    Build with `make50 <program>` (alias in ~/.zshrc), or compile by hand:
      clang foo.c -lcs50 -o foo
    After a python minor upgrade, run `pipx reinstall-all`.
EOF
}

setup_pimsync() {
  local creds=~/.local/share/pimsync/credentials url user pass code

  mkdir -p ~/.local/share/calendars "${creds%/*}"
  if [[ -s "$creds" ]]; then
    echo "  unchanged: $creds"
  elif [[ "${YES_ALL:-0}" == "1" ]]; then
    echo "  WARNING: no saved Radicale login; re-run without --yes to set up calendar sync." >&2
    return 0
  else
    read -r -p "  Radicale URL: " url
    read -r -p "  Radicale username: " user
    read -r -s -p "  Radicale password: " pass
    echo
    if [[ -z "$url" || -z "$user" || -z "$pass" ]]; then
      echo "  WARNING: missing Radicale details; skipping calendar sync." >&2
      return 0
    fi
    code="$(printf 'Authorization: Basic %s' "$(printf '%s' "$user:$pass" | base64 -w0)" \
      | curl -sL --max-time 20 -X PROPFIND -H 'Depth: 0' -H @- -o /dev/null -w '%{http_code}' "$url" || true)"
    if [[ "$code" == 401 ]]; then
      echo "  WARNING: $url rejected that login; nothing saved. Re-run to try again." >&2
      return 0
    elif [[ "$code" != 2* ]]; then
      echo "  WARNING: could not check the login at $url (HTTP $code); saving it anyway." >&2
      echo "           If sync fails later, delete $creds and re-run." >&2
    fi
    (umask 077; printf '%s\n' "$url" "$user" "$pass" > "$creds")
    echo "  written:   $creds"
  fi
  systemctl --user enable --now --no-block pimsync
}

stow_packages() {
  local repo_dir
  repo_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

  local pkg src target_path

  for pkg in "$@"; do
    # Back up any real file sitting where a symlink needs to go, or stow refuses
    # to adopt the package. Same for a symlink that doesn't resolve to this
    # repo's file (left behind when the repo moves): stow doesn't own it and
    # won't replace it. Paths are used as-is: packages store literal dotfiles
    # (stow/nvim/.config/...), not stow's dot- prefix form.
    while IFS= read -r -d '' src; do
      target_path="$HOME/${src#"$repo_dir/stow/$pkg/"}"
      if [[ -f "$target_path" || -L "$target_path" ]] && [[ ! "$target_path" -ef "$src" ]]; then
        mv --backup=numbered "$target_path" "$target_path.bak"
      fi
    done < <(find "$repo_dir/stow/$pkg" -type f -print0)

    stow --no-folding -R --override='.*' -d "$repo_dir/stow" -t "$HOME" "$pkg"
  done
}
