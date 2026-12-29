#!/bin/sh
# Adds an interactive menu to an existing native next-socks5 installation.
set -eu
PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH
umask 077

launcher=/usr/local/bin/next-socks5
libdir=/usr/local/libexec/next-socks5
binary=$libdir/next-socks5
config=/etc/next-socks5/config.toml

die() { printf '%s\n' "$*" >&2; exit 1; }

[ "$(uname -s)" = Linux ] || die '此脚本仅支持 Linux。'
[ "$(id -u)" -eq 0 ] || die '请用 sudo sh install-menu.sh 执行。'
[ -f "$launcher" ] && [ ! -L "$launcher" ] && [ -x "$launcher" ] ||
  die "找不到默认安装的程序 $launcher。Docker 和通过 --bin-dir 安装到其他目录的版本不适用。"
[ -f "$config" ] ||
  die "找不到默认配置 $config。"

stage=$(mktemp -d /usr/local/bin/.next-socks5-menu.XXXXXX)
trap 'rm -rf -- "$stage"' 0
trap 'exit 130' INT
trap 'exit 143' TERM

install -d -m 0755 "$libdir"
# A menu already installed by this script has a marker on its second line.
magic=$(od -An -tx1 -N4 "$launcher" | tr -d '[:space:]')
case "$magic" in
  7f454c46)
    install -m 0755 "$launcher" "$stage/native"
    # Stage on the destination filesystem so the program is replaced atomically.
    native_tmp=$(mktemp "$libdir/.next-socks5.XXXXXX")
    if ! install -m 0755 "$stage/native" "$native_tmp" || ! mv -f -- "$native_tmp" "$binary"; then
      rm -f -- "$native_tmp"
      die '保存原程序失败。'
    fi
    ;;
  # Recognize a shell wrapper by its shebang, then check our marker.
  2321*)
    [ "$(sed -n '2p' "$launcher")" = '# next-socks5 interactive launcher' ] ||
      die "现有的 $launcher 是另一个脚本，已保留。"
    [ -x "$binary" ] || die "找不到原程序 $binary。"
    ;;
  *) die "无法识别 $launcher 的文件格式，已保留原文件。" ;;
esac

cat > "$stage/launcher" <<'MENU_SH'
#!/bin/sh
# next-socks5 interactive launcher
launcher=/usr/local/bin/next-socks5
binary=/usr/local/libexec/next-socks5/next-socks5

if [ "$#" -ne 0 ] && { [ "$1" != menu ] || [ "$#" -ne 1 ]; }; then
  exec "$binary" "$@"
fi
if [ ! -t 0 ] || [ ! -t 1 ]; then
  if [ "$#" -eq 0 ]; then exec "$binary"; fi
  printf '%s\n' '请从交互终端打开菜单。' >&2
  exit 1
fi

PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH
if [ "$(id -u)" -ne 0 ]; then
  if command -v sudo >/dev/null 2>&1; then exec sudo -- "$launcher" menu; fi
  printf '%s\n' '请以 root 身份运行 next-socks5 menu。' >&2
  exit 1
fi
umask 077

config=/etc/next-socks5/config.toml
unit=next-socks5.service
manager=none
if [ -d /run/systemd/system ] && command -v systemctl >/dev/null 2>&1 &&
   [ "$(systemctl show -p LoadState --value "$unit" 2>/dev/null)" = loaded ]; then
  manager=systemd
elif command -v rc-service >/dev/null 2>&1 && [ -x /etc/init.d/next-socks5 ]; then
  manager=openrc
fi

say() { printf '%s\n' "$*"; }
confirm() {
  printf '%s [y/N] ' "$1"
  IFS= read -r reply && case "$reply" in y|Y|yes|YES) return 0;; esac
  return 1
}
need_service() {
  if [ "$manager" = none ]; then
    say '未找到默认的 systemd 或 OpenRC 服务。仍可查看和编辑默认配置。'
    return 1
  fi
}
service_command() {
  case "$manager" in
    systemd) systemctl "$1" "$unit" ;;
    openrc) rc-service next-socks5 "$1" ;;
    *) return 1 ;;
  esac
}
active() {
  case "$manager" in
    systemd) systemctl is-active --quiet "$unit" ;;
    openrc) rc-service next-socks5 status >/dev/null 2>&1 ;;
    *) return 1 ;;
  esac
}
status() {
  need_service || return
  case "$manager" in
    systemd)
      systemctl status --no-pager --lines=0 "$unit" || :
      printf '\n开机启动状态：'
      systemctl is-enabled "$unit"
      ;;
    openrc)
      rc-service next-socks5 status
      printf '\n默认运行级别开机启动：'
      if rc-update show default | grep -Eq '^[[:space:]]*next-socks5[[:space:]]*\|'; then
        say '已启用'
      else
        say '未启用'
      fi
      ;;
  esac
}
show_config() {
  [ -f "$config" ] || { say "找不到 $config"; return; }
  confirm '配置含明文密码，确定要显示吗？' || return
  printf '\n配置文件：%s\n\n' "$config"
  cat -- "$config"
  printf '\n客户端请使用服务器公网 IP 或域名。0.0.0.0 是监听地址。\n'
}
logs() {
  need_service || return
  case "$manager" in
    systemd) journalctl -u "$unit" -n 40 --no-pager ;;
    openrc)
      for log in /var/log/next-socks5.log /var/log/next-socks5.err; do
        if [ -f "$log" ]; then printf '\n%s\n' "$log"; tail -n 40 "$log"; fi
      done
      ;;
  esac
}
autostart() {
  need_service || return
  printf '%s\n' '1. 启用开机启动' '2. 关闭开机启动' '0. 返回'
  printf '请选择：'
  IFS= read -r answer || return
  case "$manager:$answer" in
    systemd:1) systemctl enable "$unit" ;;
    systemd:2) systemctl disable "$unit" ;;
    openrc:1) rc-update add next-socks5 default ;;
    openrc:2) rc-update del next-socks5 default ;;
  esac
}

# Edit a staged copy. Quick edits support the standard installer TOML layout.
# New credential values arrive through stdin, keeping them out of process args.
quick_edit() {
  LC_ALL=C awk -v edit_mode="$1" '
    NR == 1 { value = $0; next }
    NR == 2 { secret = $0; next }
    /"""/ || index($0, sprintf("%c%c%c",39,39,39)) { unsupported = 1 }
    /^[[:space:]]*\[/ {
      section_seen = 1
      section = $0
      sub(/^[[:space:]]*/, "", section)
      sub(/[[:space:]]*#.*/, "", section)
      sub(/[[:space:]]*$/, "", section)
      if (section == "[[auth.users]]") users++
    }
    edit_mode == "port" && !section_seen &&
        /^[[:space:]]*listen[[:space:]]*=[[:space:]]*"[^"]+:[0-9]+"[[:space:]]*(#.*)?$/ {
      sub(/:[0-9]+"/, ":" value "\"")
      change++
    }
    edit_mode == "account" && section == "[auth]" &&
        /^[[:space:]]*method[[:space:]]*=[[:space:]]*"password"[[:space:]]*(#.*)?$/ { auth++ }
    edit_mode == "account" && section == "[[auth.users]]" &&
        /^[[:space:]]*username[[:space:]]*=[[:space:]]*"[A-Za-z0-9_.-]+"[[:space:]]*(#.*)?$/ {
      sub(/"[^"]*"/, "\"" value "\"")
      names++
    }
    edit_mode == "account" && section == "[[auth.users]]" &&
        /^[[:space:]]*password[[:space:]]*=[[:space:]]*"[A-Za-z0-9_.-]+"[[:space:]]*(#.*)?$/ {
      sub(/"[^"]*"/, "\"" secret "\"")
      passwords++
    }
    { print }
    END {
      if (unsupported) exit 2
      if (edit_mode == "port" && change != 1) exit 2
      if (edit_mode == "account" && (auth != 1 || users != 1 || names != 1 || passwords != 1)) exit 2
    }
  '
}

read_secret() (
  tty_mode=$(stty -g) || exit 1
  trap 'stty "$tty_mode"; printf "\n" >&2' 0
  trap 'exit 130' INT
  trap 'exit 143' TERM
  stty -echo || exit 1
  IFS= read -r input || exit 1
  printf '%s' "$input"
)

change_config() (
  # A private directory on the same filesystem keeps credentials private and
  # allows an atomic rename both when saving and when rolling back.
  [ -f "$config" ] && [ ! -L "$config" ] ||
    { say "未找到普通配置文件 $config，未修改。"; exit 1; }
  pending=$(mktemp -d /etc/next-socks5/.menu-change.XXXXXX) || exit 1
  trap 'rm -rf -- "$pending"' 0
  trap 'exit 130' INT
  trap 'exit 143' TERM
  cp -p -- "$config" "$pending/original" &&
    cp -p -- "$pending/original" "$pending/proposed" ||
    { say '读取配置失败。'; exit 1; }

  case "$1" in
    port)
      printf '输入新端口（1–65535，直接回车取消）：'
      IFS= read -r port || exit 1
      case "$port" in
        '') exit 0 ;;
        *[!0-9]*) say '端口必须是数字。'; exit 1 ;;
      esac
      if [ "$port" -le 0 ] 2>/dev/null || ! [ "$port" -le 65535 ] 2>/dev/null; then
        say '端口必须在 1–65535 之间。'; exit 1
      fi
      port=$(printf '%s' "$port" | sed 's/^0*//')
      { printf '%s\n\n' "$port"; cat "$pending/original"; } |
        quick_edit port > "$pending/proposed" ||
        { say '无法识别监听配置。请用菜单 9 编辑。'; exit 1; }
      say "新端口：$port。请按需更新防火墙、安全组和客户端。"
      ;;
    account)
      printf '输入新用户名（直接回车取消）：'
      IFS= read -r user || exit 1
      case "$user" in
        '') exit 0 ;;
        *[!A-Za-z0-9_.-]*) say '用户名只支持字母、数字、点、下划线和连字符。'; exit 1 ;;
      esac
      [ "${#user}" -le 255 ] || { say '用户名最多 255 字符。'; exit 1; }
      printf '输入新密码（隐藏输入，直接回车随机生成）：'
      pass=$(read_secret) || exit 1
      if [ -z "$pass" ]; then
        pass=$(od -An -N16 -tx1 /dev/urandom | tr -d '[:space:]')
        [ "${#pass}" -eq 32 ] || { say '生成随机密码失败。'; exit 1; }
      else
        case "$pass" in
          *[!A-Za-z0-9_.-]*) say '密码只支持字母、数字、点、下划线和连字符。'; exit 1 ;;
        esac
        [ "${#pass}" -le 255 ] || { say '密码最多 255 字符。'; exit 1; }
        printf '再次输入新密码：'
        check=$(read_secret) || exit 1
        [ "$pass" = "$check" ] || { say '两次密码不同，未修改。'; exit 1; }
      fi
      { printf '%s\n%s\n' "$user" "$pass"; cat "$pending/original"; } |
        quick_edit account > "$pending/proposed" ||
        { say '快捷修改需要默认的单账号密码认证配置。多账号或自定义配置请用菜单 9。'; exit 1; }
      say '保存后可用菜单 2 查看新密码。'
      ;;
    advanced)
      if command -v nano >/dev/null 2>&1; then
        nano "$pending/proposed" || exit 1
      elif command -v vi >/dev/null 2>&1; then
        vi "$pending/proposed" || exit 1
      else
        say '未找到 nano 或 vi。'; exit 1
      fi
      ;;
  esac

  if cmp -s -- "$pending/original" "$pending/proposed"; then say '配置没有变化。'; exit 0; fi
  if active; then
    running=yes
    confirm '保存配置并重启服务？现有代理连接会断开。' || exit 0
  else
    running=no
    confirm '保存配置？下次启动时会加载新配置。' || exit 0
  fi
  cmp -s -- "$config" "$pending/original" ||
    { say '配置已在其他地方修改，本次未保存。'; exit 1; }

  backup=$(mktemp -d /etc/next-socks5/.menu-backup.XXXXXX) || exit 1
  cp -p -- "$pending/original" "$backup/config.toml" ||
    { say '创建备份失败，未修改配置。'; exit 1; }
  # Preserve the original ownership and access mode even when an editor saves a replacement.
  cp -p -- "$pending/original" "$pending/apply" &&
    cat "$pending/proposed" > "$pending/apply" &&
    mv -f -- "$pending/apply" "$config" ||
    { say '写入失败，请检查磁盘空间和文件权限。'; exit 1; }

  if [ "$running" = yes ]; then
    if service_command restart && sleep 2 && active; then
      say '配置已保存，服务正在运行。'
    else
      say '服务未能正常启动，正在恢复修改前的配置。'
      if mv -f -- "$pending/original" "$config"; then
        if service_command restart && sleep 2 && active; then
          say '已恢复原配置和服务。'
        else
          say '原配置已恢复，服务仍未运行。可用菜单 8 查看日志。'
        fi
      else
        say "自动恢复配置失败。原配置备份：$backup/config.toml"
      fi
      exit 1
    fi
  else
    say '配置已保存，当前未启动服务。'
  fi
  say "原配置备份：$backup/config.toml"
)

# Color is optional. Keep the menu readable on basic terminals.
accent='' muted='' good='' warn_color='' bad='' reset=''
if [ -t 1 ] && [ -n "${TERM:-}" ] && [ "$TERM" != dumb ] && [ -z "${NO_COLOR:-}" ]; then
  accent=$(printf '\033[36m')
  muted=$(printf '\033[2m')
  good=$(printf '\033[32m')
  warn_color=$(printf '\033[33m')
  bad=$(printf '\033[31m')
  reset=$(printf '\033[0m')
fi

menu_section() {
  printf '%s--- %s --------------------%s\n' "$muted" "$1" "$reset"
}
menu_item() {
  printf '  %s%2s.%s %s\n' "$accent" "$1" "$reset" "$2"
}
menu_status() {
  label='未配置服务'
  shade=$warn_color
  case "$manager" in
    systemd)
      state=$(systemctl is-active "$unit" 2>/dev/null || :)
      case "$state" in
        active)       label='运行中'; shade=$good ;;
        inactive)     label='已停止' ;;
        activating)   label='启动中' ;;
        deactivating) label='停止中' ;;
        failed)       label='运行失败'; shade=$bad ;;
        *)            label='状态未知' ;;
      esac
      ;;
    openrc)
      if active; then
        label='运行中'; shade=$good
      else
        label='未运行'
      fi
      ;;
  esac
  printf '  当前状态  %s已安装%s  ·  %s%s%s\n' "$good" "$reset" "$shade" "$label" "$reset"
}
show_menu() {
  printf '\n%snext-socks5 管理菜单%s\n' "$accent" "$reset"
  menu_section '查看'
  menu_item 1 '查看服务状态'
  menu_item 2 '查看连接配置（含密码）'
  menu_section '服务控制'
  menu_item 3 '启动服务'
  menu_item 4 '停止服务'
  menu_item 5 '重启服务'
  menu_section '配置与维护'
  menu_item 6 '修改监听端口'
  menu_item 7 '修改用户名和密码'
  menu_item 8 '查看最近日志'
  menu_item 9 '编辑完整配置'
  menu_item 10 '设置开机启动'
  printf '%s--------------------------------%s\n' "$muted" "$reset"
  menu_item 0 '退出'
  printf '\n'
  menu_status
  printf '\n请输入编号 [0–10]：'
}

while :; do
  show_menu
  IFS= read -r choice || exit 0
  case "$choice" in
    1) status ;;
    2) show_config ;;
    3) need_service && service_command start ;;
    4) need_service && confirm '停止服务？现有代理连接会断开。' && service_command stop ;;
    5) need_service && confirm '重启服务？现有代理连接会断开。' && service_command restart ;;
    6) change_config port ;;
    7) change_config account ;;
    8) logs ;;
    9) change_config advanced ;;
    10) autostart ;;
    0|q|Q) exit 0 ;;
    *) say '请输入菜单里的编号。' ;;
  esac
  printf '\n按回车返回菜单。'
  IFS= read -r unused || exit 0
done
MENU_SH

sh -n "$stage/launcher"
chmod 0755 "$stage/launcher"
mv -f -- "$stage/launcher" "$launcher"
printf '%s\n' '菜单已安装。现有配置和运行中的服务保持原样。' \
  '在终端输入 next-socks5 打开菜单。'
