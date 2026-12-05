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
  G2 pressure macOS memory pressure never reaches critical, and swap grows by at most --max-swap-growth MiB
  G3 speed    reply speed at depth is at least 70% of the short-context speed
  G4 resident the long chat is not re-read after the /review passes, nor after the handoff
Info only: exact recall of an ID near the start of the long chat, prompt speed, the server's slot and
prompt-cache log lines.

--lsp FILE (repeatable) opens FILE in a headless nvim-local before the model loads, so its language server
(gopls, terraform-ls, pyright, ... as configured; rust-analyzer is started directly for .rs files) runs and
indexes its project for the whole session. The gate then measures the model and the language servers
together. A FILE whose language server never attaches fails G1 (the run would not test what it claims).
"""

import argparse
import csv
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
    ap.add_argument("--lsp", action="append", default=[], metavar="FILE",
                    help="open FILE in a headless nvim-local first, so its language server runs during the gate (repeatable)")
    ap.add_argument("--lsp-warmup", type=int, default=120, help="seconds the language servers get to start and index (default 120)")
    ap.add_argument("--out", required=True)
    a = ap.parse_args()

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
    peak_swap = max((r["swap_used_mib"] for r in rows), default=base["swap_used_mib"])
    worst_level = max((r["pressure_level"] for r in rows), default=-1)
    min_free = min((r["free_pct"] for r in rows if r["free_pct"] >= 0), default=-1)
    swapouts = (rows[-1]["swapouts"] - base["swapouts"]) if rows else 0
    swapins = (rows[-1]["swapins"] - base["swapins"]) if rows else 0
    page = 16384
    t1, t3, t4, sh_ = (s.get("long chat turn 1"), s.get("long chat turn 3 (after /review)"),
                       s.get("long chat turn 4 (after the handoff)"), s.get("short reply"))
    def resident(t):
        return bool(t and t["prompt_n"] is not None and t["prompt_n"] < 2000)
    gates = {
        "G1 load": ok_all and lsp_ok and not mem_errors,
        "G2 pressure": worst_level < 4 and (peak_swap - base["swap_used_mib"]) <= a.max_swap_growth,
        "G3 speed": bool(t1 and sh_ and sh_["gen_tps"] and t1["gen_tps"] >= 0.7 * sh_["gen_tps"]),
        "G4 resident": resident(t3) and resident(t4),
    }
    results.update({"gates": gates, "peak_swap_mib": peak_swap, "swap_growth_mib": round(peak_swap - base["swap_used_mib"]),
                    "worst_pressure_level": worst_level, "min_free_pct": min_free,
                    "swapouts_mib": round(swapouts * page / 1048576), "swapins_mib": round(swapins * page / 1048576),
                    "peak_wired_mib": max((r["wired_mib"] for r in rows), default=0)})
    json.dump(results, open(os.path.join(a.out, "results.json"), "w"), indent=2)

    lvl = {1: "normal", 2: "warn", 4: "critical"}
    L = ["# Memory gate: %s" % model, "", "Started %s; server: %s; %s." % (results["started"], results["server"], results.get("slots")), "",
         "| Gate | Result |", "|---|---|"]
    detail = {
        "G1 load": "all requests ok, %d memory errors in the server log" % len(mem_errors) if (ok_all and lsp_ok) else "; ".join(results["errors"]),
        "G2 pressure": "worst pressure %s, swap %.0f -> peak %.0f MiB (growth %d, limit %d), min free %d%%" % (
            lvl.get(worst_level, worst_level), base["swap_used_mib"], peak_swap, results["swap_growth_mib"], a.max_swap_growth, min_free),
        "G3 speed": "short %s tok/s, at depth %s tok/s" % (sh_ and sh_["gen_tps"], t1 and t1["gen_tps"]),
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
