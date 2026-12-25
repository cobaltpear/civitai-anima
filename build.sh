#!/bin/sh
# Anima Universal (any Anima model from Civitai or Hugging Face) — everything the worker image needs. The Dockerfile in your copy downloads this file
# from the original repo on every build, so fixes made there reach you with a rebuild.
set -eu
# civitai.env in your copy (made by Cobalt Pear's «Add your token» link) wins over the two Dockerfile lines
if [ -f /setup/civitai.env ]; then
  for k in CIVITAI_TOKEN CIVITAI_MODEL HF_TOKEN; do
    v=$(sed -n "s/^[[:space:]]*$k[[:space:]]*=//p" /setup/civitai.env | tr -d '\r"'"'"' ' | head -n 1)
    [ -z "$v" ] || eval "$k=\$v"
  done
fi
export CIVITAI_TOKEN CIVITAI_MODEL HF_TOKEN
case "${CIVITAI_MODEL:-}" in ""|PASTE_*) echo "ERROR: put the model in civitai.env (or at the top of the Dockerfile) — its Civitai page link or version number, or its Hugging Face link" >&2; exit 1;; esac

# Find the one file the link means, check it is an Anima model, then download it and check its SHA-256.
# Civitai: its API names the file. Hugging Face: the repo's single-file model (a .safetensors at its top, not the diffusers folders).
# The model is always saved as diffusion_models/model.safetensors — the pack's workflow loads that name.
python3 - <<'PY'
import hashlib, json, os, re, struct, sys, urllib.request
token, link, hf_token = os.environ.get("CIVITAI_TOKEN", ""), os.environ["CIVITAI_MODEL"].strip(), os.environ.get("HF_TOKEN", "")
def fail(msg): sys.exit("ERROR: " + msg)
def download(url, dest, sha, name, headers={}):
    h = hashlib.sha256()
    try: r = urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": "cobaltpear", **headers}), timeout=600)
    except urllib.error.HTTPError as e:
        fail(f"the download of {name} was refused ({e.code})" + (" — the version is probably in Early Access, or its page asks you to accept or buy it first; open the page while logged in with the account of your token" if e.code in (401, 403) else ""))
    with r, open(dest, "wb") as out:
        while chunk := r.read(1 << 22): h.update(chunk); out.write(chunk)
    if sha and h.hexdigest() != sha: fail(f"{name} does not match its SHA-256 — try the build again")
    print("SHA-256 OK" if sha else "No SHA-256 listed for this file — not checked")
dest = "/comfyui/models/diffusion_models/model.safetensors"
hf = None if "civitai.com" in link or re.fullmatch(r"\d+", link) else \
    re.fullmatch(r"(?:https?://huggingface\.co/)?([\w.-]+/[\w.-]+)(?:/(?:blob|resolve|tree)/[^/]+(?:/(.+?))?)?/?(?:\?.*)?", link)
if hf:
    repo, want = hf.group(1), hf.group(2)
    auth = {"Authorization": "Bearer " + hf_token} if hf_token and not hf_token.startswith("PASTE_") else {}
    def get(url, **kw):
        try: return urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": "cobaltpear", **auth, **kw}), timeout=60)
        except urllib.error.HTTPError as e:
            fail(f"Hugging Face answered {e.code} for {repo}" + (" — it is gated: accept its license on its page and put HF_TOKEN=<a Read token> in civitai.env" if e.code in (401, 403) else ""))
    info = json.load(get(f"https://huggingface.co/api/models/{repo}?blobs=true"))
    files = [f for f in info.get("siblings", []) if f["rfilename"].endswith(".safetensors") and (f["rfilename"] == want if want else "/" not in f["rfilename"])]
    files = [f for f in files if f.get("size", 0) > 3e+09 or want]  # a whole model, not a VAE or a LoRA
    if not files: fail(f"{repo} has no single-file checkpoint (.safetensors) at its top — it only has diffusers folders, which this worker can't load")
    f = min(files, key=lambda f: f.get("size", 0))  # fp16 rather than fp32
    url = f"https://huggingface.co/{repo}/resolve/main/{f['rfilename']}"
    head = get(url, Range="bytes=0-7").read(); n = struct.unpack("<Q", head)[0]
    keys = list(json.loads(get(url, Range=f"bytes=8-{7 + n}").read()))
    if not any("llm_adapter." in k for k in keys): fail(f"{f['rfilename']} is not an Anima model — this worker takes Anima models only")
    print(f"Hugging Face: {repo} — {f['rfilename']}")
    print(f"Downloading {f['rfilename']} ({f.get('size', 0) / 1e9:.1f} GB)")
    download(url, dest, (f.get("lfs") or {}).get("sha256", ""), f["rfilename"], auth)
    json.dump({"repo": repo, "name": repo.split("/")[-1], "file": f["rfilename"], "base": "Anima"}, open("/comfyui/models/diffusion_models/model.json", "w"))
    sys.exit(0)
if not token or token.startswith("PASTE_"): fail("put your Civitai token in civitai.env (or at the top of the Dockerfile)")
# a model file the worker loads: .safetensors (full precision, FP8, INT8 or NVFP4 — ComfyUI v0.43 loads them as they are) or .gguf (the ComfyUI-GGUF node)
def gguf(f): return f.get("metadata", {}).get("format") == "GGUF" or f["name"].lower().endswith(".gguf")
def usable(v):
    return [f for f in v.get("files", []) if f.get("type") in ("Model", "Diffusion Model")
            and (gguf(f) or f.get("metadata", {}).get("format") == "SafeTensor" and f["name"].lower().endswith(".safetensors"))
            and not nf4(f)]
def nf4(f):  # bitsandbytes NF4 needs a node no Anima model uses yet; no Anima NF4 file exists to test one with
    return f.get("metadata", {}).get("fp") == "nf4" or bool(re.search(r"(^|[^v])nf4", f["name"], re.I))
def nvfp4(f): return f.get("metadata", {}).get("fp") == "nvfp4" or "nvfp4" in f["name"].lower()
def rank(f):  # a plain file first (BF16, FP16 or FP8 — the smallest: faster to build), then INT8, then GGUF (its largest = best quality), NVFP4 only when that is all there is; then the smallest
    fp, name = f.get("metadata", {}).get("fp") or "", f["name"].lower()
    if nvfp4(f): return (3, f.get("sizeKB", 0))
    if gguf(f): return (2, -f.get("sizeKB", 0))
    if fp == "int8" or re.search(r"int8|convrot", name): return (1, f.get("sizeKB", 0))
    return (0, f.get("sizeKB", 0))
def get(path):
    req = urllib.request.Request("https://civitai.com/api/v1/" + path, headers={"Authorization": "Bearer " + token, "User-Agent": "cobaltpear"})
    try: return json.load(urllib.request.urlopen(req, timeout=60))
    except Exception as e: fail(f"could not ask Civitai about {link!r} ({e})")
m = re.search(r"modelVersionId=(\d+)", link) or re.fullmatch(r"(\d+)", link)
if m: version = get(f"model-versions/{m.group(1)}")
else:
    m = re.search(r"/models/(\d+)", link) or fail(f"CIVITAI_MODEL {link!r} is not a Civitai model link")
    vs = get(f"models/{m.group(1)}")["modelVersions"]
    version = next((v for v in vs if usable(v)), vs[0])   # the newest version with a file this worker can load
    version = get(f"model-versions/{version['id']}")
base, kind = version.get("baseModel", ""), version.get("model", {}).get("type", "")
print(f"Civitai: {version.get('model', {}).get('name')} — {version.get('name')} (version {version['id']}, {base}, {kind})")
if kind != "Checkpoint": fail(f"this is a {kind}, not a Checkpoint")
if base not in ('Anima', 'Anima Turbo'): fail(f"this is a {base} model — this worker takes Anima and Anima Turbo models (base model Anima or Anima Turbo on Civitai)")
files = usable(version)
if not files: fail("this version has no model file the worker loads (.safetensors or .gguf; NF4 is not taken yet) — pick another version")
f = min(files, key=rank)
if gguf(f): dest = "/comfyui/models/diffusion_models/model.gguf"
if nvfp4(f): print("WARNING: this version has only an NVFP4 file. It makes good pictures only on an RTX 50-series or B200-class GPU (Blackwell) — on older GPUs the picture comes out blurred and smeared. Tick a Blackwell GPU for this endpoint, or pick a version with another file.")
print(f"Downloading {f['name']} ({f.get('sizeKB', 0) / 1e6:.1f} GB)")
download(f["downloadUrl"] + ("&" if "?" in f["downloadUrl"] else "?") + "token=" + token, dest, f.get("hashes", {}).get("SHA256", "").lower(), f["name"])
json.dump({"version": version["id"], "name": version.get("model", {}).get("name"), "file": f["name"], "base": base}, open("/comfyui/models/diffusion_models/model.json", "w"))
def local_keys(p):
    with open(p, "rb") as fh: n = struct.unpack("<Q", fh.read(8))[0]; return list(json.loads(fh.read(n)))
if not gguf(f):  # a GGUF file is checked after ComfyUI-GGUF is installed (below)
    keys = local_keys(dest)
    if not any("llm_adapter." in k for k in keys): fail(f"{f['name']} is not an Anima model inside, though Civitai lists it as {base} — pick another version")
PY

# the text encoder and VAE every Anima model uses, pinned by SHA-256
file() {
  wget -q -O "$1" "$2"
  echo "$3  $1" | sha256sum -c - || { echo "ERROR: $1 changed upstream — wait for an update of the original repo, then rebuild" >&2; exit 1; }
}

file /comfyui/models/text_encoders/qwen_3_06b_base.safetensors \
  "https://huggingface.co/circlestone-labs/Anima/resolve/f973fc41ec7545364ac9776c2440285f43ff2a30/split_files/text_encoders/qwen_3_06b_base.safetensors" \
  cd2a512003e2f9f3cd3c32a9c3573f820bb28c940f73c57b1ddaa983d9223eba

file /comfyui/models/vae/qwen_image_vae.safetensors \
  "https://huggingface.co/circlestone-labs/Anima/resolve/f973fc41ec7545364ac9776c2440285f43ff2a30/split_files/vae/qwen_image_vae.safetensors" \
  a70580f0213e67967ee9c95f05bb400e8fb08307e017a924bf3441223e023d1f

# Anima needs a newer ComfyUI than the base image has (INT8 files load natively)
cd /comfyui
git fetch --depth 1 https://github.com/Comfy-Org/ComfyUI.git tag v0.43.1
git checkout -f v0.43.1
uv pip install --python /opt/venv/bin/python -r requirements.txt "transformers>=4.50.3,<5" "huggingface-hub<1.0"
# GGUF models load with the ComfyUI-GGUF node (pinned); the worker swaps it in when the model is model.gguf
git clone -q https://github.com/city96/ComfyUI-GGUF.git custom_nodes/ComfyUI-GGUF
git -C custom_nodes/ComfyUI-GGUF checkout -q 6ea2651e7df66d7585f6ffee804b20e92fb38b8a
uv pip install --python /opt/venv/bin/python -r custom_nodes/ComfyUI-GGUF/requirements.txt
if [ -f /comfyui/models/diffusion_models/model.gguf ]; then
  /opt/venv/bin/python -c "
import sys, gguf
names = [t.name for t in gguf.GGUFReader('/comfyui/models/diffusion_models/model.gguf').tensors]
any('llm_adapter.' in n for n in names) or sys.exit('ERROR: this GGUF file is not an Anima model inside — pick another version')
print('GGUF: an Anima model,', len(names), 'tensors')"
fi
timeout 300 /opt/venv/bin/python main.py --quick-test-for-ci --cpu
