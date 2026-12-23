# AfterTake, for coding agents

Read [CLAUDE.md](CLAUDE.md) first, whichever tool you are. It has the commands, the rules and the notes on audio repair, and it is the
only copy: nothing is repeated here that could go stale.

Before you say that something is done, read its section `## Done`. In short: work on a branch `agent/<work>`, run
`python3 scripts/harness.py verify-done --base origin/main --run`, and report the receipt's first line as it is. READY, INCOMPLETE and
FAIL are not done. Only CI's `completion` check says DONE.
