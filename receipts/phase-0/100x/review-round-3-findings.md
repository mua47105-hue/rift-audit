# Round 3 — fix verification (fresh-context judge), recorded by the builder from the judge's reply

Scope: verify the eight round-2 findings and two facts (merge on main with the license note; tag phase-0 in main).

| Finding | Judge's verdict | What the judge saw | Builder's correction |
|---|---|---|---|
| F1 | PARTLY FIXED | Baseline table and heal rows match the kept log (55 s, 114 s, 116 s). README status did not say 148/150; the run pitch did not either; baseline "not covered" line still said heal time is derived. | README status now says 148/150, FAIL, one of three heals; pitch restored to 219 chars with the figure; the "not covered" line now scopes the derivation to the sandbox. |
| F2 | PARTLY FIXED | Cascade paragraph, run-5 receipt and worst case present. README said four of four default runs failed "this way or worse" (only run 5 reached the cascade); baseline claimed run 4 "reached the same state" (its receipt: 24/25, no 502); run-5 row said 7 files lack a marker (8 of 13); the environments line listed runs 1 to 4 only. | README: four of four ended FAIL, one reached the cascade. Baseline: run-4 claim removed with the correct statement; 8 of 13; run 5 and the agent-task run added to the environments row. |
| F3 | FIXED | Merge tree equals the reviewed branch; CI green on main. | — |
| F4 | FIXED | Rolling-window note present. | — |
| F5 | FIXED | 41 tests pass; the judge's own four probes return UNVERIFIED with a reason and no traceback. | — |
| F6 | PARTLY FIXED | steps.json kept and numbers match. Two sandbox numbers still carried [O] while saying "not kept". | New label [N] (read on the machine at the time, not kept as a file) defined at the top and applied to the two numbers; the clean-install size is also backed by the judge's cold-install.log. |
| F7 | FIXED | LICENSE scopes the grant; README agrees. Gap: the LICENSE file list omitted docs/runtime-README.md. | Added to the list. |
| F8 | FIXED | README table, provider path, footprint and removal steps, status. | — |
| (a) | TRUE | main on the remote contains the merge commit; its message names the missing upstream license. | — |
| (b) | TRUE | Tag phase-0 is an annotated tag on the merge commit, which is in main. | — |

Judge's final line: "Ready to ship: no" — "what remains is text, not code or evidence ... About three sentences in README.md and docs/baseline.md separate this from done."

No fourth look was run. The corrections above were verified by grep, not by a judge.
