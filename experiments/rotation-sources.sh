# Stage an isolated machine/workspace pair for a historical comparison.
# The checkout already contains rotation. Undo it only in control builds.
stage_rotation_sources() {
  local variant=$1 dest=$2
  mkdir -p "$dest/Backend/Arena"
  cp arena/Backend/Arena/{Machine,Workspace}.hs "$dest/Backend/Arena/"
  case $variant in
    rotate) return ;;
    base|copy) patch -sfR -p2 --fuzz=0 -d "$dest" < experiments/Reuse-rotate.patch ;;
    *) echo "Unknown division variant $variant" >&2; return 1 ;;
  esac
  if [[ $variant == copy ]]; then
    patch -sf -p2 --fuzz=0 -d "$dest" < experiments/Reuse-copy.patch
  fi
}
