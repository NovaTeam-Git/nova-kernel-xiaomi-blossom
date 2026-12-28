#!/usr/bin/env bash
# ============================================================================
# build-clang.sh — сборка mt6765 / 5.10 vendor-ядра (ShadowKernel) на LLVM/Clang
#
# СИНТАКСИС:
#   ./build-clang.sh [ОПЦИИ] [defconfig]
#   Скрипт можно держать в корне дерева ядра или запускать из него откуда угодно.
#
# ОПЦИИ:
#   -s, --stage full|hybrid   full   = clang + llvm-as + ld.lld (как GKI; по умолчанию)
#                             hybrid = только CC=clang, GNU as/ld из системного binutils
#                                      (фолбэк, если IAS/lld падают на вендорном asm)
#   -t, --toolchain DIR       каталог с bin/clang (по умолчанию ../proton-clang/bin)
#   -o, --out DIR             out-каталог (по умолчанию ./out-clang)
#   -c, --clean               полная чистка out перед сборкой
#   -m, --modules             дополнительно собрать модули
#   -M, --menuconfig          открыть menuconfig после подготовки .config
#   -q, --quiet               весь вывод только в build.log (в терминал — ошибки)
#   -h, --help                эта справка
#
# ПЕРЕМЕННЫЕ ОКРУЖЕНИЯ (то же самое + тонкая настройка):
#   STAGE, TC, OUT            вместо -s / -t / -o
#   DEFCONFIG                 вместо позиционного аргумента
#   SRCCONFIG=файл            взять готовый .config (defconfig + доработки), а не голый defconfig
#   CROSS_COMPILE             префикс кросс-инструментов (по умолчанию aarch64-linux-gnu-)
#   KCPUS=N                   параллелизм make -j (по умолчанию все ядра)
#   KCFLAGS_EXTRA="..."       доп. флаги компилятора, добавляются в конец KBUILD_CFLAGS
#   REF_DTB=файл              сравнить собранный dtb с эталоном (cmp, байт-в-байт)
#
# ПРИМЕРЫ:
#   ./build-clang.sh mt6765_defconfig                     # full: clang + lld + IAS
#   ./build-clang.sh -s hybrid mt6765_defconfig           # только CC=clang
#   ./build-clang.sh -t ~/android/toolchains/clang/clang-r416183b/bin
#   ./build-clang.sh -o /tmp/out-clang                    # свой out-каталог
#   SRCCONFIG=out/.config ./build-clang.sh                # готовый .config как база
#   ./build-clang.sh -m -q mt6765_defconfig               # модули, тихо
#
# РЕЗУЛЬТАТ:
#   $OUT/arch/arm64/boot/Image.gz          ядро
#   $OUT/arch/arm64/boot/dts/mediatek/*.dtb
#   $OUT/build.log                         полный лог последней сборки
# ============================================================================
set -euo pipefail

# ---------------------------------------------------------------------------
# Вспомогательные
# ---------------------------------------------------------------------------
die() { echo "ERR: $*" >&2; exit 1; }
log() { echo ">>> $*"; }
usage() { sed -n '3,/^# =\{10,\}$/p' "$0" | sed -e '$d' -e 's/^# \{0,1\}//'; }
need_arg() { if (( $# < 2 )) || [[ -z "$2" ]]; then die "опция $1 требует аргумент"; fi; }

# ---------------------------------------------------------------------------
# Значения по умолчанию
# ---------------------------------------------------------------------------
STAGE="${STAGE:-full}"
TC="${TC:-}"
OUT="${OUT:-}"
SRCCONFIG="${SRCCONFIG:-}"
DEFCONFIG="${DEFCONFIG:-}"
KCFLAGS_EXTRA="${KCFLAGS_EXTRA:-}"
KCPUS="${KCPUS:-$(nproc)}"
CROSS_COMPILE="${CROSS_COMPILE:-aarch64-linux-gnu-}"
DEFCONFIG_GLOB="${DEFCONFIG_GLOB:-mt6765|blossom|bengal}"
REF_DTB="${REF_DTB:-}"
DO_CLEAN=0 BUILD_MODULES=0 DO_MENUCONFIG=0 QUIET=0

# ---------------------------------------------------------------------------
# Разбор аргументов
# ---------------------------------------------------------------------------
while (( $# )); do
  case "$1" in
    -s|--stage)      need_arg "$@"; STAGE="$2"; shift 2 ;;
    --stage=*)       STAGE="${1#*=}"; shift ;;
    -t|--toolchain)  need_arg "$@"; TC="$2"; shift 2 ;;
    --toolchain=*)   TC="${1#*=}"; shift ;;
    -o|--out)        need_arg "$@"; OUT="$2"; shift 2 ;;
    --out=*)         OUT="${1#*=}"; shift ;;
    -c|--clean)      DO_CLEAN=1; shift ;;
    -m|--modules)    BUILD_MODULES=1; shift ;;
    -M|--menuconfig) DO_MENUCONFIG=1; shift ;;
    -q|--quiet)      QUIET=1; shift ;;
    -h|--help)       usage; exit 0 ;;
    -*)              die "неизвестная опция: $1 (-h — справка)" ;;
    *)  [[ -z "$DEFCONFIG" ]] || die "лишний аргумент: $1"
        DEFCONFIG="$1"; shift ;;
  esac
done
case "$STAGE" in
  full|hybrid) ;;
  *) die "STAGE должен быть full или hybrid, а не '$STAGE'" ;;
esac

# ---------------------------------------------------------------------------
# Дерево ядра: ищем рядом со скриптом, иначе — в текущем каталоге
# ---------------------------------------------------------------------------
is_kernel_tree() { [[ -f "$1/Makefile" && -f "$1/scripts/config" && -d "$1/arch/arm64/configs" ]]; }
if [[ -z "${SRCDIR:-}" ]]; then
  script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
  if is_kernel_tree "$script_dir"; then SRCDIR="$script_dir"
  elif is_kernel_tree "$PWD"; then SRCDIR="$PWD"
  else die "не нашёл дерево ядра: запусти из его корня, положи скрипт туда или задай SRCDIR="; fi
fi
cd "$SRCDIR"

# ---------------------------------------------------------------------------
# 0. Тулчейн
# ---------------------------------------------------------------------------
TC="${TC:-$SRCDIR/../proton-clang/bin}"
[[ -d "$TC" ]] || die "каталог тулчейна не найден: $TC (задай -t DIR или TC=.../bin)"
TC="$(cd "$TC" && pwd)"
[[ -x "$TC/clang" ]] || die "clang не найден в $TC (задай -t DIR или TC=.../bin)"
export PATH="$TC:$PATH"

CLANG_VER="$("$TC/clang" --version | head -n1)"
CLANG_MAJ="$("$TC/clang" -dumpversion | head -n1 | cut -d. -f1)"
[[ "$CLANG_MAJ" =~ ^[0-9]+$ ]] || die "не понял версию clang: '$CLANG_MAJ'"

if (( CLANG_MAJ < 11 )) && [[ "$STAGE" == full ]]; then
  log "WARN: clang < 11 не умеет встроенный ассемблер для arm64 — переключаюсь на hybrid"
  STAGE=hybrid
fi
case "$STAGE" in
  full)   [[ -x "$TC/ld.lld" ]] || die "для STAGE=full нужен ld.lld в $TC (или используй -s hybrid)" ;;
  hybrid) for tool in "${CROSS_COMPILE}as" "${CROSS_COMPILE}ld"; do
            command -v "$tool" >/dev/null 2>&1 \
              || die "для STAGE=hybrid нужен $tool в PATH (пакет binutils-aarch64-linux-gnu)"
          done ;;
esac

# ---------------------------------------------------------------------------
# 1. Подавители диагностик НОВЫХ clang на старом вендорном коде.
#    clang 12-14 их не требует; clang>=15 сделал ошибками deprecated-non-prototype,
#    clang>=16 — ещё implicit-function-declaration, implicit-int, int-conversion,
#    incompatible-function-pointer-types, enum-constexpr-conversion.
#    KCFLAGS дописывается в КОНЕЦ KBUILD_CFLAGS -> перекрывает дефолты.
# ---------------------------------------------------------------------------
SUPPRESS=""
if (( CLANG_MAJ >= 16 )); then
  SUPPRESS="-Wno-error=implicit-function-declaration -Wno-error=implicit-int \
-Wno-error=int-conversion -Wno-error=incompatible-function-pointer-types \
-Wno-error=enum-constexpr-conversion"
fi
if (( CLANG_MAJ >= 15 )); then
  SUPPRESS="$SUPPRESS -Wno-error=deprecated-non-prototype"
fi
export KCFLAGS="${SUPPRESS:+$SUPPRESS }$KCFLAGS_EXTRA"

# ---------------------------------------------------------------------------
# 2. defconfig (нужен, только если не задан готовый SRCCONFIG)
# ---------------------------------------------------------------------------
if [[ -z "$DEFCONFIG" && -z "$SRCCONFIG" ]]; then
  DEFCONFIG="$(ls arch/arm64/configs/ | grep -iE "$DEFCONFIG_GLOB" | head -n1 || true)"
  [[ -n "$DEFCONFIG" ]] || die "не нашёл defconfig по маске '$DEFCONFIG_GLOB' в arch/arm64/configs/ — задай имя аргументом"
  log "auto-defconfig: $DEFCONFIG"
fi
if [[ -n "$SRCCONFIG" ]]; then
  [[ -f "$SRCCONFIG" ]] || die "SRCCONFIG не найден: $SRCCONFIG"
fi

# ---------------------------------------------------------------------------
# 3. Out-каталог и стадия сборки
# ---------------------------------------------------------------------------
OUT="${OUT:-$SRCDIR/out-clang}"
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"
LOG="$OUT/build.log"
STAMP="$OUT/.build-stamp"

MK=( O="$OUT" ARCH=arm64 CC="$TC/clang" CROSS_COMPILE="$CROSS_COMPILE" -j"$KCPUS" )   # аргументы make
if [[ "$STAGE" == full ]]; then
  MK+=( LLVM=1 LLVM_IAS=1 )
fi

# Чистый out-каталог ОБЯЗАТЕЛЕН при смене компилятора/стадии/флагов:
# kbuild не отслеживает такие изменения и иначе смешает объекты.
stamp_new="stage=$STAGE
clang=$CLANG_VER
cross=$CROSS_COMPILE
kcflags=$KCFLAGS"
stamp_old="$(cat "$STAMP" 2>/dev/null || true)"
if [[ -f "$OUT/.config" ]] && { (( DO_CLEAN )) || [[ "$stamp_old" != "$stamp_new" ]]; }; then
  log "чищу $OUT (-c, либо сменились компилятор/стадия/флаги)"
  make O="$OUT" ARCH=arm64 mrproper
fi
printf '%s\n' "$stamp_new" > "$STAMP"
: > "$LOG"

log "clang:  $CLANG_VER"
log "stage:  $STAGE"
log "out:    $OUT"
log "config: ${SRCCONFIG:-$DEFCONFIG}"

# make с логом: обычно — терминал + build.log, при -q — только build.log
run() {
  local rc=0
  if (( QUIET )); then
    make "${MK[@]}" "$@" >>"$LOG" 2>&1 || rc=$?
  else
    make "${MK[@]}" "$@" 2>&1 | tee -a "$LOG" || rc=$?
  fi
  if (( rc != 0 )); then
    echo "ERR: make $* завершился с кодом $rc — полный лог: $LOG" >&2
    if (( QUIET )); then tail -n 40 "$LOG" >&2; fi
    exit "$rc"
  fi
}

# ---------------------------------------------------------------------------
# 4. Конфиг
# ---------------------------------------------------------------------------
# SRCCONFIG — ГОТОВЫЙ рабочий .config (слоёный вендорский: defconfig +
# scripts-доработки) вместо голого defconfig из дерева.
if [[ -n "$SRCCONFIG" ]]; then
  log "база конфига: $SRCCONFIG"
  cp "$SRCCONFIG" "$OUT/.config"
  run olddefconfig
else
  run "$DEFCONFIG"
fi

# Предохранители (срабатывают только если опции были включены).
"$SRCDIR/scripts/config" --file "$OUT/.config" \
  -d LTO_CLANG_THIN -d LTO_CLANG_FULL -d CFI_CLANG \
  -d GCC_PLUGINS -d COMPAT_VDSO || true
run olddefconfig

if (( DO_MENUCONFIG )); then
  make "${MK[@]}" menuconfig     # напрямую, без tee — иначе сломается интерфейс
fi

# ---------------------------------------------------------------------------
# 5. Сборка: dtbs + ядро (all = Image.gz на arm64), опционально модули
# ---------------------------------------------------------------------------
TARGETS=( dtbs all )
if (( BUILD_MODULES )); then TARGETS+=( modules ); fi
SECONDS=0
run "${TARGETS[@]}"

# ---------------------------------------------------------------------------
# 6. Итоги и проверки
# ---------------------------------------------------------------------------
echo "=== Готово за ${SECONDS} с: $CLANG_VER ==="
ls -l "$OUT/arch/arm64/boot/Image.gz" 2>/dev/null || echo "WARN: нет $OUT/arch/arm64/boot/Image.gz"
ls -l "$OUT"/arch/arm64/boot/dts/mediatek/*.dtb 2>/dev/null || echo "WARN: нет dtb в arch/arm64/boot/dts/mediatek/"

# Проверка №1: чем реально собран vmlinux
if [[ -f "$OUT/vmlinux" ]] && command -v strings >/dev/null 2>&1; then
  COMP="$(strings "$OUT/vmlinux" | grep -m1 -E -o '(clang|gcc) version [^ )]*' || true)"
  if [[ "$COMP" == "clang"* ]]; then
    log "vmlinux собран: $COMP"
  else
    echo "WARN: в vmlinux не найден clang ('${COMP:-пусто}') — проверь тулчейн"
  fi
fi

# Проверка №2: при смене только компилятора dtb должен совпасть с прежней сборкой
if [[ -n "$REF_DTB" ]]; then
  dtb="$OUT/arch/arm64/boot/dts/mediatek/${REF_DTB##*/}"
  if cmp -s "$REF_DTB" "$dtb"; then
    log "dtb совпадает с эталоном $REF_DTB (байт-в-байт)"
  else
    echo "WARN: dtb отличается от эталона $REF_DTB"
  fi
fi 