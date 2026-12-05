"""Tests for memory_gate.py's G2 and G3 verdicts, page-in info, and G3's reference (presets, model file,
llama-bench command and output, cache). No server, no model. python3 -I; standard library only.

The tables re-score every gate run kept so far (2026-12-02 to 2026-12-05, numbers from their reports). G2: only
g26lean changes, from PASS to FAIL (993 MiB net growth, but 4,039 MiB swapped out). G3: every 12B run stays PASS;
only the 26B IQ3_S runs change, from FAIL to PASS (2x the 12B's speed at depth, at or above their reference).
Output lines start with ok / FAIL; exit status is non-zero on any FAIL."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import memory_gate as mg  # noqa: E402

failed = 0
PAGE = 16384


def check(name, cond):
    global failed
    print(("ok   " if cond else "FAIL ") + name)
    failed |= not cond


def run(growth, outs, level=2, page=PAGE, start=1000.0, ins=0):
    """base + rows for a run whose swap peaks at start + growth and writes `outs` MiB to swap."""
    base = {"swap_used_mib": start, "swapouts": 5000, "swapins": 7000, "pressure_level": 2, "page": page}
    per = 1048576 // page
    rows = [dict(base, phase="load"),
            dict(base, swap_used_mib=start + growth, pressure_level=level, phase="long chat turn 1"),
            dict(base, swap_used_mib=start + growth / 2, swapouts=5000 + outs * per, swapins=7000 + ins * per, phase="done")]
    return base, rows


def verdict(growth, outs, **kw):
    return mg.g2_verdict(*run(growth, outs, **kw), max_growth=1024, max_outs=2048, borderline=300)


# name, growth, swap-outs, old G2, new G2, borderline
HISTORY = [
    ("20261202-132713 prompt cache", 4475, 8696, False, False, False),
    ("20261202-134206 prompt cache", 2157, 10048, False, False, False),
    ("20261202-141714", 1944, 4880, False, False, False),
    ("20261202-142157", 400, 1393, True, True, False),
    ("20261202-204844", 1198, 3960, False, False, False),
    ("20261203-215245 f16 KV", 1229, 3022, False, False, False),
    ("current f16 KV", 1437, 3920, False, False, False),
    ("lean 12B", 1014, 1718, True, True, True),
    ("q8kv (adopted)", 452, 714, True, True, False),
    ("ngram (adopted)", 782, 1698, True, True, True),
    ("lsp (adopted)", 462, 550, True, True, False),
    ("g26-quick (Claude open)", 2744, 13457, False, False, False),
    ("g26 IQ4_XS", 1863, 7077, False, False, False),
    ("g26lean IQ4_XS", 993, 4039, True, False, False),
    ("g26iq3 IQ3_S", 0, 59, True, True, False),
]
for name, g, o, old, new, near in HISTORY:
    v = verdict(g, o)
    check("history %s: old G2 %s (growth only)" % (name, old), (g <= 1024) == old)
    check("history %s: new G2 %s, borderline %s" % (name, new, near), v["ok"] == new and v["borderline"] == near)

check("limits are inclusive: growth 1024 and 2048 swapped out pass", verdict(1024, 2048)["ok"])
check("growth 1025 fails", not verdict(1025, 0)["ok"])
check("2049 MiB swapped out fails", not verdict(0, 2049)["ok"])
check("critical pressure fails however little swap moved", not verdict(0, 0, level=4)["ok"])
check("a clear pass is not borderline", not verdict(700, 1700)["borderline"])
check("a pass 300 MiB under the growth limit is borderline", verdict(724, 0)["borderline"])
check("a pass 300 MiB under the swap-out limit is borderline", verdict(0, 1748)["borderline"])
check("a fail is never borderline (a rerun cannot turn it into a pass)", not verdict(1100, 0)["borderline"])
v = verdict(0, 2000, page=4096)
check("swap-outs use the sampled page size (4 KiB pages)", v["swapouts_mib"] == 2000)
check("swap-ins are reported", verdict(0, 0, ins=150)["swapins_mib"] == 150)
base = {"swap_used_mib": 900.0, "swapouts": 1, "swapins": 1, "page": PAGE}
e = mg.g2_verdict(base, [], 1024, 2048, 300)
check("no samples: no growth, no swap-outs, pass", e["ok"] and e["swap_growth_mib"] == 0 and e["swapouts_mib"] == 0)

per = 1048576 // PAGE
rows = [{"phase": "load", "pageins": 0, "page": PAGE}, {"phase": "long chat turn 1", "pageins": 10 * per, "page": PAGE},
        {"phase": "review pass 1", "pageins": 60 * per, "page": PAGE}, {"phase": "done", "pageins": 110 * per, "page": PAGE}]
check("page-ins count from the long chat on (the model load is excluded)", mg.pageins_after_load(rows) == 100)
check("page-ins: None without a long-chat sample", mg.pageins_after_load(rows[:1]) is None)
check("page-ins: None for samples without the counter (older runs)",
      mg.pageins_after_load([{"phase": "long chat turn 1"}, {"phase": "done"}]) is None)

# --- G3: reply speed at depth >= 8.0 tok/s and >= 85% of the model's unloaded speed at that depth (llama-bench).
# References measured 2026-12-05 at 45,000 tokens with no other model loaded: 12B UD-Q6_K_XL 8.83, 26B IQ3_S 17.95.
# name, reply tok/s at depth, short-reply tok/s, reference, old G3 (70% of short), new G3
# References measured 2026-12-05 with llama-bench at 43,000 tokens: 12B 8.40, IQ3_S 22.53, lean IQ3_S (ub128) 22.59.
G3_HISTORY = [
    ("20261202-132713", 11.4, 11.8, 8.40, True, True), ("20261202-134206", 10.2, 12.0, 8.40, True, True),
    ("20261202-141714", 11.2, 11.6, 8.40, True, True), ("20261202-142157", 9.7, 11.6, 8.40, True, True),
    ("20261202-204844", 9.9, 12.0, 8.40, True, True), ("20261203-215245", 9.6, 11.6, 8.40, True, True),
    ("current", 9.6, 11.8, 8.40, True, True), ("lean 12B", 9.6, 12.0, 8.40, True, True),
    ("q8kv", 9.4, 11.8, 8.40, True, True), ("ngram", 8.8, 11.4, 8.40, True, True), ("lsp", 8.9, 11.6, 8.40, True, True),
    ("g26iq3 IQ3_S", 19.7, 35.7, 22.53, False, True), ("iq3 IQ3_S", 19.4, 35.2, 22.53, False, True),
    ("iq3lean IQ3_S", 23.9, 36.9, 22.59, False, True), ("iq3lean rerun", 24.2, 37.3, 22.59, False, True),
    # IQ4_XS with 6 layers' experts on the CPU has no measured reference; its floor alone fails it.
    ("g26 IQ4_XS", 7.3, 13.1, 7.3 / 0.5, False, False), ("g26-quick IQ4_XS", 6.5, 12.5, 6.5 / 0.5, False, False),
]
for name, depth, short, ref, old, new in G3_HISTORY:
    check("G3 history %s: old %s (70%% of short)" % (name, old), (depth >= 0.7 * short) == old)
    check("G3 history %s: new %s" % (name, new), mg.g3_verdict(depth, ref)["ok"] == new)
check("G3: 8.0 tok/s at the reference passes (both limits inclusive)", mg.g3_verdict(8.0, 8.0 / 0.85)["ok"])
check("G3: 7.99 tok/s fails the floor however close to the reference", not mg.g3_verdict(7.99, 7.99)["ok"])
v = mg.g3_verdict(15.0, 20.0)
check("G3: fast but 75% of the reference fails (memory trouble on a fast model)",
      not v["ok"] and "under 85%" in v["why"] and v["ratio"] == 0.75)
check("G3: no reference fails, and says how to get one", not mg.g3_verdict(30.0, None)["ok"]
      and "--depth-ref" in mg.g3_verdict(30.0, None)["why"])
check("G3: no reply at depth fails", not mg.g3_verdict(None, 9.0)["ok"] and not mg.g3_verdict(0, 9.0)["ok"])
check("G3: faster than the reference passes", mg.g3_verdict(24.2, 17.95)["ok"])
check("G3: options apply", mg.g3_verdict(9.0, 10.0, min_tps=9.5)["ok"] is False and mg.g3_verdict(9.0, 10.0, ratio=0.95)["ok"] is False)
calls = []
_sh = mg.sh
mg.sh = lambda *cmd: (calls.append(cmd), "123\n")[1]
try:
    check("Claude check includes pgrep's ancestors (-a), since the app is one when run from a Claude shell",
          mg.claude_open() is True and calls and calls[-1][:2] == ("pgrep", "-a") and calls[-1][-1] == "Claude")
    mg.sh = lambda *cmd: ""
    check("Claude check: no match reads as closed", mg.claude_open() is False)
finally:
    mg.sh = _sh

# --- presets, model file, llama-bench command and output, reference cache (temporary files only).
import json  # noqa: E402
import tempfile  # noqa: E402
tmp = tempfile.mkdtemp()
ini = os.path.join(tmp, "presets.ini")
open(ini, "w").write("version = 1\n[*]\n; ctx-size = 1\nctx-size = 73728\nubatch-size = 256\ncache-type-k = q8_0\n"
                     "cache-type-v = q8_0\nflash-attn = on\nn-gpu-layers = 99\nspec-type = ngram-map-k\n\n"
                     "[m]\nhf-repo = org/Repo-GGUF:UD-Q6_K_XL\nn-cpu-moe = 6\n# ubatch-size = 1\n")
st = mg.preset_settings(ini)
check("presets: [*] merged with the model section; comment lines ignored",
      st["ctx-size"] == "73728" and st["n-cpu-moe"] == "6" and st["ubatch-size"] == "256")
hub = os.path.join(tmp, "hub")
snap = os.path.join(hub, "models--org--Repo-GGUF", "snapshots", "abc")
os.makedirs(snap)
for f in ("m-Q6_K.gguf", "m-UD-Q6_K_XL.gguf", "mmproj-UD-Q6_K_XL.gguf"):
    open(os.path.join(snap, f), "w").write("x")
check("model file: -QUANT.gguf matches exactly (Q6_K is not UD-Q6_K_XL; mmproj skipped)",
      mg.model_file(st, hub).endswith("m-UD-Q6_K_XL.gguf") and
      mg.model_file(dict(st, **{"hf-repo": "org/Repo-GGUF:Q6_K"}), hub).endswith("/m-Q6_K.gguf"))


def raises(fn):
    try:
        fn()
    except RuntimeError:
        return True
    return False


open(os.path.join(snap, "m-IQ4_XS.gguf"), "w").write("x")
check("model file: the quant must start at a separator (Q4_XS does not match IQ4_XS)",
      raises(lambda: mg.model_file(dict(st, **{"hf-repo": "org/Repo-GGUF:Q4_XS"}), hub)) and
      mg.model_file(dict(st, **{"hf-repo": "org/Repo-GGUF:IQ4_XS"}), hub).endswith("m-IQ4_XS.gguf"))
open(os.path.join(snap, "n-UD-Q6_K_XL.gguf"), "w").write("x")
check("model file: two matches is an error, not a guess", raises(lambda: mg.model_file(st, hub)))
check("model file: no match, a bad hf-repo, or a missing model = path is an error",
      raises(lambda: mg.model_file(dict(st, **{"hf-repo": "org/Repo-GGUF:IQ3_S"}), hub)) and
      raises(lambda: mg.model_file({"hf-repo": "../x:Q4"}, hub)) and raises(lambda: mg.model_file({}, hub)) and
      raises(lambda: mg.model_file({"model": os.path.join(tmp, "missing.gguf")}, hub)))
mpath = os.path.join(snap, "m-Q6_K.gguf")
check("model file: model = PATH is used as given", mg.model_file({"model": mpath}) == mpath)
cmd = mg.bench_cmd("/m.gguf", st, 43000)
check("bench command: depth, 64 tokens, JSON, and the preset's speed settings (not spec-type or ctx-size)",
      cmd[:4] == ["llama-bench", "-m", "/m.gguf", "-p"] and cmd[cmd.index("-d") + 1] == "43000" and
      cmd[cmd.index("-n") + 1] == "64" and cmd[cmd.index("-o") + 1] == "json" and cmd[cmd.index("-ncmoe") + 1] == "6" and
      cmd[cmd.index("-ctk") + 1] == "q8_0" and cmd[cmd.index("-ub") + 1] == "256" and cmd[cmd.index("-fa") + 1] == "on" and
      "ngram-map-k" not in cmd and "73728" not in cmd)
out = json.dumps([{"n_prompt": 0, "n_gen": 64, "n_depth": 0, "avg_ts": 37.1},
                  {"n_prompt": 0, "n_gen": 64, "n_depth": 43000, "avg_ts": 17.95}])
check("bench output: the generation result at the asked depth is used", mg.parse_bench(out, 43000) == 17.95)
check("bench output: wrong depth, not JSON, or no speed is an error",
      raises(lambda: mg.parse_bench(out, 45000)) and raises(lambda: mg.parse_bench("| md table |", 43000)) and
      raises(lambda: mg.parse_bench(json.dumps([{"n_prompt": 0, "n_gen": 64, "n_depth": 43000}]), 43000)))
k1 = mg.ref_key(mpath, st, 43000)
check("reference key changes with depth and with a speed setting, not with others",
      k1 != mg.ref_key(mpath, st, 3000) and k1 != mg.ref_key(mpath, dict(st, **{"ubatch-size": "128"}), 43000) and
      k1 == mg.ref_key(mpath, dict(st, **{"spec-type": ""}), 43000))
cache = os.path.join(tmp, "state", "depth-ref.json")
check("reference cache: nothing saved reads as None", mg.load_ref(k1, cache) is None)
mg.store_ref(k1, {"tps": 17.95}, cache)
mg.store_ref("other", {"tps": 8.83}, cache)
check("reference cache: saved and read back, other entries kept",
      mg.load_ref(k1, cache) == {"tps": 17.95} and mg.load_ref("other", cache) == {"tps": 8.83})
open(cache, "w").write("not json")
check("reference cache: a damaged file reads as None and is replaced on the next save",
      mg.load_ref(k1, cache) is None and (mg.store_ref(k1, {"tps": 1.0}, cache) or mg.load_ref(k1, cache) == {"tps": 1.0}))
import shutil  # noqa: E402
shutil.rmtree(tmp)

print("RESULT memory_gate_verdict_spec: %s" % ("passed" if not failed else "FAILED"))
sys.exit(1 if failed else 0)
