#!/usr/bin/env bash
# ============================================================================
# build-clang.sh — сборка mt6765 / 5.10 vendor-ядра (ShadowKernel) на LLVM/Clang
#
# Использование:
#   ./build-clang.sh mt6765_defconfig              # full: clang + lld + IAS
#   STAGE=hybrid ./build-clang.sh mt6765_defconfig # только CC=clang, GNU as/ld
#   TC=~/android/toolchains/clang/clang-r416183b/bin ./build-clang.sh
#   OUT=/tmp/out-clang ./build-clang.sh            # свой out-каталог
#   SRCCONFIG=out/.config ./build-clang.sh         # готовый .config как база
#
# STAGE:
#   full   = LLVM=1 LLVM_IAS=1  (clang + llvm-as + ld.lld) — как GKI
#   hybrid = только CC=clang    (GNU as + GNU ld из системных binutils)
#            фолбэк, если IAS/lld упали на вендорном asm/линкер-скриптах
# ============================================================================
set -euo pipefail

DEFCONFIG="${1:-${DEFCONFIG:-}}"
STAGE="${STAGE:-full}"
OUT="${OUT:-$(pwd)/out-clang}"
TC="${TC:-$(pwd)/../proton-clang/bin}"
KCFLAGS_EXTRA="${KCFLAGS_EXTRA:-}"
KCPUS="${KCPUS:-$(nproc)}"

# ---------------------------------------------------------------------------
# 0. Тулчейн
# ---------------------------------------------------------------------------
[[ -x "$TC/clang" ]] || { echo "ERR: clang не найден в $TC (задай TC=.../bin)"; exit 1; }
export PATH="$TC:$PATH"
CLANG_MAJ="$("$TC/clang" -dumpversion | cut -d. -f1)"
echo ">>> clang $CLANG_MAJ ($("$TC/clang" --version | head -n1))"

# ---------------------------------------------------------------------------
# 1. Подавители диагностик НОВЫХ clang (16+) на старом вендорном коде.
#    clang 12-14 их не требует; вешаются только на clang>=16.
#    KCFLAGS дописывается в КОНЕЦ KBUILD_CFLAGS -> перекрывает дефолты.
# ---------------------------------------------------------------------------
SUPPRESS=""
if (( CLANG_MAJ >= 16 )); then
  SUPPRESS="-Wno-error=implicit-function-declaration -Wno-error=int-conversion \
-Wno-error=incompatible-function-pointer-types -Wno-error=enum-constexpr-conversion"
fi
if (( CLANG_MAJ >= 15 )); then
  SUPPRESS="$SUPPRESS -Wno-error=deprecated-non-prototype"
fi
export KCFLAGS="$SUPPRESS $KCFLAGS_EXTRA"

# ---------------------------------------------------------------------------
# 2. defconfig
# ---------------------------------------------------------------------------
if [[ -z "$DEFCONFIG" ]]; then
  DEFCONFIG="$(ls arch/arm64/configs/ | grep -iE 'mt6765|blossom|bengal' | head -n1 || true)"
  [[ -n "$DEFCONFIG" ]] || { echo "ERR: задай defconfig первым аргументом"; exit 1; }
  echo ">>> auto-defconfig: $DEFCONFIG"
fi

# ---------------------------------------------------------------------------
# 3. Стадия сборки
# ---------------------------------------------------------------------------
case "$STAGE" in
  full)   ARGS=( LLVM=1 LLVM_IAS=1 CROSS_COMPILE=aarch64-linux-gnu- ) ;;
  hybrid) ARGS=( CROSS_COMPILE=aarch64-linux-gnu- ) ;;
  *) echo "ERR: STAGE=full|hybrid"; exit 1 ;;
esac

COMMON=( O="$OUT" ARCH=arm64 CC="$TC/clang" -j"$KCPUS" )

echo ">>> stage : $STAGE"
echo ">>> out   : $OUT"

# Чистый out-каталог ОБЯЗАТЕЛЕН: kbuild не умеет менять компилятор «на лету»
if [[ -d "$OUT" && ! -f "$OUT/.clang-ok" ]]; then
  echo ">>> чищу старый $OUT (смена компилятора)"
  make O="$OUT" ARCH=arm64 mrproper
fi

# ---------------------------------------------------------------------------
# 4. Конфиг
# ---------------------------------------------------------------------------
# Если задан SRCCONFIG — берём ГОТОВЫЙ рабочий .config (слоёный вендорский:
# defconfig + scripts-доработки), а не голый defconfig из дерева:
if [[ -n "${SRCCONFIG:-}" ]]; then
  mkdir -p "$OUT"
  cp "$SRCCONFIG" "$OUT/.config"
  echo ">>> база конфига: $SRCCONFIG"
  make "${COMMON[@]}" olddefconfig
else
  make "${COMMON[@]}" "$DEFCONFIG"
fi

# Предохранители (срабатывают только если опции были включены):
scripts/config --file "$OUT/.config" \
  -d LTO_CLANG_THIN -d LTO_CLANG_FULL -d CFI_CLANG \
  -d GCC_PLUGINS -d COMPAT_VDSO 2>/dev/null || true
make "${COMMON[@]}" olddefconfig

make "${COMMON[@]}" "${ARGS[@]}" dtbs

# ---------------------------------------------------------------------------
# 5. Ядро
# ---------------------------------------------------------------------------
make "${COMMON[@]}" "${ARGS[@]}" 2>&1 | tee "$OUT/build.log"
touch "$OUT/.clang-ok"

echo "=== Готово: $("$TC/clang" --version | head -n1) ==="
ls -l "$OUT/arch/arm64/boot/Image.gz" || true
ls -l "$OUT/arch/arm64/boot/dts/mediatek/"*.dtb || true

# sanity-check №1: бинарь собран именно clang'ом
strings "$OUT/vmlinux" | grep -m1 -i "clang version" || true

# sanity-check №2: dtb ДОЛЖЕН совпасть байт-в-байт с прежней сборкой
# cmp "$OUT/arch/arm64/boot/dts/mediatek/mt6765.dtb" out/arch/arm64/boot/dts/mediatek/mt6765.dtb