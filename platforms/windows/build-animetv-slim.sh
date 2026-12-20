#!/usr/bin/env bash
set -euo pipefail

# Opt-in slim decoder-only Windows x64 libmpv-2.dll build via MSYS2 UCRT64.
# Uses MSYS2 prebuilt static dependencies instead of bootstrapping LLVM from source,
# builds static decoder-only FFmpeg, static slim libplacebo (required by mpv v0.41.0),
# static patched libass, and shared libmpv-2.dll linked without MSYS2 runtime DLLs.

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/../.." && pwd)"
VERSIONS_MANIFEST="${VERSIONS_MANIFEST:-$REPO_ROOT/versions.json}"
PATCHES_ROOT="${PATCHES_ROOT:-$REPO_ROOT}"

if [[ "${MSYSTEM:-}" != "UCRT64" ]]; then
  echo "error: expected MSYS2 UCRT64 environment (got MSYSTEM=${MSYSTEM:-unset})" >&2
  exit 1
fi

export GIT_CONFIG_COUNT=2
export GIT_CONFIG_KEY_0=core.autocrlf
export GIT_CONFIG_VALUE_0=false
export GIT_CONFIG_KEY_1=core.eol
export GIT_CONFIG_VALUE_1=lf

win_path() {
  cygpath -m "$1"
}

resolve_pins() {
  local dump line
  dump="$(python3 - "$(win_path "$VERSIONS_MANIFEST")" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as source:
    components = json.load(source)["components"]

def resolve_git(name, use_upstream=False):
    entry = components.get(name)
    if not entry:
        raise SystemExit(f"versions.json: no component {name!r}")
    override = (entry.get("overrides") or {}).get("windows") or {}
    base = entry.get("upstream") if use_upstream else entry
    if not base:
        raise SystemExit(f"versions.json: component {name!r} has no upstream block")
    out = {}
    for key in ("version", "url", "ref", "commit", "mirror"):
        val = override.get(key, base.get(key, ""))
        if not isinstance(val, str) or (not val and key != "mirror"):
            raise SystemExit(f"invalid versions.json pin: {name}.{key}")
        out[key] = val
    return out

for prefix, name, use_upstream in (
    ("FFMPEG", "ffmpeg", False),
    ("LIBASS", "libass", False),
    ("MPV", "mpv", False),
    ("LIBPLACEBO", "libplacebo", True),
):
    pin = resolve_git(name, use_upstream=use_upstream)
    for k, v in pin.items():
        print(f"{prefix}_{k.upper()}={v}")
PY
)" || exit 1
  dump="${dump//$'\r'/}"

  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    printf -v "${line%%=*}" '%s' "${line#*=}"
  done <<< "$dump"
}

resolve_pins

checkout_verified_ref() {
  local url="$1"
  local ref="$2"
  local expected_commit="$3"
  local destination="$4"
  local mirror="${5:-}"
  local actual_commit source attempt

  if [[ ! "$expected_commit" =~ ^[0-9a-f]{40}$ ]]; then
    echo "Invalid Git commit pin for $url at $ref" >&2
    return 1
  fi

  rm -rf "$destination"
  for source in "$url" ${mirror:+"$mirror"}; do
    for attempt in 1 2 3; do
      if [[ "$ref" =~ ^[0-9a-f]{40}$ ]]; then
        if git init --quiet "$destination" &&
          git -C "$destination" fetch --quiet --depth 1 "$source" "$ref" &&
          git -C "$destination" update-ref --no-deref HEAD FETCH_HEAD; then
          break 2
        fi
      elif git clone --quiet --depth 1 --branch "$ref" --no-checkout \
        "$source" "$destination"; then
        break 2
      fi
      rm -rf "$destination"
      if [ "$attempt" -lt 3 ]; then sleep $((attempt * 5)); fi
    done
    echo "Could not clone $source at $ref after 3 attempts" >&2
  done

  if [ ! -d "$destination" ]; then
    echo "No source produced $ref for $url" >&2
    return 1
  fi

  actual_commit="$(git -C "$destination" rev-parse 'HEAD^{commit}')"
  if [ "$actual_commit" != "$expected_commit" ]; then
    echo "Git ref mismatch for $ref" >&2
    echo "Expected: $expected_commit" >&2
    echo "Actual:   $actual_commit" >&2
    rm -rf "$destination"
    return 1
  fi

  git -C "$destination" checkout --quiet --detach "$expected_commit"
}

apply_patch_series() {
  local component="$1" tree="$2"
  (cd "$PATCHES_ROOT" && python3 "$(win_path "$REPO_ROOT/scripts/patches.py")" apply "$component" windows "$(win_path "$tree")")
}

finish_step() {
  cd "$srcdir"
  printf '\n==> %s done.\n\n' "$1"
}

check_dll_imports() {
  local dll="$1"
  local imports
  imports="$(objdump -p "$dll" | awk '/DLL Name:/ { print $3 }' | tr -d '\r')"
  echo "=== DLL imports for $(basename "$dll") ==="
  echo "$imports"

  python3 - "$imports" <<'PY'
import re
import sys

ALLOWED = {
    "advapi32.dll",
    "avrt.dll",
    "bcrypt.dll",
    "cfgmgr32.dll",
    "combase.dll",
    "comctl32.dll",
    "comdlg32.dll",
    "crypt32.dll",
    "d3d11.dll",
    "d3d9.dll",
    "dbghelp.dll",
    "dnsapi.dll",
    "dsound.dll",
    "dwmapi.dll",
    "dwrite.dll",
    "dxgi.dll",
    "dxva2.dll",
    "gdi32.dll",
    "gdiplus.dll",
    "imagehlp.dll",
    "imm32.dll",
    "iphlpapi.dll",
    "kernel32.dll",
    "mfplat.dll",
    "mfuuid.dll",
    "mmdevapi.dll",
    "msimg32.dll",
    "msvcp140.dll",
    "msvcrt.dll",
    "ncrypt.dll",
    "netapi32.dll",
    "normaliz.dll",
    "ntdll.dll",
    "ole32.dll",
    "oleaut32.dll",
    "opengl32.dll",
    "pdh.dll",
    "powrprof.dll",
    "propsys.dll",
    "psapi.dll",
    "rpcrt4.dll",
    "secur32.dll",
    "setupapi.dll",
    "shcore.dll",
    "shell32.dll",
    "shlwapi.dll",
    "ucrtbase.dll",
    "user32.dll",
    "userenv.dll",
    "usp10.dll",
    "uuid.dll",
    "uxtheme.dll",
    "vcruntime140.dll",
    "vcruntime140_1.dll",
    "version.dll",
    "winhttp.dll",
    "wininet.dll",
    "winmm.dll",
    "winspool.drv",
    "wldap32.dll",
    "ws2_32.dll",
}
API_SET_RE = re.compile(r"^(api|ext)-ms-win-[a-z0-9-]+\.dll$")

imports = [line.strip() for line in sys.argv[1].splitlines() if line.strip()]
if not imports:
    raise SystemExit("error: objdump returned no DLL imports")

unexpected = sorted({
    name for name in imports
    if name.lower() not in ALLOWED and not API_SET_RE.match(name.lower())
})
if unexpected:
    raise SystemExit(
        "error: libmpv-2.dll imports non-Windows-system DLL(s): "
        + ", ".join(unexpected)
    )
print("DLL import check OK: Windows system/UCRT DLLs only.")
PY
}

cleanup_workdir=""
cleanup() {
  if [ -n "$cleanup_workdir" ]; then
    rm -rf -- "$cleanup_workdir"
  fi
}

main() {
  local workdir="${WORKDIR:-$REPO_ROOT/build/animetv-slim}"
  local prefix="${PREFIX:-$workdir/prefix}"
  local srcdir="$workdir/src"
  local out_dir="${OUT_DIR:-$REPO_ROOT/stage/windows-x64}"
  local jobs="${JOBS:-$(nproc)}"
  local keep_workdir="${KEEP_WORKDIR:-0}"

  rm -rf "$workdir" "$out_dir"
  mkdir -p "$srcdir" "$prefix" "$out_dir"
  if [[ "$keep_workdir" != "1" ]]; then
    cleanup_workdir="$workdir"
    trap cleanup EXIT
  fi

  local prefix_win
  prefix_win="$(win_path "$prefix")"
  export PKG_CONFIG_PATH="$prefix/lib/pkgconfig:/ucrt64/lib/pkgconfig:/ucrt64/share/pkgconfig"
  export ACLOCAL_PATH="/ucrt64/share/aclocal:${ACLOCAL_PATH:-}"

  cd "$srcdir"
  echo "==> Sources: $srcdir"
  echo "==> Prefix:  $prefix ($prefix_win)"
  echo "==> Output:  $out_dir"
  echo "==> Jobs:    $jobs"
  echo ""

  # ─── Step 1: FFmpeg (static, slim decoder-only) ────────────────────────────
  echo "==> Building ffmpeg $FFMPEG_VERSION (static, decoder-only)..."
  checkout_verified_ref \
    "$FFMPEG_URL" "$FFMPEG_REF" "$FFMPEG_COMMIT" \
    "$srcdir/ffmpeg-${FFMPEG_VERSION}"
  apply_patch_series ffmpeg "$srcdir/ffmpeg-${FFMPEG_VERSION}"
  cd "ffmpeg-${FFMPEG_VERSION}"

  ./configure \
    --prefix="$prefix" \
    --target-os=mingw32 \
    --arch=x86_64 \
    --enable-gpl \
    --enable-version3 \
    --enable-static \
    --disable-shared \
    --pkg-config-flags=--static \
    --enable-runtime-cpudetect \
    --disable-autodetect \
    --disable-programs \
    --disable-doc \
    --disable-debug \
    --enable-stripping \
    --disable-everything \
    --disable-encoders \
    --disable-muxers \
    --disable-devices \
    --disable-indevs \
    --disable-outdevs \
    --enable-network \
    --enable-openssl \
    --enable-libxml2 \
    --enable-libdav1d \
    --enable-zlib \
    --enable-bzlib \
    --enable-iconv \
    --enable-d3d11va \
    --enable-dxva2 \
    --enable-swscale \
    --enable-swresample \
    --enable-w32threads \
    --enable-decoder=h264,hevc,vp8,vp9,av1,libdav1d,mpeg4,mpeg2video,mjpeg,png,webp,gif,aac,aac_latm,opus,vorbis,flac,mp3,mp3float,ac3,eac3,truehd,dca,pcm_s16le,pcm_s16be,pcm_s24le,pcm_s24be,pcm_s32le,pcm_s32be,pcm_f32le,pcm_f32be,pcm_u8,alac,subrip,srt,webvtt,ass,ssa,mov_text,pgssub,dvdsub \
    --enable-hwaccel=h264_d3d11va,h264_d3d11va2,hevc_d3d11va,hevc_d3d11va2,vp9_d3d11va,vp9_d3d11va2,av1_d3d11va,av1_d3d11va2,mpeg2_d3d11va,mpeg2_d3d11va2,h264_dxva2,hevc_dxva2,vp9_dxva2,av1_dxva2,mpeg2_dxva2 \
    --enable-demuxer=hls,dash,matroska,mov,mpegts,mpegps,webm_dash_manifest,flv,ogg,mp3,flac,aac,ac3,eac3,wav,ass,srt,webvtt,image2,image2pipe,gif,png_pipe,jpeg_pipe,webp_pipe \
    --enable-parser=h264,hevc,vp8,vp9,av1,mpeg4video,mpegvideo,aac,aac_latm,opus,vorbis,flac,mpegaudio,ac3,dca,dvdsub \
    --enable-protocol=file,pipe,http,https,httpproxy,tls,tcp,udp,hls,crypto,data,subfile \
    --enable-bsf=aac_adtstoasc,av1_frame_split,av1_metadata,extract_extradata,h264_metadata,h264_mp4toannexb,hevc_metadata,hevc_mp4toannexb,vp9_metadata,vp9_superframe,vp9_superframe_split,null,pgs_frame_merge,dca_core \
    --enable-filter=abuffer,abuffersink,buffer,buffersink,acompressor,aeval,aformat,anull,aresample,bwdif,decimate,equalizer,fieldmatch,format,loudnorm,null,scale,setpts,asetpts,hwdownload,hwupload \
    --extra-cflags='-Wno-error=int-conversion'

  make -j"$jobs"
  make install
  finish_step ffmpeg

  # ─── Step 2: libplacebo (static, minimal — required by mpv v0.41.0) ────────
  echo "==> Building libplacebo $LIBPLACEBO_VERSION (static, minimal)..."
  checkout_verified_ref \
    "$LIBPLACEBO_URL" "$LIBPLACEBO_REF" "$LIBPLACEBO_COMMIT" \
    "$srcdir/libplacebo-v${LIBPLACEBO_VERSION}" "$LIBPLACEBO_MIRROR"
  cd "libplacebo-v${LIBPLACEBO_VERSION}"
  git submodule update --init --recursive --depth 1 || git submodule update --init --recursive

  meson setup build \
    --prefix="$prefix_win" \
    --libdir="$prefix_win/lib" \
    --default-library=static \
    --buildtype=release \
    -Dvulkan=disabled \
    -Dd3d11=disabled \
    -Dopengl=disabled \
    -Ddemos=false \
    -Dtests=false

  ninja -C build -j"$jobs"
  ninja -C build install
  finish_step libplacebo

  # ─── Step 3: libass (static, patched series matching mpv patches) ──────────
  echo "==> Building libass $LIBASS_VERSION (static, patched)..."
  checkout_verified_ref \
    "$LIBASS_URL" "$LIBASS_REF" "$LIBASS_COMMIT" \
    "$srcdir/libass-${LIBASS_VERSION}"
  apply_patch_series libass "$srcdir/libass-${LIBASS_VERSION}"
  cd "libass-${LIBASS_VERSION}"

  ./autogen.sh
  PKG_CONFIG="pkgconf --static" ./configure \
    --prefix="$prefix" \
    --enable-static \
    --disable-shared \
    --enable-fontconfig

  make -j"$jobs"
  make install
  finish_step libass

  # ─── Step 4: mpv (shared libmpv-2.dll, statically linked deps) ─────────────
  echo "==> Building mpv $MPV_VERSION (shared libmpv-2.dll)..."
  checkout_verified_ref \
    "$MPV_URL" "$MPV_REF" "$MPV_COMMIT" \
    "$srcdir/mpv-${MPV_VERSION}"
  apply_patch_series mpv "$srcdir/mpv-${MPV_VERSION}"
  cd "mpv-${MPV_VERSION}"

  # Pure-C libmpv links with gcc, so pull static libstdc++ right after libgraphite2.a.
  if [[ -f /ucrt64/lib/pkgconfig/graphite2.pc ]]; then
    local libstdcxx libwinpthread
    libstdcxx="$(cygpath -m "$(gcc -print-file-name=libstdc++.a)")"
    libwinpthread="$(cygpath -m "$(gcc -print-file-name=libwinpthread.a)")"
    mkdir -p "$prefix/lib/pkgconfig"
    cp /ucrt64/lib/pkgconfig/graphite2.pc "$prefix/lib/pkgconfig/graphite2.pc"
    if grep -q '^Libs\.private:' "$prefix/lib/pkgconfig/graphite2.pc"; then
      sed -i "s|^Libs\\.private:.*|& $libstdcxx $libwinpthread|" "$prefix/lib/pkgconfig/graphite2.pc"
    else
      printf '\nLibs.private: %s %s\n' "$libstdcxx" "$libwinpthread" >> "$prefix/lib/pkgconfig/graphite2.pc"
    fi
  fi

  # Keep d3d11 VO disabled (it requires shaderc + spirv-cross); AnimeTV uses SW render API
  # with d3d11va/dxva2 hwdec via d3d-hwaccel / d3d9-hwaccel.
  meson setup build \
    --prefix="$prefix_win" \
    --libdir="$prefix_win/lib" \
    --default-library=shared \
    --prefer-static \
    --buildtype=release \
    -Db_ndebug=true \
    -Dlibmpv=true \
    -Dcplayer=false \
    -Dbuild-date=false \
    -Dtests=false \
    -Dlua=disabled \
    -Djavascript=disabled \
    -Dcplugins=disabled \
    -Dmanpage-build=disabled \
    -Dpdf-build=disabled \
    -Dvulkan=disabled \
    -Dshaderc=disabled \
    -Dspirv-cross=disabled \
    -Dgl=disabled \
    -Dd3d11=disabled \
    -Dd3d-hwaccel=enabled \
    -Dd3d9-hwaccel=enabled \
    -Dlcms2=disabled \
    -Ddvdnav=disabled \
    -Dlibbluray=disabled \
    -Dlibarchive=disabled \
    -Duchardet=disabled \
    -Dopenal=disabled \
    -Dsdl2-gamepad=disabled \
    -Drubberband=disabled \
    -Dvapoursynth=disabled \
    -Dsixel=disabled \
    -Dc_args="['-Wno-error=int-conversion']" \
    -Dc_link_args="['-static-libgcc','-static-libstdc++','-Wl,-Bstatic','-l:libwinpthread.a','-Wl,-Bdynamic']" \
    -Dcpp_link_args="['-static-libgcc','-static-libstdc++','-Wl,-Bstatic','-l:libwinpthread.a','-Wl,-Bdynamic']"

  ninja -C build -j"$jobs"
  ninja -C build install
  finish_step mpv

  # ─── Step 5: Stage, strip, verify imports, collect licenses ────────────────
  local dll_src=""
  for candidate in "$prefix/bin/libmpv-2.dll" "$srcdir/mpv-${MPV_VERSION}/build/libmpv-2.dll"; do
    if [[ -f "$candidate" ]]; then
      dll_src="$candidate"
      break
    fi
  done
  if [[ -z "$dll_src" ]]; then
    echo "error: libmpv-2.dll not found after build" >&2
    exit 1
  fi

  cp "$dll_src" "$out_dir/libmpv-2.dll"
  chmod 755 "$out_dir/libmpv-2.dll"

  local before_bytes after_bytes
  before_bytes="$(stat -c%s "$out_dir/libmpv-2.dll")"
  strip --strip-unneeded "$out_dir/libmpv-2.dll"
  after_bytes="$(stat -c%s "$out_dir/libmpv-2.dll")"
  echo "=== strip libmpv-2.dll ==="
  echo "Before: $before_bytes bytes"
  echo "After:  $after_bytes bytes"
  echo "Saved:  $((before_bytes - after_bytes)) bytes"

  check_dll_imports "$out_dir/libmpv-2.dll"

  mkdir -p "$out_dir/licenses/msys2"
  python3 "$(win_path "$REPO_ROOT/scripts/licenses.py")" collect "$(win_path "$out_dir/licenses")" \
    "ffmpeg=$(win_path "$srcdir/ffmpeg-${FFMPEG_VERSION}")" \
    "libplacebo=$(win_path "$srcdir/libplacebo-v${LIBPLACEBO_VERSION}")" \
    "libass=$(win_path "$srcdir/libass-${LIBASS_VERSION}")" \
    "mpv=$(win_path "$srcdir/mpv-${MPV_VERSION}")"

  local pkg
  for pkg in dav1d openssl libxml2 zlib bzip2 freetype fribidi harfbuzz libunibreak libpng fontconfig libiconv glib2 pcre2 expat brotli graphite2 gettext-runtime xz winpthreads gcc-libs; do
    if [[ -d "/ucrt64/share/licenses/$pkg" ]]; then
      cp -r "/ucrt64/share/licenses/$pkg" "$out_dir/licenses/msys2/$pkg"
    fi
  done

  cat > "$out_dir/THIRD_PARTY_NOTICES.txt" <<EOF
Windows x64 slim decoder-only libmpv-2.dll built via MSYS2 UCRT64 (platforms/windows/build-animetv-slim.sh).

Source-built pinned components (versions.json):
- ffmpeg $FFMPEG_VERSION ($FFMPEG_COMMIT)
- libplacebo $LIBPLACEBO_VERSION ($LIBPLACEBO_COMMIT) [minimal static, no vulkan/d3d11/opengl]
- libass $LIBASS_VERSION ($LIBASS_COMMIT) [with repo windows patch series]
- mpv $MPV_VERSION ($MPV_COMMIT) [with repo windows patch series]

Statically linked MSYS2 UCRT64 packages include dav1d, openssl, libxml2, zlib, bzip2,
freetype, fribidi, harfbuzz, libunibreak, libpng, fontconfig, libiconv (and their static
transitive deps such as glib2, pcre2, expat, brotli, graphite2, gettext-runtime, xz,
libwinpthread, libgcc, libstdc++).

See licenses/ for component license texts.
EOF

  echo "==> Slim Windows libmpv-2.dll staged in $out_dir"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
