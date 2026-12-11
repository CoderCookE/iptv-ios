#!/bin/bash
# tools/ci-report.sh - CI writes its own results onto the
# pull request (or a rolling issue when there is no PR),
# because Atlas cannot see Actions.
#
# Eric, Dec 11, 2026 08:49 EST: "maybe we can have CI put
# the files in an Issue where you can see them?" - then
# 09:07, after the first reports landed: "ok I like
# comments on the PR itself". So a PR run comments on its
# own PR, where the code under discussion is; the rolling
# "CI status" issue (#2) is the home for runs with no PR
# (push to main, workflow_dispatch) AND the fallback when
# a PR comment fails for any reason, so reporting can
# never go dark over a permission.
#
# Why: the connected Muse GitHub app has code/PR/issue
# access but NO workflows or Actions permission - it cannot
# edit .github/workflows/ and cannot read runs or logs. The
# first CI run failed and nobody on Atlas's side could see
# why. So the workflow does the one thing only it can do:
# tee every step's output to ci-logs/, then call this script
# with the step outcomes. Everything interesting lives HERE,
# in a file Atlas can edit and push, so Eric touches the
# workflow once and never again for reporting changes.
#
# Shape: ONE comment per run, never an edited body:
# history is the point ("did that fix the compile error or
# move it?"), and a comment is immutable evidence of what a
# given SHA did. pull_request runs comment on the PR from
# the event payload. Everything else - and any PR run
# whose comment is refused (403 until the workflow grants
# pull-requests: write, a closed PR, an API hiccup) - goes
# to ONE rolling issue titled "CI status" (label
# ci-status, #2), reopened if closed, its body showing the
# latest run that landed there in one line; a fallback
# report says plainly at the top why it is on the issue and
# not the PR. The static job only reports on failure (the
# Apple job never starts then, so otherwise a static failure
# would be invisible); the Apple job reports success too,
# because "green, 1,204 tests" is information Atlas needs
# before saying a branch is good. Cancelled runs report
# nothing - cancel-in-progress would spam the PR.
#
# Report contents, errors first: run URL / SHA / branch or
# PR / job / step outcomes, compile errors grepped from the
# xcodebuild logs, test failures (xcresulttool summary when
# the bundle exists, log lines as well), then log tails for
# failed steps only, the tails collapsed in <details> so a
# PR thread stays readable - errors and test failures are
# visible without expanding anything, because they are the
# reason anyone opened the comment. GitHub caps comments
# at 65,536
# characters; we budget to ~60,000, errors before tails, and
# say plainly when something was cut. Full logs stay in the
# run's failure artifact for a human with Actions access.
#
# No secrets should ever be on a runner (simulator builds,
# signing off, no keys), but log text is scrubbed anyway:
# the job token verbatim, GitHub token shapes, bearer
# tokens, credentialed URLs, 32-hex strings (TMDB-key
# shaped), password=/token= pairs.
#
# This script must never change the CI verdict: a reporting
# failure prints a ::warning:: and exits 0. The build is the
# gate, not the messenger.
#
# Contract with the workflow (env):
#   CI_REPORT_JOB   "apple" or "static" (label only)
#   CI_JOB_STATUS   ${{ job.status }} at report time
#   STEP_OUTCOMES   one line per step: Label|outcome|logfile
#                   (logfile relative to CI_LOG_DIR, may be
#                   empty; outcome is success/failure/skipped)
#   CI_LOG_DIR      default ci-logs
#   GH_TOKEN        the job token; workflow grants
#                   contents: read, issues: write and
#                   pull-requests: write (without the last,
#                   PR reports fall back to the issue and
#                   say so - they do not vanish)
#   CI_REPORT_DRY_RUN=1  print the comment body, touch no API
# Plus the standard GITHUB_* variables Actions sets itself.
#
# Test locally with fake logs:
#   CI_REPORT_DRY_RUN=1 CI_LOG_DIR=/tmp/fake \
#   STEP_OUTCOMES='Test iOS|failure|xcodebuild-ios.log' \
#   bash tools/ci-report.sh

set -uo pipefail

# The parsing/budgeting/API work is Python (stdlib only,
# present on macOS and Ubuntu runners); bash is just the door
# the workflow knocks on. Quoted heredoc: no shell expansion
# inside, env is read in Python.
python3 - <<'PYEOF'
import json, os, re, subprocess, sys

ENV = os.environ
DRY = ENV.get("CI_REPORT_DRY_RUN") == "1"
LOG_DIR = ENV.get("CI_LOG_DIR", "ci-logs")
LIMIT = 60000  # GitHub comment cap is 65536; leave headroom
ISSUE_TITLE = "CI status"
ISSUE_LABEL = "ci-status"

def warn(msg):
    print(f"::warning::ci-report: {msg}", flush=True)

# ---- scrubbing -------------------------------------------------
def scrub(text):
    token = ENV.get("GH_TOKEN", "")
    if token:
        text = text.replace(token, "[redacted]")
    patterns = [
        r"\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9_]{20,}\b",
        r"\bgithub_pat_[A-Za-z0-9_]{20,}\b",
        r"(?i)\bbearer\s+[A-Za-z0-9._\-]{16,}",
        r"\bAKIA[0-9A-Z]{16}\b",
        r"\bxox[baprs]-[A-Za-z0-9\-]{10,}\b",
        r"\bsk-[A-Za-z0-9]{20,}\b",
        r"://[^/\s:@]+:[^/\s:@]+@",          # credentialed URL
        r"\b[0-9a-f]{32}\b",                  # TMDB-key shaped
        r"(?i)\b(password|passwd|token|api[_-]?key|secret)\s*=\s*[^\s&'\"]+",
    ]
    for p in patterns:
        text = re.sub(p, "[redacted]", text)
    return text

def clean(text):
    # Runner paths are noise; repo-relative is what a reader
    # (human or Atlas) can act on. Also keep log text from
    # breaking out of its markdown fence.
    ws = ENV.get("GITHUB_WORKSPACE", "")
    if ws:
        text = text.replace(ws.rstrip("/") + "/", "")
    text = re.sub(r"/Users/runner/work/[^/\s]+/[^/\s]+/", "", text)
    return scrub(text).replace("```", "` ` `")

# ---- log mining ------------------------------------------------
# Compile errors: Swift/Clang file:line:col: error:, plus the
# errors that have no source line (linker, xcodebuild itself,
# signing, pod). Warnings are counted, not quoted - a first
# CI run can have hundreds and they are not why it is red.
ERROR_RES = [
    re.compile(r"\S+:\d+:\d+: (?:fatal )?error: "),
    re.compile(r"\S+:\d+: (?:fatal )?error: "),
    re.compile(r"^xcodebuild: error: "),
    re.compile(r"^error: "),
    re.compile(r"\bld: (?:error|warning: object file)"),
    re.compile(r"^Undefined symbols for architecture"),
    re.compile(r"^\s+\"[^\"]+\", referenced from:"),
    re.compile(r"^\[!] "),                      # CocoaPods
    re.compile(r"^(?:fatal|FATAL)[: ]"),
    re.compile(r"CodeSign.*failed|requires a development team|No profiles for"),
    re.compile(r"^\*\* (?:BUILD|TEST) FAILED \*\*"),
    re.compile(r"^The following build commands failed:"),
    re.compile(r"^\t[A-Za-z].*\((?:in target|in '.*')"),  # failed-command list
]
# Test failures, both frameworks. Swift Testing lines carry
# unicode status glyphs, so match the words, not the glyph.
TEST_RES = [
    re.compile(r"recorded an issue"),
    re.compile(r"Expectation failed"),
    re.compile(r"Test .+ failed after"),
    re.compile(r"Test run with \d+ tests? .* failed"),
    re.compile(r"error: -\[[^\]]+\] :"),
    re.compile(r"XCTAssert\w* failed"),
    re.compile(r"failed \(\d+\.\d+ seconds\)"),
    re.compile(r"Test Case '-\[[^\]]+\]' failed"),
    re.compile(r"\*\* TEST FAILED \*\*"),
    re.compile(r"Testing failed:"),
    re.compile(r"crashed with signal|Crash (?:report|in)|Fatal error:"),
]

def mine(lines, regexes):
    seen, out = set(), []
    for line in lines:
        line = line.rstrip()
        if not line.strip() or line in seen:
            continue
        if any(r.search(line) for r in regexes):
            seen.add(line)
            out.append(line)
    return out

def read_log(name):
    if not name:
        return []
    path = os.path.join(LOG_DIR, name)
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return clean(f.read()).splitlines()
    except OSError:
        return []

# ---- test summary from the xcresult ----------------------------
def test_summary():
    # The workflow's summary step already wrote this when the
    # bundle exists; if it did not (step order, tool change),
    # ask xcresulttool directly. Defensive throughout: the
    # JSON shape is Apple's to change.
    data = None
    if os.path.exists("test-summary.json"):
        try:
            data = json.load(open("test-summary.json"))
        except Exception:
            data = None
    if data is None and os.path.isdir("TestResults.xcresult"):
        try:
            out = subprocess.run(
                ["xcrun", "xcresulttool", "get", "test-results",
                 "summary", "--path", "TestResults.xcresult",
                 "--format", "json"],
                capture_output=True, text=True, timeout=120)
            data = json.loads(out.stdout)
        except Exception:
            data = None
    if not isinstance(data, dict):
        return [], []
    keys = ("totalTestCount", "passedTests", "failedTests",
            "skippedTests", "expectedFailures", "result")
    counts = [f"{k}: {data[k]}" for k in keys if k in data]
    failures = []
    for f in data.get("testFailures") or []:
        if not isinstance(f, dict):
            continue
        name = f.get("testName") or f.get("testIdentifier") or "?"
        target = f.get("targetName") or ""
        text = (f.get("failureText") or "").strip()
        failures.append(clean(
            f"{target} {name}: {text}".strip()))
    return counts, failures

# ---- assemble, errors first, budgeted --------------------------
def section(title, lines, budget, lang="", collapsed=False):
    if not lines or budget <= 0:
        return "", 0
    if collapsed:
        # Log tails only (Eric, Dec 11, 2026: reports live
        # on the PR now, so 120 lines of xcodebuild must not
        # bury the conversation). Blank lines around the
        # fence are load-bearing: GitHub only renders
        # markdown inside <details> when they are there.
        # The title is our own step label plus counts, never
        # log text, so nothing here needs HTML escaping;
        # log lines sit inside the fence, backticks already
        # broken up by clean().
        head = f"\n<details><summary>{title}</summary>\n\n```{lang}\n"
        foot = "\n```\n\n</details>\n"
    else:
        head = f"\n### {title}\n\n```{lang}\n"
        foot = "\n```\n"
    room = budget - len(head) - len(foot)
    kept, used = [], 0
    for line in lines:
        if used + len(line) + 1 > room:
            break
        kept.append(line)
        used += len(line) + 1
    cut = len(lines) - len(kept)
    body = "\n".join(kept)
    if cut:
        body += f"\n... and {cut} more lines cut for the issue size cap (full log in the run artifact)"
    return head + body + foot, cut

def build_report():
    repo = ENV.get("GITHUB_REPOSITORY", "CoderCookE/iptv-ios")
    server = ENV.get("GITHUB_SERVER_URL", "https://github.com")
    run_id = ENV.get("GITHUB_RUN_ID", "")
    run_url = f"{server}/{repo}/actions/runs/{run_id}" if run_id else "(local dry run)"
    sha = ENV.get("GITHUB_SHA", "")
    status = ENV.get("CI_JOB_STATUS", "unknown")
    job = ENV.get("CI_REPORT_JOB", "apple")
    event = ENV.get("GITHUB_EVENT_NAME", "")
    ref = ENV.get("GITHUB_REF_NAME", "")
    # PR runs: GITHUB_SHA is the merge commit and the ref is
    # N/merge; the event payload has what a reader wants.
    where = f"branch `{ref}`" if ref else "unknown ref"
    pr_number = None
    try:
        payload = json.load(open(ENV["GITHUB_EVENT_PATH"]))
        pr = payload.get("pull_request")
        if pr:
            # Only a pull_request event owns a PR thread.
            # The payload check alone would do today, but a
            # future event carrying a pull_request object
            # (a review, a comment trigger) must not
            # silently start posting CI reports there.
            if event == "pull_request":
                pr_number = pr["number"]
            where = (f"PR #{pr['number']} "
                     f"(`{pr['head']['ref']}` into `{pr['base']['ref']}`), "
                     f"head `{pr['head']['sha'][:8]}`")
    except Exception:
        pass
    icon = {"success": "✅", "failure": "❌"}.get(status, "⚠️")
    steps = []
    for raw in (ENV.get("STEP_OUTCOMES") or "").splitlines():
        parts = [p.strip() for p in raw.split("|")]
        if len(parts) >= 2 and parts[0]:
            steps.append((parts[0], parts[1],
                          parts[2] if len(parts) > 2 else ""))
    head = [
        f"## {icon} CI {status} - {job} job",
        "",
        f"- Run: {run_url} (attempt {ENV.get('GITHUB_RUN_ATTEMPT', '1')}, {event})",
        f"- Where: {where}",
        f"- SHA: `{sha[:8]}`" + (f" ({sha})" if sha else ""),
        "- Steps: " + (", ".join(
            f"{n} **{o}**" if o == "failure" else f"{n} {o}"
            for n, o, _ in steps) or "(none reported)"),
    ]
    counts, xc_failures = test_summary()
    if counts:
        head.append("- Tests: " + ", ".join(counts))
    report = "\n".join(head) + "\n"

    logs = {name: read_log(log) for name, _, log in steps}
    failed = [(n, logs[n]) for n, o, _ in steps if o == "failure"]
    # Errors and test failures are mined from every log that
    # exists, not only failed steps: tvOS runs even when iOS
    # failed, and a green step can still hold a crash line.
    errors, test_lines, warnings = [], [], 0
    for name, _, _ in steps:
        lines = logs.get(name) or []
        found = mine(lines, ERROR_RES)
        if found:
            errors += [f"[{name}] {l}" for l in found]
        found = mine(lines, TEST_RES)
        if found:
            test_lines += [f"[{name}] {l}" for l in found]
        warnings += sum(1 for l in lines if ": warning: " in l)
    if warnings:
        report += f"- Warnings in logs: {warnings} (counted, not quoted)\n"
    if status == "success" and not errors and not xc_failures:
        report += "\nAll steps green. No errors mined from the logs.\n"
        return report, status, sha, run_url, where, pr_number

    # Budget: errors get the lion's share, then test failures,
    # then tails split what is left. Nothing here may push the
    # comment past LIMIT.
    def add(title, lines, share):
        nonlocal report
        room = LIMIT - len(report)
        text, _ = section(title, lines, min(room, share))
        report += text
    add(f"Compile and tool errors ({len(errors)} unique)", errors, 26000)
    add(f"Test failures from xcresult ({len(xc_failures)})", xc_failures, 14000)
    # Log test lines repeat xcresult failures in another shape;
    # keep them only when the bundle gave us nothing, or they
    # carry crashes the summary can miss.
    if test_lines and (not xc_failures or
                       any("crash" in l.lower() or "Fatal" in l
                           for l in test_lines)):
        add(f"Test failure lines from logs ({len(test_lines)} unique)",
            test_lines, 12000)
    for index, (name, lines) in enumerate(failed):
        if not lines:
            report += (f"\n### {name}\n\nStep failed with no log file "
                       f"(it may have died before tee started - "
                       f"timeout, runner, or checkout).\n")
            continue
        room = LIMIT - len(report)
        if room < 800:
            report += f"\n(Log tail for {name} cut entirely for the size cap.)\n"
            continue
        tail = lines[-120:]
        # Split what is left over the tails still to come,
        # so two failed steps cannot each spend the whole
        # room and push the comment into the blunt
        # truncation below (which would also behead a
        # <details> block).
        share = room // max(1, len(failed) - index)
        text, _ = section(f"Log tail: {name} (last {len(tail)} of {len(lines)} lines)",
                          tail, share, collapsed=True)
        # Tails are the one place keeping the END matters more
        # than the start; section() keeps the start, so if the
        # tail did not fit, rebuild from the last lines that do.
        if len(text) + len(report) > LIMIT or "more lines cut" in text:
            budget = share
            kept, used = [], 0
            for line in reversed(tail):
                if used + len(line) + 1 > budget - 400:
                    break
                kept.append(line); used += len(line) + 1
            kept.reverse()
            text = (f"\n<details><summary>Log tail: {name} "
                    f"(last {len(kept)} of {len(lines)} lines)"
                    f"</summary>\n\n```\n" + "\n".join(kept)
                    + "\n```\n\n</details>\n")
        report += text
    if len(report) > LIMIT:
        report = report[:LIMIT - 120] + \
            "\n\n(Truncated at the issue size cap; full logs in the run artifact.)\n"
    return report, status, sha, run_url, where, pr_number

# ---- where the comment lands -----------------------------------
# PR runs comment on the PR (Eric, Dec 11, 2026 09:07 EST);
# the rolling issue takes no-PR runs and ANY PR run whose
# comment fails. One comment per run either way - never
# both, so nobody has to check two places for one verdict,
# and a fallback report names the failure at the top.
def gh(*args, stdin=None):
    out = subprocess.run(["gh", *args], input=stdin,
                         capture_output=True, text=True, timeout=120)
    if out.returncode != 0:
        raise RuntimeError(f"gh {' '.join(args[:3])}... failed: "
                           f"{out.stderr.strip()[:300]}")
    return out.stdout

def find_or_create_issue(repo):
    # Label first (survives a retitle), title as fallback,
    # lowest number wins if a race ever made two.
    for query in (f"repos/{repo}/issues?labels={ISSUE_LABEL}&state=all&per_page=20",
                  f"repos/{repo}/issues?state=all&per_page=50"):
        issues = json.loads(gh("api", query))
        matches = [i for i in issues if "pull_request" not in i and
                   (ISSUE_LABEL in [l.get("name") for l in i.get("labels", [])]
                    or i.get("title") == ISSUE_TITLE)]
        if matches:
            return sorted(matches, key=lambda i: i["number"])[0]
    try:
        gh("api", f"repos/{repo}/labels", "-f", f"name={ISSUE_LABEL}",
           "-f", "color=1d76db",
           "-f", "description=CI reports itself here; Atlas reads this")
    except Exception:
        pass  # label may already exist; the issue is the point
    body = ("CI writes its results here because Atlas has no "
            "Actions access (Eric, Dec 11, 2026). One comment "
            "per run, errors first; this body shows the latest. "
            "Script: `tools/ci-report.sh`.\n")
    return json.loads(gh("api", f"repos/{repo}/issues",
                         "-f", f"title={ISSUE_TITLE}",
                         "-f", f"body={body}",
                         "-f", f"labels[]={ISSUE_LABEL}"))

def post_comment(repo, number, report):
    # The issues comments endpoint serves PRs too - a PR is
    # an issue with code attached, as far as comments go.
    # Body via stdin JSON: reports contain anything a
    # compiler can print, and argv is no place for it.
    gh("api", f"repos/{repo}/issues/{number}/comments",
       "--input", "-", stdin=json.dumps({"body": report}))

def post_to_issue(repo, report, status, sha, run_url, where):
    issue = find_or_create_issue(repo)
    n = issue["number"]
    latest = (f"CI writes its results here when a run has no "
              f"pull request, or when commenting on the PR "
              f"failed - Atlas has no Actions access (Eric, "
              f"Dec 11, 2026). PR runs normally comment on the "
              f"PR itself. One comment per run, errors first. "
              f"Script: `tools/ci-report.sh`.\n\n"
              f"**Latest here: {status}** - {where}, SHA "
              f"`{sha[:8]}`, [run]({run_url}). Full report in "
              f"the newest comment.\n")
    # PATCH also reopens: a closed CI issue that stays
    # closed is a report nobody sees.
    gh("api", f"repos/{repo}/issues/{n}", "-X", "PATCH",
       "-f", "state=open", "-f", f"body={latest}")
    post_comment(repo, n, report)
    return n

def main():
    report, status, sha, run_url, where, pr_number = build_report()
    summary_path = ENV.get("GITHUB_STEP_SUMMARY")
    if summary_path:
        try:
            with open(summary_path, "a") as f:
                f.write(report + "\n")
        except OSError:
            pass
    if DRY:
        print(report)
        target = (f"PR #{pr_number}" if pr_number
                  else "the rolling CI status issue")
        print(f"\n[dry run: {len(report)} chars, would comment "
              f"on {target}, no API touched]", file=sys.stderr)
        return 0
    repo = ENV.get("GITHUB_REPOSITORY", "")
    if not repo or not ENV.get("GH_TOKEN"):
        warn("no GITHUB_REPOSITORY or GH_TOKEN; report is in the step summary only")
        print(report)
        return 0
    if pr_number:
        try:
            post_comment(repo, pr_number, report)
            print(f"ci-report: posted to PR #{pr_number} "
                  f"({len(report)} chars)")
            return 0
        except Exception as e:
            # Never go dark over a permission: until the
            # workflow grants pull-requests: write this is
            # a 403 on every PR run, and the report still
            # has to land somewhere Atlas can read. The
            # note goes right under the heading, not at the
            # end where a size cap could eat it; LIMIT keeps
            # ~5,500 chars of headroom under GitHub's cap,
            # so the note cannot push the comment over.
            warn(f"PR #{pr_number} comment failed ({e}); "
                 f"falling back to the CI status issue")
            note = (f"\n> Note: this run belongs on PR "
                    f"#{pr_number}, but commenting there failed "
                    f"({scrub(str(e))[:300]}), so it fell back "
                    f"to this issue. Likely the workflow still "
                    f"needs `pull-requests: write`.\n")
            heading, _, rest = report.partition("\n")
            report = heading + "\n" + note + rest
    try:
        n = post_to_issue(repo, report, status, sha, run_url, where)
        print(f"ci-report: posted to issue #{n} ({len(report)} chars)")
    except Exception as e:
        warn(f"could not post the issue comment ({e}); "
             f"report follows in the step log")
        print(report)
    return 0

sys.exit(main())
PYEOF
