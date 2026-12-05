"""Memory gate for nvim-local's model (run through tests/memory-gate.sh, not directly).

Drives llama-server through one realistic long session and decides whether the model fits this Mac:
  load -> short reply -> long chat (~hard limit) -> appended turn -> two /review-sized passes -> back to
  the long chat -> a handoff-sized request -> the long chat once more (checks the handoff's slot pin).
Requests are pinned like nvim-local's (lib/slots.lua): the chat in slot 0, everything else in slot 1, when
presets.ini has parallel >= 2.
Memory is sampled every 5 s the whole time. Results: report.md, results.json, samples.csv and the
server log excerpt in the output folder. Standard library only.

Gates (FAIL on any):
  G1 load     the model loads, every request succeeds, no Metal/memory errors in the server log
  G2 pressure macOS memory pressure never reaches critical, swap grows by at most --max-swap-growth MiB, and
              at most --max-swap-outs MiB are written to swap during the run (paging out and back in can end with
              little net growth: 993 MiB growth but 4,039 MiB swapped out on 2026-12-05). A PASS within
              --borderline MiB of either limit is reported as BORDERLINE: run the gate again and count the worse run.
              Pages other apps lost in an earlier run stay out, so only the first gate after a quiet start is fair.
  G3 speed    reply speed at depth (the long chat's first reply) is at least --min-depth-tps (8.0 tok/s: about
              today's 12B, 8.8-11.4 in every gate) and at least --depth-ratio (85%) of the same model's speed at
              that depth with nothing else loaded (llama-bench, measured beforehand with --depth-ref and cached
              per model file and settings). The first catches a model too slow to use; the second catches memory
              trouble whatever the model's design. Replaced "70% of the short-reply speed" on 2026-12-05: a
              mixture-of-experts model keeps less of its speed at depth by design (Gemma 4 26B-A4B IQ3_S: 37.1 ->
              17.95 tok/s at 45k with no pressure; the 12B 10.4 -> 8.8), so the ratio failed a model 2x faster.
              No reference for this model and these settings fails G3 (measure one first, see --depth-ref).
  G4 resident the long chat is not re-read after the /review passes, nor after the handoff
Info only: exact recall of an ID near the start of the long chat, prompt speed, the server's slot and
prompt-cache log lines, and file page-ins after the model has loaded (model weights are mapped from the file:
when they don't fit, macOS drops and re-reads them without using swap, so G2 cannot see it).

--lsp FILE (repeatable) opens FILE in a headless nvim-local before the model loads, so its language server
(gopls, terraform-ls, pyright, ... as configured; rust-analyzer is started directly for .rs files) runs and
indexes its project for the whole session. The gate then measures the model and the language servers
together. A FILE whose language server never attaches fails G1 (the run would not test what it claims).

--depth-ref measures G3's reference and exits: llama-bench on the preset's model file with its GPU layers,
flash attention, KV cache types, batch sizes and n-cpu-moe, at --chat-tokens depth. Run it with no model loaded
and not right before a gate: it loads the whole model, which pushes other apps' memory out the way an earlier
gate does and would flatter G2. Results are kept in ~/.local/state/nvim-local/memory-gate/depth-ref.json.
"""

import argparse
import csv
import glob
import json
import os
import random
import re
import shutil
import signal
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request

HERE = os.path.dirname(os.path.realpath(__file__))
PRESETS = os.path.normpath(os.path.join(HERE, "..", "server", "presets.ini"))
MEM_ERRORS = re.compile(r"out of memory|failed to allocate|insufficient memory|OutOfMemory|kIOGPUCommandBufferCallbackError", re.I)
SLOT_LINES = re.compile(r"launch_slot_|selected slot|get_available_slot|id_slot", re.I)
CACHE_LINES = re.compile(r"prompt state size|cache size limit|prompt_save|prompt_load|cache state|saving prompt|restored|loaded prompt", re.I)
STATE = os.path.join(os.environ.get("XDG_STATE_HOME") or os.path.expanduser("~/.local/state"), "nvim-local", "memory-gate")
REF_CACHE = os.path.join(STATE, "depth-ref.json")
# presets.ini key -> llama-bench flag: the settings that change single-reply speed at depth. Others (parallel,
# kv-unified, cache-ram, ...) don't apply to one benchmark sequence; spec-type has no llama-bench equivalent.
BENCH_FLAGS = [("n-gpu-layers", "-ngl"), ("flash-attn", "-fa"), ("cache-type-k", "-ctk"), ("cache-type-v", "-ctv"),
               ("batch-size", "-b"), ("ubatch-size", "-ub"), ("n-cpu-moe", "-ncmoe")]
REF_GEN_TOKENS = 64


def hf_hub():
    """The Hugging Face cache llama-server reads (same order as setup-local.sh)."""
    if os.environ.get("HF_HUB_CACHE"):
        return os.environ["HF_HUB_CACHE"]
    home = os.environ.get("HF_HOME") or os.path.join(os.environ.get("XDG_CACHE_HOME") or os.path.expanduser("~/.cache"),
                                                     "huggingface")
    return os.path.join(home, "hub")


def sh(*cmd):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=30).stdout
    except Exception:
        return ""


def mem_sample():
    vm = sh("vm_stat")
    page = 16384
    m = re.search(r"page size of (\d+)", vm)
    if m:
        page = int(m.group(1))

    def pages(label):
        mm = re.search(re.escape(label) + r":\s+(\d+)", vm)
        return int(mm.group(1)) if mm else 0

    swap = sh("sysctl", "-n", "vm.swapusage")
    used = re.search(r"used = ([\d.]+)M", swap)
    level = sh("sysctl", "-n", "kern.memorystatus_vm_pressure_level").strip()
    free = re.search(r"free percentage: (\d+)%", sh("memory_pressure"))
    return {
        "t": round(time.time(), 1),
        "wired_mib": round(pages("Pages wired down") * page / 1048576),
        "compressor_mib": round(pages("Pages occupied by compressor") * page / 1048576),
        "swap_used_mib": float(used.group(1)) if used else -1,
        "swapins": pages("Swapins"),
        "swapouts": pages("Swapouts"),
        "pageins": pages("Pageins"),
        "page": page,
        "pressure_level": int(level) if level.isdigit() else -1,  # 1 normal, 2 warn, 4 critical
        "free_pct": int(free.group(1)) if free else -1,
    }


def app_groups():
    """Memory per app group (top's MEM column = footprint incl. compressed), for the report."""
    out = sh("top", "-l", "1", "-o", "mem", "-n", "400", "-stats", "pid,command,mem")
    groups = {}
    started = False
    for line in out.splitlines():
        if line.startswith("PID"):
            started = True
            continue
        if not started or not line.strip():
            continue
        parts = line.split()
        if len(parts) < 3:
            continue
        cmd, mem = " ".join(parts[1:-1]), parts[-1]
        mm = re.match(r"([\d.]+)([KMGB]?)", mem)
        if not mm:
            continue
        v = float(mm.group(1)) * {"G": 1024, "M": 1, "K": 1 / 1024, "B": 1 / 1048576, "": 1 / 1048576}[mm.group(2)]
        if re.search(r"WebKit|Safari", cmd):
            g = "Safari"
        elif re.search(r"llama-server", cmd):
            g = "llama-server (footprint; its GPU buffers show as wired memory)"
        elif re.search(r"Claude|claude", cmd):
            g = "Claude"
        elif re.search(r"nvim|terraform|lua-language|gopls|pyright|node|marksman|yaml|taplo|tflint|rust-analyzer", cmd):
            g = "nvim + language servers"
        elif re.search(r"Slack", cmd):
            g = "Slack app"
        elif re.search(r"WindowServer|kernel_task", cmd):
            g = "WindowServer + kernel"
        else:
            g = "other"
        groups[g] = groups.get(g, 0) + v
    return {k: round(v) for k, v in sorted(groups.items(), key=lambda kv: -kv[1])}


class Sampler(threading.Thread):
    def __init__(self, path, phase_ref):
        super().__init__(daemon=True)
        self.path, self.phase_ref, self.stop_ev, self.rows = path, phase_ref, threading.Event(), []

    def run(self):
        with open(self.path, "w", newline="") as f:
            w = None
            while not self.stop_ev.is_set():
                r = mem_sample()
                r["phase"] = self.phase_ref[0]
                self.rows.append(r)
                if w is None:
                    w = csv.DictWriter(f, fieldnames=list(r))
                    w.writeheader()
                w.writerow(r)
                f.flush()
                self.stop_ev.wait(5)


def g2_verdict(base, rows, max_growth, max_outs, borderline):
    """G2 from the memory samples: pressure, net swap growth and swap written during the run (MiB).

    Returns a dict with ok, borderline (a pass within `borderline` MiB of a limit: confirm it with a second run;
    a fail stays a fail whatever a rerun shows), and the numbers."""
    page = (rows[-1].get("page") if rows else None) or base.get("page") or 16384
    peak_swap = max((r["swap_used_mib"] for r in rows), default=base["swap_used_mib"])
    growth = round(peak_swap - base["swap_used_mib"])
    outs = round(((rows[-1]["swapouts"] - base["swapouts"]) if rows else 0) * page / 1048576)
    ins = round(((rows[-1]["swapins"] - base["swapins"]) if rows else 0) * page / 1048576)
    worst = max((r["pressure_level"] for r in rows), default=-1)
    ok = worst < 4 and growth <= max_growth and outs <= max_outs
    near = ok and (max_growth - growth <= borderline or max_outs - outs <= borderline)
    return {"ok": ok, "borderline": near, "peak_swap_mib": peak_swap, "swap_growth_mib": growth,
            "swapouts_mib": outs, "swapins_mib": ins, "worst_pressure_level": worst}


def pageins_after_load(rows, first_phase="long chat turn 1"):
    """MiB read from files (page-ins) from the first sample of `first_phase` to the end; None if not sampled."""
    start = next((r for r in rows if r.get("phase") == first_phase and "pageins" in r), None)
    if not start or "pageins" not in rows[-1]:
        return None
    return round((rows[-1]["pageins"] - start["pageins"]) * (start.get("page") or 16384) / 1048576)


def post(url, model, messages, max_tokens, timeout=1800, slot=None):
    body = {"model": model, "max_tokens": max_tokens, "messages": messages, "temperature": 0,
            "chat_template_kwargs": {"enable_thinking": False}}
    if slot is not None:
        body["id_slot"] = slot
    body = json.dumps(body).encode()
    req = urllib.request.Request(url + "/v1/chat/completions", body, {"Content-Type": "application/json"})
    t0 = time.time()
    with urllib.request.urlopen(req, timeout=timeout) as r:
        d = json.load(r)
    t = d.get("timings", {})
    return {
        "text": (d["choices"][0]["message"].get("content") or "").strip(),
        "wall_s": round(time.time() - t0, 1),
        "prompt_n": t.get("prompt_n"),
        "prompt_tps": round(t.get("prompt_per_second") or 0, 1),
        "gen_n": t.get("predicted_n"),
        "gen_tps": round(t.get("predicted_per_second") or 0, 1),
    }


def healthy(url):
    try:
        with urllib.request.urlopen(url + "/health", timeout=3) as r:
            return r.status == 200
    except Exception:
        return False


def preset_parallel():
    """parallel in presets.ini's [*] section (1 if unset)."""
    section = None
    for line in open(PRESETS):
        s = line.strip()
        m = re.match(r"^\[([^\]]+)\]$", s)
        if m:
            section = m.group(1).strip()
        elif section == "*":
            m = re.match(r"^parallel\s*=\s*(\d+)\s*$", s)
            if m:
                return int(m.group(1))
    return 1


def preset_model():
    """The section with load-on-startup = true (else the first section) in presets.ini."""
    section, first, default = None, None, None
    for line in open(PRESETS):
        s = line.strip()
        m = re.match(r"^\[([^\]]+)\]$", s)
        if m:
            section = m.group(1).strip()
            if section != "*" and first is None:
                first = section
        elif section and section != "*" and re.match(r"^load-on-startup\s*=\s*true", s):
            default = section
    return default or first


def preset_settings(path=None, section=None):
    """key -> value of presets.ini's [*] with the model section (preset_model()) over it; ';' and '#' lines skipped."""
    path = path or PRESETS
    sections, cur = {}, None
    for line in open(path):
        s = line.strip()
        if not s or s[0] in ";#":
            continue
        m = re.match(r"^\[([^\]]+)\]$", s)
        if m:
            cur = m.group(1).strip()
            sections.setdefault(cur, {})
        elif cur and "=" in s:
            k, v = s.split("=", 1)
            sections[cur][k.strip()] = v.strip()
    if section is None:
        section = preset_model() if path == PRESETS else next((n for n in sections if n != "*"), None)
    out = dict(sections.get("*", {}))
    out.update(sections.get(section, {}))
    return out


def model_file(settings, hub=None):
    """The GGUF a preset loads: `model = PATH`, or `hf-repo = owner/repo:QUANT` in the Hugging Face cache, where
    exactly one file must end in -QUANT.gguf (so Q6_K never matches UD-Q6_K_XL). Raises RuntimeError otherwise."""
    if settings.get("model"):
        p = os.path.expanduser(settings["model"])
        if not os.path.isfile(p):
            raise RuntimeError("model file not found: %s" % p)
        return p
    repo = settings.get("hf-repo", "")
    name, _, quant = repo.partition(":")
    if not re.fullmatch(r"[\w.-]+/[\w.-]+", name) or not re.fullmatch(r"[\w.-]+", quant):
        raise RuntimeError("no model = or hf-repo = owner/repo:QUANT in the preset (got %r)" % repo)
    snaps = os.path.join(hub or hf_hub(), "models--" + name.replace("/", "--"), "snapshots")
    end = re.compile(r"[-.]" + re.escape(quant) + r"\.gguf$", re.I)
    hits = sorted(p for p in glob.glob(os.path.join(snaps, "*", "*.gguf"))
                  if end.search(os.path.basename(p)) and "mmproj" not in os.path.basename(p).lower())
    if len(hits) != 1:
        raise RuntimeError("expected exactly one %s file for %s in %s, found %d" % (quant, name, snaps, len(hits)))
    return hits[0]


def bench_cmd(model, settings, depth, n=REF_GEN_TOKENS):
    """llama-bench measuring reply speed at `depth` with the preset's speed-relevant settings (BENCH_FLAGS)."""
    cmd = ["llama-bench", "-m", model, "-p", "0", "-n", str(n), "-d", str(depth), "-r", "1", "-o", "json"]
    for key, flag in BENCH_FLAGS:
        if settings.get(key) not in (None, ""):
            cmd += [flag, settings[key]]
    return cmd


def parse_bench(text, depth, n=REF_GEN_TOKENS):
    """tokens/s of the generation test at `depth` from llama-bench -o json; RuntimeError if it isn't there."""
    try:
        data = json.loads(text)
    except ValueError as e:
        raise RuntimeError("llama-bench output is not JSON: %s" % e)
    for t in data if isinstance(data, list) else []:
        if isinstance(t, dict) and t.get("n_gen") == n and t.get("n_prompt") == 0 and t.get("n_depth") == depth:
            ts = t.get("avg_ts")
            if isinstance(ts, (int, float)) and ts > 0:
                return float(ts)
    raise RuntimeError("no %d-token generation result at depth %d in llama-bench's output" % (n, depth))


def ref_key(model, settings, depth):
    """What the reference depends on: the model file (path, size, mtime), the bench settings and the depth."""
    st = os.stat(os.path.realpath(model))
    return json.dumps({"model": os.path.realpath(model), "size": st.st_size, "mtime": int(st.st_mtime),
                       "flags": {k: settings.get(k) for k, _ in BENCH_FLAGS}, "depth": depth, "n": REF_GEN_TOKENS},
                      sort_keys=True)


def load_ref(key, path=None):
    try:
        return json.load(open(path or REF_CACHE)).get(key)
    except (OSError, ValueError, AttributeError):
        return None


def store_ref(key, entry, path=None):
    path = path or REF_CACHE
    try:
        data = json.load(open(path))
        if not isinstance(data, dict):
            data = {}
    except (OSError, ValueError):
        data = {}
    data[key] = entry
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = path + ".tmp"
    json.dump(data, open(tmp, "w"), indent=2)
    os.replace(tmp, path)


def g3_verdict(depth_tps, ref_tps, min_tps=8.0, ratio=0.85):
    """G3: the reply at depth is fast enough to use (>= min_tps) and not slowed by memory trouble (>= ratio x the
    same model's unloaded speed at that depth). A missing measurement or reference fails."""
    out = {"depth_tps": depth_tps, "ref_tps": ref_tps, "min_tps": min_tps, "ratio_min": ratio, "ratio": None}
    if not depth_tps:
        return dict(out, ok=False, why="no reply speed at depth")
    if not ref_tps:
        return dict(out, ok=False, why="no reference for this model and settings: run memory-gate.sh --depth-ref first")
    out["ratio"] = round(depth_tps / ref_tps, 2)
    fails = []
    if depth_tps < min_tps:
        fails.append("below %.1f tok/s" % min_tps)
    if depth_tps < ratio * ref_tps:
        fails.append("under %d%% of the reference" % round(ratio * 100))
    return dict(out, ok=not fails, why="; ".join(fails))


def model_server_running():
    """True if any llama-server process is running (a reference measured beside a loaded model would be wrong)."""
    return bool(sh("pgrep", "-x", "llama-server").strip())


def claude_open():
    """True if the Claude app is running. -a: BSD pgrep leaves out its own ancestors by default, and the app is
    one when this runs from a Claude shell."""
    return bool(sh("pgrep", "-a", "-x", "Claude").strip())


def measure_depth_ref(a):
    settings = preset_settings()
    model = model_file(settings)
    key = ref_key(model, settings, a.chat_tokens)
    if model_server_running():
        print("A llama-server is running: stop nvim-local (and any other model server) first, so the reference is "
              "measured with nothing else loaded.", file=sys.stderr)
        return 3
    cmd = bench_cmd(model, settings, a.chat_tokens)
    print("Measuring the depth reference (%d tokens) for %s ...\n  %s" % (a.chat_tokens, os.path.basename(model), " ".join(cmd)),
          flush=True)
    swap0 = mem_sample()["swap_used_mib"]
    r = subprocess.run(cmd, capture_output=True, text=True, timeout=3600, stdin=subprocess.DEVNULL)
    if r.returncode != 0:
        print("llama-bench failed (exit %d):\n%s" % (r.returncode, r.stderr[-2000:]), file=sys.stderr)
        return 2
    tps = parse_bench(r.stdout, a.chat_tokens)
    entry = {"tps": round(tps, 2), "measured": time.strftime("%Y-%m-%d %H:%M:%S %Z"), "swap_used_at_start_mib": swap0,
             "claude_open": claude_open()}
    store_ref(key, entry)
    print("Reference: %.2f tok/s at %d tokens (saved to %s)." % (tps, a.chat_tokens, REF_CACHE), flush=True)
    return 0


def hcl_blocks(rng, n_chars, needle=None):
    out, i = [], 0
    while sum(len(b) for b in out) < n_chars:
        sg = needle if (needle and i == 3) else "sg-0%015x" % rng.getrandbits(60)
        out.append('resource "aws_security_group_rule" "svc_%04d" {\n  type                     = "ingress"\n'
                   '  from_port                = %d\n  to_port                  = %d\n  protocol                 = "tcp"\n'
                   '  security_group_id        = "%s"\n  source_security_group_id = "sg-0%015x"\n'
                   '  description              = "service %04d ingress, owner role arn:aws:iam::%012d:role/svc-%04d"\n}\n'
                   % (i, 8000 + i, 8000 + i, sg, rng.getrandbits(60), i, rng.randrange(10**11, 10**12), i))
        i += 1
    return "\n".join(out)


def diff_text(rng, n_chars):
    out, i = [], 0
    while sum(len(b) for b in out) < n_chars:
        out.append("diff --git a/modules/app/svc_%03d.tf b/modules/app/svc_%03d.tf\n--- a/modules/app/svc_%03d.tf\n"
                   "+++ b/modules/app/svc_%03d.tf\n@@ -1,6 +1,8 @@\n resource \"aws_lambda_function\" \"svc_%03d\" {\n"
                   "-  memory_size = %d\n+  memory_size = %d\n+  timeout     = %d\n   runtime     = \"provided.al2023\"\n"
                   "+  kms_key_arn = \"arn:aws:kms:us-west-2:%012d:key/%08x\"\n }\n"
                   % (i, i, i, i, i, 128 * (1 + i % 8), 256 * (1 + i % 8), 30 + i % 60, rng.randrange(10**11, 10**12), rng.getrandbits(32)))
        i += 1
    return "\n".join(out)


LSP_NAMES = 'luaeval("table.concat(vim.tbl_map(function(c) return c.name end, vim.lsp.get_clients()), \\",\\")")'


def rust_analyzer():
    for c in (shutil.which("rust-analyzer"), "/opt/homebrew/opt/rustup/bin/rust-analyzer",
              os.path.expanduser("~/.cargo/bin/rust-analyzer")):
        if c and os.path.exists(c):
            return c
    return None


class Lsps:
    """Headless nvim-local instances, one per --lsp file, each with its language server attached."""

    def __init__(self, files, out):
        self.items, self.out = [], out
        for i, f in enumerate(files):
            f = os.path.abspath(os.path.expanduser(f))
            sock = os.path.join(out, "lsp-%d.sock" % i)
            cmd = ["nvim", "--headless", "--listen", sock, f]
            if f.endswith(".rs"):
                ra = rust_analyzer()
                if ra:
                    cmd += ["-c", "lua vim.lsp.start({name='rust_analyzer', cmd={'%s'}, root_dir=vim.fs.root(0, 'Cargo.toml')})" % ra]
            env = dict(os.environ, NVIM_APPNAME=os.environ.get("NVIM_APPNAME", "nvim-local"))
            p = subprocess.Popen(cmd, cwd=os.path.dirname(f), stdin=subprocess.DEVNULL,
                                 stdout=open(os.path.join(out, "lsp-%d.log" % i), "w"), stderr=subprocess.STDOUT,
                                 env=env, start_new_session=True)
            self.items.append({"file": f, "sock": sock, "proc": p, "clients": ""})

    def clients(self, it):
        if it["proc"].poll() is not None:
            return ""
        # No terminal on stdin: started from Terminal (memory-gate.sh), the client nvim otherwise opens its
        # full-screen UI and the reply is lost in its escape codes. Anything but a list of names counts as none.
        try:
            out = subprocess.run(["nvim", "--server", it["sock"], "--remote-expr", LSP_NAMES], stdin=subprocess.DEVNULL,
                                 capture_output=True, text=True, timeout=30).stdout.strip()
        except Exception:
            return ""
        return out if re.fullmatch(r"[A-Za-z0-9_.,-]*", out) else ""

    def warm(self, seconds):
        """Wait until every instance has a language server, then let them index for the rest of `seconds`."""
        t0 = time.time()
        while time.time() - t0 < seconds:
            for it in self.items:
                if not it["clients"]:
                    it["clients"] = self.clients(it)
            if all(it["clients"] for it in self.items) and time.time() - t0 >= seconds:
                break
            time.sleep(5)
        # Read them again: a file's servers attach one by one (terraform-ls before tflint), the first poll
        # may have seen only some.
        for it in self.items:
            it["clients"] = self.clients(it) or it["clients"]
        return [{"file": it["file"], "clients": it["clients"] or None, "alive": it["proc"].poll() is None}
                for it in self.items]

    def stop(self):
        for it in self.items:
            try:
                os.killpg(it["proc"].pid, signal.SIGTERM)
                it["proc"].wait(10)
            except Exception:
                try:
                    os.killpg(it["proc"].pid, signal.SIGKILL)
                except Exception:
                    pass


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=int(os.environ.get("NVIM_LOCAL_PORT", "8484")))
    ap.add_argument("--chat-tokens", type=int, default=43000, help="size of the long chat (default: just under the 45k hard limit)")
    ap.add_argument("--review-tokens", type=int, default=15000, help="size of each /review-like pass")
    ap.add_argument("--handoff-tokens", type=int, default=3000)
    ap.add_argument("--max-swap-growth", type=int, default=1024, help="MiB of swap growth allowed (gate G2)")
    ap.add_argument("--max-swap-outs", type=int, default=2048,
                    help="MiB written to swap during the run allowed (gate G2; every adopted setup so far: 550-1,718)")
    ap.add_argument("--borderline", type=int, default=300,
                    help="MiB under a G2 limit within which a pass is flagged BORDERLINE (run again, count the worse)")
    ap.add_argument("--lsp", action="append", default=[], metavar="FILE",
                    help="open FILE in a headless nvim-local first, so its language server runs during the gate (repeatable)")
    ap.add_argument("--lsp-warmup", type=int, default=120, help="seconds the language servers get to start and index (default 120)")
    ap.add_argument("--min-depth-tps", type=float, default=8.0, help="G3: slowest acceptable reply at depth (tok/s)")
    ap.add_argument("--depth-ratio", type=float, default=0.85,
                    help="G3: reply at depth as a share of the model's unloaded speed at that depth (default 0.85)")
    ap.add_argument("--depth-ref-tps", type=float, default=None,
                    help="G3 reference in tok/s, instead of the one saved by --depth-ref")
    ap.add_argument("--depth-ref", action="store_true",
                    help="only measure and save G3's reference for the preset's model and settings, then exit")
    ap.add_argument("--out", default=None)
    a = ap.parse_args()

    if a.depth_ref:
        return measure_depth_ref(a)
    if not a.out:
        ap.error("--out is required (except with --depth-ref)")

    # G3's reference: given, or saved earlier for this exact model file, settings and depth.
    ref_tps, ref_note = a.depth_ref_tps, "given with --depth-ref-tps"
    if ref_tps is None:
        try:
            settings = preset_settings()
            entry = load_ref(ref_key(model_file(settings), settings, a.chat_tokens))
            ref_tps = entry and entry.get("tps")
            ref_note = ("measured %s" % entry.get("measured")) if entry else "none saved for this model, settings and depth"
        except (RuntimeError, OSError) as e:
            ref_note = "none: %s" % e

    os.makedirs(a.out, exist_ok=True)
    url = "http://127.0.0.1:%d" % a.port
    model = preset_model()
    phase = ["baseline"]
    results = {"started": time.strftime("%Y-%m-%d %H:%M:%S %Z"), "model": model, "port": a.port, "steps": {}, "errors": []}
    results["presets_ini"] = open(PRESETS).read()
    results["apps_before"] = app_groups()
    base = mem_sample()
    results["baseline"] = base
    sampler = Sampler(os.path.join(a.out, "samples.csv"), phase)
    sampler.start()

    lsps, lsp_ok = None, True
    if a.lsp:
        phase[0] = "language servers"
        print("Starting language servers for %d file(s), %d s to start and index ..." % (len(a.lsp), a.lsp_warmup), flush=True)
        lsps = Lsps(a.lsp, a.out)
        results["language_servers"] = lsps.warm(a.lsp_warmup)
        for l in results["language_servers"]:
            print("    %s: %s" % (l["file"], l["clients"] or "NO LANGUAGE SERVER"), flush=True)
            if not (l["clients"] and l["alive"]):
                lsp_ok = False
                results["errors"].append("language server did not attach for %s" % l["file"])
        results["apps_after_lsp_warmup"] = app_groups()

    server, own_server = None, False
    log_path = os.path.expanduser("~/.local/state/nvim-local/server.log")
    log_offset = os.path.getsize(log_path) if os.path.exists(log_path) else 0
    if healthy(url):
        print("Using the llama-server already running on port %d (nvim-local's)." % a.port, flush=True)
        results["server"] = "existing (nvim-local's) on port %d" % a.port
    else:
        log_path, log_offset, own_server = os.path.join(a.out, "server.log"), 0, True
        print("Starting llama-server on port %d with %s ..." % (a.port, PRESETS), flush=True)
        env = dict(os.environ, HF_HUB_OFFLINE="1", HF_HUB_DISABLE_TELEMETRY="1")
        server = subprocess.Popen(["llama-server", "--host", "127.0.0.1", "--port", str(a.port), "--offline",
                                   "--models-preset", PRESETS, "--models-max", "1"],
                                  stdout=open(log_path, "w"), stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL, env=env,
                                  start_new_session=True)
        results["server"] = "started by this test on port %d" % a.port
        for _ in range(120):
            if healthy(url) or server.poll() is not None:
                break
            time.sleep(1)

    rng = random.Random(7)
    ok_all = True

    def step(name, fn):
        nonlocal ok_all
        phase[0] = name
        print("[%s] %s ..." % (time.strftime("%H:%M:%S"), name), flush=True)
        try:
            r = fn()
            results["steps"][name] = r
            print("    " + json.dumps({k: v for k, v in r.items() if k != "text"}), flush=True)
            return r
        except Exception as e:  # a failed request fails G1
            ok_all = False
            results["errors"].append("%s: %s" % (name, e))
            print("    FAILED: %s" % e, flush=True)
            return None

    # Same pins as nvim-local (lib/slots.lua): chat in slot 0, side requests in slot 1.
    two = preset_parallel() >= 2
    CHAT, SIDE = (0, 1) if two else (None, None)
    results["slots"] = "chat in slot 0, side requests in slot 1" if two else "one slot (no pinning)"
    try:
        step("load", lambda: post(url, model, [{"role": "user", "content": "hi"}], 1, timeout=600, slot=SIDE))
        short = step("short reply", lambda: post(url, model, [{"role": "user", "content":
            "Write a Terraform aws_s3_bucket named logs with separate versioning and SSE-KMS resources (AWS provider v5). Code only."}], 300, slot=SIDE))
        # Characters per token for this kind of text, measured (HCL full of hex IDs packs fewer chars per token).
        tiny = post(url, model, [{"role": "user", "content": "x"}], 1, slot=SIDE)
        sample = hcl_blocks(random.Random(1), 6000)
        cal = post(url, model, [{"role": "user", "content": sample}], 1, slot=SIDE)
        cpt = len(sample) / max(1, (cal["prompt_n"] or 0) - (tiny["prompt_n"] or 0))
        dsample = diff_text(random.Random(2), 6000)
        dcal = post(url, model, [{"role": "user", "content": dsample}], 1, slot=SIDE)
        dcpt = len(dsample) / max(1, (dcal["prompt_n"] or 0) - (tiny["prompt_n"] or 0))
        results["chars_per_token"] = {"hcl": round(cpt, 2), "diff": round(dcpt, 2)}

        needle = "sg-0%015x" % rng.getrandbits(60)
        doc = hcl_blocks(rng, int(a.chat_tokens * cpt), needle)
        q = "Above is main.tf. What is the exact security_group_id of aws_security_group_rule.svc_0003? Reply with the ID only."
        chat = [{"role": "user", "content": "```hcl\n" + doc + "\n```\n\n" + q}]
        t1 = step("long chat turn 1", lambda: post(url, model, chat, 60, slot=CHAT))
        if t1:
            t1["recall_exact"] = t1["text"].strip("` \n") == needle
            print("    recall exact: %s" % t1["recall_exact"], flush=True)
            chat += [{"role": "assistant", "content": t1["text"]}, {"role": "user", "content": "What is from_port of svc_0010? Number only."}]
            t2 = step("long chat turn 2 (appended)", lambda: post(url, model, chat, 20, slot=CHAT))
            if t2:
                chat += [{"role": "assistant", "content": t2["text"]}]
        diff = diff_text(rng, int(a.review_tokens * dcpt))
        for i, focus in enumerate(["project standards", "the spec"]):
            step("review pass %d" % (i + 1), lambda f=focus: post(url, model, [
                {"role": "system", "content": "You review a diff against %s. List at most 6 findings, each quoting a diff line." % f},
                {"role": "user", "content": "```diff\n" + diff + "\n```"}], 200, slot=SIDE))
        # Back to the chat after /review (the realistic case: a handoff ends the chat, so it comes last).
        chat += [{"role": "user", "content": "What protocol do these rules use? One word."}]
        t3 = step("long chat turn 3 (after /review)", lambda: post(url, model, chat, 10, slot=CHAT))
        if t3:
            chat += [{"role": "assistant", "content": t3["text"]}]
        hand = diff_text(rng, int(a.handoff_tokens * dcpt))
        step("handoff-sized request", lambda: post(url, model, [{"role": "user", "content":
            "Summarise the work so far in Done/Files/Next lines.\n\n" + hand}], 150, slot=SIDE))
        # Not needed in real use (the chat rolls over), but shows the handoff didn't take the chat's slot.
        chat += [{"role": "user", "content": "How many rules are there? Number only."}]
        step("long chat turn 4 (after the handoff)", lambda: post(url, model, chat, 10, slot=CHAT))
    except Exception as e:  # e.g. the calibration requests: still write the report, and fail G1
        ok_all = False
        results["errors"].append("setup: %s" % e)
        print("FAILED: %s" % e, flush=True)
    finally:
        phase[0] = "done"
        time.sleep(6)
        sampler.stop_ev.set()
        sampler.join(10)
        results["apps_during_end"] = app_groups()
        if lsps:
            results["language_servers_at_end"] = [{"file": it["file"], "clients": lsps.clients(it) or None}
                                                  for it in lsps.items]
            lsps.stop()
        if own_server and server:
            os.killpg(server.pid, signal.SIGTERM)
            try:
                server.wait(30)
            except Exception:
                os.killpg(server.pid, signal.SIGKILL)

    # Server log since the start: memory errors and prompt-cache lines.
    log = ""
    if os.path.exists(log_path):
        with open(log_path, errors="replace") as f:
            f.seek(log_offset)
            log = f.read()
    if own_server is False:
        with open(os.path.join(a.out, "server-excerpt.log"), "w") as f:
            f.write(log)
    mem_errors = [l for l in log.splitlines() if MEM_ERRORS.search(l)]
    cache_lines = [re.sub(r"^\[\d+\] [\d.]+ [IDWE] ", "", l) for l in log.splitlines() if CACHE_LINES.search(l)]
    results["memory_errors"] = mem_errors[:20]
    results["cache_lines"] = cache_lines[-40:]
    slot_lines = [re.sub(r"^\[\d+\] [\d.]+ [IDWE] ", "", l) for l in log.splitlines() if SLOT_LINES.search(l)]
    results["slot_lines"] = slot_lines[-60:]

    rows = sampler.rows
    s = results["steps"]
    g2 = g2_verdict(base, rows, a.max_swap_growth, a.max_swap_outs, a.borderline)
    peak_swap, worst_level = g2["peak_swap_mib"], g2["worst_pressure_level"]
    min_free = min((r["free_pct"] for r in rows if r["free_pct"] >= 0), default=-1)
    file_pageins = pageins_after_load(rows)
    t1, t3, t4, sh_ = (s.get("long chat turn 1"), s.get("long chat turn 3 (after /review)"),
                       s.get("long chat turn 4 (after the handoff)"), s.get("short reply"))
    def resident(t):
        return bool(t and t["prompt_n"] is not None and t["prompt_n"] < 2000)
    g3 = g3_verdict(t1 and t1["gen_tps"], ref_tps, a.min_depth_tps, a.depth_ratio)
    results["g3"] = dict(g3, ref_note=ref_note, short_tps=sh_ and sh_["gen_tps"])
    gates = {
        "G1 load": ok_all and lsp_ok and not mem_errors,
        "G2 pressure": g2["ok"],
        "G3 speed": g3["ok"],
        "G4 resident": resident(t3) and resident(t4),
    }
    results.update({"gates": gates, "peak_swap_mib": peak_swap, "swap_growth_mib": g2["swap_growth_mib"],
                    "worst_pressure_level": worst_level, "min_free_pct": min_free,
                    "swapouts_mib": g2["swapouts_mib"], "swapins_mib": g2["swapins_mib"], "g2_borderline": g2["borderline"],
                    "file_pageins_after_load_mib": file_pageins, "swap_used_at_start_mib": base["swap_used_mib"],
                    "peak_wired_mib": max((r["wired_mib"] for r in rows), default=0)})
    json.dump(results, open(os.path.join(a.out, "results.json"), "w"), indent=2)

    lvl = {1: "normal", 2: "warn", 4: "critical"}
    L = ["# Memory gate: %s" % model, "", "Started %s; server: %s; %s." % (results["started"], results["server"], results.get("slots")), "",
         "| Gate | Result |", "|---|---|"]
    detail = {
        "G1 load": "all requests ok, %d memory errors in the server log" % len(mem_errors) if (ok_all and lsp_ok) else "; ".join(results["errors"]),
        "G2 pressure": "worst pressure %s, swap %.0f -> peak %.0f MiB (growth %d, limit %d), swapped out %d MiB (limit %d), min free %d%%%s" % (
            lvl.get(worst_level, worst_level), base["swap_used_mib"], peak_swap, results["swap_growth_mib"], a.max_swap_growth,
            results["swapouts_mib"], a.max_swap_outs, min_free,
            "; **BORDERLINE** (within %d MiB of a limit): run again and count the worse run" % a.borderline if g2["borderline"] else ""),
        "G3 speed": "at depth %s tok/s (floor %.1f); reference %s tok/s (%s), ratio %s (min %.2f); short reply %s tok/s%s" % (
            t1 and t1["gen_tps"], a.min_depth_tps, ref_tps, ref_note, g3["ratio"], a.depth_ratio, sh_ and sh_["gen_tps"],
            ("; " + g3["why"]) if g3["why"] else ""),
        "G4 resident": "after /review the chat processed %s prompt tokens (%s s); after the handoff %s (%s s); under 2000 = not re-read" % (
            t3 and t3["prompt_n"], t3 and t3["wall_s"], t4 and t4["prompt_n"], t4 and t4["wall_s"]),
    }
    for g, v in gates.items():
        L.append("| %s | %s: %s |" % (g, "PASS" if v else "**FAIL**", detail[g]))
    L += ["", "Overall: **%s**" % ("PASS" if all(gates.values()) else "FAIL"), "", "## Steps", "",
          "| Step | prompt tokens processed | prompt tok/s | reply tok/s | wall s |", "|---|---|---|---|---|"]
    for k, v in s.items():
        L.append("| %s | %s | %s | %s | %s |" % (k, v.get("prompt_n"), v.get("prompt_tps"), v.get("gen_tps"), v.get("wall_s")))
    L += ["", "Recall of an exact ID near the start of the long chat: %s" % (t1 and t1.get("recall_exact")),
          "Characters per token: %s" % results.get("chars_per_token"), "",
          "## Memory", "", "Peak wired %d MiB; swap-outs %d MiB and swap-ins %d MiB during the run; compressor at end %d MiB." % (
              results["peak_wired_mib"], results["swapouts_mib"], results["swapins_mib"], rows[-1]["compressor_mib"] if rows else -1),
          "File page-ins after the model loaded (info; re-read model weights show up here, not in swap): %s MiB." % file_pageins,
          "", "Apps before: %s" % results["apps_before"], "Apps at end: %s" % results["apps_during_end"], ""]
    if lsps:
        L += ["Language servers (during the whole run): %s" % "; ".join(
                  "%s -> %s" % (os.path.basename(l["file"]), l["clients"]) for l in results["language_servers"]),
              "Apps after the language servers warmed up: %s" % results.get("apps_after_lsp_warmup"), ""]
    L += [
          "## Slots (server log)", "", "```"] + (slot_lines[-30:] or ["(no slot lines in the log)"]) + ["```", "",
          "## Prompt cache (server log)", "", "```"] + (cache_lines[-25:] or ["(none)"]) + ["```", ""]
    if mem_errors:
        L += ["## Memory errors", "", "```"] + mem_errors[:20] + ["```"]
    open(os.path.join(a.out, "report.md"), "w").write("\n".join(L) + "\n")
    print("\n".join(L[:12]), flush=True)
    return 0 if all(gates.values()) else 1


if __name__ == "__main__":
    sys.exit(main())
