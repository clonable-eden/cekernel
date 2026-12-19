# cekernel-v2.3.0

## Highlights

- **Formal verification in CI (ADR-0022)**: TLA+ specs of the issue lock, the Worker state file and slots, and the human suspend path now run under TLC in CI. Model checking found real interleaving bugs — a non-atomic issue lock (#701), resurrection of a `TERMINATED` Worker (#703), and lost preemption victims (#704) — all fixed here. The issue lock is now taken atomically with a symlink, and `spawn.sh --resume` takes it too (#700).
- **Automatic preemption retired (ADR-0023)**: the Orchestrator no longer preempts Workers on its own. `SUSPEND` is now a human yield (`orchctl suspend`): the slot goes to the same Orchestrator's queue first, and the Orchestrator resumes the Worker once the queue is empty. `orchctl resume` also resumes a human-suspended Worker, and `orchctl gc` keeps the records `resume` needs while the worktree exists. `CEKERNEL_MIN_RUNTIME` is deprecated (read by nothing) and will be removed in the next major version.
- **Orchestrator waits with Monitor (ADR-0025)**: the Orchestrator runs one `watch.sh` per Worker under a Monitor instead of a blocking foreground poll. `watch.sh` gains `--chunk`, a parent-liveness check and signal cleanup.
- **Permission-blocked Workers, end to end**: the blocked verdict now follows the claude v2.1.214+ `waitingFor` field (`blocked` vs `stale-blocked`, ADR-0018 Amendment 1). A blocked session is stopped before it is recorded. Its cause (the pending command) is read first; the issue comment carries only a summary (tool and program name) and paths written as cekernel variables, never the arguments or a machine's absolute paths. The full text stays local in the IPC directory. The worktree and any unpushed commits are kept, and `docs/internals.md` documents the way back (Resuming a Blocked Worker). Verified in plugin mode (`--plugin-dir`) in a foreign repository.
- **Safer resource handling**: a fresh spawn refuses to delete a preserved worktree that holds work; a Worker that ended after a timeout TERM keeps its worktree; failed `spawn-orchestrator.sh` runs clean up or report their metadata; `orchctl gc` reclaims `orchestrator.settings.json`, watch logs and other leftovers, and reports kept records it cannot release.
- **CI**: GitHub Actions are pinned with a workflow lockfile (`actions.lock`), duplicate ADR numbers fail CI (ADR-0024), and the bats suite runs in parallel (`--jobs`), roughly halving the test job.

## New Features

- feat: stale-blocked verdict — waitingFor-based blocked split and consumer policies (ADR-0018 Amendment 1) (#685)
- feat: introduce GitHub Actions workflow lockfile (actions.lock) (#696)
- feat: run TLC model checking in CI (ADR-0022) (#725)
- feat: `orchctl resume` resumes a human-suspended Worker, and gc keeps the records it needs (#745)
- feat: retire automatic preemption from the Orchestrator; SUSPEND is a human yield (ADR-0023) (#746)
- feat: detect duplicate ADR numbers in CI (ADR-0024) (#757)
- feat: `watch.sh --chunk`, parent liveness check and signal cleanup (#675, ADR-0025) (#763)
- feat: the Orchestrator waits on each Worker with its own Monitor running `watch.sh` (#675, ADR-0025 Phase 1) (#764)
- feat: record the cause of a blocked Worker (the pending command) in the escalation comment and the resume steps (#783)
- feat: run the CI test job in parallel with `bats --jobs` (#787)

## Bug Fixes

- fix: recognize waiting/blocked as blocked verdict (claude v2.1.214 schema drift) (#682)
- fix: send the zero-result message of `orchctl ls`/`ps` to stderr so JSON Lines stay clean (#687)
- fix: scrub CEKERNEL_* from claude_bg_spawn env to stop cross-session IPC writes (#689)
- fix: `spawn.sh --resume` takes the issue lock (#700) (#707)
- fix: take the issue lock atomically with a symlink (#701) (#708, #709)
- fix: stop blocked sessions before recording TERMINATED (kill-then-record) (#703) (#710)
- fix: fresh spawn refuses to delete a preserved worktree holding work (#706) (#711)
- fix: keep a preemption victim that did not suspend in time (#704) (#712)
- fix: Orchestrator always runs watch.sh in the foreground (#702) (#713)
- fix: keep the worktree of a Worker that ended after a timeout TERM (#715) (#717)
- fix: describe a checkpoint-less resume as interrupted resume (#716) (#718)
- fix: exclude interrupted resume from the Missing checkpoint postmortem pattern (#720)
- fix: deliver CLAUDE_CODE_DISABLE_BACKGROUND_TASKS to the Orchestrator via --settings (#728)
- fix: fail cekernel tests status on changes failure or cancelled runs (#730)
- fix: `orchctl gc` removes `orchestrator.settings.json` (#743)
- fix: clean up or report the metadata a failed `spawn-orchestrator.sh` leaves, and refuse a session dir holding an earlier launch's metadata (#748, #751)
- fix: show claude's stderr when `claude --bg` fails (#752)
- fix: spawn failure details — stop on causes that a retry cannot fix, handle mktemp failure (#754)
- fix: ADR number check nits (#760)
- fix: `orchctl gc` reclaims `logs/watch-N.stderr` (#765) (#767)
- fix: `wait-ci.sh` no longer reports unregistered checks as failed (#772)
- fix: transcript-locator finds subagent Reviewer transcripts (#773)
- fix: read the Reviewer verdict from a SubagentHandback report (#769) (#774)
- fix: the Worker blocked handler keeps unpushed work (#780)
- fix: Worker / Reviewer definitions — merge commit message rules, standalone phase-transition calls, anchor verification as a gate (#781)
- fix: postmortem finds the Orchestrator transcript after `orchctl gc` (#782)
- fix: drop the health-check step that checked nothing from the blocked handler (#789)
- fix: never post the full blocked command to the issue comment (#791)
- fix: keep the full blocked cause in the IPC directory, not the worktree, and keep it through gc while the worktree exists (#794)
- fix: `orchctl gc` reports blocked causes and resume records kept in a session without a token (#798)
- fix: write escalation comment paths as cekernel variables and repository-relative paths (#803)

## Documentation

- docs: ADR-0018 Amendment 1 — blocked verdict split by waitingFor (#683)
- docs: update constraints ledger to claude v2.1.317 probe results (Subagent Nesting / --bg trust) (#694)
- docs: model and verify the #704 fix in the Preemption spec (#714)
- docs: add ADR-0022 TLC model checking in CI (#722)
- docs: ADR-0023 retire automatic preemption; keep SUSPEND as a human-initiated yield (#736, #738)
- docs: ADR-0025 the Orchestrator waits on Workers with Monitor and watch.sh (#762), Amendment 1 — Phase 2 results, Accepted (#771)
- docs: align CLAUDE.md's parallel execution notes with Test Isolation (#790)
- docs: write the spec ↔ script mapping with landmarks instead of line numbers, and fix stale notes in spec/tla (#796, #799)
- docs: align the envs/README.md variable catalog with the implementation (#801)

## Other Changes

- test: TLA+ PoC for Worker lifecycle, issue lock and preemption (#699) (#705)
- test: add TLC mutation witnesses and accept ADR-0022 (#727)
- refactor: move session-env settings merging into bare-mode.sh (bare_mode_add_env) (#731)
- test: replace Preemption.tla with the human-suspend Yield.tla (ADR-0023 Decision 6) (#747)
- test: no temp files left by Worker spawn, and add assert_not_match (#756)
- test: spawn temp files are created under TMPDIR (#758) (#761)
- chore(deps): dependency updates (#690, #691, #692, #697, #698)

## What's Changed
* fix: recognize waiting/blocked as blocked verdict (claude v2.1.214 schema drift) by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/682
* docs: ADR-0018 Amendment 1 — blocked verdict の waitingFor ベース分割 (#673) by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/683
* feat: stale-blocked verdict — waitingFor-based blocked split and consumer policies (ADR-0018 Amendment 1) by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/685
* fix: orchctl ls/ps の0件時メッセージを stderr へ移動(JSON Lines 汚染の解消) by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/687
* fix: scrub CEKERNEL_* from claude_bg_spawn env to stop cross-session IPC writes by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/689
* chore(deps): update actions/checkout digest to 3d3c42e by @renovate in https://github.com/clonable-eden/cekernel/pull/690
* chore(deps): update dependency bats-core/bats-core to v1.14.0 by @renovate in https://github.com/clonable-eden/cekernel/pull/691
* chore(deps): update dorny/paths-filter digest to ceb8a2b by @renovate in https://github.com/clonable-eden/cekernel/pull/692
* docs: update constraints ledger to claude v2.1.317 probe results (Subagent Nesting / --bg trust) by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/694
* feat: introduce GitHub Actions workflow lockfile (actions.lock) by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/696
* chore(deps): update dependency github/gh-actions-lock to v0.5.0 by @renovate in https://github.com/clonable-eden/cekernel/pull/697
* chore(deps): update dependency github/gh-actions-lock to v0.5.1 by @renovate in https://github.com/clonable-eden/cekernel/pull/698
* test: TLA+ PoC for Worker lifecycle, issue lock and preemption (#699) by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/705
* fix: spawn.sh --resume で issue lock を取得する (#700) by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/707
* fix: issue lock の取得を symlink で atomic にする (#701 1/2) by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/708
* fix: orchctl gc を symlink issue lock に対応させる (#701 2/2) by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/709
* fix: stop blocked sessions before recording TERMINATED (kill-then-record) (#703) by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/710
* fix: fresh spawn refuses to delete a preserved worktree holding work (#706) by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/711
* fix: keep a preemption victim that did not suspend in time (#704) by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/712
* fix: Orchestrator always runs watch.sh in the foreground (#702) by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/713
* docs: model and verify the #704 fix in the Preemption spec by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/714
* fix: keep the worktree of a Worker that ended after a timeout TERM (#715) by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/717
* fix: describe a checkpoint-less resume as interrupted resume (#716) by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/718
* fix: exclude interrupted resume from the Missing checkpoint postmortem pattern by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/720
* docs: add ADR-0022 TLC model checking in CI by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/722
* feat: run TLC model checking in CI (ADR-0022) by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/725
* test: add TLC mutation witnesses and accept ADR-0022 by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/727
* fix: deliver CLAUDE_CODE_DISABLE_BACKGROUND_TASKS to the Orchestrator via --settings by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/728
* fix: fail cekernel tests status on changes failure or cancelled runs by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/730
* refactor: move session-env settings merging into bare-mode.sh (bare_mode_add_env) by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/731
* docs: ADR-0023 retire automatic preemption; keep SUSPEND as a human-initiated yield by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/736
* docs: ADR-0023 を Accepted にする by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/738
* fix: orchctl gc が orchestrator.settings.json を消すようにする by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/743
* feat: orchctl resume で人が suspend した Worker を再開し、gc が再開用の record を残す by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/745
* feat: Orchestrator から自動 preemption を外し、SUSPEND を人による yield にする（ADR-0023） by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/746
* test: Preemption.tla を人の suspend を扱う Yield.tla に置き換え（ADR-0023 Decision 6） by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/747
* fix: spawn-orchestrator.sh の失敗時に残る metadata を片付け、gc で報告する by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/748
* fix: spawn-orchestrator.sh は以前の起動の metadata がある session dir を拒否する by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/751
* fix: claude --bg が失敗したときに claude の stderr を表示する by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/752
* fix: spawn 失敗時の扱いの細部（直らない原因では止まる / mktemp 失敗 / 一時ファイルの回帰テスト） by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/754
* test: Worker spawn でも一時ファイルが残らないことを固定し、assert_not_match を追加 by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/756
* feat: ADR 番号の重複を CI で検出する（ADR-0024） by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/757
* fix: ADR 番号 check の nit 対応（テストの実データ依存の解消、ADR-0024 の限界を事実として記述） by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/760
* test: spawn の一時ファイルが TMPDIR に作られていることを観測する（#758） by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/761
* docs: ADR-0025 Orchestrator は Monitor で watch.sh を回して Worker を待つ（#675） by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/762
* feat: watch.sh に --chunk・親の生存確認・signal 後始末を追加（#675, ADR-0025 item 5） by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/763
* feat: Orchestrator は Worker ごとに Monitor で watch.sh を回して待つ（#675, ADR-0025 Phase 1） by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/764
* fix: orchctl gc が logs/watch-N.stderr を回収する（#765） by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/767
* docs: ADR-0025 Amendment 1 — Phase 2 results, Accepted by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/771
* fix: wait-ci.sh が check 未登録を failed と誤判定しない by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/772
* fix: transcript-locator が subagent の Reviewer transcript を見つける by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/773
* fix: read the Reviewer verdict from a SubagentHandback report (#769) by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/774
* fix: Worker blocked の handler が未 push の作業を残す by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/780
* fix: Worker / Reviewer 定義の修正（merge commit のメッセージ規則、phase-transition の単独呼び出し、anchor 検証の gate 化） by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/781
* fix: orchctl gc の後も postmortem が Orchestrator の transcript を見つける by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/782
* feat: blocked の原因（保留中のコマンド）を記録し、エスカレーションコメントと再開手順に載せる by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/783
* feat: CI の test ジョブを bats --jobs で並列化する by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/787
* fix: blocked handler から何も確かめていない health-check.sh の手順を消す by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/789
* docs: CLAUDE.md の並列実行の説明を Test Isolation 節と揃える by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/790
* fix: blocked の原因のコマンド全文を issue コメントに載せない by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/791
* fix: blocked の原因の全文を worktree ではなく IPC に置き、gc で worktree のある間は残す by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/794
* docs: formal-verification.md の spec ↔ script 対応表を行番号ではなく目印で書く by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/796
* fix: session token のないセッションに残った blocked の原因と resume 記録を gc が報告する by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/798
* docs: spec/tla のコメントの行番号と formal-verification.md の古い記述を直す by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/799
* docs: envs/README.md の環境変数の一覧を実装と揃える (#800) by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/801
* fix: escalation コメントの絶対パスを cekernel の変数名と相対パスで書く by @clonable-eden in https://github.com/clonable-eden/cekernel/pull/803

**Full Changelog**: https://github.com/clonable-eden/cekernel/compare/cekernel-v2.2.0...cekernel-v2.3.0
