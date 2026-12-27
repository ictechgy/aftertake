"""The receipt on one screen: a terminal form and a Markdown form of the same rows, never more than 24 lines. What does not
fit is counted, and is in receipt.json."""
from __future__ import annotations

LINES = 24
WIDTH = 150
WORD = {"DONE": "완료", "READY": "로컬 통과, CI 대기", "INCOMPLETE": "아직 아님", "FAIL": "실패"}


def word(r: dict) -> str:
    return "출시 확인이 다 있음" if r["stage"] == "release" and r["verdict"] == "READY" else WORD[r["verdict"]]


def platform(r: dict) -> str:
    """What a release's receipt is of. A receipt of one platform is not the other's."""
    return "" if r["stage"] != "release" else " · 출시: " + {"mac": "Mac", "windows": "Windows"}.get(r.get("platform", "all"), "Mac, Windows")


def one(text: str) -> str:
    """A row is one line, whatever somebody wrote in a note."""
    text = " ".join(str(text).split())
    return text if len(text) <= WIDTH else text[:WIDTH - 1] + "…"


def limits(r: dict) -> list:
    """What even the passes say nothing about: once for each text, tier0's only when nothing else ran."""
    by_text: dict = {}
    for line in r["open"]:
        gate, _, what = line.partition(": ")
        by_text.setdefault(what, []).append(gate)
    rows = [f"{what}  ({', '.join(gates)})" for what, gates in by_text.items() if gates != ["tier0"]]
    return rows or [f"{what}  (tier0)" for what in by_text]


def passed(h: dict) -> str:
    skipped = (h.get("tests") or {}).get("skipped")
    return h["gate"] + (f" (건너뜀 {skipped})" if skipped else "")


def parts(r: dict) -> list:
    """The rows by what they mean. What held, what did not, what is somebody else's and what nobody looked at never share a part."""
    jobs: dict = {}
    for x in r["left_to_ci"]:
        jobs.setdefault(x["job"], []).append(x["gate"])
    good = [passed(h) for h in r["hard"] if h["status"] == "pass"]
    order = ("NEEDS_OWNER_ACK", "WAIVED", "ACKED")
    owner = sorted((s for s in r["soft"] if s["status"] in order), key=lambda s: order.index(s["status"]))
    loop = r.get("review_loop") or {}
    stop_rows = []
    if loop.get("stop"):
        loop_why = next((s["why"] for s in r["soft"] if s["gate"] == "review-loop"), f"검토-수정 {loop.get('rounds', 0)}/{loop.get('limit', 0)}회 도달")
        stop_rows.append(loop_why)
    return [(name, [one(row) for row in rows]) for name, rows in (
        ("HARD FAIL", [f"{h['gate']}: {h['why']}" for h in r["hard"] if h["status"] == "fail"]),
        ("루프 중단", stop_rows),
        ("HARD 안 돌림", [f"{h['gate']}: {h['why']}" for h in r["hard"] if h["status"] == "not_run"]),
        ("HARD PASS", [" · ".join(good)] if good else []),
        ("CI에 남음", [f"{job}: {', '.join(gates)}" for job, gates in jobs.items()]),
        ("약해진 것", r["weaker"]),
        ("SOFT 주인", [f"{s['gate']}: {s['status']} ({s['why']})" for s in owner]),
        ("SOFT WARN", [f"{s['gate']}: {s['why']}" for s in r["soft"] if s["status"] == "WARN" and not (stop_rows and s["gate"] == "review-loop")]),
        ("확인 안 된 것", limits(r)),
    ) if rows]


def fitted(r: dict, room: int) -> list:
    """At most three rows for each part, and fewer from the bottom up until all of it fits."""
    found = parts(r)
    keep = [min(3, len(rows)) for _, rows in found]

    def lines() -> int:
        return sum(k + (len(rows) > k) for k, (_, rows) in zip(keep, found))
    while lines() > room and max(keep) > 1:
        most = max(keep)
        keep[max(n for n, k in enumerate(keep) if k == most)] -= 1
    out = []
    for k, (name, rows) in zip(keep, found):
        out.append((name, rows[:k] + ([f"외 {len(rows) - k}건 (receipt.json)"] if len(rows) > k else [])))
    return out


def where(r: dict) -> str:
    return (r["git_head"][:7] or "?") + ("" if r["committed"] else " + 커밋 안 한 변경")


def text(r: dict) -> str:
    lines = [f"{r['verdict']} ({word(r)})  {where(r)}  tree {r['tree'][:12]}  발급 {r['issuer']}{platform(r)}",
             one(f"  범위  {r['base'][:7]}부터 {r['changed_files']}개 파일: {', '.join(r['classes'])}")]
    for name, rows in fitted(r, LINES - len(lines)):
        lines += [f"  {name if n == 0 else '':<10}  {row}" for n, row in enumerate(rows)]
    return "\n".join(lines)


def markdown(r: dict) -> str:
    def cell(row: str) -> str:
        return row.replace("&", "&amp;").replace("<", "&lt;").replace("|", "&#124;").replace("`", "'")
    lines = [f"### {r['verdict']} · {word(r)} · `{where(r)}`", "",
             cell(one(f"tree {r['tree'][:12]} · base {r['base'][:7]} · {r['changed_files']}개 파일 ({', '.join(r['classes'])}) · 발급 {r['issuer']}{platform(r)}")), "", "| | |", "|---|---|"]
    return "\n".join([*lines, *(f"| {name} | {'<br>'.join(map(cell, rows))} |" for name, rows in fitted(r, LINES - len(lines)))])
