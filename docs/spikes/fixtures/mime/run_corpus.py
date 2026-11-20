#!/usr/bin/env python3
"""Run the S8 corpus through the harness binary for one candidate and score it.

usage: run_corpus.py <harness-binary> <mf|inhouse> <results.json>
Each case runs in its own process (30 s timeout) so a crash or hang is attributed
to that case. Scoring rules are in gen_corpus.py's docstring; text is compared after
CRLF->LF and stripping trailing newlines.
"""
import glob, json, os, subprocess, sys

HERE = os.path.dirname(os.path.abspath(__file__))


def nt(s):
    return None if s is None else s.replace("\r\n", "\n").replace("\r", "\n").rstrip("\n")


def match(exp, act, norm=False):
    f = nt if norm else (lambda x: x)
    if isinstance(exp, dict) and "any" in exp:
        return f(act) in [f(x) for x in exp["any"]]
    return f(act) == f(exp)


def score(exp, res):
    fails = []
    if exp.get("robust"):
        return [] if res.get("ok") else ["no result: " + res.get("error", "?")]
    if not res.get("ok"):
        return ["error: " + res.get("error", "?")]
    if exp.get("subject_absent"):
        if res.get("subject") not in (None, ""): fails.append(f"subject: expected absent, got {res.get('subject')!r}")
    elif "subject" in exp and not match(exp["subject"], res.get("subject")):
        fails.append(f"subject: expected {exp['subject']!r}, got {res.get('subject')!r}")
    if "from" in exp:
        a = res.get("from") or {}
        if not match(exp["from"]["name"], a.get("name")): fails.append(f"from.name: expected {exp['from']['name']!r}, got {a.get('name')!r}")
        if a.get("address") != exp["from"]["address"]: fails.append(f"from.address: expected {exp['from']['address']!r}, got {a.get('address')!r}")
    if "parts" in exp:
        ap = res.get("parts", [])
        if len(ap) != len(exp["parts"]):
            fails.append(f"parts: expected {len(exp['parts'])} leaves, got {len(ap)}")
        else:
            for i, (e, a) in enumerate(zip(exp["parts"], ap)):
                for k, v in e.items():
                    if k == "text": ok = match(v, a.get("text"), norm=True)
                    elif k == "type": ok = a.get("type") == v
                    else: ok = a.get(k) == v
                    if not ok:
                        fails.append(f"part[{i}].{k}: expected {json.dumps(v, ensure_ascii=False)[:90]}, got {json.dumps(a.get(k), ensure_ascii=False)[:90]}")
    return fails


def main():
    binary, cand, out = sys.argv[1:4]
    results = {}
    for ef in sorted(glob.glob(os.path.join(HERE, "corpus", "*.expected.json"))):
        base = os.path.basename(ef)[:-len(".expected.json")]
        src = [p for p in glob.glob(os.path.join(HERE, "corpus", base + ".*")) if not p.endswith(".expected.json")][0]
        exp = json.load(open(ef))
        try:
            p = subprocess.run([binary, cand, src], capture_output=True, timeout=30)
            if p.returncode != 0:
                status, fails = "CRASH", [f"exit {p.returncode}: " + p.stderr.decode(errors='replace').strip().splitlines()[-1:][0][:120] if p.stderr.strip() else f"exit {p.returncode}"]
            else:
                res = json.loads(p.stdout)
                fails = score(exp, res); status = "PASS" if not fails else "FAIL"
        except subprocess.TimeoutExpired:
            status, fails = "TIMEOUT", ["no result in 30 s"]
        results[base] = {"status": status, "category": exp.get("category", ""), "failures": fails}
    json.dump(results, open(out, "w"), ensure_ascii=False, indent=1, sort_keys=True)
    n = len(results); ok = sum(1 for r in results.values() if r["status"] == "PASS")
    print(f"{cand}: {ok}/{n} pass")
    for k, r in results.items():
        if r["status"] != "PASS": print(f"  {r['status']:7} {k}: {'; '.join(r['failures'])[:200]}")


if __name__ == "__main__":
    main()
