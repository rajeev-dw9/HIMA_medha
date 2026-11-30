#!/usr/bin/env bash
#===============================================================================
# setup_gromacs.sh -- one-shot GROMACS installer for Linux (GPU-enabled)
#
#   Pinned to GROMACS 2026.4 to MATCH the version your 200 ns runs used.
#   Replicates must be produced with the same version, so do not bump
#   GMX_VERSION unless you are re-running every replicate including r1.
#
# Usage:
#   bash setup_gromacs.sh                  # default: CUDA build into /usr/local/gromacs
#   bash setup_gromacs.sh --cpu-only       # skip CUDA entirely
#   bash setup_gromacs.sh --install-cuda   # also install CUDA toolkit (Debian/Ubuntu only)
#   bash setup_gromacs.sh --tests          # run 'make check' (adds ~20-40 min)
#   bash setup_gromacs.sh --prefix /opt/gromacs --jobs 16
#
# Safe to re-run: every step is idempotent and skips work already done.
#===============================================================================

set -Eeuo pipefail

#------------------------------------------------------------------- settings --
GMX_VERSION="${GMX_VERSION:-2026.4}"
GMX_MD5="fbe7d5071dee17e3f448502b1fd30d55"       # published md5 for 2026.4
PREFIX="${PREFIX:-/usr/local/gromacs}"
WORKDIR="${WORKDIR:-$HOME/gromacs_build}"
JOBS="${JOBS:-$(nproc)}"
USE_CUDA=1
INSTALL_CUDA=0
RUN_TESTS=0

MIN_CMAKE="3.28"
MIN_GCC="11"

#------------------------------------------------------------------ cli parse --
while [[ $# -gt 0 ]]; do
  case "$1" in
    --cpu-only)     USE_CUDA=0 ;;
    --install-cuda) INSTALL_CUDA=1 ;;
    --tests)        RUN_TESTS=1 ;;
    --prefix)       PREFIX="$2"; shift ;;
    --jobs)         JOBS="$2"; shift ;;
    --version)      GMX_VERSION="$2"; GMX_MD5=""; shift ;;
    -h|--help)      sed -n '2,20p' "$0"; exit 0 ;;
    *)              echo "Unknown option: $1 (try --help)"; exit 2 ;;
  esac
  shift
done

#------------------------------------------------------------------- logging ---
mkdir -p "$WORKDIR"
LOGFILE="$WORKDIR/setup_gromacs_$(date +%Y%m%d_%H%M%S).log"
exec > >(tee -a "$LOGFILE") 2>&1

ts()   { date '+%H:%M:%S'; }
step() { echo; echo "=============================================================="; \
         echo "[$(ts)] STEP $*"; echo "=============================================================="; }
log()  { echo "[$(ts)]   $*"; }
ok()   { echo "[$(ts)]   [ OK ] $*"; }
warn() { echo "[$(ts)]   [WARN] $*"; }
die()  { echo "[$(ts)]   [FAIL] $*"; echo "   Full log: $LOGFILE"; exit 1; }

trap 'rc=$?; echo; echo "[$(ts)] [FAIL] line $LINENO exited $rc while running:"; \
      echo "        $BASH_COMMAND"; echo "        Full log: $LOGFILE"; exit $rc' ERR

SUDO=""
[[ $EUID -ne 0 ]] && SUDO="sudo"

echo "=============================================================="
echo " GROMACS $GMX_VERSION setup"
echo " prefix : $PREFIX"
echo " build  : $WORKDIR"
echo " jobs   : $JOBS"
echo " cuda   : $([[ $USE_CUDA -eq 1 ]] && echo yes || echo no)"
echo " log    : $LOGFILE"
echo "=============================================================="

#=============================================================== STEP 1 ========
step "1/8  Preflight checks"

log "Host      : $(hostname)"
log "Kernel    : $(uname -sr)"
log "Arch      : $(uname -m)"
if [[ -r /etc/os-release ]]; then . /etc/os-release; log "Distro    : ${PRETTY_NAME:-unknown}"; fi

[[ "$(uname -m)" == "x86_64" || "$(uname -m)" == "aarch64" ]] \
  || die "Unsupported architecture: $(uname -m)"

AVAIL_GB=$(df -BG --output=avail "$WORKDIR" | tail -1 | tr -dc '0-9')
log "Free space : ${AVAIL_GB} GB in $WORKDIR"
[[ ${AVAIL_GB:-0} -ge 6 ]] || die "Need at least 6 GB free to build; only ${AVAIL_GB} GB available."

if [[ -n "$SUDO" ]]; then
  log "Not root -- checking sudo (you may be prompted now)..."
  $SUDO -v || die "sudo is required to install packages and write to $PREFIX"
fi
ok "Preflight passed"

#=============================================================== STEP 2 ========
step "2/8  Installing build dependencies"

if   command -v apt-get >/dev/null 2>&1; then PKGMGR=apt
elif command -v dnf     >/dev/null 2>&1; then PKGMGR=dnf
elif command -v zypper  >/dev/null 2>&1; then PKGMGR=zypper
elif command -v pacman  >/dev/null 2>&1; then PKGMGR=pacman
else die "No supported package manager found (apt/dnf/zypper/pacman)."
fi
log "Package manager: $PKGMGR"

case "$PKGMGR" in
  apt)
    export DEBIAN_FRONTEND=noninteractive
    $SUDO apt-get update -qq
    $SUDO apt-get install -y -qq build-essential cmake wget curl git pkg-config \
        libfftw3-dev libhwloc-dev zlib1g-dev python3 python3-pip ca-certificates
    ;;
  dnf)
    $SUDO dnf -y -q groupinstall "Development Tools" || $SUDO dnf -y -q group install development-tools
    $SUDO dnf -y -q install cmake wget curl git pkgconf-pkg-config \
        fftw-devel hwloc-devel zlib-devel python3 python3-pip
    ;;
  zypper)
    $SUDO zypper --non-interactive install -t pattern devel_C_C++
    $SUDO zypper --non-interactive install cmake wget curl git pkg-config \
        fftw3-devel hwloc-devel zlib-devel python3 python3-pip
    ;;
  pacman)
    $SUDO pacman -Sy --noconfirm --needed base-devel cmake wget curl git \
        fftw hwloc zlib python python-pip
    ;;
esac
ok "Dependencies installed"

#=============================================================== STEP 3 ========
step "3/8  Verifying toolchain versions"

vge() { [[ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -1)" == "$2" ]]; }   # $1 >= $2 ?

GCC_VER=$(gcc -dumpfullversion -dumpversion 2>/dev/null | cut -d. -f1)
log "gcc   : $(gcc --version | head -1)"
if ! vge "${GCC_VER:-0}" "$MIN_GCC"; then
  warn "gcc $GCC_VER is older than the required $MIN_GCC -- attempting upgrade"
  case "$PKGMGR" in
    apt) $SUDO apt-get install -y -qq gcc-12 g++-12 \
           && export CC=/usr/bin/gcc-12 CXX=/usr/bin/g++-12 ;;
    dnf) $SUDO dnf -y -q install gcc-toolset-12 \
           && { source /opt/rh/gcc-toolset-12/enable || true; } ;;
    *)   die "Install gcc >= $MIN_GCC manually, then re-run." ;;
  esac
  command -v "${CXX:-g++}" >/dev/null || die "Could not provide gcc >= $MIN_GCC"
fi
ok "C++ compiler: ${CXX:-$(command -v g++)}"

CMAKE_VER=$(cmake --version 2>/dev/null | head -1 | awk '{print $3}')
log "cmake : ${CMAKE_VER:-not found}"
if ! vge "${CMAKE_VER:-0}" "$MIN_CMAKE"; then
  warn "cmake ${CMAKE_VER:-missing} < $MIN_CMAKE -- installing a newer one via pip"
  $SUDO python3 -m pip install --upgrade cmake --break-system-packages 2>/dev/null \
    || $SUDO python3 -m pip install --upgrade cmake
  hash -r
  CMAKE_VER=$(cmake --version | head -1 | awk '{print $3}')
  vge "$CMAKE_VER" "$MIN_CMAKE" || die "cmake is still $CMAKE_VER; need >= $MIN_CMAKE"
fi
ok "cmake $CMAKE_VER"

#=============================================================== STEP 4 ========
step "4/8  GPU / CUDA detection"

CUDA_FLAGS=()
if [[ $USE_CUDA -eq 1 ]]; then
  if command -v nvidia-smi >/dev/null 2>&1; then
    log "GPU(s) detected:"
    nvidia-smi --query-gpu=index,name,compute_cap,driver_version,memory.total \
               --format=csv,noheader | sed 's/^/           /'
  else
    warn "nvidia-smi not found -- no NVIDIA driver visible on this host"
  fi

  if ! command -v nvcc >/dev/null 2>&1; then
    for c in /usr/local/cuda/bin /usr/local/cuda-*/bin; do
      [[ -x "$c/nvcc" ]] && { export PATH="$c:$PATH"; break; }
    done
  fi

  if command -v nvcc >/dev/null 2>&1; then
    NVCC_VER=$(nvcc --version | grep -oP 'release \K[0-9]+\.[0-9]+')
    log "nvcc  : $NVCC_VER"
    vge "$NVCC_VER" "12.1" || die "CUDA $NVCC_VER is too old; GROMACS $GMX_VERSION needs >= 12.1"
    CUDA_ROOT=$(dirname "$(dirname "$(command -v nvcc)")")
    CUDA_FLAGS=(-DGMX_GPU=CUDA -DCUDAToolkit_ROOT="$CUDA_ROOT")

    if command -v nvidia-smi >/dev/null 2>&1; then
      ARCHS=$(nvidia-smi --query-gpu=compute_cap --format=csv,noheader \
              | tr -d '.' | sort -u | paste -sd';')
      [[ -n "$ARCHS" ]] && { CUDA_FLAGS+=(-DCMAKE_CUDA_ARCHITECTURES="$ARCHS"); \
                             log "Building for compute capability: $ARCHS"; }
    fi
    ok "CUDA build enabled (toolkit at $CUDA_ROOT)"

  elif [[ $INSTALL_CUDA -eq 1 && "$PKGMGR" == "apt" ]]; then
    log "Installing CUDA toolkit from NVIDIA's repository..."
    . /etc/os-release
    DISTRO="${ID}$(echo "$VERSION_ID" | tr -d '.')"
    KEYRING="/tmp/cuda-keyring.deb"
    wget -q -O "$KEYRING" \
      "https://developer.download.nvidia.com/compute/cuda/repos/${DISTRO}/$(uname -m)/cuda-keyring_1.1-1_all.deb" \
      || die "No NVIDIA repo for ${DISTRO}/$(uname -m); install CUDA manually."
    $SUDO dpkg -i "$KEYRING"
    $SUDO apt-get update -qq
    $SUDO apt-get install -y -qq cuda-toolkit-12-6
    export PATH="/usr/local/cuda/bin:$PATH"
    command -v nvcc >/dev/null || die "CUDA install finished but nvcc is still missing"
    CUDA_ROOT=/usr/local/cuda
    CUDA_FLAGS=(-DGMX_GPU=CUDA -DCUDAToolkit_ROOT="$CUDA_ROOT")
    ok "CUDA toolkit installed"

  else
    die "nvcc not found. Either install the CUDA toolkit (>= 12.1), re-run with
        --install-cuda (Debian/Ubuntu only), or build CPU-only with --cpu-only."
  fi
else
  warn "CUDA disabled by --cpu-only; mdrun will be CPU-only and far slower"
fi

#=============================================================== STEP 5 ========
step "5/8  Downloading and verifying source"

cd "$WORKDIR"
TARBALL="gromacs-${GMX_VERSION}.tar.gz"

if [[ -f "$TARBALL" ]] && [[ -n "$GMX_MD5" ]] \
   && echo "$GMX_MD5  $TARBALL" | md5sum -c --status 2>/dev/null; then
  ok "$TARBALL already present and checksum matches -- skipping download"
else
  log "Fetching https://ftp.gromacs.org/gromacs/$TARBALL"
  wget -q --show-progress -O "$TARBALL" "https://ftp.gromacs.org/gromacs/$TARBALL" \
    || die "Download failed. Check network/proxy, or fetch the tarball manually into $WORKDIR"
  if [[ -n "$GMX_MD5" ]]; then
    echo "$GMX_MD5  $TARBALL" | md5sum -c --status \
      || die "Checksum MISMATCH -- the download is corrupt. Delete $WORKDIR/$TARBALL and retry."
    ok "md5 verified: $GMX_MD5"
  else
    warn "No checksum known for version $GMX_VERSION -- skipping verification"
  fi
fi

SRCDIR="$WORKDIR/gromacs-${GMX_VERSION}"
if [[ -d "$SRCDIR" ]]; then
  log "Source tree already extracted at $SRCDIR"
else
  log "Extracting..."
  tar xzf "$TARBALL"
fi
[[ -f "$SRCDIR/CMakeLists.txt" ]] || die "Extraction looks incomplete: $SRCDIR/CMakeLists.txt missing"
ok "Source ready at $SRCDIR"

#=============================================================== STEP 6 ========
step "6/8  Configuring (cmake)"

BUILD="$SRCDIR/build"
mkdir -p "$BUILD" && cd "$BUILD"

# Prefer the system FFTW; fall back to letting GROMACS build its own.
if [[ -f /usr/include/fftw3.h || -f /usr/local/include/fftw3.h ]]; then
  FFT_FLAGS=(-DGMX_FFT_LIBRARY=fftw3)
  log "Using system FFTW3"
else
  FFT_FLAGS=(-DGMX_BUILD_OWN_FFTW=ON)
  warn "System FFTW3 headers not found -- GROMACS will download and build its own"
fi

CMAKE_ARGS=(
  -DCMAKE_BUILD_TYPE=Release
  -DCMAKE_INSTALL_PREFIX="$PREFIX"
  -DGMX_MPI=OFF                 # thread-MPI: correct for single-node, single-GPU runs
  -DGMX_OPENMP=ON
  -DGMX_DOUBLE=OFF
  -DGMX_SIMD=AUTO               # detects AVX2/AVX-512 for THIS cpu
  "${FFT_FLAGS[@]}"
  "${CUDA_FLAGS[@]}"
)
[[ $RUN_TESTS -eq 1 ]] && CMAKE_ARGS+=(-DREGRESSIONTEST_DOWNLOAD=ON)
[[ -n "${CC:-}"  ]] && CMAKE_ARGS+=(-DCMAKE_C_COMPILER="$CC")
[[ -n "${CXX:-}" ]] && CMAKE_ARGS+=(-DCMAKE_CXX_COMPILER="$CXX")

log "cmake .. ${CMAKE_ARGS[*]}"
cmake .. "${CMAKE_ARGS[@]}" || die "cmake configure failed -- see $BUILD/CMakeFiles/CMakeError.log"
ok "Configured"

#=============================================================== STEP 7 ========
step "7/8  Building and installing  (this is the slow part)"

log "Compiling with $JOBS parallel jobs..."
BUILD_START=$(date +%s)
make -j"$JOBS" || die "Build failed. Re-run with --jobs 1 to get a readable error."
log "Compile time: $(( ($(date +%s) - BUILD_START) / 60 )) min"

if [[ $RUN_TESTS -eq 1 ]]; then
  log "Running regression tests..."
  make check || die "Regression tests FAILED -- do not use this build for production"
  ok "All regression tests passed"
else
  log "Skipping regression tests (re-run with --tests to enable)"
fi

log "Installing to $PREFIX ..."
$SUDO make install || die "make install failed (permissions on $PREFIX?)"

PROFILE_D="/etc/profile.d/gromacs.sh"
if [[ -w "$(dirname "$PROFILE_D")" || -n "$SUDO" ]]; then
  echo "source ${PREFIX}/bin/GMXRC" | $SUDO tee "$PROFILE_D" >/dev/null
  $SUDO chmod 644 "$PROFILE_D"
  ok "GMXRC will be sourced for all users at login ($PROFILE_D)"
fi
grep -q "GMXRC" "$HOME/.bashrc" 2>/dev/null \
  || echo "source ${PREFIX}/bin/GMXRC" >> "$HOME/.bashrc"
ok "Installed"

#=============================================================== STEP 8 ========
step "8/8  VERIFICATION"

# From here on a failed check must be recorded, not fatal: drop the ERR trap,
# errexit and nounset (GMXRC touches possibly-unset vars like LD_LIBRARY_PATH).
trap - ERR
set +eu

source "${PREFIX}/bin/GMXRC"
PASS=0; FAIL=0
check() { if eval "$2" >/dev/null 2>&1; then echo "   [ PASS ] $1"; PASS=$((PASS+1)); \
          else echo "   [ FAIL ] $1"; FAIL=$((FAIL+1)); fi; }

echo
echo "--- binary ---------------------------------------------------"
check "gmx is on PATH"                 "command -v gmx"
check "gmx --version runs"             "gmx --version"
GMXBIN=$(command -v gmx || echo "")
[[ -n "$GMXBIN" ]] && echo "   location: $GMXBIN"

echo
echo "--- build configuration --------------------------------------"
VER_OUT=$(gmx --version 2>/dev/null)
echo "$VER_OUT" | grep -E "GROMACS version|Precision|SIMD instructions|FFT library|GPU support|CUDA (driver|runtime)" \
  | sed 's/^/   /'

check "version is $GMX_VERSION"        "echo \"\$VER_OUT\" | grep -q '$GMX_VERSION'"
check "single precision (mixed)"       "echo \"\$VER_OUT\" | grep -qi 'Precision:.*mixed'"
if [[ $USE_CUDA -eq 1 ]]; then
  check "GPU support = CUDA"           "echo \"\$VER_OUT\" | grep -qi 'GPU support:.*CUDA'"
  check "CUDA runtime detected"        "echo \"\$VER_OUT\" | grep -qi 'CUDA runtime'"
fi

echo
echo "--- functional smoke test (water box, 500 steps) -------------"
SMOKE="$WORKDIR/smoke_test"
rm -rf "$SMOKE"; mkdir -p "$SMOKE"; cd "$SMOKE"

cat > topol.top <<'EOF'
#include "oplsaa.ff/forcefield.itp"
#include "oplsaa.ff/spc.itp"
[ system ]
smoke test
[ molecules ]
EOF

cat > smoke.mdp <<'EOF'
integrator   = md
dt           = 0.002
nsteps       = 500
cutoff-scheme= Verlet
nstlist      = 20
rvdw         = 1.0
rcoulomb     = 1.0
coulombtype  = PME
tcoupl       = v-rescale
tc_grps      = System
tau_t        = 0.5
ref_t        = 300
constraints  = h-bonds
gen_vel      = yes
gen_temp     = 300
gen_seed     = 12345
EOF

check "gmx solvate builds a water box"  "gmx solvate -cs spc216.gro -box 3 3 3 -o box.gro -p topol.top"
check "gmx grompp produces a tpr"       "gmx grompp -f smoke.mdp -c box.gro -p topol.top -o smoke.tpr -maxwarn 2"

if [[ $USE_CUDA -eq 1 ]]; then
  if gmx mdrun -s smoke.tpr -deffnm smoke -nb gpu -pme gpu -ntmpi 1 -nsteps 500 >mdrun.log 2>&1; then
    echo "   [ PASS ] gmx mdrun completed 500 steps ON GPU"; PASS=$((PASS+1))
    NSDAY=$(grep -i "Performance" smoke.log 2>/dev/null | awk '{print $2}')
    [[ -n "$NSDAY" ]] && echo "            throughput: ${NSDAY} ns/day (tiny system, not representative)"
  else
    echo "   [ FAIL ] gmx mdrun on GPU -- see $SMOKE/mdrun.log"; FAIL=$((FAIL+1))
  fi
else
  check "gmx mdrun completed 500 steps (CPU)" \
        "gmx mdrun -s smoke.tpr -deffnm smoke -nb cpu -ntmpi 1 -nsteps 500"
fi

echo
echo "=============================================================="
if [[ $FAIL -eq 0 ]]; then
  echo "  RESULT: ALL $PASS CHECKS PASSED -- GROMACS $GMX_VERSION is ready"
  echo "=============================================================="
  echo
  echo "  Open a NEW shell (or: source ${PREFIX}/bin/GMXRC), then:"
  echo
  echo "    gmx grompp -f step7_production.mdp -c eq6.gro -r eq6.gro \\"
  echo "               -p topol.top -n index.ndx -o md200_r2.tpr"
  echo
  echo "    gmx mdrun -s md200_r2.tpr -deffnm md -noappend \\"
  echo "              -nb gpu -pme gpu -bonded gpu -update cpu \\"
  echo "              -ntmpi 1 -ntomp $JOBS -pin on -cpt 5 -maxh 23.5"
  echo
  echo "  Reminder: -update cpu and -noappend are deliberate. The GPU update"
  echo "  path segfaulted on your MspA systems, and -append with a mismatched"
  echo "  working directory is what broke the pep_07 restart."
  echo
  echo "  Log: $LOGFILE"
  exit 0
else
  echo "  RESULT: $FAIL check(s) FAILED, $PASS passed"
  echo "=============================================================="
  echo "  Do NOT start production runs until these are resolved."
  echo "  Log: $LOGFILE"
  exit 1
fi
