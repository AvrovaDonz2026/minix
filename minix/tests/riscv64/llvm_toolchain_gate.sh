#!/bin/bash
#
# LLVM/clang functional gate for MINIX/riscv64.
#
# Supports legacy LLVM 3.6.1 (frontend-only RISC-V) and modern CMake LLVM
# 18+ (full RISC-V codegen backend).
#
# Layers:
#   host     TOOLDIR clang/tblgen frontend, IR, RISC-V/Minix macros
#            and i586-elf32-minix when the wrapper is installed
#   destdir  guest clang ELF payload; /usr/bin/cc stays gcc;
#            libc++ must not install __mutex_base over libstdc++;
#            clang embeds static libstdc++/libgcc (no NEEDED libstdc++.so)
#   guest    QEMU: clang --version, -dM, -emit-llvm; LLVM 18+ also tests -c.
#            LLVM_GATE_CROSS_RUN=1 adds the real hosted chain here: host
#            LLVM 18/clang object -> MINIX GNU gcc/GNU ld link -> base64
#            transport -> uudecode install -> run on this same boot
#            (guest LLVM 3.6.1 stays syntax/IR only: no RISC-V backend).
#            Cross-run also builds+runs, in the same boot: clang-driver
#            invocation through GNU ld (-fuse-ld=bfd, -nostdlib + explicit
#            CRT/libs; NOT default hosted autodetection), a no-STL C++
#            object (codegen/class/template ABI only; NOT libstdc++,
#            exceptions, RTTI or STL) via GNU gcc link, an explicit LLD
#            link and a clang -fuse-ld=lld link (integer probe; see
#            run_guest_layer for the lp64d/LLD and baremetal limits).
#
# Exit codes:
#   0 = pass
#   1 = fail
#   2 = skip (selected layers missing; not used with --require)
#

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
MINIX_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)"

QEMU_SCRIPT="${MINIX_ROOT}/minix/scripts/qemu-riscv64.sh"
RUNTIME_PROBE="${SCRIPT_DIR}/qemu_runtime_probe.py"

MODE="all"
REQUIRE=""
TOOLDIR="${TOOLDIR:-}"
DESTDIR="${DESTDIR:-}"
KERNEL="${KERNEL:-}"
DISK_IMAGE="${SMOKE_DISK_IMAGE:-}"
TIMEOUT="${NATIVE_GATE_TIMEOUT:-180}"
CMD_TIMEOUT="${NATIVE_GATE_CMD_TIMEOUT:-60}"
CLANG_TARGET="${LLVM_CLANG_TARGET:-riscv64-elf32-minix}"
X86_CLANG_TARGET="${LLVM_X86_CLANG_TARGET:-i586-elf32-minix}"

passed=0
failed=0
skipped=0
known=0

usage() {
  cat <<'USAGE'
Usage: llvm_toolchain_gate.sh [options]

Options:
  --mode host|destdir|guest|all
                         Which layers to run (default: all)
  --require host|destdir|guest|all
                         Fail instead of skip when a selected layer
                         is missing its inputs
  --tooldir <path>       Host TOOLDIR (default: auto-detect)
  --destdir <path>       DESTDIR root (default: auto-detect)
  --kernel <path>        Kernel for guest layer (default: auto-detect)
  --disk-image <path>    Disk image for guest layer
  --qemu-script <path>   QEMU launcher
  --timeout <sec>        Guest prompt timeout (default: 180)
  --cmd-timeout <sec>    Guest per-command timeout (default: 60)
  --target <triple>      Primary clang target (default: riscv64-elf32-minix)
  --x86-target <triple>  x86 MINIX clang target (default: i586-elf32-minix)
  -h, --help             Show this help
USAGE
}

log() { echo "[llvm-gate] $*"; }
log_pass() { echo "[llvm-gate] PASS: $*"; passed=$((passed + 1)); }
log_fail() { echo "[llvm-gate] FAIL: $*" >&2; failed=$((failed + 1)); }
log_skip() { echo "[llvm-gate] SKIP: $*"; skipped=$((skipped + 1)); }
log_known() { echo "[llvm-gate] KNOWN: $*"; known=$((known + 1)); }

detect_llvm_generation() {
  local verfile="$1"
  if grep -Eqi 'clang[[:space:]]+version[[:space:]]+3\.6' "$verfile"; then
    echo "legacy"
  elif grep -Eqi 'clang[[:space:]]+version[[:space:]]+1[0-9]' "$verfile"; then
    echo "modern"
  else
    echo "unknown"
  fi
}

want_mode() {
  case "$MODE" in
    all) return 0 ;;
    "$1") return 0 ;;
    *) return 1 ;;
  esac
}

want_require() {
  case "$REQUIRE" in
    all) return 0 ;;
    "$1") return 0 ;;
    *) return 1 ;;
  esac
}

pick_best_tooldir() {
  local best="" best_mt=0 d mt

  for d in "$@"; do
    [ -d "$d" ] || continue
    [ -x "$d/bin/nbmake" ] || continue
    if [ ! -x "$d/bin/riscv64-elf32-minix-clang" ] && \
       [ ! -x "$d/bin/riscv64-elf32-minix-gcc" ]; then
      continue
    fi
    mt=$(stat -c %Y "$d" 2>/dev/null || echo 0)
    if [ -z "$best" ] || [ "$mt" -ge "$best_mt" ]; then
      best="$d"
      best_mt="$mt"
    fi
  done
  printf '%s' "$best"
}

detect_tooldir() {
  if [ -n "$TOOLDIR" ] && [ -d "$TOOLDIR" ]; then
    echo "$TOOLDIR"
    return 0
  fi
  pick_best_tooldir \
    "$MINIX_ROOT"/obj.intrgcc/tooldir.* \
    "$MINIX_ROOT"/obj/tooldir.*
}

detect_destdir() {
  if [ -n "$DESTDIR" ] && [ -d "$DESTDIR" ]; then
    echo "$DESTDIR"
    return 0
  fi
  local c
  for c in \
    "${MINIX_ROOT}/obj.intrgcc/destdir.evbriscv64" \
    "${MINIX_ROOT}/obj/destdir.evbriscv64"; do
    if [ -d "$c" ]; then
      echo "$c"
      return 0
    fi
  done
  return 1
}

detect_kernel() {
  if [ -n "$KERNEL" ] && [ -f "$KERNEL" ]; then
    echo "$KERNEL"
    return 0
  fi
  local c
  for c in \
    "${MINIX_ROOT}/obj.intrgcc/minix/kernel/kernel" \
    "${MINIX_ROOT}/minix/kernel/obj/kernel" \
    "${MINIX_ROOT}/obj/minix/kernel/kernel"; do
    if [ -f "$c" ]; then
      echo "$c"
      return 0
    fi
  done
  return 1
}

find_host_bin() {
  local dir="$1"
  shift
  local name
  for name in "$@"; do
    if [ -x "${dir}/bin/${name}" ]; then
      echo "${dir}/bin/${name}"
      return 0
    fi
  done
  return 1
}
# Echo the GNU-ld _gp value for an LLD-linked probe: the address MINIX's
# GNU ld script assigns (_gp = .sdata + 0x800). Callers prefer asking LLD
# itself (--defsym=_gp=ADDR(.sdata)+0x800, single pass); this fallback
# derives it from a dummy-_gp pass-1 link via readelf. Section numbers
# vary ([ 5] vs [15]), so strip the leading bracket field first, then
# take name/type/address positionally and require an exact .sdata match.
# Args: readelf, elf.
lld_gp_for() {
  local readelf="$1" elf="$2" addr
  [ -n "$readelf" ] && [ -x "$readelf" ] || return 1
  addr="$("$readelf" -W -S "$elf" 2>/dev/null | awk '
    /^[[:space:]]*\[[[:space:]]*[0-9]+\][[:space:]]/ {
      sub(/^[[:space:]]*\[[[:space:]]*[0-9]+\][[:space:]]+/, "")
      if ($1 == ".sdata") { print $3; exit }
    }')"
  [ -n "$addr" ] || return 1
  case "$addr" in *[!0-9a-fA-F]*) return 1 ;; esac
  printf '0x%x' $((0x$addr + 0x800))
}

host_machine_of() {
  local bin="$1"
  local readelf="$2"
  local out=""

  if [ -n "$readelf" ] && [ -x "$readelf" ]; then
    out="$("$readelf" -h "$bin" 2>/dev/null | awk -F: '/Machine:/ {print $2; exit}')"
    out="${out#"${out%%[![:space:]]*}"}"
    if [ -n "$out" ]; then
      echo "$out"
      return 0
    fi
  fi
  if command -v file >/dev/null 2>&1; then
    file -b "$bin" 2>/dev/null || true
    return 0
  fi
  return 1
}

elf_has_interp() {
  local bin="$1"
  local readelf="$2"

  [ -n "$readelf" ] && [ -x "$readelf" ] || return 1
  "$readelf" -l "$bin" 2>/dev/null | grep -q 'INTERP'
}

elf_needs_shared() {
  local bin="$1"
  local readelf="$2"
  local soname="$3"

  [ -n "$readelf" ] && [ -x "$readelf" ] || return 1
  "$readelf" -d "$bin" 2>/dev/null | grep -Fq "Shared library: [$soname]"
}

object_matches_arch() {
  local machine="$1"
  local arch="$2"

  case "$arch" in
    riscv)
      case "$machine" in
        *RISC-V*|*RiscV*|*riscv*) return 0 ;;
      esac
      ;;
    x86)
      case "$machine" in
        *80386*|*i386*|*i686*|*x86*) return 0 ;;
      esac
      ;;
  esac
  return 1
}

run_host_target_checks() {
  local label="$1"
  local clang="$2"
  local clangxx="$3"
  local target="$4"
  local arch="$5"
  local llvm_gen="$6"
  local readelf="$7"
  local tmp="$8"
  local src="$9"
  local macros ir cxxir obj stderrf machine rc

  log "host target ${label}: ${target}"

  macros="${tmp}/${label}-macros.h"
  if ! "$clang" -target "$target" -ffreestanding -nostdinc \
      -dM -E -x c /dev/null >"$macros" 2>"${tmp}/${label}-macros.err"; then
    log_fail "${label}: clang -dM -E -target ${target}"
    cat "${tmp}/${label}-macros.err" >&2 || true
  else
    case "$arch" in
      riscv)
        if grep -q '#define __riscv ' "$macros" && \
           grep -Eq '#define __riscv_xlen 64' "$macros"; then
          log_pass "${label}: clang RISC-V macros (__riscv, __riscv_xlen 64)"
        else
          log_fail "${label}: clang RISC-V macros missing from -dM output"
          grep -E '__riscv|__minix' "$macros" >&2 || true
        fi
        ;;
      x86)
        if grep -Eq '#define __i386(__)? 1' "$macros"; then
          log_pass "${label}: clang x86 macros (__i386)"
        else
          log_fail "${label}: clang x86 macros missing from -dM output"
          grep -E '__i386|__minix' "$macros" >&2 || true
        fi
        ;;
    esac
    if grep -Eq '#define __minix(__)? 3' "$macros" || \
       grep -q '#define __Minix__ 3' "$macros"; then
      log_pass "${label}: clang Minix macros (__minix)"
    else
      log_fail "${label}: clang Minix macros missing from -dM output"
      grep -E '__minix|__Minix' "$macros" >&2 || true
    fi
  fi

  if "$clang" -target "$target" -ffreestanding -nostdinc \
      -fsyntax-only -x c "$src" 2>"${tmp}/${label}-syntax.err"; then
    log_pass "${label}: clang -fsyntax-only freestanding C"
  else
    log_fail "${label}: clang -fsyntax-only"
    cat "${tmp}/${label}-syntax.err" >&2 || true
  fi

  printf '#define V 9\nV\n' >"${tmp}/${label}-pp.c"
  if "$clang" -target "$target" -E -P -nostdinc "${tmp}/${label}-pp.c" \
      >"${tmp}/${label}-pp.out" 2>"${tmp}/${label}-pp.err" && \
     grep -q '9' "${tmp}/${label}-pp.out"; then
    log_pass "${label}: clang -E preprocessor"
  else
    log_fail "${label}: clang -E preprocessor"
    cat "${tmp}/${label}-pp.err" >&2 || true
  fi

  ir="${tmp}/${label}-add.ll"
  set +e
  "$clang" -target "$target" -ffreestanding -nostdinc \
      -emit-llvm -S -x c "$src" -o "$ir" 2>"${tmp}/${label}-ir.err"
  rc=$?
  set -e
  if [ "$rc" -eq 0 ] && grep -Eq 'define[[:space:]].*@add' "$ir"; then
    log_pass "${label}: clang -emit-llvm -S (C IR)"
  elif [ "$rc" -eq 0 ]; then
    log_fail "${label}: clang -emit-llvm produced IR without @add"
    head -n 40 "$ir" >&2 || true
  else
    log_fail "${label}: clang -emit-llvm -S failed (legacy 3.6.1: IR only, no skip)"
    cat "${tmp}/${label}-ir.err" >&2 || true
  fi

  cxxir="${tmp}/${label}-add.ll.cpp"
  if [ -n "$clangxx" ]; then
    if "$clangxx" -target "$target" -ffreestanding -nostdinc \
        -emit-llvm -S -x c++ "$src" -o "$cxxir" 2>"${tmp}/${label}-cxxir.err"; then
      if grep -Eq 'define[[:space:]].*@' "$cxxir"; then
        log_pass "${label}: clang++ -emit-llvm -S (C++ IR)"
      else
        log_fail "${label}: clang++ -emit-llvm produced empty-looking IR"
      fi
    else
      if grep -Eqi 'no available targets|unable to create target' \
           "${tmp}/${label}-cxxir.err"; then
        log_pass "${label}: clang++ -emit-llvm skipped (no backend, expected)"
      else
        log_fail "${label}: clang++ -emit-llvm -S"
        cat "${tmp}/${label}-cxxir.err" >&2 || true
      fi
    fi
  fi

  obj="${tmp}/${label}-add.o"
  stderrf="${tmp}/${label}-c.err"
  set +e
  "$clang" -target "$target" -ffreestanding -nostdinc \
    -c -x c "$src" -o "$obj" >"$stderrf" 2>&1
  rc=$?
  set -e
  if [ "$rc" -ge 128 ]; then
    log_fail "${label}: clang -c crashed (rc=${rc})"
    cat "$stderrf" >&2 || true
  elif [ "$llvm_gen" = "modern" ]; then
    if [ "$rc" -eq 0 ] && [ -s "$obj" ]; then
      machine="$(host_machine_of "$obj" "$readelf" || true)"
      if object_matches_arch "$machine" "$arch"; then
        log_pass "${label}: clang -c emitted ${arch} object (LLVM modern backend)"
      else
        log_fail "${label}: clang -c succeeded but object is not ${arch} (${machine})"
      fi
    else
      log_fail "${label}: clang -c failed on modern LLVM (expected ${arch} object)"
      cat "$stderrf" >&2 || true
    fi
  elif [ "$rc" -eq 0 ] && [ -s "$obj" ]; then
    machine="$(host_machine_of "$obj" "$readelf" || true)"
    if object_matches_arch "$machine" "$arch"; then
      log_fail "${label}: clang -c emitted a ${arch} object; legacy 3.6.1 has no backend"
    else
      log_fail "${label}: clang -c unexpectedly succeeded (machine='${machine}')"
    fi
    cat "$stderrf" >&2 || true
  else
    log_pass "${label}: clang -c does not emit ${arch} objects (legacy 3.6.1, expected)"
  fi
}

run_host_layer() {
  local tooldir clang clangxx clangcpp tblgen ctblgen readelf
  local tmp macros ir cxxir obj stderrf src
  local machine llvm_gen x86_clang x86_clangxx

  tooldir="$(detect_tooldir || true)"
  if [ -z "$tooldir" ]; then
    if want_require host; then
      log_fail "host TOOLDIR not found (required)"
    else
      log_skip "host TOOLDIR not found"
    fi
    return 0
  fi

  clang="$(find_host_bin "$tooldir" riscv64-elf32-minix-clang || true)"
  if [ -z "$clang" ]; then
    if want_require host; then
      log_fail "host clang missing under $tooldir/bin"
    else
      log_skip "host clang missing under $tooldir/bin"
    fi
    return 0
  fi

  clangxx="$(find_host_bin "$tooldir" riscv64-elf32-minix-clang++ || true)"
  clangcpp="$(find_host_bin "$tooldir" riscv64-elf32-minix-clang-cpp || true)"
  tblgen="$(find_host_bin "$tooldir" nbllvm-tblgen-cmake nbllvm-tblgen llvm-tblgen || true)"
  ctblgen="$(find_host_bin "$tooldir" nbclang-tblgen-cmake nbclang-tblgen clang-tblgen || true)"
  readelf="$(find_host_bin "$tooldir" riscv64-elf32-minix-readelf readelf || true)"

  log "host tooldir: $tooldir"
  log "host clang: $clang"

  tmp="$(mktemp -d)"
  # shellcheck disable=SC2064
  trap 'rm -rf "$tmp"; trap - RETURN' RETURN
  src="${tmp}/add.c"
  printf 'int add(int a, int b) { return a + b; }\n' >"$src"

  if ! "$clang" --version >"${tmp}/clang.ver" 2>&1; then
    log_fail "clang --version"
    cat "${tmp}/clang.ver" >&2 || true
    return 0
  fi
  llvm_gen="$(detect_llvm_generation "${tmp}/clang.ver")"
  case "$llvm_gen" in
    legacy)
      log_pass "clang --version (LLVM 3.6 legacy frontend)"
      ;;
    modern)
      log_pass "clang --version (LLVM modern with RISC-V backend)"
      ;;
    *)
      log_fail "clang --version is not a supported LLVM/clang (3.6 or 10+)"
      cat "${tmp}/clang.ver" >&2 || true
      ;;
  esac

  if [ -n "$clangxx" ]; then
    if "$clangxx" --version >/dev/null 2>&1; then
      log_pass "clang++ --version"
    else
      log_fail "clang++ --version"
    fi
  else
    log_fail "clang++ missing (tools should install the symlink)"
  fi

  if [ -n "$clangcpp" ]; then
    if "$clangcpp" --version >/dev/null 2>&1; then
      log_pass "clang-cpp --version"
    else
      log_fail "clang-cpp --version"
    fi
  else
    log_fail "clang-cpp missing (tools should install the symlink)"
  fi

  if [ -n "$tblgen" ]; then
    if "$tblgen" -help >"${tmp}/tblgen.help" 2>&1 || \
       "$tblgen" --help >"${tmp}/tblgen.help" 2>&1; then
      if grep -Eqi 'tblgen|tablegen' "${tmp}/tblgen.help"; then
        log_pass "llvm-tblgen help ($(basename "$tblgen"))"
      else
        log_fail "llvm-tblgen help output missing tblgen text"
        head -n 20 "${tmp}/tblgen.help" >&2 || true
      fi
    else
      log_fail "llvm-tblgen -help"
    fi
  else
    log_fail "llvm-tblgen missing (nbllvm-tblgen)"
  fi

  if [ -n "$ctblgen" ]; then
    if "$ctblgen" -help >/dev/null 2>&1 || "$ctblgen" --help >/dev/null 2>&1; then
      log_pass "clang-tblgen help ($(basename "$ctblgen"))"
    else
      log_fail "clang-tblgen -help"
    fi
  else
    log_fail "clang-tblgen missing (nbclang-tblgen)"
  fi

  machine="$(host_machine_of "$clang" "$readelf" || true)"
  case "$machine" in
    *RISC-V*|*RiscV*|*riscv*)
      log_fail "host clang is a RISC-V binary ($machine); expected a host toolchain"
      ;;
    "")
      log_skip "could not classify host clang machine"
      ;;
    *)
      log_pass "host clang is a host binary ($machine)"
      ;;
  esac

  run_host_target_checks "riscv64" "$clang" "$clangxx" "$CLANG_TARGET" \
    riscv "$llvm_gen" "$readelf" "$tmp" "$src"

  x86_clang="$(find_host_bin "$tooldir" i586-elf32-minix-clang || true)"
  x86_clangxx="$(find_host_bin "$tooldir" i586-elf32-minix-clang++ || true)"
  if [ -n "$x86_clang" ]; then
    run_host_target_checks "i586" "$x86_clang" "$x86_clangxx" "$X86_CLANG_TARGET" \
      x86 "$llvm_gen" "$readelf" "$tmp" "$src"
  elif want_require host; then
    log_fail "host i586-elf32-minix-clang missing under $tooldir/bin"
  else
    log_skip "host i586-elf32-minix-clang missing (x86 MINIX cross-compile)"
  fi
}

run_destdir_layer() {
  local root clang clangxx clangcpp cc gcc readelf machine target

  root="$(detect_destdir || true)"
  if [ -z "$root" ]; then
    if want_require destdir; then
      log_fail "DESTDIR not found (required)"
    else
      log_skip "DESTDIR not found"
    fi
    return 0
  fi

  log "destdir: $root"

  clang="${root}/usr/bin/clang"
  clangxx="${root}/usr/bin/clang++"
  clangcpp="${root}/usr/bin/clang-cpp"
  cc="${root}/usr/bin/cc"
  gcc="${root}/usr/bin/gcc"

  if [ -x "$clang" ]; then
    log_pass "DESTDIR usr/bin/clang"
  else
    log_fail "DESTDIR missing usr/bin/clang"
  fi
  if [ -e "$clangxx" ]; then
    log_pass "DESTDIR usr/bin/clang++"
  else
    log_fail "DESTDIR missing usr/bin/clang++"
  fi
  if [ -e "$clangcpp" ]; then
    log_pass "DESTDIR usr/bin/clang-cpp"
  else
    log_fail "DESTDIR missing usr/bin/clang-cpp"
  fi

  if [ ! -x "$cc" ] && [ ! -x "$gcc" ]; then
    log_fail "DESTDIR missing usr/bin/cc and usr/bin/gcc"
  else
    log_pass "DESTDIR native gcc/cc present"
  fi

  if [ -L "$cc" ]; then
    target="$(readlink "$cc" 2>/dev/null || true)"
    case "$target" in
      *clang*)
        log_fail "usr/bin/cc symlink points at clang (${target}); RISC-V cc must stay gcc"
        ;;
      *)
        log_pass "usr/bin/cc is not a clang symlink (${target:-unknown})"
        ;;
    esac
  elif [ -x "$cc" ] && [ -x "$clang" ]; then
    if cmp -s "$cc" "$clang"; then
      log_fail "usr/bin/cc is identical to clang; RISC-V cc must stay gcc"
    else
      log_pass "usr/bin/cc is distinct from clang"
    fi
  fi

  readelf="$(find_host_bin "$(detect_tooldir || true)" \
    riscv64-elf32-minix-readelf readelf || true)"
  if [ -e "${root}/usr/include/c++/__mutex_base" ]; then
    log_fail "DESTDIR has libc++ __mutex_base; MKLIBCXX must stay no on riscv64 (shadows libstdc++ / pulls pthread.h)"
  else
    log_pass "DESTDIR has no libc++ __mutex_base"
  fi

  if [ -x "$clang" ]; then
    machine="$(host_machine_of "$clang" "$readelf" || true)"
    case "$machine" in
      *RISC-V*|*RiscV*|*riscv*)
        log_pass "DESTDIR clang is RISC-V ELF (${machine})"
        ;;
      "")
        if want_require destdir; then
          log_fail "could not read DESTDIR clang ELF machine"
        else
          log_skip "could not read DESTDIR clang ELF machine"
        fi
        ;;
      *)
        log_fail "DESTDIR clang is not RISC-V ELF (${machine})"
        ;;
    esac
  fi

  if [ -x "${root}/usr/libexec/ld.elf_so" ] || [ -x "${root}/libexec/ld.elf_so" ]; then
    log_pass "DESTDIR ld.elf_so present (usr/libexec or libexec)"
  else
    log_fail "DESTDIR missing ld.elf_so under usr/libexec or libexec (MKPIC/MKPICINSTALL)"
  fi

  if [ -e "${root}/usr/lib/libgcc_s.so" ]; then
    log_pass "DESTDIR libgcc_s.so present"
  else
    log_fail "DESTDIR missing usr/lib/libgcc_s.so"
  fi

  if [ -x "$clang" ] && [ -n "$readelf" ]; then
    if elf_has_interp "$clang" "$readelf"; then
      log_pass "DESTDIR clang is dynamically linked"
    else
      log_fail "DESTDIR clang is not dynamically linked (expected PT_INTERP)"
    fi
    if elf_needs_shared "$clang" "$readelf" "libstdc++.so.6"; then
      log_fail "DESTDIR clang lists NEEDED libstdc++.so (guest LLVM embeds static libstdc++ in link.mk)"
    else
      log_pass "DESTDIR clang has no NEEDED libstdc++.so"
    fi
  fi
}

run_guest_layer() {
  local root kern disk probe_cmdtsv="" probe_cmdfile=""
  # shellcheck disable=SC2064
  trap 'rm -f "$probe_cmdtsv" "$probe_cmdfile"; trap - RETURN' RETURN

  root="$(detect_destdir || true)"
  kern="$(detect_kernel || true)"
  disk="$DISK_IMAGE"

  if [ ! -x "$QEMU_SCRIPT" ]; then
    if want_require guest; then
      log_fail "qemu script not executable: $QEMU_SCRIPT"
    else
      log_skip "qemu script not executable"
    fi
    return 0
  fi
  if [ ! -f "$RUNTIME_PROBE" ]; then
    if want_require guest; then
      log_fail "runtime probe missing: $RUNTIME_PROBE"
    else
      log_skip "runtime probe missing"
    fi
    return 0
  fi
  if [ -z "$kern" ] || [ ! -f "$kern" ]; then
    if want_require guest; then
      log_fail "kernel not found (required for guest clang)"
    else
      log_skip "kernel not found"
    fi
    return 0
  fi
  if [ -z "$root" ] || [ ! -d "$root" ]; then
    if want_require guest; then
      log_fail "DESTDIR not found (required for guest clang)"
    else
      log_skip "DESTDIR not found"
    fi
    return 0
  fi
  if [ -z "$disk" ]; then
    if want_require guest; then
      log_fail "disk image not provided (required for guest clang)"
    else
      log_skip "disk image not provided"
    fi
    return 0
  fi
  if [ ! -f "$disk" ]; then
    if want_require guest; then
      log_fail "disk image not found: $disk"
    else
      log_skip "disk image not found"
    fi
    return 0
  fi
  if [ ! -x "${root}/usr/bin/clang" ]; then
    if want_require guest; then
      log_fail "DESTDIR has no usr/bin/clang; guest layer cannot run"
    else
      log_skip "DESTDIR has no usr/bin/clang"
    fi
    return 0
  fi

  log "guest kernel: $kern"
  log "guest destdir: $root"
  log "guest disk: $disk"

  # /usr must be writable for writing fresh IR (lt.c/lt.ll);
  # the existing prepare_usr_mount* sequence mounts a writable /usr.  Clear
  # stale outputs before emitting so old files can never satisfy checks; a
  # failed redirect/report then fails its own step with no extra probes.
  local guest_cmds=(
    'prepare_usr_umount=/bin/umount /usr >/dev/null 2>&1 || true'
    'prepare_usr_mount_stage1=[ -x /usr/bin/clang ] || /bin/mount -t ext2 /dev/c0d0p2 /usr'
    'prepare_usr_mount_stage2=[ -x /usr/bin/clang ] || /bin/mount -t ext2 /dev/c0d1p2 /usr || true'
    'prepare_usr_check=/bin/mount | /bin/grep /usr >/dev/null || (/bin/mount; false)'
    'llvm_clang_detect=test -x /usr/bin/clang'
    'llvm_clangxx_detect=test -e /usr/bin/clang++'
    'llvm_clang_version=/usr/bin/clang --version >/usr/lt_ver.txt && test -s /usr/lt_ver.txt'
    'llvm_cc_is_gcc=test -x /usr/bin/gcc || test -x /usr/bin/cc'
    'llvm_src_prep=: >/usr/lt.ll && : >/usr/lt_ir.err && printf "int add(int a,int b){return a+b;}\n" >/usr/lt.c'
    'llvm_syntax=/usr/bin/clang -ffreestanding -nostdinc -fsyntax-only /usr/lt.c'
    'llvm_macros=/usr/bin/clang -ffreestanding -nostdinc -dM -E -x c /dev/null >/usr/lt_m.h'
    'llvm_macros_riscv=grep __riscv /usr/lt_m.h >/dev/null'
    'llvm_emit_ir=/usr/bin/clang -ffreestanding -nostdinc -emit-llvm -S /usr/lt.c -o /usr/lt.ll'
    'llvm_emit_ir_ok=grep -Eq "define[[:space:]].*@add" /usr/lt.ll'
  )

  # Opt-in LLVM_GATE_CROSS_RUN=1: run the real host cross toolchain here
  # (NOT the guest 3.6.1 clang, which has no RISC-V backend). Four
  # payloads are built on the host and run on this same guest boot:
  #   gnu-c    clang -c (lp64d) -> MINIX GNU gcc/GNU ld link
  #   driver-c clang driver link via GNU ld (-fuse-ld=bfd,
  #            -nostdlib + explicit crt, -B gnubin for riscv ld.bfd)
  #   cxx-gnu  clang++ -c (no-STL, -fno-exceptions -fno-rtti) ->
  #            MINIX GNU gcc link (GNU ld 2.23.2 cannot read clang's
  #            R_RISCV_SUB32 (0x39) reloc in default eh_frame; suppression avoids it)
  #   lld-int  clang -c (-mabi=lp64, integer probe) -> explicit LLD link
  #            AND clang -fuse-ld=lld link (same two-pass _gp recipe)
  # cxx-gnu scope is exactly this no-STL probe: codegen/class/template
  # ABI plus GNU gcc linking. It does NOT validate libstdc++, STL
  # headers/containers, exceptions or RTTI (the packaged sysroot does
  # ship libstdc++ -- workflow step 14 requires it -- but no cross-run
  # probe consumes STL). The probe declares its tiny C surface itself.
  # KNOWN limits, reported (never counted as PASS):
  #   * bare clang --sysroot link: clang treats riscv64-elf32-minix as
  #     baremetal (LLD, -Bstatic, baremetal -L paths, -lc -lm -lgcc,
  #     no crt0) -> "unable to find library -lc/-lm/-lgcc".
  #   * LLD with an lp64d object: "cannot link object files with
  #     different floating-point ABI" (clang tag 0x4 vs GCC crt tag 0x0;
  #     no LLD flag relaxes it). FP code also cannot reuse the lp64/
  #     LLD recipe against the lp64d libc. LLD needs --image-base
  #     0x800000, --no-dynamic-linker, -z norelro, --build-id=none and
  #     a two-pass _gp (see lld_gp_for); default LLD output exceeds
  #     MINIX libexec's 512-byte phdr window (exec_elf.c SECTOR_SIZE).
  if [ "${LLVM_GATE_CROSS_RUN:-0}" = "1" ]; then
    local cross_tooldir cross_clang cross_clangxx cross_gcc cross_lld cross_readelf
    local cross_src cross_libgcc_dir cross_gnubin
    cross_tooldir="$(detect_tooldir || true)"
    cross_clang="$(find_host_bin "$cross_tooldir" riscv64-elf32-minix-clang || true)"
    cross_clangxx="$(find_host_bin "$cross_tooldir" riscv64-elf32-minix-clang++ || true)"
    cross_gcc="$(find_host_bin "$cross_tooldir" riscv64-elf32-minix-gcc || true)"
    cross_lld="$(find_host_bin "$cross_tooldir" riscv64-elf32-minix-ld.lld ld.lld || true)"
    cross_readelf="$(find_host_bin "$cross_tooldir" riscv64-elf32-minix-readelf readelf || true)"
    if [ ! -x "$cross_clang" ]; then
      log_fail "LLVM_GATE_CROSS_RUN=1: missing riscv64-elf32-minix-clang under ${cross_tooldir:-no TOOLDIR}/bin"
      return 0
    fi
    if [ ! -x "$cross_gcc" ]; then
      log_fail "LLVM_GATE_CROSS_RUN=1: missing riscv64-elf32-minix-gcc under ${cross_tooldir:-no TOOLDIR}/bin"
      return 0
    fi
    if [ ! -x "$cross_clangxx" ]; then
      log_fail "LLVM_GATE_CROSS_RUN=1: missing riscv64-elf32-minix-clang++ under ${cross_tooldir:-no TOOLDIR}/bin"
      return 0
    fi
    if [ ! -x "$cross_lld" ]; then
      log_fail "LLVM_GATE_CROSS_RUN=1: missing riscv64-elf32-minix-ld.lld (LLD) under ${cross_tooldir:-no TOOLDIR}/bin"
      return 0
    fi
    if [ ! -x "$cross_readelf" ]; then
      log_fail "LLVM_GATE_CROSS_RUN=1: missing riscv64-elf32-minix-readelf under ${cross_tooldir:-no TOOLDIR}/bin"
      return 0
    fi
    if [ ! -f "$root/usr/lib/crt0.o" ] || [ ! -f "$root/usr/lib/libc.a" ]; then
      log_fail "LLVM_GATE_CROSS_RUN=1: sysroot missing usr/lib/crt0.o and/or usr/lib/libc.a under $root"
      return 0
    fi
    cross_libgcc_dir="$(dirname "$("$cross_gcc" --sysroot="$root" -print-libgcc-file-name 2>/dev/null || true)")"
    if [ -z "$cross_libgcc_dir" ] || [ ! -f "$cross_libgcc_dir/libgcc.a" ]; then
      log_fail "LLVM_GATE_CROSS_RUN=1: MINIX libgcc.a not found via gcc -print-libgcc-file-name"
      return 0
    fi

    if ! cross_src="$(mktemp -d "${TMPDIR:-/tmp}/llvm-gate-cross.XXXXXX")"; then
      log_fail "LLVM_GATE_CROSS_RUN=1: mktemp failed"
      return 0
    fi
    trap 'rm -rf "$cross_src"; rm -f "$probe_cmdtsv" "$probe_cmdfile"; trap - RETURN' RETURN
    cross_gnubin="$cross_src/gnubin"
    mkdir -p "$cross_gnubin"
    local ld_abs=""
    ld_abs="$(readlink -f "$(find_host_bin "$cross_tooldir" riscv64-elf32-minix-ld)" 2>/dev/null || true)"
    if [ -z "$ld_abs" ] || [ ! -x "$ld_abs" ]; then
      log_fail "LLVM_GATE_CROSS_RUN=1: cannot resolve riscv64-elf32-minix-ld to an absolute executable"
      return 0
    fi
    ln -s "$ld_abs" "$cross_gnubin/ld"
    ln -s "$ld_abs" "$cross_gnubin/ld.bfd"
    cat >"$cross_src/lt.c" <<'EOF'
#include <stdio.h>
#include <stdlib.h>
int main(int argc, char **argv) {
  if (argc != 3 || strtod(argv[1], NULL) != 1.25 || strtold(argv[2], NULL) != 3.5L)
    return 1;
  return puts("clang-hello: libc ABI OK") < 0;
}
EOF
    cat >"$cross_src/lt_int.c" <<'EOF'
#include <stdio.h>
#include <string.h>
int main(int argc, char **argv) {
  if (argc != 2 || strcmp(argv[1], "42") != 0) return 1;
  return puts("lld-int: OK") < 0;
}
EOF
    cat >"$cross_src/lt_cxx.cc" <<'EOF'
// No-STL C++ probe: declare the tiny C surface used (sysroot has no
// usable cross libstdc++ headers for clang++/g++; see gate header).
extern "C" {
int printf(const char *, ...);
}
class Acc {
public:
  explicit Acc(int v) : v_(v) {}
  int get() const { return v_; }
  int bump(int d) { v_ += d; return v_; }
private:
  int v_;
};
template <typename T> T add_t(T a, T b) { return a + b; }
namespace ns { inline int triple(int x) { return x * 3; } }
int main(int argc, char **argv) {
  if (argc != 2) return 2;
  Acc a(40);
  int v = a.bump(add_t<int>(1, 1));
  if (v != 42 || ns::triple(14) != 42) return 1;
  return printf("cxx-hello: C++ ABI OK %d\n", a.get()) < 0;
}
EOF
    if ! "$cross_clang" --sysroot="$root" -c "$cross_src/lt.c" \
        -o "$cross_src/lt.o" 2>"$cross_src/lt.err"; then
      log_fail "LLVM_GATE_CROSS_RUN=1: host clang -c failed"
      sed -n '1,20p' "$cross_src/lt.err" >&2 || true
      return 0
    fi
    if ! "$cross_gcc" --sysroot="$root" -march=RV64IMAFD -mcmodel=medany -s \
        "$cross_src/lt.o" -o "$cross_src/clang-hello" \
        2>"$cross_src/lt_link.err"; then
      log_fail "LLVM_GATE_CROSS_RUN=1: MINIX gcc link failed"
      sed -n '1,20p' "$cross_src/lt_link.err" >&2 || true
      return 0
    fi
    if ! "$cross_clang" --sysroot="$root" -c "$cross_src/lt_int.c" \
        -o "$cross_src/lt_int.o" 2>"$cross_src/lt_int.err" || \
       ! "$cross_clang" --sysroot="$root" -mabi=lp64 -c "$cross_src/lt_int.c" \
        -o "$cross_src/lt_int_lp64.o" 2>"$cross_src/lt_int_lp64.err"; then
      log_fail "LLVM_GATE_CROSS_RUN=1: host clang -c (int probe) failed"
      sed -n '1,20p' "$cross_src/lt_int.err" "$cross_src/lt_int_lp64.err" >&2 || true
      return 0
    fi
    if ! "$cross_clangxx" --sysroot="$root" -nostdinc++ \
        -fno-exceptions -fno-rtti -c "$cross_src/lt_cxx.cc" \
        -o "$cross_src/lt_cxx.o" 2>"$cross_src/lt_cxx.err"; then
      log_fail "LLVM_GATE_CROSS_RUN=1: host clang++ -c failed"
      sed -n '1,20p' "$cross_src/lt_cxx.err" >&2 || true
      return 0
    fi
    local -a cross_crt=(
      "$root/usr/lib/crt0.o" "$root/usr/lib/crti.o" "$root/usr/lib/crtbegin.o"
    )
    local -a cross_crt_end=(
      "$root/usr/lib/crtend.o" "$root/usr/lib/crtn.o"
    )
    # driver-c: clang driver performs the link itself (GNU ld).
    if ! "$cross_clang" --sysroot="$root" -fuse-ld=bfd -B "$cross_gnubin" \
        -nostdlib "${cross_crt[@]}" "$cross_src/lt.o" \
        -L"$root/usr/lib" -L"$cross_libgcc_dir" -Wl,-Bstatic -lgcc -lc -lgcc -Wl,-Bdynamic \
        "${cross_crt_end[@]}" -o "$cross_src/driver-hello" \
        2>"$cross_src/driver_link.err"; then
      log_fail "LLVM_GATE_CROSS_RUN=1: clang driver link (GNU ld) failed"
      sed -n '1,20p' "$cross_src/driver_link.err" >&2 || true
      return 0
    fi
    # cxx-gnu: clang++ object via unchanged MINIX GNU gcc driver link.
    if ! "$cross_gcc" --sysroot="$root" -march=RV64IMAFD -mcmodel=medany -s \
        "$cross_src/lt_cxx.o" -o "$cross_src/cxx-hello" \
        2>"$cross_src/cxx_link.err"; then
      log_fail "LLVM_GATE_CROSS_RUN=1: MINIX gcc link of clang++ object failed"
      sed -n '1,20p' "$cross_src/cxx_link.err" >&2 || true
      return 0
    fi
    # lld-int (explicit LLD): single-pass _gp via linker-script
    # expression (proven against pinned LLVM 18 LLD:
    # --defsym=_gp=ADDR(.sdata)+0x800). The clang-driver form below
    # reuses the concrete value read back from this output via nm;
    # lld_gp_for (readelf, exact .sdata) is the fallback if nm fails.
    local lld_gp=""
    if ! "$cross_lld" -m elf64lriscv --sysroot="$root" \
        --no-dynamic-linker -z norelro --build-id=none \
        --image-base=0x800000 '--defsym=_gp=ADDR(.sdata)+0x800' -z noexecstack \
        "${cross_crt[@]}" "$cross_src/lt_int_lp64.o" \
        -L"$root/usr/lib" -L"$cross_libgcc_dir" -Bstatic -lgcc -lc -lgcc -Bdynamic \
        "${cross_crt_end[@]}" -o "$cross_src/lld-int" \
        2>"$cross_src/lld_int.err"; then
      log_fail "LLVM_GATE_CROSS_RUN=1: explicit LLD link failed"
      sed -n '1,20p' "$cross_src/lld_int.err" >&2 || true
      return 0
    fi
    local cross_nm=""
    cross_nm="$(find_host_bin "$cross_tooldir" riscv64-elf32-minix-nm nm || true)"
    if [ -n "$cross_nm" ] && [ -x "$cross_nm" ]; then
      lld_gp="$("$cross_nm" "$cross_src/lld-int" 2>/dev/null | awk '$3 == "_gp" {print "0x" $1; exit}')"
    fi
    if [ -z "$lld_gp" ]; then
      lld_gp="$(lld_gp_for "$cross_readelf" "$cross_src/lld-int" || true)"
    fi
    if [ -z "$lld_gp" ]; then
      log_fail "LLVM_GATE_CROSS_RUN=1: could not resolve _gp value for clang -fuse-ld=lld link"
      return 0
    fi
    # lld-int (clang -fuse-ld=lld): same recipe through the driver.
    if ! "$cross_clang" --sysroot="$root" -mabi=lp64 -nostdlib \
        -fuse-ld=lld "${cross_crt[@]}" "$cross_src/lt_int_lp64.o" \
        -L"$root/usr/lib" -L"$cross_libgcc_dir" -Wl,-Bstatic -lgcc -lc -lgcc -Wl,-Bdynamic \
        "${cross_crt_end[@]}" \
        -Wl,--no-dynamic-linker -Wl,-z,norelro -Wl,--build-id=none \
        -Wl,--image-base=0x800000 -Wl,--defsym=_gp="$lld_gp" \
        -Wl,-z,noexecstack -o "$cross_src/clang-lld-int" \
        2>"$cross_src/clang_lld.err"; then
      log_fail "LLVM_GATE_CROSS_RUN=1: clang -fuse-ld=lld link failed"
      sed -n '1,20p' "$cross_src/clang_lld.err" >&2 || true
      return 0
    fi
    # KNOWN diagnostics (host-side only; never PASS): baremetal default
    # link and lp64d-object LLD link. Logged with the exact stderr so a
    # future fix can promote them to real payloads.
    if "$cross_clang" --sysroot="$root" "$cross_src/lt.o" \
        -o "$cross_src/baremetal-probe" 2>"$cross_src/baremetal.err"; then
      log_known "bare clang --sysroot link unexpectedly succeeded; promote baremetal-probe to a payload"
    else
      log_known "bare clang --sysroot link (baremetal default): $(head -n 1 "$cross_src/baremetal.err")"
    fi
    if "$cross_lld" -m elf64lriscv --sysroot="$root" \
        --no-dynamic-linker -z norelro --build-id=none \
        --image-base=0x800000 --defsym=_gp="$lld_gp" -z noexecstack \
        "${cross_crt[@]}" "$cross_src/lt.o" \
        -L"$root/usr/lib" -L"$cross_libgcc_dir" -Bstatic -lgcc -lc -lgcc -Bdynamic \
        "${cross_crt_end[@]}" -o "$cross_src/lld-lp64d-probe" \
        2>"$cross_src/lld_lp64d.err"; then
      log_known "LLD link of lp64d object unexpectedly succeeded; promote lld-lp64d-probe to a payload"
    else
      log_known "LLD link of lp64d object: $(head -n 1 "$cross_src/lld_lp64d.err")"
    fi
    # Strip payloads: guest checks are exec-exit + marker only, and
    # unstripped ELFs (100+ base64 blocks each) risk the 900s wrapper.
    local cross_strip=""
    cross_strip="$(find_host_bin "$cross_tooldir" riscv64-elf32-minix-strip strip || true)"
    if [ -n "$cross_strip" ] && [ -x "$cross_strip" ]; then
      for cross_elf in clang-hello driver-hello cxx-hello lld-int clang-lld-int; do
        "$cross_strip" "$cross_src/$cross_elf" 2>/dev/null || true
      done
    fi
    local cross_payload_names=(clang-hello driver-hello cxx-hello lld-int clang-lld-int)
    local cross_elf payload_b64 part
    guest_cmds+=(
      'llvm_cross_stage=cross_dir=$(/usr/bin/mktemp -d /usr/llvm-cross.XXXXXX) && test -n "$cross_dir"'
    )
    for cross_elf in "${cross_payload_names[@]}"; do
      if [ ! -s "$cross_src/$cross_elf" ]; then
        log_fail "LLVM_GATE_CROSS_RUN=1: linked ELF missing/empty: $cross_elf"
        return 0
      fi
      if ! payload_b64="$(base64 -w 76 "$cross_src/$cross_elf")"; then
        log_fail "LLVM_GATE_CROSS_RUN=1: base64 encode failed: $cross_elf"
        return 0
      fi
      # Batch 20 base64 lines per guest command as newline-joined
      # printf lines (one printf exec per line, 20 lines per command).
      # Each physical line stays short: a single ~1600-char argv line
      # and 100-line mega-commands both overflow the guest tty input
      # buffer (continuation-prompt timeouts observed locally), while
      # unbatched 1-exec-per-line (18k round-trips) stresses guest VFS.
      # Identical begin-base64 framing throughout.
      local batch="" batch_n=0
      part=0
      guest_cmds+=("llvm_cross_${cross_elf}_header=printf \"%s\\n\" \"begin-base64 700 $cross_elf\" >\"\$cross_dir/$cross_elf.payload\"")
      while IFS= read -r line; do
        batch="${batch}printf '%s\\n' '$line' >>\"\$cross_dir/$cross_elf.payload\""$'\n'
        batch_n=$((batch_n + 1))
        if [ "$batch_n" -ge 20 ]; then
          part=$((part + 1))
          guest_cmds+=("llvm_cross_${cross_elf}_payload_${part}=${batch%$'\n'}")
          batch=""
          batch_n=0
        fi
      done <<<"$payload_b64"
      if [ -n "$batch" ]; then
        part=$((part + 1))
        guest_cmds+=("llvm_cross_${cross_elf}_payload_${part}=${batch%$'\n'}")
      fi
      guest_cmds+=(
        "llvm_cross_${cross_elf}_decode=printf \"%s\\n\" \"====\" >>\"\$cross_dir/$cross_elf.payload\" && /usr/bin/uudecode -o \"\$cross_dir/$cross_elf\" \"\$cross_dir/$cross_elf.payload\" && test -s \"\$cross_dir/$cross_elf\""
        "llvm_cross_${cross_elf}_install=/usr/bin/install -m 700 \"\$cross_dir/$cross_elf\" \"\$cross_dir/$cross_elf.run\""
      )
    done
    guest_cmds+=(
      'llvm_cross_gnu_c_run="$cross_dir/clang-hello.run" 1.25 3.5 >"$cross_dir/gnu-c.marker" && test -s "$cross_dir/gnu-c.marker"'
      'llvm_cross_driver_c_run="$cross_dir/driver-hello.run" 1.25 3.5 >"$cross_dir/driver-c.marker" && test -s "$cross_dir/driver-c.marker"'
      'llvm_cross_cxx_run="$cross_dir/cxx-hello.run" x >"$cross_dir/cxx.marker" && test -s "$cross_dir/cxx.marker"'
      'llvm_cross_lld_run="$cross_dir/lld-int.run" 42 >"$cross_dir/lld.marker" && test -s "$cross_dir/lld.marker"'
      'llvm_cross_clang_lld_run="$cross_dir/clang-lld-int.run" 42 >"$cross_dir/clang-lld.marker" && test -s "$cross_dir/clang-lld.marker"'
      'llvm_cross_cleanup=(cd /usr && /usr/bin/find "${cross_dir##*/}" -delete && test ! -e "${cross_dir##*/}")'
    )
    log_pass "cross-run host builds: gnu-c driver-c cxx-gnu lld-int clang-lld-int"
  fi

  # Pass guest commands via --cmd-file (JSON), not --cmd argv: five
  # base64 payloads exceed ARG_MAX as argv entries (both to the probe
  # and to any writer taking them as arguments). Serialize the
  # NAME=COMMAND lines through a temp file instead: bash appends TSV
  # lines (name TAB command; control bytes escaped, see below),
  # then a tiny python step converts TSV to the probe's JSON format.
  probe_cmdtsv="$(mktemp "${TMPDIR:-/tmp}/llvm-gate-cmds.XXXXXX.tsv")"
  probe_cmdfile="${probe_cmdtsv%.tsv}.json"
  # Cleanup for both temp sets rides the RETURN traps above
  # (probe trap armed at function entry covers CROSS_RUN=0 too).
  local guest_c guest_esc
  for guest_c in "${guest_cmds[@]}"; do
    guest_esc="${guest_c#*=}"
    guest_esc="${guest_esc//\\/$'\x03'}"
    guest_esc="${guest_esc//$'\t'/$'\x02'}"
    guest_esc="${guest_esc//$'\n'/$'\x01'}"
    printf '%s\t%s\n' "${guest_c%%=*}" "$guest_esc" >>"$probe_cmdtsv"
  done
  python3 - "$probe_cmdtsv" "$probe_cmdfile" <<'PY'
import json, sys
cmds = []
with open(sys.argv[1], encoding="utf-8") as fh:
    for line in fh:
        line = line.rstrip("\n")
        if not line:
            continue
        name, sep, command = line.partition("\t")
        if not sep:
            raise SystemExit(f"bad guest cmd line: {line!r}")
        command = command.replace("\x01", "\n").replace("\x02", "\t").replace("\x03", "\\")
        cmds.append([name, command])
with open(sys.argv[2], "w", encoding="utf-8") as fh:
    json.dump(cmds, fh)
PY
  if python3 "$RUNTIME_PROBE" \
    --qemu-script "$QEMU_SCRIPT" \
    --kernel "$kern" \
    --destdir "$root" \
    --disk "$disk" \
    --timeout "$TIMEOUT" \
    --cmd-timeout "$CMD_TIMEOUT" \
    --require-disk-node \
    --only-custom-cmds \
    --cmd-file "$probe_cmdfile" ; then
    log_pass "guest clang QEMU smoke"
  else
    rc=$?
    if [ "$rc" -eq 2 ]; then
      if want_require guest; then
        log_fail "guest clang QEMU smoke skipped but required"
      else
        log_skip "guest clang QEMU smoke"
      fi
    else
      log_fail "guest clang QEMU smoke"
    fi
  fi
}

while [ $# -gt 0 ]; do
  case "$1" in
    --mode)
      MODE="$2"
      shift 2
      ;;
    --require)
      REQUIRE="$2"
      shift 2
      ;;
    --tooldir)
      TOOLDIR="$2"
      shift 2
      ;;
    --destdir)
      DESTDIR="$2"
      shift 2
      ;;
    --kernel)
      KERNEL="$2"
      shift 2
      ;;
    --disk-image)
      DISK_IMAGE="$2"
      shift 2
      ;;
    --qemu-script)
      QEMU_SCRIPT="$2"
      shift 2
      ;;
    --timeout)
      TIMEOUT="$2"
      shift 2
      ;;
    --cmd-timeout)
      CMD_TIMEOUT="$2"
      shift 2
      ;;
    --target)
      CLANG_TARGET="$2"
      shift 2
      ;;
    --x86-target)
      X86_CLANG_TARGET="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage
      exit 1
      ;;
  esac
done

case "$MODE" in
  host|destdir|guest|all) ;;
  *)
    echo "Invalid --mode: $MODE" >&2
    exit 1
    ;;
esac
case "$REQUIRE" in
  ''|host|destdir|guest|all) ;;
  *)
    echo "Invalid --require: $REQUIRE" >&2
    exit 1
    ;;
esac

if want_mode host; then
  run_host_layer
fi
if want_mode destdir; then
  run_destdir_layer
fi
if want_mode guest; then
  run_guest_layer
fi

echo "[llvm-gate] summary: passed=${passed} failed=${failed} skipped=${skipped} known=${known}"

if [ "$failed" -ne 0 ]; then
  exit 1
fi
if [ "$passed" -eq 0 ]; then
  if [ -n "$REQUIRE" ]; then
    exit 1
  fi
  exit 2
fi
exit 0
