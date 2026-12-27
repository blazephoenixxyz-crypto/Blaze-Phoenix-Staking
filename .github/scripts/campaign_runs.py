#!/usr/bin/env python3
"""The deeper pass ran the campaigns it was asked for, or this fails.

    FOUNDRY_INVARIANT_RUNS=.. FOUNDRY_INVARIANT_DEPTH=.. FOUNDRY_FUZZ_RUNS=.. forge test .. --json > deep.json || true
    python3 .github/scripts/campaign_runs.py deep.json

What a deep campaign finds is reported and does not gate, so its step drops the exit code of forge, and with it the
case in which nothing ran. That is what happened: the step passed two options that forge does not have, forge printed
its usage and the step was green. This reads what forge says it ran.

It fails when there is no result to read, when there is no campaign in it, when a set-up failed (its campaigns never
started) and when a campaign that passed did not do the runs asked for (for an invariant, the calls too). The number
asked for is the one in the environment, or the test's own where its file has a `forge-config` line. A campaign that
found something stops there: it is printed with its sequence, as a warning, and it does not fail this check.
"""
import json, os, re, sys


def results(path):
    """{suite: {test: result}}, or nothing when forge wrote no result."""
    text = open(path).read()
    start = text.find('{"')
    try:
        return {s: v["test_results"] for s, v in json.JSONDecoder().raw_decode(text[start:])[0].items()}
    except (ValueError, KeyError, TypeError):
        return {}


def asked(suite, kind, key):
    """The numbers the file of this suite sets for itself, or the one in the environment."""
    own = re.findall(rf"forge-config: default\.{kind}\.{key} = (\d+)", open(suite.split(":")[0]).read())
    return {int(n) for n in own} or {int(os.environ[f"FOUNDRY_{kind}_{key}".upper()])}


def found(r, test):
    """[(name, reason, counterexample)]. Forge 1.8 runs the invariants of a contract in one campaign, under the name of
    one of them, and lists there the ones that broke, by their own names; the result's own reason is null."""
    hits = r.get("invariant_failures") or [r]
    return [(h.get("name") or test, h.get("reason") or "no reason given", h.get("counterexample")) for h in hits]


def sequence(counterexample):
    """The calls of a counterexample, one per line."""
    calls = (counterexample or {}).get("Sequence", [0, []])[1] or [(counterexample or {}).get("Single", {})]
    return "\n".join(f"    {c.get('sender', '')} {c.get('contract_name') or c.get('addr', '')}.{c.get('func_name', '')}({c.get('args', '')})" for c in calls if c)


def main():
    ran, wrong = 0, []
    for suite, tests in results(sys.argv[1]).items():
        for test, r in tests.items():
            (kind, n), = r["kind"].items()
            kind = kind.lower()
            suite_name, test = suite.split(":")[-1], test.split("(")[0]
            name = f"{suite_name}.{test}"
            if kind not in ("fuzz", "invariant"):
                if test == "setUp" and r["status"] == "Failure":
                    print(f"- {name}: FAILED, SO NONE OF ITS CAMPAIGNS RAN: {r['reason']}")
                    wrong.append(name)
                continue
            ran += 1
            did = f"{n['runs']} runs" + (f", {n['calls']} calls" if kind == "invariant" else "")
            if r["status"] == "Failure":
                for what, reason, calls in found(r, test):
                    print(f"::warning title=a deep campaign found something::{suite_name}.{what}: {reason}")
                    print(f"- {suite_name}.{what}: FOUND SOMETHING after {did}: {reason}\n{sequence(calls)}")
                continue
            runs = asked(suite, kind, "runs")
            ok = n["runs"] in runs
            if kind == "invariant":
                ok = ok and n["calls"] in {n["runs"] * d for d in asked(suite, kind, "depth")}
            print(f"- {name}: {did}" + ("" if ok else ", AND THAT IS NOT WHAT WAS ASKED"))
            if not ok:
                wrong.append(name)
    if not ran or wrong:
        what = "these did not do the runs asked for: " + ", ".join(wrong) if wrong else "no campaign ran"
        print(f"::error title=deeper invariant pass::{what}")
        return 1
    print(f"{ran} campaigns, each with the runs asked for")
    return 0


if __name__ == "__main__":
    sys.exit(main())
