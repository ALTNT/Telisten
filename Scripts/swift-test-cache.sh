# Sourced from the project root by the Swift test scripts.
cache_root=$(/usr/bin/python3 Scripts/build_cache.py)
if [ "$cache_root" = /private/tmp ] && [ ! -f .local/build-cache-image ]; then
  cache_root=${TMPDIR:-/private/tmp}
fi
# Reuse compiler modules, but keep each test's executable and fixtures isolated.
module_cache="$cache_root/TelistenTests/ModuleCache.noindex"
export TMPDIR="$cache_root/TelistenTests/tmp"
mkdir -p "$TMPDIR" "$module_cache"
