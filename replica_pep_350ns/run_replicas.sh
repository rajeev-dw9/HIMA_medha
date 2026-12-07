#!/usr/bin/env bash
#===============================================================================
# run_replicas.sh -- driver for the MspA peptide replicate set
#
#   Runs each replica to its target, printing live progress.
#   Fully resumable: re-run after any interruption and it skips finished runs
#   and picks the rest up from their last checkpoint.
#
#   Targets (changed 2026-12-01 to finish sooner):
#     r1     : 350 ns  (200 -> 350 ns continuations, input md350.tpr)
#     r2/r3  : 200 ns  (fresh runs, input md200.tpr = md350.tpr with -until 200000)
#   Override with R1_TARGET_PS / R23_TARGET_PS (r2/r3 then use md<ns>.tpr).
#
#   mdrun uses -update gpu by default (UPDATE=cpu to revert). If a run exits
#   non-zero with GPU update, that replica falls back to -update cpu.
#
# Usage:
#   bash run_replicas.sh              # clean, then run everything in order
#   bash run_replicas.sh --status     # just print the progress table and exit
#   bash run_replicas.sh --clean      # just tidy the folder and exit
#   bash run_replicas.sh --only pep7_r1 pep7_r2
#
#   POLL=120 bash run_replicas.sh     # progress line every 120 s (default 300)
#===============================================================================

set -uo pipefail

#------------------------------------------------------------------ settings --
R1_TARGET_PS="${R1_TARGET_PS:-350000}"
R23_TARGET_PS="${R23_TARGET_PS:-200000}"
MAXH=23.5                        # wall-clock cap per mdrun chunk
MAXTRY=20                        # retries per run before giving up
POLL="${POLL:-300}"              # seconds between progress lines
NTOMP="${NTOMP:-16}"
UPDATE="${UPDATE:-gpu}"
if [[ ${HIMA_PARALLEL:-0} == 1 ]]; then HIMA_PIN=off; fi

MDOPTS=(-nb gpu -pme gpu -bonded gpu
        -ntmpi 1 -ntomp "$NTOMP" -pin "${HIMA_PIN:-on}" -cpt 5 -maxh "$MAXH" -noappend)

# r1 first: they need the least time to give one full 350 ns run per peptide
RUNS=(pep4_r1 pep7_r1 pep22_r1
      pep4_r2 pep7_r2 pep22_r2 pep4_r3 pep7_r3 pep22_r3)

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT" || { echo "FATAL: cannot cd to $ROOT"; exit 1; }
LOGFILE="$ROOT/run_replicas_$(date +%Y%m%d_%H%M%S)_${BASHPID}.log"

#------------------------------------------------------------------ cli parse --
MODE=run
ONLY=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --status) MODE=status ;;
    --clean)  MODE=clean ;;
    --only)   shift; while [[ $# -gt 0 && "$1" != --* ]]; do ONLY+=("$1"); shift; done; continue ;;
    -h|--help) sed -n '2,24p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1"; exit 2 ;;
  esac
  shift
done
[[ ${#ONLY[@]} -gt 0 ]] && RUNS=("${ONLY[@]}")

#------------------------------------------------------------------- helpers --
ts()  { date '+%Y-%m-%d %H:%M:%S'; }
say() { echo "[$(ts)] $*"; }
hr()  { echo "--------------------------------------------------------------------"; }

target_ps() {                     # per-replica target in ps
  case "$1" in *_r1) echo "$R1_TARGET_PS" ;; *) echo "$R23_TARGET_PS" ;; esac
}
tpr_for() {                       # run input matching that target
  case "$1" in *_r1) echo md350.tpr ;; *) echo "md$(( $(target_ps "$1") / 1000 )).tpr" ;; esac
}

# last simulated time (ps) in a run folder, 0 if nothing yet
last_ps() {
  local d="$1" l
  l=$(ls -t "$d"/md.part*.log 2>/dev/null | head -1)
  [[ -z "$l" ]] && { echo 0; return; }
  awk '/^ *Step *Time/{getline; x=$2} END{printf "%.0f", x+0}' "$l"
}

finished() {                      # 0 = this run has reached its target
  local t; t=$(last_ps "$1")
  awk -v t="$t" -v g="$(target_ps "$1")" 'BEGIN{exit !(t+1 >= g)}'
}

fmt_eta() {                       # seconds -> "1d 7h" / "31.5 h" / "42 min"
  local s=${1%.*}
  if   (( s > 86400 )); then printf "%dd %dh" $((s/86400)) $(((s%86400)/3600))
  elif (( s > 3600  )); then printf "%.1f h"  "$(awk -v s="$s" 'BEGIN{print s/3600}')"
  else                       printf "%d min"  $((s/60))
  fi
}

#------------------------------------------------------------------- cleanup --
do_clean() {
  hr; say "Tidying $ROOT"
  local n
  n=$(find . -name '#*#' -type f | wc -l)
  find . -name '#*#' -type f -print -delete | sed 's/^/    removed /'
  say "removed $n GROMACS backup file(s)"

  n=$(find . -name 'mdout.mdp' -type f | wc -l)
  find . -name 'mdout.mdp' -type f -delete
  say "removed $n mdout.mdp file(s)"

  # the 200 ns tprs in the r1 folders are superseded by md350.tpr
  for d in pep4_r1 pep7_r1 pep22_r1; do
    [[ -f "$d/md350.tpr" && -f "$d/md200.tpr" ]] && { rm -f "$d/md200.tpr"; say "removed $d/md200.tpr (superseded)"; }
  done
  hr
}

#-------------------------------------------------------------- status table --
do_status() {
  hr
  printf "  %-10s %12s %10s %8s  %s\n" SYSTEM "TIME (ps)" "TARGET" "DONE" STATE
  hr
  local total=0 donesum=0
  for d in "${RUNS[@]}"; do
    [[ -d "$d" ]] || { printf "  %-10s %12s\n" "$d" "MISSING"; continue; }
    local t g pct state
    t=$(last_ps "$d"); g=$(target_ps "$d")
    pct=$(awk -v t="$t" -v g="$g" 'BEGIN{printf "%.1f", 100*t/g}')
    # "running" = mdrun touched this folder's log within the last 5 minutes.
    if finished "$d"; then state="complete"
    elif [[ -n "$(find "$d" -maxdepth 1 -name 'md.part*.log' -newermt '-5 minutes' 2>/dev/null)" ]]; then
      state="RUNNING"
    elif [[ "$t" -gt 0 || -f "$d/md.cpt" ]]; then state="partial"
    else state="queued"; fi
    printf "  %-10s %12s %10s %7s%%  %s\n" "$d" "$t" "$g" "$pct" "$state"
    total=$((total + g)); donesum=$((donesum + (t < g ? t : g)))
  done
  hr
  awk -v d="$donesum" -v t="$total" \
      'BEGIN{printf "  OVERALL: %.1f / %.1f ns  (%.1f%%)\n", d/1000, t/1000, 100*d/t}'
  hr
}

#----------------------------------------------------------------- one system --
run_one() {
  local d="$1" try rc t0 ps0 tnow psnow rate eta cpi
  local target tpr upd="$UPDATE"
  target=$(target_ps "$d"); tpr=$(tpr_for "$d")
  hr
  say "SYSTEM $d   (target ${target} ps, input $tpr)"
  hr

  [[ -d "$d" ]]       || { say "  SKIP: folder not found"; return 1; }
  [[ -f "$d/$tpr" ]]  || { say "  SKIP: $d/$tpr not found -- make it first (gmx convert-tpr -until)"; return 1; }

  if finished "$d"; then say "  already complete at $(last_ps "$d") ps -- skipping"; return 0; fi

  for ((try=1; try<=MAXTRY; try++)); do
    finished "$d" && break

    cpi=()
    [[ -f "$d/md.cpt" ]] && cpi=(-cpi md.cpt)
    ps0=$(last_ps "$d"); t0=$(date +%s)

    say "  attempt $try -- starting from ${ps0} ps $([[ ${#cpi[@]} -gt 0 ]] && echo '(checkpoint)' || echo '(fresh, new velocities)')  -update $upd"

    ( cd "$d" && gmx mdrun -s "$tpr" "${cpi[@]}" -deffnm md -update "$upd" "${MDOPTS[@]}" ) \
        >> "$d/mdrun_driver.out" 2>&1 &
    local pid=$!

    while kill -0 "$pid" 2>/dev/null; do
      sleep "$POLL"
      kill -0 "$pid" 2>/dev/null || break
      psnow=$(last_ps "$d"); tnow=$(date +%s)
      read -r rate eta < <(awk -v p0="$ps0" -v p1="$psnow" -v t0="$t0" -v t1="$tnow" -v g="$target" '
        BEGIN{ dt=t1-t0; dp=p1-p0;
               if (dt>0 && dp>0){ r=(dp/1000)/(dt/86400); e=((g-p1)/1000)/(r/86400) }
               else { r=0; e=0 }
               printf "%.1f %.0f", r, e }')
      printf "[%s]   %-10s %9s / %s ps  %5.1f%%  %6s ns/day  ETA %s\n" \
        "$(ts)" "$d" "$psnow" "$target" \
        "$(awk -v a="$psnow" -v b="$target" 'BEGIN{print 100*a/b}')" \
        "$rate" "$(fmt_eta "$eta")"
    done

    wait "$pid"; rc=$?
    psnow=$(last_ps "$d")
    say "  attempt $try ended (exit $rc) at ${psnow} ps"

    if finished "$d"; then say "  *** $d COMPLETE at ${psnow} ps ***"; return 0; fi

    if [[ $rc -ne 0 ]]; then
      say "  non-zero exit -- GPU state:"
      nvidia-smi --query-gpu=utilization.gpu,memory.used --format=csv,noheader 2>/dev/null | sed 's/^/        /'
      if [[ $upd == gpu ]]; then
        upd=cpu
        say "  falling back to -update cpu for $d"
      fi
      say "  pausing 90 s before retry"
      sleep 90
    else
      say "  mdrun stopped cleanly before target (-maxh or signal), continuing from checkpoint"
    fi
  done

  finished "$d" && return 0
  say "  !! $d did NOT finish after $MAXTRY attempts -- see $d/mdrun_driver.out"
  return 1
}

#====================================================================== main ==
if [[ $MODE == status ]]; then do_status; exit 0; fi

exec > >(tee -a "$LOGFILE") 2>&1

if [[ ${HIMA_PARALLEL:-0} != 1 ]]; then
    exec {lockfd}>>"$ROOT/.parallel-driver.lock"
    flock -n "$lockfd" || { echo "A production driver is already running in $ROOT"; exit 1; }
fi

if [[ $MODE == clean ]]; then do_clean; exit 0; fi

echo "===================================================================="
echo " MspA peptide replicate set -- driver"
echo " started : $(ts)"
echo " folder  : $ROOT"
echo " runs    : ${RUNS[*]}"
echo " targets : r1 ${R1_TARGET_PS} ps, r2/r3 ${R23_TARGET_PS} ps"
echo " mdrun   : -update ${UPDATE} ${MDOPTS[*]}"
echo " log     : $LOGFILE"
echo "===================================================================="

command -v gmx >/dev/null || { say "FATAL: gmx not on PATH -- source GMXRC first"; exit 1; }
say "gmx: $(gmx --version 2>/dev/null | grep -i '^GROMACS version' | head -1)"

if [[ ${HIMA_PARALLEL:-0} != 1 ]]; then do_clean; fi
do_status

OK=(); BAD=()
START=$(date +%s)
for d in "${RUNS[@]}"; do
  if run_one "$d"; then OK+=("$d"); else BAD+=("$d"); fi
done

echo
echo "===================================================================="
echo " FINISHED  $(ts)   total wall time: $(fmt_eta $(( $(date +%s) - START )))"
echo "===================================================================="
do_status
echo "  completed : ${#OK[@]}  ${OK[*]:-none}"
echo "  failed    : ${#BAD[@]}  ${BAD[*]:-none}"
echo "  log       : $LOGFILE"
[[ ${#BAD[@]} -eq 0 ]] && exit 0 || exit 1
