@echo off & title White Background & (where py >nul 2>&1 || (echo Python is not installed - installing it now... & winget install -e --id Python.Python.3.12 --accept-package-agreements --accept-source-agreements & echo. & echo Done. Close this window and double-click the file again. & pause & exit /b)) & py -u -x "%~f0" %* & pause & exit /b
# ---------------------------------------------------------------------------
# Everything below is Python. Drop this .bat into a folder of photos and
# double-click it (or drag a folder onto it).
#
# Built to Nordstrom's vendor image specs for shoes:
#   - 2640 x 4048 portrait (Nordstrom's in-house size, 2:3 crop)
#   - pure white background, RGB 255
#   - product centered, whole item in frame (never cropped into)
#   - NEVER enlarged: photos too small to fill the frame without upscaling
#     go to a "Too small - reshoot" folder instead (Nordstrom rejects
#     upscaled images)
#   - sRGB JPG at max quality, well under 20 MB
#   - warns if the file name isn't Brand Name_VPN_Color.jpg
# Your original photos are never changed.
# ---------------------------------------------------------------------------
W, H = 2640, 4048      # output size in pixels
MARGIN = 0.06          # white space on each side (0.06 = 6%); lower = bigger product
OUT_NAME = "White Background"
SMALL_NAME = "Too small - reshoot"
MAX_MB = 20
USE_GPU = True         # run the AI on the graphics card when possible (much faster)
QUALITY = "best"       # "best" = cleanest edges (BiRefNet, ~1 GB download, slower); "fast" = quicker, rougher edges

import io, json, os, re, subprocess, sys
from pathlib import Path
print("Starting... loading the background-removal tools.")
print("The first run can sit here quietly for 1-3 minutes while they set up - that is normal.\n", flush=True)


# --------------------------------------------------------------- GPU support
GPU_STATE = Path.home() / ".nordstrom-photo-prep" / "gpu.json"


def has_dist(name):
    """Is a package installed? (checked without loading it - loaded files can't be swapped)"""
    from importlib import metadata
    try:
        metadata.distribution(name)
        return True
    except metadata.PackageNotFoundError:
        return False


def setup_gpu_runtime(wanted):
    """Windows: swap the CPU AI engine for DirectML, which runs the AI on any DirectX 12
    graphics card (NVIDIA, AMD, Intel). Done once, before the engine is loaded."""
    if os.name != "nt" or not wanted or has_dist("onnxruntime-directml"):
        return
    try:
        if json.loads(GPU_STATE.read_text()).get("failed"):
            return
    except Exception:
        pass
    print("Setting up graphics card (GPU) support - one time, about a minute...", flush=True)
    pip = [sys.executable, "-m", "pip"]
    try:
        for d in ("onnxruntime", "onnxruntime-gpu"):
            if has_dist(d):
                subprocess.check_call(pip + ["uninstall", "-y", "--quiet", d])
        subprocess.check_call(pip + ["install", "--quiet", "onnxruntime-directml"])
    except Exception as e:
        print("GPU support couldn't be installed - using the processor instead.", flush=True)
        GPU_STATE.parent.mkdir(parents=True, exist_ok=True)
        GPU_STATE.write_text(json.dumps({"failed": str(e)[:300]}))
        if not has_dist("onnxruntime"):
            subprocess.call(pip + ["install", "--quiet", "onnxruntime"])


def ensure_tools(gpu_wanted):
    need = [d for d in ("rembg", "pillow", "pillow-heif", "opencv-python-headless") if not has_dist(d)]
    if not any(has_dist(d) for d in ("onnxruntime", "onnxruntime-directml", "onnxruntime-gpu")):
        need.append("onnxruntime")
    if need:
        print("Installing tools...", flush=True)
        subprocess.check_call([sys.executable, "-m", "pip", "install", "--quiet", *need])
    setup_gpu_runtime(gpu_wanted)


ensure_tools(USE_GPU)

import pillow_heif
from PIL import Image, ImageCms, ImageOps
from rembg import new_session, remove

pillow_heif.register_heif_opener()  # lets it read iPhone .HEIC photos
import numpy as np

MODELS = {"best": "birefnet-general", "fast": "isnet-general-use"}


def make_session(quality, gpu=True):
    """AI model session. 'best' = BiRefNet (fine detail, ~1 GB download, needs ~6 GB RAM).
    gpu: run on the graphics card through DirectML when it's available."""
    import onnxruntime as ort
    from rembg import new_session
    so = ort.SessionOptions()
    so.enable_cpu_mem_arena = False   # lower peak memory
    providers = ["CPUExecutionProvider"]
    if gpu and "DmlExecutionProvider" in ort.get_available_providers():
        so.enable_mem_pattern = False                         # DirectML requirements
        so.execution_mode = ort.ExecutionMode.ORT_SEQUENTIAL
        providers = ["DmlExecutionProvider", "CPUExecutionProvider"]
    return new_session(MODELS[quality], sess_opts=so, providers=providers)


def session_device(sessions):
    """'GPU' if any model is actually running on the graphics card, else 'CPU'."""
    for s in (sessions or {}).values():
        try:
            if s.inner_session.get_providers()[0] == "DmlExecutionProvider":
                return "GPU"
        except Exception:
            pass
    return "CPU"


def mask_from_white(img, tol=12):
    from PIL import ImageChops
    diff = ImageChops.difference(img, Image.new("RGB", img.size, "white")).convert("L")
    return diff.point(lambda v: 255 if v > tol else 0)


def local_backdrop(lum, product):
    import numpy as np
    """Estimate backdrop brightness everywhere (also behind the product)."""
    import cv2
    h, w = lum.shape
    k = 16
    sl = cv2.resize(lum, (w // k, h // k), interpolation=cv2.INTER_AREA)
    sp = cv2.resize(product.astype(np.uint8) * 255, (w // k, h // k), interpolation=cv2.INTER_NEAREST)
    sp = cv2.dilate(sp, np.ones((9, 9), np.uint8))
    bg = cv2.inpaint(np.clip(sl, 0, 255).astype(np.uint8), sp, 15, cv2.INPAINT_TELEA).astype(np.float32)
    bg = cv2.GaussianBlur(bg, (0, 0), 3)
    return cv2.resize(bg, (w, h), interpolation=cv2.INTER_LINEAR)


def combine_masks(img, best, fast):
    """best/fast: L masks from the two AI models. Best is cleaner but can miss white parts on a
    light backdrop (white toe caps, rubber sidewalls). Adds back what the fast model sees there
    when it isn't a shadow, fills gaps enclosed by the shoe, and seals thin light seams."""
    import cv2
    import numpy as np
    a = np.asarray(img).astype(np.float32)
    lum = a @ np.array([0.299, 0.587, 0.114], np.float32)
    B = np.asarray(best).astype(np.float32)
    F = np.asarray(fast).astype(np.float32)
    union = (B > 128) | (F > 128)
    bg = local_backdrop(lum, union)
    extra = (F > 128) & (B < 128)                      # parts only the fast model kept
    n, lab, stats, _ = cv2.connectedComponentsWithStats(extra.astype(np.uint8), 8)
    near = cv2.dilate((B > 128).astype(np.uint8), np.ones((15, 15), np.uint8)) > 0
    touch = np.zeros(n, bool)
    touch[np.unique(lab[near & extra])] = True
    keep = np.zeros(n, bool)
    for i in np.nonzero(touch & (stats[:, cv2.CC_STAT_AREA] >= 0.0005 * lum.size))[0]:
        if i == 0:
            continue
        m = lab == i
        not_shadow = np.median(lum[m] - bg[m]) > -25      # shadows are much darker than the backdrop
        confident = (F[m] > 250).mean() > 0.25 or np.median(F[m]) > 235   # fast model is sure it's product
        keep[i] = not_shadow and confident
    add = keep[lab]
    out = np.where(add, np.maximum(B, F), B)
    # second pass: thick regions the fast model half-believes (35+ of 255) next to the shoe that
    # aren't shadows - e.g. a white toe cap. Thin halos around edges are removed by the opening.
    k = max(15, int(max(h_ := out.shape[0], out.shape[1]) * 0.006)) | 1
    soft = ((F > 35) & (out < 128)).astype(np.uint8)
    soft = cv2.morphologyEx(soft, cv2.MORPH_OPEN, cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (k, k)))
    n3, lab3, st3, _ = cv2.connectedComponentsWithStats(soft, 8)
    near2 = cv2.dilate((out > 128).astype(np.uint8), np.ones((k, k), np.uint8)) > 0
    region = np.zeros(out.shape, bool)
    for i in range(1, n3):
        if st3[i, cv2.CC_STAT_AREA] < 0.002 * lum.size:
            continue
        m = lab3 == i
        if (near2 & m).any() and np.median(lum[m] - bg[m]) > -25:
            region |= m
    if region.any():
        region = cv2.morphologyEx(region.astype(np.uint8), cv2.MORPH_CLOSE, np.ones((k, k), np.uint8)) > 0
        soft_edge = cv2.GaussianBlur(region.astype(np.float32) * 255, (0, 0), 2)
        out = np.maximum(out, soft_edge)
    extra_px = int(region.sum())
    # fill gaps fully enclosed by the shoe (e.g. a white toe cap inside its rubber rim) when the
    # fast model partly sees product there; real openings (sandal straps) score near zero and stay open
    solid = (out > 128).astype(np.uint8)
    prod_area = max(int(solid.sum()), 1)
    inv = 1 - solid
    n2, lab2, st2, _ = cv2.connectedComponentsWithStats(inv, 4)
    h, w = solid.shape
    filled = 0
    for i in range(1, n2):
        x, y, bw, bh, ar = st2[i]
        if x == 0 or y == 0 or x + bw >= w or y + bh >= h:      # touches the photo edge: real background
            continue
        m = lab2 == i
        tiny = ar < 0.01 * prod_area                       # slivers/notches inside the shoe outline
        if (F[m].mean() > 90 or (tiny and F[m].mean() > 30)) and np.median(lum[m] - bg[m]) > -25:
            out[m] = np.maximum(out[m], np.maximum(F[m], 230))
            filled += int(ar)
    # seal thin half-transparent seams between solid parts (e.g. toe cap meeting its rubber rim)
    ks = max(9, int(max(out.shape) * 0.004)) | 1
    closed = cv2.morphologyEx(out.astype(np.uint8), cv2.MORPH_CLOSE,
                              cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (ks, ks))).astype(np.float32)
    seam = (closed > out + 20) & (F > 30) & (lum > bg - 25)       # never seal dark gaps (tread lugs, shadows)
    out = np.where(seam, closed, out)
    return Image.fromarray(out.astype(np.uint8)), int(add.sum()) + filled + extra_px + int(seam.sum())


def ai_mask(img, s, sessions):
    """Cut-out mask for img using the quality setting's model(s)."""
    from rembg import remove
    if s.get("quality") == "fast":
        return remove(img, session=sessions["fast"], only_mask=True, post_process_mask=True)
    best = remove(img, session=sessions["best"], only_mask=True)
    fast = remove(img, session=sessions["fast"], only_mask=True)
    return combine_masks(img, best, fast)[0]


def compose(img, mask, W, H, margin):
    """Cut the product out with its soft mask and center it on a pure white W x H canvas.
    Returns (canvas, scale) where scale > 1 means the product had to be enlarged."""
    import numpy as np
    from PIL import ImageFilter
    from pymatting import estimate_foreground_ml
    m = mask.point(lambda a: 0 if a < 12 else a)                     # drop faint noise
    bb = m.point(lambda a: 255 if a > 40 else 0).getbbox()
    if not bb:
        return None, None
    l, t, r, b = bb
    scale = min(W * (1 - 2 * margin) / (r - l), H * (1 - 2 * margin) / (b - t))
    pad = 8
    box = (max(l - pad, 0), max(t - pad, 0), min(r + pad, img.width), min(b + pad, img.height))
    size = (max(1, round((box[2] - box[0]) * scale)), max(1, round((box[3] - box[1]) * scale)))
    ci = img.crop(box).resize(size, Image.LANCZOS)
    cm = m.crop(box).resize(size, Image.LANCZOS)
    cm = cm.filter(ImageFilter.MinFilter(3)).filter(ImageFilter.GaussianBlur(0.6))   # tighten edge 1 px
    rgb = np.asarray(ci).astype(np.float64) / 255
    a = np.asarray(cm).astype(np.float64) / 255
    rgb = np.clip(estimate_foreground_ml(rgb, a), 0, 1)              # remove background color from edges
    out = rgb * a[..., None] + (1 - a[..., None])                    # onto pure white
    tile = Image.fromarray((out * 255 + 0.5).astype(np.uint8))
    canvas = Image.new("RGB", (W, H), (255, 255, 255))
    x = (W - round((r - l) * scale)) // 2 - round((l - box[0]) * scale)
    y = (H - round((b - t) * scale)) // 2 - round((t - box[1]) * scale)
    canvas.paste(tile, (x, y))
    return canvas, scale



EXTS = {".jpg", ".jpeg", ".png", ".webp", ".heic", ".heif", ".bmp", ".tif", ".tiff"}
NAME_OK = re.compile(r"^[^_]+_[^_]+_[^_]+$")   # Brand Name_VPN_Color
SRGB = ImageCms.createProfile("sRGB")
SRGB_BYTES = ImageCms.ImageCmsProfile(SRGB).tobytes()


def to_srgb(img):
    """iPhones shoot in Display P3; convert so colors look right on Nordstrom's site."""
    icc = img.info.get("icc_profile")
    if not icc:
        return img
    try:
        src = ImageCms.ImageCmsProfile(io.BytesIO(icc))
        mode = "RGBA" if "A" in img.getbands() else "RGB"
        return ImageCms.profileToProfile(img, src, SRGB, outputMode=mode)
    except Exception:
        return img


src = Path(sys.argv[1]) if len(sys.argv) > 1 and Path(sys.argv[1]).is_dir() else Path(__file__).resolve().parent
out, small = src / OUT_NAME, src / SMALL_NAME
files = sorted(p for p in src.iterdir() if p.is_file() and p.suffix.lower() in EXTS)
if not files:
    print(f"No photos found in {src}")
    sys.exit()
out.mkdir(exist_ok=True)

print(f"Processing {len(files)} photo(s) in {src}")
print("Loading background-removal model...")
print("(Best quality downloads ~1 GB the first time.)" if QUALITY == "best" else "")
sessions = {q: make_session(q, USE_GPU) for q in (["best", "fast"] if QUALITY == "best" else ["fast"])}
print(f"AI is running on the {'graphics card (GPU)' if session_device(sessions) == 'GPU' else 'processor (CPU)'}.")

ok, too_small, bad_names = 0, [], []
for i, f in enumerate(files, 1):
    print(f"[{i}/{len(files)}] {f.name}", end=" ... ", flush=True)
    try:
        img = ImageOps.exif_transpose(Image.open(f))
        img = to_srgb(img.convert("RGB")).convert("RGB")
        mask = ai_mask(img, {"quality": QUALITY}, sessions)
        canvas, scale = compose(img, mask, W, H, MARGIN)
        if canvas is None:
            print("no product found, skipped")
            continue
        dest_dir = out
        if scale > 1.02:   # would need enlarging -> Nordstrom rejects upscaled images
            small.mkdir(exist_ok=True)
            dest_dir = small
            too_small.append(f"{f.name} (needs {scale:.1f}x enlargement)")
        dest = dest_dir / f"{f.stem}.jpg"
        for q in (100, 95, 92):
            canvas.save(dest, quality=q, subsampling=0, dpi=(300, 300), icc_profile=SRGB_BYTES)
            if dest.stat().st_size < MAX_MB * 1024 * 1024:
                break
        if not NAME_OK.match(f.stem):
            bad_names.append(f.name)
        print("TOO SMALL - see list below" if dest_dir is small else "done")
        if dest_dir is out:
            ok += 1
    except Exception as e:
        print(f"FAILED: {e}")

print(f"\nFinished: {ok} ready for Nordstrom in '{OUT_NAME}'")
if too_small:
    print(f"\n{len(too_small)} photo(s) are too small - Nordstrom rejects enlarged images.")
    print(f"Use the original full-size camera photo instead. (Saved in '{SMALL_NAME}' for reference only.)")
    for t in too_small:
        print("   -", t)
if bad_names:
    print("\nRename these to Nordstrom's format  Brand Name_VPN_Color.jpg  (e.g. Leith_TL351309MI_Blue.jpg):")
    for n in bad_names:
        print("   -", n)
print("\nStill check by eye: whole shoe visible, single shoe (not a pair), clean edges, no text or logos added.")
