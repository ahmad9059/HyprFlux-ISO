#!/bin/bash
# ============================================================================
# lib/tui.sh -- HyprFlux installer UI
# ============================================================================
# One screen = logo, title, optional note, one widget, one hint line. Everything
# is aligned to the logo's left edge and never wider than the logo.
#
#   tui_screen "Title" ["note" ...]     describe the next screen (draws nothing)
#   tui_menu DEFAULT ITEM...            vertical list, prints the chosen item
#   tui_search DEFAULT < items          the same list with type-to-filter
#   tui_input [DEFAULT] [INITIAL]       text field, prints the value
#   tui_password                        masked text field, prints the value
#   tui_confirm YES NO [yes|no]         two buttons and the preselected one
#   tui_button LABEL
#   tui_error "message"                 shown in red on the next screen
#   start_progress "Status" FROM TO     progress bar and log tail (percentages)
#
# Every widget returns 0 when submitted, TUI_BACK on Esc and TUI_CANCEL on
# Ctrl+C or a lost terminal. tui_confirm also returns 1 for its NO button.
#
# The layout follows Omarchy's classic installer, commit
# b45e8464ef4cc094d6edec46faa2a3632a462dd4; MIT attribution is installed at
# /usr/share/licenses/hyprflux-iso/omarchy-ui-MIT.txt.
# ============================================================================

[[ -n "${_TUI_SH_LOADED:-}" ]] && return 0
_TUI_SH_LOADED=1

readonly TUI_BACK=2
readonly TUI_CANCEL=130
readonly LOGO_DISPLAY_WIDTH=66
readonly ANSI_HIDE_CURSOR=$'\033[?25l'
readonly ANSI_SHOW_CURSOR=$'\033[?25h'

# ============================================================================
# Colours
# ============================================================================
# Cyan (#55FFFF) is only for the logo, the ">" prompt and the progress bar. The
# text, selection and cursor are #A9B1D6 on #11111B. Hints and logs are the text
# colour at two thirds strength (#777C98). Red is only for errors.
# The Linux console only has 16 colours, so there the palette itself is
# redefined. Terminal emulators get the same values as 24-bit colours.
_tui_colors() {
  local terminal
  terminal=$(tty 2>/dev/null) || terminal=""
  case "$terminal" in
    /dev/tty[0-9]*|/dev/console) TUI_PROFILE=console ;;
    *) case "${TERM:-}" in
         *color*|*direct*|foot*|alacritty*|xterm-kitty) TUI_PROFILE=truecolor ;;
         *) TUI_PROFILE=basic ;;
       esac ;;
  esac

  if [[ "$TUI_PROFILE" == truecolor ]]; then
    RESET=$'\033[0;38;2;169;177;214;48;2;17;17;27m'
    ACCENT=$'\033[1;38;2;85;255;255m'
    DIM=$'\033[38;2;119;124;152m'
    RED=$'\033[1;38;2;247;118;142m'
    SELECTED=$'\033[0;38;2;17;17;27;48;2;169;177;214m'
  else
    RESET=$'\033[0m'
    ACCENT=$'\033[1;36m'
    DIM=$'\033[90m'
    RED=$'\033[1;31m'
    SELECTED=$'\033[0;30;47m'
  fi
  ANSI_CLEAR_SCREEN="${RESET}"$'\033[H\033[2J'
}

_tui_palette() {
  [[ "$TUI_PROFILE" == console ]] || return 0
  local index=0 color
  for color in 11111B F7768E 9ECE6A E0AF68 7AA2F7 BB9AF7 55FFFF A9B1D6 \
               777C98 F7768E 9ECE6A E0AF68 7AA2F7 BB9AF7 55FFFF C0CAF5; do
    printf '\033]P%X%s' "$index" "$color"
    index=$((index + 1))
  done
}

# ============================================================================
# Screen size
# ============================================================================
# The console draws fixed-size glyphs, so an unscaled UI is tiny on 4K and huge
# on small panels. Pick the largest font that keeps at least 112x34 cells: the
# logo then covers roughly half the width on every resolution.
# Prints "<font height> <scale>".
_tui_font_for() {
  local width=$1 height=$2 cell
  for cell in '32 64 32 2' '28 56 28 2' '24 48 24 2' '22 44 22 2' '20 40 20 2' \
              '16 32 32 1' '14 28 28 1' '12 24 24 1' '11 22 22 1' '10 20 20 1' '10 18 18 1'; do
    # shellcheck disable=SC2086
    set -- $cell
    if (( width / $1 >= 112 && height / $2 >= 34 )); then
      printf '%s %s' "$3" "$4"
      return 0
    fi
  done
  printf '16 1'
}

# Load the font for a console of "ROWS COLUMNS" cells. Cells times the current
# font size are the pixels of the screen really in use, which is also right with
# two graphics cards or a rotated panel.
_tui_fit_font() {
  local rows=${1%% *} columns=${1##* } width="" height="" font scale
  local -a double=()
  # Prints WIDTHxHEIGHTxCOUNT although its help says rows first. Glyphs are never
  # wider than tall, so either order is understood.
  IFS=x read -r width height _ < <(showconsolefont -i 2>/dev/null </dev/tty) || true
  [[ "$rows $columns $height $width" =~ ^[0-9]+\ [0-9]+\ [0-9]+\ [0-9]+$ ]] || return 0
  if (( width > height )); then font=$width width=$height height=$font; fi
  read -r font scale <<< "$(_tui_font_for "$((columns * width))" "$((rows * height))")"
  (( scale == 2 )) && double=(-d)
  # ter-i is the CP437 set: the logo needs its double-line box glyphs. "b" is the
  # bold weight, the normal one looks thin on large screens. A kernel
  # without very large font support still gets the biggest regular size.
  setfont "${double[@]}" "ter-i${font}b" 2>/dev/null \
    || setfont ter-i32b 2>/dev/null || true
}

TERM_WIDTH=80
TERM_HEIGHT=24
TUI_WIDTH=$LOGO_DISPLAY_WIDTH
PAD=""
_TUI_TOP=0
_TUI_FITTED=""

_tui_size() { stty size 2>/dev/null </dev/tty || true; }

_compute_layout() {
  local size
  size=$(_tui_size)
  # Fit again whenever the console changed, for example because the graphics
  # driver took over from the firmware while a question was on screen.
  if [[ "$TUI_PROFILE" == console && "$size" != "$_TUI_FITTED" ]]; then
    _tui_fit_font "$size"
    size=$(_tui_size)
    _TUI_FITTED="$size"
  fi
  TERM_HEIGHT=${size%% *}
  TERM_WIDTH=${size##* }
  [[ "$TERM_WIDTH" =~ ^[1-9][0-9]*$ ]] || TERM_WIDTH=80
  [[ "$TERM_HEIGHT" =~ ^[1-9][0-9]*$ ]] || TERM_HEIGHT=24
  TUI_WIDTH=$LOGO_DISPLAY_WIDTH
  (( TUI_WIDTH > TERM_WIDTH - 2 )) && TUI_WIDTH=$((TERM_WIDTH - 2))
  (( TUI_WIDTH < 1 )) && TUI_WIDTH=1
  printf -v PAD '%*s' "$(( (TERM_WIDTH - TUI_WIDTH) / 2 ))" ""
  # Keep the same optical top margin as the screen gets taller.
  _TUI_TOP=$(( (TERM_HEIGHT - 28) / 4 ))
  (( _TUI_TOP < 0 )) && _TUI_TOP=0
  return 0
}

# ============================================================================
# Painting
# ============================================================================
# Rows are addressed absolutely and collected in _BUF, so a frame reaches the
# terminal in one write and never scrolls it.
_BUF=""
_ROW=1
TUI_TITLE=""
TUI_STEP=""
TUI_ESC_LABEL="back"
_TUI_NOTES=()
_TUI_NOTICE=""
_TUI_NEXT_NOTICE=""
_TUI_PROGRESS_SIZE=""

_put() {
  (( _ROW <= TERM_HEIGHT )) && _BUF+="${RESET}"$'\033['"${_ROW};1H${PAD}$1${RESET}"$'\033[K'
  _ROW=$((_ROW + 1))
}

_logo() {
  _ROW=$((_TUI_TOP + 2))
  if (( TERM_WIDTH < LOGO_DISPLAY_WIDTH + 2 || TERM_HEIGHT < 20 )); then
    _put "${ACCENT}HyprFlux"
  else
    local line
    while IFS= read -r line; do _put "${ACCENT}${line}"; done <<'LOGO'
██╗  ██╗██╗   ██╗██████╗ ██████╗ ███████╗██╗     ██╗   ██╗██╗  ██╗
██║  ██║╚██╗ ██╔╝██╔══██╗██╔══██╗██╔════╝██║     ██║   ██║╚██╗██╔╝
███████║ ╚████╔╝ ██████╔╝██████╔╝█████╗  ██║     ██║   ██║ ╚███╔╝ 
██╔══██║  ╚██╔╝  ██╔═══╝ ██╔══██╗██╔══╝  ██║     ██║   ██║ ██╔██╗ 
██║  ██║   ██║   ██║     ██║  ██║██║     ███████╗╚██████╔╝██╔╝ ██╗
╚═╝  ╚═╝   ╚═╝   ╚═╝     ╚═╝  ╚═╝╚═╝     ╚══════╝ ╚═════╝ ╚═╝  ╚═╝
LOGO
  fi
  _put ""
}

# LEFT in COLOR plus a dim right-aligned value, cut to fit on one row.
_put_pair() {
  local left="$1" right="$2" color="${3:-}" room gap
  room=$((TUI_WIDTH - ${#right} - 1))
  (( room < 0 )) && room=0
  left=${left:0:room}
  printf -v gap '%*s' "$((room - ${#left} + 1))" ""
  _put "${color}${left}${gap}${DIM}${right}"
}

_put_hint() { _put_pair "$1" "${2:-}" "$DIM"; }

_put_wrapped() {
  local color="$1" line
  while IFS= read -r line; do _put "${color}${line}"; done \
    < <(printf '%s\n' "$2" | fold -s -w "$TUI_WIDTH")
}

_paint_base() {
  local note
  _TUI_PROGRESS_SIZE=""
  _compute_layout
  _BUF="${ANSI_HIDE_CURSOR}${ANSI_CLEAR_SCREEN}"
  _logo
  _put_pair "$TUI_TITLE" "$TUI_STEP"
  for note in "${_TUI_NOTES[@]}"; do _put_wrapped "$DIM" "$note"; done
  [[ -z "$_TUI_NOTICE" ]] || _put_wrapped "$RED" "$_TUI_NOTICE"
  _put ""
}

_flush() { printf '%s' "$_BUF"; _BUF=""; }

tui_screen() {
  TUI_TITLE="$1"; shift
  _TUI_NOTES=("$@")
  _TUI_NOTICE="$_TUI_NEXT_NOTICE"
  _TUI_NEXT_NOTICE=""
  _TUI_PROGRESS_SIZE=""
}

tui_error() { _TUI_NEXT_NOTICE="$1"; }

# Draw the current screen without a widget and leave the cursor below it.
tui_draw() {
  _paint_base
  _flush
}

# Show a message while a short command runs.
tui_busy() {
  tui_screen "$1"; shift
  tui_draw
  "$@" &>/dev/null
}

# ============================================================================
# Logging -- never painted over the UI; the progress view tails the stage log.
# ============================================================================
_log() {
  local file="${PROGRESS_LOG:-${INSTALL_LOG_DIR:-/var/log/hyprflux-installer}/installer.log}"
  { mkdir -p "${file%/*}" && printf '%s\n' "$*" >> "$file"; } 2>/dev/null || true
}
log_step() { _log "==> $*"; }
log_ok()   { _log "[OK] $*"; }
log_warn() { _log "[WARN] $*"; }
log_error(){ _log "[ERROR] $*"; }
log_cmd()  { _log "    $*"; }
log_info() { _log "$*"; }

# ============================================================================
# Keyboard
# ============================================================================
_TUI_FD=""
_TUI_STTY=""
KEY=""
CHAR=""

# Raw mode for one widget. Keys typed before it appeared are dropped, so a held
# or repeated Enter can never answer a question the user has not seen.
_tui_open() {
  { exec {_TUI_FD}<>/dev/tty; } 2>/dev/null || return 1
  _TUI_STTY=$(stty -g <&"$_TUI_FD" 2>/dev/null) || _TUI_STTY=""
  # bash's read turns isig back on, so unmap the signal keys instead: Ctrl+C has
  # to arrive as a key for the caller to clean up.
  stty -echo -icanon min 1 time 0 intr undef quit undef susp undef \
    <&"$_TUI_FD" 2>/dev/null || true
  local _discard
  while IFS= read -r -d '' -n1 -t 0.02 _discard <&"$_TUI_FD"; do :; done
  return 0
}

_tui_close() {
  [[ -n "$_TUI_FD" ]] || return 0
  if [[ -n "$_TUI_STTY" ]]; then stty "$_TUI_STTY" <&"$_TUI_FD" 2>/dev/null || true; fi
  exec {_TUI_FD}>&-
  _TUI_FD=""
}

_tui_key() {
  local char="" sequence="" status=0
  KEY="" CHAR=""
  IFS= read -r -d '' -n1 -t 1 char <&"$_TUI_FD" || status=$?
  # A key that arrives together with the timeout still counts.
  if (( status != 0 )) && [[ -z "$char" ]]; then
    if (( status > 128 )); then KEY=idle; else KEY=cancel; fi
    return 0
  fi
  case "$char" in
    $'\n'|$'\r') KEY=enter ;;
    $'\t') KEY=tab ;;
    $'\177'|$'\b') KEY=backspace ;;
    $'\003') KEY=cancel ;;
    $'\001') KEY=home ;;
    $'\005') KEY=end ;;
    $'\025') KEY=clear ;;
    $'\033')
      KEY=escape
      IFS= read -r -d '' -n1 -t 0.1 char <&"$_TUI_FD" || return 0
      KEY=ignore
      [[ "$char" == '[' || "$char" == O ]] || return 0
      while IFS= read -r -d '' -n1 -t 0.1 char <&"$_TUI_FD"; do
        sequence+="$char"
        [[ "$char" == [A-Za-z~] ]] && break
      done
      case "$sequence" in
        A) KEY=up ;; B) KEY=down ;; C) KEY=right ;; D) KEY=left ;;
        H|1~|7~) KEY=home ;; F|4~|8~) KEY=end ;;
        3~) KEY=delete ;; 5~) KEY=pageup ;; 6~) KEY=pagedown ;; Z) KEY=backtab ;;
      esac ;;
    [[:cntrl:]]|'') KEY=ignore ;;
    *) KEY=char CHAR="$char" ;;
  esac
}

# True when the console changed size since the last paint.
_tui_resized() {
  local size
  size=$(stty size <&"$_TUI_FD" 2>/dev/null) || return 1
  [[ "$size" != "0 0" && "$size" != "$TERM_HEIGHT $TERM_WIDTH" ]]
}

# _tui_run DRAW HANDLE: DRAW appends rows at _ROW. HANDLE acts on KEY and
# returns 0 to keep going, 10 to submit, or a final status.
_tui_run() {
  local draw="$1" handle="$2" first status
  _tui_open || return "$TUI_CANCEL"
  _paint_base
  first=$_ROW
  while true; do
    _ROW=$first
    "$draw"
    _BUF+=$'\033[J'
    _flush >&"$_TUI_FD"
    while _tui_key; [[ "$KEY" == idle || "$KEY" == ignore ]]; do
      if [[ "$KEY" == idle ]] && _tui_resized; then break; fi
    done
    status=0
    case "$KEY" in
      idle) ;;
      cancel) status=$TUI_CANCEL ;;
      escape) status=$TUI_BACK ;;
      *) "$handle" || status=$? ;;
    esac
    if (( status == 0 )); then
      # Also checked after a key: someone may keep typing during the change.
      if _tui_resized; then _paint_base; first=$_ROW; fi
      continue
    fi
    _tui_close
    (( status == 10 )) && return 0
    return "$status"
  done
}

# ============================================================================
# Lists
# ============================================================================
# An empty item is a gap that the selection skips.
_list_all=() _list=() _list_query="" _list_at=0 _list_top=0 _list_rows=1 _list_filter=no

_list_find() {
  local index
  _list_at=0 _list_top=0
  for index in "${!_list[@]}"; do
    if [[ -n "$1" && "${_list[$index]}" == "$1" ]]; then _list_at=$index; return 0; fi
  done
}

_list_apply_filter() {
  local query="${_list_query,,}" item
  query=${query// /_}
  _list=()
  for item in "${_list_all[@]}"; do
    [[ "${item,,}" == *"$query"* ]] && _list+=("$item")
  done
  _list_at=0 _list_top=0
}

_list_move() {
  local next=$((_list_at + $1)) last=$((${#_list[@]} - 1))
  (( last >= 0 )) || return 0
  if (( $1 == 1 || $1 == -1 )); then
    # Single steps wrap around, larger ones stop at the ends.
    (( next > last )) && next=0
    (( next < 0 )) && next=$last
  fi
  (( next > last )) && next=$last
  (( next < 0 )) && next=0
  _list_at=$next
  if [[ -z "${_list[$next]}" ]]; then _list_move $(( $1 > 0 ? 1 : -1 )); fi
  return 0
}

_list_draw() {
  local index row text position="" count=${#_list[@]}
  if [[ "$_list_filter" == yes ]]; then
    if [[ -n "$_list_query" ]]; then
      _put "${ACCENT}> ${RESET}${_list_query}${SELECTED} "
    else
      _put "${ACCENT}> ${SELECTED} ${RESET}${DIM}type to search"
    fi
    _put ""
  fi
  # Leave room for the gap and the hint line.
  _list_rows=$((TERM_HEIGHT - _ROW - 1))
  (( _list_rows > 12 )) && _list_rows=12
  (( _list_rows < 1 )) && _list_rows=1
  (( _list_at < _list_top )) && _list_top=$_list_at
  (( _list_at >= _list_top + _list_rows )) && _list_top=$((_list_at - _list_rows + 1))
  (( count == 0 )) && _put "${DIM}No match"
  for (( row = 0; row < _list_rows && _list_top + row < count; row++ )); do
    index=$((_list_top + row))
    text=" ${_list[$index]}"
    text=${text:0:TUI_WIDTH}
    if (( index == _list_at )); then
      printf -v text '%s%*s' "$text" "$((TUI_WIDTH - ${#text}))" ""
      _put "${SELECTED}${text}"
    else
      _put "$text"
    fi
  done
  _put ""
  if (( count > _list_rows )); then position="$((_list_at + 1))/${count}"; fi
  _put_hint "↑↓ move • enter select • esc ${TUI_ESC_LABEL}" "$position"
}

_list_handle() {
  case "$KEY" in
    up|backtab) _list_move -1 ;;
    down|tab) _list_move 1 ;;
    pageup) _list_move "-$((_list_rows > 1 ? _list_rows : 2))" ;;
    pagedown) _list_move "$((_list_rows > 1 ? _list_rows : 2))" ;;
    home) _list_move -100000 ;;
    end) _list_move 100000 ;;
    left) return "$TUI_BACK" ;;
    enter|right) if (( ${#_list[@]} > 0 )); then return 10; fi ;;
    char)
      if [[ "$_list_filter" == yes ]]; then _list_query+="$CHAR"; _list_apply_filter; fi ;;
    backspace)
      if [[ -n "$_list_query" ]]; then _list_query=${_list_query%?}; _list_apply_filter; fi ;;
    clear)
      if [[ -n "$_list_query" ]]; then _list_query=""; _list_apply_filter; fi ;;
  esac
  return 0
}

tui_menu() {
  local selected="$1" status=0; shift
  _list=("$@") _list_all=("$@") _list_query="" _list_filter=no
  _list_find "$selected"
  _tui_run _list_draw _list_handle || status=$?
  (( status == 0 )) || return "$status"
  printf '%s' "${_list[$_list_at]}"
}

tui_search() {
  local status=0
  mapfile -t _list_all
  _list=("${_list_all[@]}") _list_query="" _list_filter=yes
  _list_find "${1:-}"
  _tui_run _list_draw _list_handle || status=$?
  (( status == 0 )) || return "$status"
  printf '%s' "${_list[$_list_at]}"
}

# ============================================================================
# Text fields
# ============================================================================
_field="" _field_at=0 _field_default="" _field_secret=no

_field_draw() {
  local shown="$_field" width=$((TUI_WIDTH - 3)) offset=0 under
  if [[ "$_field_secret" == yes ]]; then shown=${shown//?/•}; fi
  if [[ -z "$shown" && -n "$_field_default" ]]; then
    _put "${ACCENT}> ${SELECTED}${_field_default:0:1}${RESET}${DIM}${_field_default:1}"
  else
    # Scroll horizontally so the cursor always stays visible.
    (( _field_at > width )) && offset=$((_field_at - width))
    under=${shown:_field_at:1}
    _put "${ACCENT}> ${RESET}${shown:offset:_field_at-offset}${SELECTED}${under:- }${RESET}${shown:_field_at+1:width-(_field_at-offset)}"
  fi
  _put ""
  _put_hint "enter continue • esc ${TUI_ESC_LABEL}"
}

_field_handle() {
  case "$KEY" in
    char)
      _field="${_field:0:_field_at}${CHAR}${_field:_field_at}"
      _field_at=$((_field_at + 1)) ;;
    backspace)
      if (( _field_at > 0 )); then
        _field="${_field:0:_field_at-1}${_field:_field_at}"
        _field_at=$((_field_at - 1))
      fi ;;
    delete) _field="${_field:0:_field_at}${_field:_field_at+1}" ;;
    left) if (( _field_at > 0 )); then _field_at=$((_field_at - 1)); fi ;;
    right) if (( _field_at < ${#_field} )); then _field_at=$((_field_at + 1)); fi ;;
    home) _field_at=0 ;;
    end) _field_at=${#_field} ;;
    clear) _field="" _field_at=0 ;;
    enter) return 10 ;;
  esac
  return 0
}

# DEFAULT is a dim suggestion used when the field is left empty.
tui_input() {
  local status=0
  _field_default="${1:-}" _field="${2:-}" _field_secret=no
  _field_at=${#_field}
  _tui_run _field_draw _field_handle || status=$?
  (( status == 0 )) || return "$status"
  printf '%s' "${_field:-$_field_default}"
}

tui_password() {
  local status=0
  _field_default="" _field="" _field_secret=yes _field_at=0
  _tui_run _field_draw _field_handle || status=$?
  (( status == 0 )) || return "$status"
  printf '%s' "$_field"
}

# ============================================================================
# Buttons
# ============================================================================
_buttons=() _button_at=0

_buttons_draw() {
  local index row="" color
  for index in "${!_buttons[@]}"; do
    color="$RESET"
    if (( index == _button_at )); then color="$SELECTED"; fi
    row+="${color}   ${_buttons[$index]}   ${RESET}  "
  done
  _put "$row"
  _put ""
  if (( ${#_buttons[@]} > 1 )); then
    _put_hint "←→ move • enter select • esc ${TUI_ESC_LABEL}"
  else
    _put_hint "enter ${_buttons[0],,}"
  fi
}

_buttons_handle() {
  local count=${#_buttons[@]}
  case "$KEY" in
    left|up|backtab) if (( _button_at > 0 )); then _button_at=$((_button_at - 1)); fi ;;
    right|down) if (( _button_at < count - 1 )); then _button_at=$((_button_at + 1)); fi ;;
    tab) _button_at=$(( (_button_at + 1) % count )) ;;
    enter) return 10 ;;
  esac
  return 0
}

tui_confirm() {
  local status=0
  _buttons=("$1" "$2") _button_at=0
  if [[ "${3:-yes}" == no ]]; then _button_at=1; fi
  _tui_run _buttons_draw _buttons_handle || status=$?
  (( status == 0 )) || return "$status"
  return "$_button_at"
}

# A single action. Esc does nothing here, so only Enter moves on.
tui_button() {
  local status
  while true; do
    status=0
    _buttons=("$1") _button_at=0
    _tui_run _buttons_draw _buttons_handle || status=$?
    (( status == TUI_BACK )) || return "$status"
  done
}

# ============================================================================
# Progress
# ============================================================================
#   start_progress "Installing base system" 12 32
#   command >> "$PROGRESS_LOG" 2>&1
#   stop_progress
# A background process repaints only the status, bar and log rows. Consecutive
# stages reuse the screen, so there is no flicker between them.
PROGRESS_LOG=""
LAST_STAGE_LOG=""
_PROGRESS_PID=""

start_progress() {
  stop_progress
  INSTALL_LOG_DIR="${INSTALL_LOG_DIR:-/var/log/hyprflux-installer}"
  mkdir -p "$INSTALL_LOG_DIR" || return 1
  chmod 700 "$INSTALL_LOG_DIR"
  # Every stage keeps its log, including failures.
  PROGRESS_LOG=$(mktemp "${INSTALL_LOG_DIR}/stage.XXXXXX.log") || return 1
  printf '==> %s\n' "$1" >> "$PROGRESS_LOG"
  _compute_layout
  if [[ "$_TUI_PROGRESS_SIZE" != "$TERM_HEIGHT $TERM_WIDTH" ]]; then
    _paint_progress_base
    _flush
  fi
  _progress_loop "$1" "${2:-0}" "${3:-${2:-0}}" &
  _PROGRESS_PID=$!
}

_paint_progress_base() {
  _compute_layout
  _BUF="${ANSI_HIDE_CURSOR}${ANSI_CLEAR_SCREEN}"
  _logo
  _TUI_PROGRESS_SIZE="$TERM_HEIGHT $TERM_WIDTH"
}

# How far the running stage has got (0-100), read from its own output: bytes copied
# from the ISO, pacman's installed/total package count, or the desktop wrapper's
# phase markers.
_stage_percent() {
  awk '
    /^copying \([0-9]+%\)/ { match($0, /[0-9]+/); copied = substr($0, RSTART, RLENGTH) }
    /^Packages? \([0-9]+\)/ && !total { match($0, /[0-9]+/); total = substr($0, RSTART, RLENGTH) }
    /^installing / { installed++ }
    # Hooks run after the last package and can take as long as a third of the install.
    installed && /^\( *[0-9]+\/[0-9]+\)/ { split(substr($0, 2), hook, /[\/)]/); hooks = hook[1] / hook[2] }
    /Phase 0:/ { desktop = 1 }
    /Phase A:/ { mark = 42 }
    /^\[A[0-9]+\]/ { step = substr($0, 3) + 0; mark = step < 5 ? 42 : 80 + step / 2.5 }
    # The long step: its package count is not known in advance.
    step == 4 && /^installing |^\( *[0-9]+\/[0-9]+\)|successfully installed|is already installed/ { added++; mark = 42 + 38 * added / (added + 20) }
    /^ +\[B\] [0-9]+/ { step = 0; mark = 86 + $2 * 13 / 16 }
    END {
      packages = total ? installed / total : 0
      if (packages > 1) packages = 1
      done = total ? packages * 80 + hooks * 20 : copied + 0
      if (desktop) done = mark ? mark : done * .42
      printf "%d", done
    }' "$1" 2>/dev/null
}

_progress_loop() {
  local status="$1" from="$2" to="$3"
  local tick=0 stage=0 percent bar_width filled bar rest elapsed line first log_rows row
  local escape=$'\033' controls=$'[\001-\037\177]'
  local -a lines
  while true; do
    _compute_layout
    if [[ "$_TUI_PROGRESS_SIZE" != "$TERM_HEIGHT $TERM_WIDTH" ]]; then
      _paint_progress_base
    fi
    first=$((_TUI_TOP + 9))
    (( TERM_WIDTH < LOGO_DISPLAY_WIDTH + 2 || TERM_HEIGHT < 20 )) && first=$((_TUI_TOP + 4))
    _ROW=$first

    (( tick % 5 == 0 )) && { stage=$(_stage_percent "$PROGRESS_LOG") || stage=0; }
    tick=$((tick + 1))
    percent=$((from + (to - from) * ${stage:-0} / 100))

    elapsed=""
    if [[ -n "${INSTALL_START_SECONDS:-}" ]] && declare -F format_duration >/dev/null; then
      elapsed=$(format_duration "$((SECONDS - INSTALL_START_SECONDS))")
    fi
    _put_pair "$status" "$elapsed"
    _put ""
    bar_width=$((TUI_WIDTH - 5))
    (( bar_width < 1 )) && bar_width=1
    filled=$((bar_width * percent / 100))
    printf -v bar '%*s' "$filled" ""
    printf -v rest '%*s' "$((bar_width - filled))" ""
    printf -v line '%4d%%' "$percent"
    _put "${ACCENT}${bar// /█}${RESET}${DIM}${rest// /░}${RESET}${line}"
    _put ""

    log_rows=$((TERM_HEIGHT - _ROW))
    (( log_rows > 6 )) && log_rows=6
    (( log_rows < 0 )) && log_rows=0
    lines=()
    # Escape sequences and control bytes from tools must not reach the screen.
    while IFS= read -r line; do
      while [[ "$line" =~ ^([^$escape]*)$escape(.*)$ ]]; do
        rest="${BASH_REMATCH[2]}"
        line="${BASH_REMATCH[1]}"
        if [[ "$rest" =~ ^[\[\(][0-9\;\?]*[a-zA-Z](.*)$ ]]; then rest="${BASH_REMATCH[1]}"
        elif [[ "$rest" =~ ^[=\>](.*)$ ]]; then rest="${BASH_REMATCH[1]}"; fi
        line+="$rest"
      done
      line="${line//$controls/}"
      [[ -n "${line// /}" ]] && lines+=("${line:0:TUI_WIDTH}")
    done < <(tail -n $((log_rows * 2)) "$PROGRESS_LOG" 2>/dev/null)
    row=$((${#lines[@]} - log_rows))
    (( row < 0 )) && row=0
    for line in "${lines[@]:row:log_rows}"; do _put "${DIM}${line}"; done
    (( _ROW <= TERM_HEIGHT )) && _BUF+="${RESET}"$'\033['"${_ROW};1H"$'\033[J'
    _flush
    sleep 0.2
  done
}

stop_progress() {
  if [[ -n "$_PROGRESS_PID" ]]; then
    kill "$_PROGRESS_PID" 2>/dev/null || true
    wait "$_PROGRESS_PID" 2>/dev/null || true
    _PROGRESS_PID=""
  fi
  [[ -z "$PROGRESS_LOG" ]] || LAST_STAGE_LOG="$PROGRESS_LOG"
  PROGRESS_LOG=""
}

# run_with_progress "Status" FROM TO command [args...]
run_with_progress() {
  local rc=0
  start_progress "$1" "$2" "$3"
  "${@:4}" >> "$PROGRESS_LOG" 2>&1 || rc=$?
  stop_progress
  return "$rc"
}

# ============================================================================
# Start and cleanup
# ============================================================================
tui_start() {
  _tui_palette
  if [[ "$TUI_PROFILE" == console ]]; then
    # After a quiet boot the kernel shows a dummy console without fonts until
    # something is printed. An invisible dot brings up the real one.
    printf '\033[0;30;40m.'
    local _try
    for _try in {1..20}; do
      showconsolefont -i &>/dev/null </dev/tty && break
      sleep 0.05
    done
  fi
  _paint_base
  _flush
}

_tui_cleanup() {
  stop_progress
  _tui_close
  printf '%s' "${ANSI_SHOW_CURSOR}"
}

_tui_colors
trap _tui_cleanup EXIT
