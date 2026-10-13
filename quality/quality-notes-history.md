# Archived quality experiment history

This is the complete earlier notebook, preserved for auditability. It includes
invalid startup runs, connectivity-affected batches and quota-blocked records.
Those measurements are not used in the current quality-notes.md conclusions.
Consult per-run eligibility in backbone-measurements.json before comparisons.
The implementation and raw debug snapshots remain unchanged.

---

# Emacs decision-agent quality experiments

## Metrics

Optimize independent task correctness first, then fallback rate and elapsed
time. A correct positive run requires both an agent pass and the independent
postcondition. A correct negative run requires an agent failure after the
requested action actually completes. We also count planner/chat calls and
decision calls. A fast false pass is a failure.

Target: all varied tasks correct (initially six, expanded to eleven), no false passes, at most 5% chat fallbacks,
and a median under 20 seconds including the initial Gemma plan. Confirm promising
changes with repeated runs; this is a local sample, not a reliability guarantee.

## Method

Each run starts a fresh Emacs daemon and generates a fresh plan; no plan cache
or scripted provider is used. The baseline planner is Gemma 4 26B A4B; the final
planner is Gemma 4 31B without thinking, with temperature zero. TypeSafe
`jev-latest` chooses actions. Confirmation runs use GNU Emacs 29.4. `quality/run.el` runs the actual YAML agent and checks independent
postconditions afterward. These checks are never shown to the models and never
drive their actions. Both agent traces and `llm-log` conversations are retained.
Credentials are staged outside the repository and are excluded from logs.
The runner uses `llm-models-add` to advertise Gemma's structured output support;
the current development model table again lacks the specific Gemma entry.

Tasks: visual wrapping without newlines; Ido buffer creation and two partial-name
switches; Org TODO transition preserving another task; Org subtree reordering
and demotion; checkbox statistics; and a deliberately false TODO assertion. The expanded set also covers Org tags
and deadlines, query-replace, two Fido completion workflows, and undo.

## Results

| Experiment / run label | Commit | Correct | Runs with chat fallback | Median seconds |
|---|---|---:|---:|---:|
| 0: baseline-real | `534b814` | 3/6 | 3/6 | 16.6 |
| 1: user-actions-only | `c4f8483` | 0/3 | 2/3 | 150.0 |
| 2: milestones-goals | `9b5e8a5` | 2/6 | 5/6 | 34.1 |
| 3: distinct-checks | `6d96b60` | 2/6 | 5/6 | 23.9 |
| 4: audited | `a7904e5` | 0/3 | 0/3 | 11.2 |
| 5: reasoning-real | `e678298` | 1/3 | 0/3 | 45.2 |
| 6: low-reasoning | `be0f8ee` | 1/6 | 2/6 | 45.2 |
| 7: gemma31 | `d002c8b` | 1/3 | 1/3 | 19.3 |
| 8: native-keys | `efcfa12` | 3/6 | 1/6 | 25.3 |
| 9: simple-schema | `770416f` | 2/6 | 4/6 | 28.5 |
| 10: stable-milestones | `770416f` | 2/6 | 0/6 | 15.6 |
| 11: literal-text | `37d0163` | 5/6 | 1/6 | 13.9 |
| 12: broader | `abd4b58` | 0/2 | 1/2 | 37.3 |
| 13: rich-help-thinking | `808b255` | 1/3 | 0/3 | 66.7 |
| 14: relevant-help | `3920d5f` | 4/8 | 1/8 | 12.8 |
| 15: typed-context-fixed | `47d854a` | 4/8 | 4/8 | 10.4 |
| 16: current-evidence | `f64ff50` | 6/8 | 3/8 | 12.0 |
| 17: behavior-audit | `c69cf72` | 2/3 | 2/3 | 14.8 |
| 18: literal-paste | `5b2cd29` | 4/4 | 1/4 | 10.3 |
| 19: visible-highlights | `eaafbdf` | 1/1 | 0/1 | 9.5 |
| 20: confirmation | `056d857` | 22/22 | 6/22 | 11.8 |
| 21: exclusive-checks | `ffd6cf1` | 20/22 | 0/22 | 12.2 |
| 22: settled-observations | `8ac08a6` | 22/22 | 3/22 | 16.8 |
| 23: latency-routing-fixed | `25747d6` | 6/6 | 0/6 | 17.4 |
| 24: transient-evidence | `8a737e1` | 6/6 | 0/6 | 16.2 |
| 25: final-confirmation | `8a737e1` | 22/22 | 0/22 | 16.6 |

Timeouts count as incorrect. For timeout records without API counters, fallback
presence is recovered from the retained chat-call trace. Experiment 7's Ido
oracle incorrectly rejected a truthy buffer value; experiment 8's checklist
oracle was sensitive to harmless indentation. Keep these original measurements
visible rather than silently relabeling them. Integration pilots `milestones`,
`reasoning`, `typed-context`, and `latency-routing` are invalid implementation/configuration runs,
excluded from the quality table and preserved in the log archive.

The commit column identifies the implementation experiment. Early runs sometimes
used a working draft. Where available, recorded source hashes and snapshots
identify the exact draft; the earliest runs have only the experiment commit.
[quality/measurements.json](quality/measurements.json) contains portable per-run
metrics and source hashes. Later confirmation runs also snapshot the harness and
YAML, and record the actual model and Emacs version.

## Experiment 0: current catalog agent

Hypothesis: the current unrestricted catalog can handle simple editing, but
intermediate assertions, repeated minibuffer inputs, and ambiguous verification
will expose problems in involved interactions. Establish the unchanged baseline
before modifying runtime behavior.

Result: only the three positive Org edits finished correctly, and all three
needed fallback chat. Visual wrapping was actually correct, but a duplicate
boolean judgment gave the no-newline assertion 0.64 after a Verify choice at
0.97 and led to failure. Ido skipped gamma creation and checked an intermediate
alpha selection after switching to beta. The negative test failed without
actually producing DONE. The Org TODO planner invented `C-u C-n` as a way to
return to the first heading, then toggled the wrong task. Subtree and checkbox
plans also stalled. Fallback repaired text but called Lisp repeatedly; TODO
took 69.7 seconds. Traces: `quality/runs/baseline-real/`.

## Experiment 1: user-action-only chat

Hypothesis: removing the Lisp escape hatch prevents fallback from bypassing
the interaction under test. It may reveal existing planning defects more
clearly; no improvement in decision-only completion is expected yet.

Removed the eval-elisp tool from chat entirely, including fallback. Explicit
programmatic setup must be supplied before the run through `:init-forms`.
Corrected the chat observation instructions: visible lines are display text,
not necessarily the full buffer, and embedded newlines distinguish hard breaks
from wrapping.

Result: the TODO run failed early; subtree and checkbox runs each timed out at
150 seconds after entering fallback chat. Removing Lisp is necessary to preserve
the tested interaction, but does not fix the flat catalog. The timeout runs were
counted as failures, not dropped. Traces: `quality/runs/user-actions-only/`.

## Experiment 2: ordered milestones and single verification

Hypothesis: local ordering removes skipped/repeated input, and milestone checks
avoid verifying a transient state too late. A single choice among Verify, Fail,
and unavailable evidence avoids the contradictory second boolean judgment.
Predict all six tasks correct without chat fallback, with median below 20s.

The planner generates stages with ordered user actions and local assertions.
The runtime offers the next operation, optional skip (only when explicitly
planned), or handoff. It then offers unverified assertions and their
contradictions. An unavailable observation hands off instead of counting as
false. Repeated commands remain distinct occurrences. Every prior action and
judgment remains in context, while old full frame snapshots stay in debug logs
rather than drowning out the current observation. Handoff includes this history.
No scenario-specific commands or state checks were added to runtime behavior.

The pilot exposed another modeling problem: putting operations and verification
in one array let Gemma use a Verify action as if it confirmed a minibuffer
prompt. The visual case omitted RET and handed off at 6.4s; chat eventually
recovered at 21.3s. Ido timed out in planning and its legacy path errored while
enumerating a completion keymap. These are retained pilot failures, not evidence
that the milestone design met the targets. Logs: `quality/runs/milestones/` and
`quality/runs/milestones-goals/`.

## Experiment 3: distinguish operations from assertions in the schema

Hypothesis: distinct `actions` (four executable kinds) and `checks` (assertion
strings) prevent the planner from substituting a check for a user operation.
The runtime still presents Verify/Fail/unavailable choices for checks. An
example demonstrates the complete command/input/RET protocol without adding
any scenario-specific behavior. Predict fewer invalid plans and fallbacks.

Result: still 2/6 correct. The planner now included confirmation keys, but
changed the visual test's no-newline requirement into exactly one newline;
fallback falsely passed it. The checkbox plan contained only buffer setup and
the runner falsely passed that incomplete task. Ido's planned repeated
switch-to-buffer occurrences were mistaken for repetition by the decision
model, which had not been shown the remaining sequence. Subtree fallback timed
out. TODO and the negative assertion completed through chat.
Traces: `quality/runs/distinct-checks/`.

## Experiment 4: native command reference and plan fidelity audit

Hypothesis: a native command enum and mode documentation remove invented command
names and improve operation effects. A pre-execution TypeSafe audit rejects
plans that weaken the original assertions or omit required steps; one bounded
Gemma revision remains part of initial planning. This should reduce false passes
and runtime chat fallback. The decision model also sees numbered, completed,
next, and pending operation occurrences so legitimate repeated commands are
unambiguous. Planner calls and fallback chat calls are counted separately.

Pilot result (visual, Ido, TODO): 0/3 correct, no runtime fallback. The audit
correctly rejected visual drafts containing a forbidden trailing newline.
The planner's revised Ido procedure looked complete, but the audit rejected it
at low confidence. TODO was accepted, but `org-beginning-of-line` was incorrectly
described as moving to the beginning of the buffer; the runner honestly failed
when the wrong task became DONE. Traces: `quality/runs/audited/`.

## Experiment 5: Gemma reasoning and structured-output routing

Hypothesis: the same Gemma model with reasoning explicitly enabled and an
OpenRouter route requiring supported request parameters will follow constraints
more consistently. Prefer throughput for these initial planning requests.
This is provider configuration, not a task-specific runtime workaround.
OpenRouter documents [configurable Gemma thinking and structured output](https://openrouter.ai/google/gemma-4-26b-a4b-it)
and [reasoning controls](https://openrouter.ai/docs/guides/best-practices/reasoning-tokens).
Inspect full decision probabilities to distinguish ambiguity from low confidence
in a selected category. No confidence thresholds were lowered.

Pilot result: visual passed without fallback at 44.3s, Ido was rejected by the
broad audit after two drafts at 75.5s, and TODO planning timed out at 45s.
The visual draft was faithful and used no trailing newline. Reasoning helps
correctness, but default thinking is too slow for the target. Traces:
`quality/runs/reasoning-real/`.

## Experiment 6: narrower audits, key routing, and low reasoning

Hypothesis: split the audit into assertion/input fidelity and coverage, reject
only a clear defect, and use execution plus a final verdict against the original
YAML to handle ambiguity. Numbered action occurrences distinguish legitimate
repeated commands. Planned key bindings become part of the observation, exposing
mode remapping such as Ido's C-x b without assuming every mode has a minor-mode
indicator. Use OpenRouter reasoning effort `low` to reduce the planning budget.
Predict a substantial improvement in both correctness and cold-run latency.

Gemma's current model metadata exposes an on/off reasoning setting without
supported effort levels or a token-budget control. The attempted `low` setting
still took about 41 seconds for a plan and hit the 45-second timeout on another.
The Ido check had key-routing evidence but the model did not confidently infer
its mode state. The next observation revision includes explicitly planned mode
variables in the existing active-mode list, including modes absent from Emacs's
`minor-mode-list`. This is generic instrumentation, not a special Ido path.

## Experiment 7: larger Gemma without reasoning

Hypothesis: Gemma 4 31B can produce accurate plans without the long thinking
phase of the 26B A4B variant. Keep supported-parameter/throughput routing and
the same generic runtime. Observe all planned mode commands through their native
mode variables, rather than assuming `minor-mode-list` covers global modes.
Record actual response provider and token usage in debug traces.

## Experiment 8: native keyboard schema and complete visible bounds

Hypothesis: bound-key enums prevent invented keyboard notation, and explicit
visible bounds let the verifier establish that it sees the whole accessible
buffer. Normalize independent oracle results to booleans: the Ido oracle
previously returned a buffer object and incorrectly recorded a successful run
as false. This affects the harness only, not the agent.

The first Ido draft emitted repeated optional C-x 2 actions while describing
C-x b; the native inventory did contain C-x b. The audit rejected that draft,
and the initial revision completed Ido without fallback at 47.4 seconds. The
visual procedure completed correctly but a low-confidence final verdict caused
three fallback calls (29.0 seconds). More schema constraints alone do not ensure
accurate planning or confident judgments. Traces: `quality/runs/native-keys/`.

## Experiment 9: simpler schema and final source judgments

Hypothesis: keep kind enums and native validation, but avoid large per-value
schema unions that produced degenerate Gemma output. Split final source judging
into action completion and assertions. Traces: `quality/runs/simple-schema/`.

The visual run's individual checks succeeded, but final judgments were only
0.37/0.44 and caused seven unnecessary chat calls. This duplicates the checks
rather than supplying new evidence. The next experiment follows the original
protocol: audit plan fidelity before execution and finish when every planned
assertion has passed. Keep the pre-execution audit and independent benchmark
oracles to catch missing requirements. No decision thresholds are reduced.

Experiment 8 also exposed two instrumentation issues. Bound-key reporting used
the server evaluation buffer instead of the selected window's buffer, so Org
bindings incorrectly appeared nil. Checklist correctness was judged by exact
indentation even though the requested assertions concern checkbox state and
statistics. Correct that oracle's indentation sensitivity; do not change the
agent to satisfy the measurement. Subtree manipulation really failed: point
ended after the last heading and the demotion command had no target. Give the
planner general guidance to anchor context-sensitive editing after structural
changes; do not assume commands preserve point or final newlines.

## Experiment 10: verification completion and stable planning

Hypothesis: return to the requested verify-all completion rule, retain the
pre-execution fidelity audit, and set planner temperature to zero. Avoid a
second whole-test judgment that merely repeats supported milestone checks.
Correct key-routing observations and teach the planner to anchor after
structural edits. Keep every actual command and verification in the trace.

Experiment 10 result: 2/6 correct, no chat fallbacks, median 15.6 seconds.
Visual and Ido succeeded. TODO input added an unrequested blank line; checklist
input indented the heading, making it a list item and producing [0/0]. Two plans
used malformed M- < notation and were rejected. The observations and execution
protocol work better, but initial planning is still the dominant quality risk.

## Experiment 11: explicit literal-text specifications and bounded repair

Hypothesis: state column-zero and exactly-one-newline requirements in the Org
scenarios, distinguish presentation indentation from literal input generally,
and allow one initial revision for invalid JSON or native key validation errors,
as already allowed for audit defects. This should eliminate syntax errors
without introducing runtime chat or task-specific execution logic. Teach the
planner the existing visible-bounds/newline evidence so it does not add
unnecessary inspection actions. Target all six correct with no runtime fallback.

## Experiment 12: broader interactive tasks and timing breakdown

Hypothesis: the same protocol handles Org tags/deadlines and query-replace's
multiple prompts and interactive confirmation without runtime chat. Add two
scenarios and independent postconditions, rather than adding task-specific agent
logic. Record planning and decision API time separately so provider latency is
not confused with time spent operating Emacs. Permit all native interactive
commands, including commands reachable through M-x without key bindings.

Experiment 11 result: 5/6 correct, one chat fallback, median 13.9 seconds.
All five positive tasks succeeded, including subtree movement and demotion.
Subtree planning needed an initial repair and took 64 seconds; retain this tail
latency in the measurements. The negative task planned an unnecessary DONE
minibuffer reply after org-todo; the missing prompt triggered fallback, whose
chat verdict incorrectly changed the assertion. Traces: `quality/runs/literal-text/`.

## Experiment 13: richer native help and Gemma 31B thinking

Hypothesis: the first line of a command docstring is insufficient for predicting
prompt behavior. Include bounded native command documentation (up to 1000
characters) and test Gemma 31B thinking on the negative and metadata workflows.
Org's own org-todo help describes its ordinary non-prompting state cycle. This
is generic help retrieval, not an Org-specific execution rule. Compare latency
and fallback behavior before committing to thinking for all plans.

Experiment 12 result: neither broader task succeeded. Tags were entered with a
space separator; completion rang the bell and fallback looped. Query-replace
correctly reached its single-key question, but the planned assertion incorrectly
required an active minibuffer. The current-message observation was nil in the
daemon even though query-replace had emitted an echo prompt. Traces:
`quality/runs/broader/`.

## Experiment 14: relevant native help and single-key prompt observations

Hypothesis: retrieve full help for commands ranked by overlap with the scenario,
keeping the complete concise key reference but avoiding 22K-token documentation
dumps. Include bounded referenced help, which explains input formats that an
interactive command's short description omits. Observe read-event's user-facing
prompt while it waits, preserving the last emitted echo message when
current-message is nil in a daemon. Expose this as input-request; do not confuse
it with a minibuffer or invent a command-specific state reader. Keep ordinary
Gemma planning without thinking for latency. Target all eight workflows correct
and no runtime fallback.

## Experiment 15: explicit response contexts and optional positioning

Hypothesis: type every action's context (buffer, minibuffer, key-prompt), make
prompt responses conditional, and permit optional positioning to be skipped
only when point is already at its named destination. Add logical line/column
and visible text at point to observations. The current rigid sequence can
execute a nonexistent fast-selection reply or an extra navigation key;
explicit contexts prevent replies from turning into buffer edits, while
state-based positioning handles already reached destinations. Required edits
and explicitly requested key actions remain mandatory. This restores useful
feedback without adding command-specific correction rules.

Experiment 15 integration pilot was invalid: the new visible-line-at-point
field called a nonexistent helper. Use the existing display-aware window range
renderer instead and rerun; do not count the pilot as agent-quality evidence.
Also prevent unrequested highlight/decoration assertions and invented exact
prompt wording generally. Describe prompt purpose and context unless the YAML
explicitly requires exact text. Remind the planner to use native input formats
and delimiters rather than assume completion readers accept space-separated
values.

## Experiment 16: complete mode observations and current-state recency

Hypothesis: include named modes from the specification and M-x inputs, not only
command actions. The prior Ido run enabled the mode through M-x but its global
mode indicator was missing, causing a needless handoff. Put past history before
the current milestone and frame, preserving the entire history while making
current evidence the last information seen. A repeated goto-line at a new
milestone was appropriate but low-confidence; current-state recency should
reduce confusion with an earlier occurrence without lowering thresholds.

## Experiment 17: native behavior audit and unambiguous conditional skips

Hypothesis: audit proposed input formats and command effects against the native
help before execution, in addition to requirement coverage and fidelity. The
planner repeatedly proposed space-separated tags despite colon-delimited native
examples. A behavior audit can request an initial correction without runtime
chat. When an explicitly conditional response's typed input context is absent,
offer only Skip: there is no unavailable-evidence question to decide, and the
subsequent assertion still checks the effect. Preserve all such skips in the
history. This follows the declared condition without lowering confidence.

## Experiment 18: literal minibuffer paste and correct reader routing

Hypothesis: minibuffer-input must enter literal text, rather than dispatch each
character as a key binding. A space currently invokes completion and rings the
bell. Use native C-y with a temporary kill ring and clipboard integration disabled
for this operation; this is the user's paste operation. Preserve buffer keyboard
typing so auto-fill and editing behavior remain exercised. Org's interactive tag
reader sanitizes the pasted space-separated text into colon-delimited tags, so
the proposed text itself was usable; the controller's entry method was wrong.

When a command is waiting in read-event, omit ordinary command-map key bindings:
query-replace interprets ! itself, while the old observation misleadingly showed
self-insert-command. Describe this input routing generally. Also remind fallback
chat to judge the original assertion even when failure is predicted.

Experiment 18 result: Ido, negative TODO, and Org tags/deadline all completed
correctly without fallback (13.8s, 10.3s, 10.2s). Query-replace completed through
one chat verdict (10.3s): its plan added an unrequested highlight check, but the
frame did not report visible highlighting. Traces: `quality/runs/literal-paste/`.

## Experiment 19: visible highlights and faithful window cursor observations

Hypothesis: expose visible overlay face ranges and text, so transient match
highlighting can be judged from actual frame evidence. Do not add a query-replace
state reader. Also mark display transformations/folding explicitly, avoiding the
incorrect inference that a complete visible viewport always proves raw buffer
characters. Compute cursor evidence at each window's own point and clip current
line text to the viewport. Target query-replace without chat and preserve other
workflows.

Experiment 19 result: query-replace completed correctly without chat fallback at
9.5 seconds, including both minibuffer replies, the visible first-match check,
and ! at the single-key prompt. Traces: `quality/runs/visible-highlights/`.

## Experiment 20: Fido, undo, and repeated confirmation

Hypothesis: the same implementation handles existing Fido completion/narrowing,
TAB completion, and undo. Replace the Fido scenarios' runtime evaluation
instructions with ordinary user operations; no agent-specific behavior is added.
Run all eleven cases repeatedly with fresh initial planning and fresh Emacs.
Snapshot the harness and YAML as well as the library, and record the source hash,
model, thinking setting, and Emacs version for reproducibility.

## Experiment 21: mutually exclusive verification choices and minibuffer display

Hypothesis: check one assertion at a time. Previously multiple simultaneously
true Verify choices split probability mass, making selection confidence low
although none of the assertions was doubtful. In the repeated run, Passport
checked and Tickets unchecked received 0.43/0.44, causing a needless handoff.
One Verify/Fail/unavailable question per assertion removes this ambiguity without
lowering thresholds or changing assertions.

Render the minibuffer's visible display, including inline completion overlays.
Fido candidates were visible to a user but missing from prompt/input-only
observations. Encode display-transformed as an explicit boolean rather than null.
Ask the planner to retain original assertion wording and avoid unrequested
arithmetic checks. The confirmation run so far is correct on every completed
case, but its fallback rate is above target; these changes address the observed
causes, not the numerical threshold.

Experiment 20 result: 22/22 correct, 6/22 chat fallbacks, median 11.8 seconds.
All eleven workflows were independently checked twice. The remaining fallbacks
came from the visual plan's additional ambiguous assertion, competing true
checkbox assertions, and missing visible Fido completion candidates. No false
pass was counted as correct. Traces: `quality/runs/confirmation/`.

Experiment 21 result: 20/22 correct, no chat fallbacks, median 11.9 seconds.
All first-round cases passed. Second-round Fido observed the completion delay
before candidates were rendered; anonymous timed read-event polling was
incorrectly labeled as a key question with a stale mode-enabled message. Undo
reached the empty-buffer goal but omitted the requested text-mode setup; its
agent pass was correctly rejected by the independent oracle. Preserve both
failures. Traces: `quality/runs/exclusive-checks/`.

## Experiment 22: UI settling and explicit setup-symbol coverage

Hypothesis: anonymous timed read-event calls are input polling/display work,
not user-facing confirmation prompts. Mark their pending delay separately and
allow at most 0.5 seconds of settling before the decision snapshot. This addresses
asynchronous display readiness without a Fido-specific branch. Reject an initial
plan if a mode explicitly named in setup appears in neither its operations nor
its checks; request the existing bounded initial revision. Do not automatically
execute omitted setup behind the model's back. Target all eleven cases correct
in two fresh repetitions, no false passes, and near-zero chat fallback.

Experiment 22 result: 22/22 correct, 3/22 runs with fallback, median 16.8
seconds. Both repetitions passed independent checks. Remaining Fido fallbacks
exposed reversed setup ordering and checks performed after a transient prompt
closed. Traces: `quality/runs/settled-observations/`.

## Experiment 23: planning provider latency routing

Hypothesis: short structured plans are sensitive to time to first token.
Compare OpenRouter latency routing with throughput routing on six mixed tasks
(visual, Ido, subtree, metadata, query-replace, Fido TAB) using the same agent and
Gemma 31B. Record routing in measurements; do not change the decision protocol.
OpenRouter documents both options in its
[provider routing guide](https://openrouter.ai/docs/guides/routing/provider-selection).
Predict lower planning time without sacrificing correctness. One run per task
is a routing pilot, not a controlled estimate of a universal speed advantage.

The first `latency-routing` launch was an invalid configuration pilot: the CLI
label recorded latency but a failed harness edit left the actual request at
throughput. Preserve it separately and rerun as `latency-routing-fixed`; do not
use the mislabeled pilot to estimate latency routing.

Experiment 23 result: 6/6 correct, no fallback, median 17.4 seconds with latency
routing. This pilot does not establish a speed advantage over throughput;
provider variability and fresh planner outputs confound the comparison. Retain
throughput as the default. Traces: `quality/runs/latency-routing-fixed/`.

## Experiment 24: explicit ordering and retained transient UI evidence

Hypothesis: audit explicit then/before/after dependencies before executing.
One Fido draft enabled completion before creating the buffers, reversing the
setup's explicit order and changing the buffer-creation interaction. Preserve
these dependencies generally; do not hard-code a Fido setup path.

Retain compact observed minibuffer and key-prompt transitions in the action
history. Another Fido draft checked TAB completion only after RET had closed the
minibuffer. The agent had seen the completed input but discarded that evidence.
Verified intermediate facts may be supported by their recorded observation,
without pretending that an old prompt is the current frame. Full frame snapshots
still remain in debug logs. Target both Fido workflows without fallback while
preserving the prior accuracy.


Experiment 24 result: 6/6 correct, no fallback, median 16.2 seconds. Each Fido
workflow and undo ran twice from fresh Emacs and a fresh plan. The transient
observations let checks refer to completed minibuffer input after RET. The
ordering audit and planner instructions preserve the explicit setup dependency.
Traces: `quality/runs/transient-evidence/`.

## Experiment 25: final repeated confirmation

Freeze the agent and run all eleven workflows twice. Keep all failures and
fallbacks in the measurement denominator. Require independent correctness on
both repetitions, at most 5% runtime chat fallback, and median below 20 seconds.
This is a confirmation of the combined approach, not an isolated causal estimate
for any one change.

Experiment 25 result: **22/22 correct, 0/22 runtime chat fallbacks, median
16.6 seconds**, range 9.3–29.9 seconds. All eleven tasks passed independent
checks on both repetitions, including the deliberately false assertion. No
agent false pass was accepted. The initial planning model remained Gemma 31B
without thinking; the decision model remained jev-latest. Traces and complete
provider conversations: `quality/runs/final-confirmation/`.

Median initial planning (including bounded revisions): 12.5 seconds. Median
aggregate decision API time (including the initial audit): 3.9 seconds.
These medians are computed separately and need not sum to the total median.
The first six baseline workflows alone had a final median of 14.5 seconds.
Baseline was 3/6 correct and 3/6 runs needed fallback, with median 16.6 seconds.
The main gain is correctness and avoiding chat recovery while extending coverage;
this is not a clean isolated speed comparison between identical systems.

| Workflow | Correct / runs | Median seconds | Median planning | Median decision API |
|---|---:|---:|---:|---:|
| Visual wrapping | 2/2 | 11.2 | 8.2 | 2.2 |
| Ido switching | 2/2 | 21.0 | 14.0 | 5.0 |
| Org TODO | 2/2 | 13.9 | 8.8 | 3.5 |
| Org subtree movement | 2/2 | 15.1 | 9.3 | 3.8 |
| Org checkboxes | 2/2 | 18.2 | 11.0 | 5.0 |
| Negative TODO assertion | 2/2 | 13.3 | 9.3 | 2.8 |
| Org tags/deadline | 2/2 | 12.7 | 7.1 | 3.8 |
| Query replace | 2/2 | 20.5 | 14.9 | 4.0 |
| Fido partial selection | 2/2 | 24.8 | 17.5 | 5.3 |
| Fido TAB completion | 2/2 | 28.8 | 21.0 | 5.2 |
| Undo | 2/2 | 16.2 | 13.1 | 2.3 |

## Lessons

- A finite action list still needs a procedure. Preserve repeated operations,
  explicit ordering, input context, and intermediate assertions. Deduplicating
  repeated commands or judging every assertion only at the final state loses
  the requested interaction.
- Native help is useful planning evidence. Retrieve relevant command docs with
  a bounded budget rather than asking the model to invent keys or infer prompt
  formats. A simple action-kind enum plus native validation behaved better than
  a very large key/command enum or deeply nested schema.
- Missing observations caused avoidable handoffs and premature failures.
  Completion candidates, highlighted matches, active global modes, cursor lines,
  and real single-key prompts are user-visible evidence. Timed anonymous input
  polling is display work, not a question requiring a reply.
- Keep observed intermediate evidence. A closed minibuffer does not invalidate
  its previously observed completed input. Identify historical observations
  clearly and put the current milestone and current frame last in the context.
- Selection confidence is not the same as assertion truth. Several true Verify
  options divided probability mass. Checking one assertion at a time resolved
  that problem without lowering the confidence threshold.
- Literal text and key commands need separate execution paths. In a completion
  minibuffer, keyboard-macro spaces can invoke completion. Native yank preserves
  the planned string while still using an ordinary user operation. Buffer typing
  continues to exercise normal editing and auto-fill behavior.
- An agent pass is insufficient evidence of fidelity. Independent checks caught
  an undo run that omitted text-mode, a negative test that failed before the
  requested edit, and some incorrect final states. The checks never steer the
  agent; they measure it afterward.
- Thinking was not a useful default here. Some Gemma thinking runs consumed the
  response budget without producing a plan. Gemma 31B without thinking was more
  useful in this sample, with bounded initial repair for defective plans.
- Runtime Elisp is no longer available, including in fallback chat. Required
  programmatic setup belongs in registration init-forms. The controller uses
  Elisp internally to observe and schedule normal user operations; it does not
  expose arbitrary evaluation to the agent.

## Limits

These are local experiments on Emacs 29.4 with one planner and decision model.
The model, observation format, controller, and some scenario wording changed
between baseline and confirmation; the measured improvement belongs to their
combination. Two repetitions per case are evidence of progress, not a general
reliability guarantee. Final-state independent oracles do not independently
prove every intermediate UI assertion; retained traces supply those observations
and the model still judges them. Hidden or transformed content can remain
unavailable. Other YAML scenarios and other Emacs versions remain unmeasured.

Compilation and focused regression checks are separate from these real-provider
runs. Lint retains one deprecated-cl warning: the development llm dependency's
chat tool dispatcher uses legacy incf, so fallback loads its compatibility
package when needed. The sibling llm source was left untouched.

Final verification: 66/66 focused ERT tests passed; byte compilation was clean;
doc and regexp lint were clean, with the compatibility warning described above.
The artifact scan found no credential values in saved conversations or metrics.


# Free decision-agent experiments

## Metrics and preserved baseline

The ordered solution remains on `experiment/decision-quality` at `43ae4da`.
Its frozen real-provider confirmation measured 22/22 correct, zero runtime
chat fallback, median 16.6 seconds. Keep correctness and original assertions
first. Compare runtime catalog extensions separately from chat tool fallback;
measure decision count and elapsed time as well. Preserve all runs and logs.

## F1: free operations toward fixed goals

Hypothesis: treating milestone operations as suggestions and offering native
active UI bindings enables recovery and exploration without handing execution
to chat. Existing milestones preserve test ordering and assertion coverage.
The model can choose any applicable action, repeat navigation, inspect help,
and verify when evidence is ready. Text inputs from the initial plan remain
available. Missing choices can trigger at most two schema-constrained catalog
requests to Gemma; these requests have no tools and cannot change assertions.
Native catalogs refresh as the UI changes. Repeating the identical operation
in the identical observed state twice removes that stagnant choice.

Prediction: retain the eleven-workflow correctness with few extensions; broad
catalogs and an explicit verification selection may increase decision time.
Begin with a mixed visual/Ido/Org pilot before a repeated full comparison.

F1 pilot result: 2/3 correct, no tool fallback; one runtime catalog request.
Visual and Org checkbox tasks passed without expansion. Ido's current alpha
input competed with literal names from all future milestones and selected it
with confidence 0.32. The expansion then proposed M-n, a valid minibuffer
binding rejected by a validator that used a deduplicated catalog rather than
actual binding lookup. Preserve this failure in `quality/runs/free-pilot/`.

## F2: goal-local inputs and actual binding validation

Hypothesis: keep the current goal's suggested inputs plus requested additions,
while retaining freely chosen native UI operations. Future milestone literals
are irrelevant alternatives that unnecessarily divide selection probability.
Validate expanded key actions with key-binding in the actual test UI, rejecting
unbound and evaluation commands. This should fix the Ido failure without lowering
confidence or restricting native exploration. Run all eleven tasks.

F2 result: 10/11 correct, zero tool fallback, three catalog requests across two
runs. Query-replace repeatedly answered the wrong prompt while staying in an
already satisfied prompt-opening goal. Goal inspection competed with many
native actions and triggered unnecessary expansion; later catalog suggestions
kept that obsolete goal alive. Traces: `quality/runs/free-goal-local/`.

## F3: independently judge goal readiness, then choose free actions

Hypothesis: ask separate verdict and action questions in one decision API call.
A ready assertion advances immediately, without competing with a large action
catalog. Unmet goals still permit native exploration. Preserve the actual
required operations before asserting a result. Permit the initial plan to omit
literal values that only become known when the UI opens, rather than inventing
them. Add two real-provider exploration scenarios: a new interactive panel
requiring a fresh runtime token, and Buffer Menu selection of a dynamically
named buffer. Their fixtures are initialized before execution; the agent only
uses ordinary UI actions, and independent oracles never drive it.

F3 pilot result: 0/3 correct. Goal readiness progressed through query-replace
prompts, but free selection skipped the explicitly requested beginning-of-buffer
operation. Runtime expansions then included invented commands, causing entire
catalogs to be rejected. The unknown-token planner emitted an empty literal
placeholder, which correctly failed validation before execution. Preserve these
runs in `quality/runs/free-readiness-pilot/`.

## F4: declared unknown inputs and native proposal filtering

Hypothesis: give the planner a non-executable request-input declaration for
values only discoverable at runtime. Preserve their purpose and context without
allowing placeholder typing. Give catalog expansion actual UI command names and
help; validate each proposal and retain valid alternatives while logging rejected
ones. Preserve fixed assertions regardless of proposal errors. Remind free
selection that explicit setup and positioning prerequisites precede commands.
Strengthen the exploration oracles to require genuine token acceptance and a
native Buffer Menu selection, rather than only the final displayed text/buffer.

F4 result: query-replace reached the correct final text, but failed its invented
intermediate highlight assertion after the highlight disappeared. Runtime token
and menu cases did not reach the agent: a fixture incorrectly required buff-menu,
which does not provide that feature on Emacs 29.4. These two startup failures
are implementation pilots, not evidence about the model. Preserve them separately.

## F5: goal-oriented planning and retained visible evidence

Hypothesis: free execution needs goal-oriented planning guidance rather than an
ordered-script prompt with a small override. Keep broad goals tied to original
assertions; retain intermediate goals only when explicitly requested. Do not
invent a highlight check where the test only requests successful replacement.
Retain compact visible observations (including highlights and buffer text) so
later intermediate judgments can use evidence actually seen. Correct the fixture
load and repeat the exploration pilot, then the broader suite if promising.

F5 findings: query-replace passed with broad outcome goals. The panel still
received a descriptive placeholder literal rather than the actual visible
runtime token; decisions repeatedly tried to correct that text instead of
requesting new input. Buffer Menu used native C-n/RET to select the generated
buffer, but the new oracle/advice read the evaluator's current buffer rather
than the selected window's buffer, incorrectly rejecting the achieved result.
Preserve the original measurements and note the oracle defect explicitly.

## F6: exact literal semantics and selected-window oracles

Hypothesis: quote input values and explicitly describe typing as EXACT literal
execution. Action descriptions cannot stand for runtime substitution. If the
visible required value is absent from the input choices, request catalog
expansion. Detect repeated stagnant actions using compact visible state rather
than incidental messages. Correct the new oracles to inspect the selected window,
and retain explicit per-test planner providers during runtime catalog requests.
No change to the confidence threshold or to the original test assertions.

F6 findings: the unknown token was successfully requested from chat as a new
literal choice and executed by TypeSafe, with no chat tool fallback. Native
Buffer Menu navigation sometimes selected the wrong row and treated the unmet
target goal as terminal failure. That is a recovery opportunity, not proof that
the intended selection happened. Preserve all pilot measurements.

## F7: distinguish unfinished navigation from completed-result failure

Hypothesis: explicitly compare visible cursor text to the requested row, heading,
or selection before activating/editing. Wrong navigation targets remain unfinished
operations and permit recovery; genuine false assertions after correct requested
operations must still fail. Add native list-buffers to the general buffer/window
binding catalog so the model can reopen a list after an incorrect selection.
Compare negative assertion behavior and both unfamiliar UI workflows twice.

## F8: visible minibuffer cursor and non-destructive input correction

Hypothesis: exposing the minibuffer's input-relative cursor position makes C-a
and C-k correction observable. Literal input inserts at point; C-g aborts the
whole command and can invalidate values learned from the UI. Add those general
semantics to decision and extension guidance and put the current frame last in
extension context. This targets the recorded token failure where chat proposed
C-g as input clearing, then copied a value that was invalidated by reopening the
panel. Confirm all thirteen workflows twice with fresh plans and Emacs.

F7 result: 5/6 correct. Both token runs used one expansion and both negative
assertions failed correctly after the requested edit. One Buffer Menu draft
used Enter instead of RET and exhausted initial repair. The full F8 confirmation
then exposed omitted setup actions and premature future-goal actions, as well
as unnecessary intermediate route checks despite broad-goal guidance.

## F9: explicit operation evidence and current-goal prerequisites

Hypothesis: distinguish goal truth from completion of the requested operations.
Supply a concise actual-execution ledger alongside observations. Ask a separate
requirements boolean in the same decision call; allow Verify/Fail only after
current-goal prerequisites have completed, never requiring future goals first.
Keep freedom to use equivalent routes. Reinforce outcome-based planning and native
navigation spelling, canonicalize physically equivalent key notation (C-m/RET),
and count/time runtime expansions separately from initial planning.

F8 full result: 13/26 correct, six catalog requests, median 11.8 seconds.
Fast failed runs make that median uninformative as a speed win. Free planning
and unconstrained selection skipped prerequisites and generated unnecessary
intermediate checks. This version is substantially less reliable than the
preserved ordered baseline.

F9 findings: the requirements question caught missing Ido buffer creation, but
free action selection still enabled Ido before creating the remaining buffers.
An arbitrary 0.8 boolean gate also vetoed a correct Org result at probability
0.78 while its assertion verdict strongly preferred Verify. This introduced a
stricter second threshold without resolving the route-selection issue.

## F10: advisory next operation with unrestricted alternatives

Hypothesis: preserve a suggested default route while leaving all native and
proposed alternatives available. Track suggestion occurrences, not just repeated
command counts; show the next suggestion as guidance. Native key equivalents
can satisfy command suggestions. This should prevent premature mode activation
while retaining exploration and runtime expansion. Interpret the requirements
boolean by its preferred truth value (>0.5), alongside the existing 0.35 verdict
selection confidence, rather than adding an arbitrary high duplicate gate.
Canonicalize physically equivalent key notation and ordinary names such as
Enter/Return to RET, avoiding needless plan rejection over spelling.

F10 finding: advisory progress did not fix Ido by itself. The catalog deduplicated
identical switch-to-buffer commands but kept the description "Create alpha".
After alpha was created, the same operation still merely opened a prompt for
beta, yet its misleading label made the model treat it as completed alpha work
and enable Ido early. This is a mismatch between an action's purpose in the draft
and what execution actually does, not missing Emacs knowledge.

## F11: describe actual operation effects, not implied arguments

Hypothesis: command labels must state that they execute an interactive command
without arguments; names and replies are separate choices. Key labels report
actual current bindings, rather than implying a particular prompt or target.
Preserve purposes in the suggested route/context, not as hidden command effects.
Suppress native key aliases of already suggested commands to avoid dividing
probability across identical operations; explicit requested keys remain available.
This should permit repeated prompt-opening commands and improve route tracking
without restricting independent actions or catalog expansion.

F11 result: 4/6 correct, five catalog requests, median 11.7 seconds. Ido and Org
TODO improved with accurate command labels. Subtree recovery and Buffer Menu
still failed. Investigation found native catalog enumeration and expansion key
validation were running in the evaluator's current buffer, not the selected UI
buffer: the advertised "current UI" alternatives were often only global bindings.

## F12: correct native binding context and untruncated serialization

Hypothesis: enumerate and validate key bindings in the actual selected buffer,
including the active minibuffer. This exposes the advertised Org, Buffer Menu,
and prompt recovery actions. Ensure all intended core buffer/help bindings are
actually present (earlier edits missed escaped source text). Bind print-length
and print-level to nil when serializing controller results: ambient UI print
limits produced an ellipsis symbol and a listp error during one token recovery.
These are controller correctness fixes, not task-specific model instructions.

F12 result: 3/6 correct. The native context fix is verified by real Emacs unit
probes, but the exploration setup described both unrelated pre-existing objects
in a shared setup block. The planner turned those facts into additional work,
spending both catalog requests discovering a buffer before the panel's token
was available. It also treated startup facts as runtime prerequisites. One Org
draft mislabeled M-< as a command and exhausted initial repair.

## F13: supplied preconditions versus requested runtime work

Hypothesis: make exploration setup accurately state that fixture objects are
already supplied and require no setup visits; keep per-test object details in
the relevant workflow. Planning and prerequisite checks must distinguish facts
from imperative requested actions. Convert a key mislabeled as a command only
when it resolves to a real safe native binding, preserving its actual semantics.
Reject unknown or evaluation strings. This corrects scenario/setup ambiguity
rather than bypassing the LLM path or reading hidden runtime values.

F13 result: 1/3 correct. The panel reached its outcome with one runtime catalog
request. Buffer Menu again selected the correct target through native commands,
but a separate requirements boolean vetoed its earlier completed menu milestone;
subsequent selection made that obsolete current-buffer assertion false. Similar
conflicts drove repeated Org editing. A second semantic gate recreated the
contradictory-judgment problem already observed in the ordered experiments.

## F14: one scoped verdict with execution evidence

Hypothesis: use one categorical verdict incorporating actual execution evidence,
current-goal prerequisites, and provided startup facts. Do not add a separate
boolean gate that can disagree and drive work past an already satisfied milestone.
Keep the actual-operation ledger, advisory route, native alternatives, canonical
labels, and runtime catalog expansion. Repeat the three failing/novel workflows;
if promising, confirm the original eleven and both exploration cases twice.

F14 result: 2/3 correct. Both unfamiliar UI workflows passed, each with one
catalog request and no chat tool execution. Subtree editing demoted the wrong
heading after a compound goal changed editing targets. Route guidance also
could not advance past an already satisfied positioning suggestion.

## F15: focused editing goals and explicitly skippable guidance

Hypothesis: a goal should focus on one editing target and meaningful change,
while navigation/prompts remain flexible. Split goals when targets change,
without returning to a fixed keystroke script. Allow TypeSafe to skip a route
suggestion whose purpose is already fulfilled or whose reply UI is absent;
this only advances guidance, leaving all operations available. Buffer-context
key labels retain suggested purpose but explicitly act at the current cursor,
so the label cannot imply automatic targeting of a named item.


F15 focused result: **3/3 correct**, three catalog requests total, median
10.7 seconds. Both unfamiliar UI tasks and subtree editing passed. This is a
small targeted sample, not evidence of general reliability. The frozen full
confirmation uses the same implementation (`570ace5`, source hash recorded in
its measurements), thirteen workflows twice, and fresh Emacs processes.

## Free experiment results

Correctness means agreement with independent postconditions, including the
expected negative TODO assertion. Null correctness is counted as incorrect.
Catalog requests are planning-only chat calls; execution remains with TypeSafe.
Medians below include failures and cannot establish a speed improvement when
accuracy differs. Raw logs are retained in `quality/runs/<label>/`.

| Experiment / run label | Commit | Correct | Catalog requests | Median seconds |
|---|---|---:|---:|---:|
| Ordered preserved confirmation | `43ae4da` | 22/22 | 0 | 16.6 |
| F1: free-pilot | `255c7ad` | 2/3 | 1 | 11.3 |
| F2: free-goal-local | `e464804` | 10/11 | 3 | 10.7 |
| F3: free-readiness-pilot | `2d40661` | 0/3 | 2 | 10.8 |
| F4: free-runtime-input | `8bfa1b3` | 0/3 | 1 | 30.3 |
| F5: free-goals-pilot | `cebec5b` | 2/6 | 1 | 13.3 |
| F6: free-literal-pilot | `9b7fefd` | 4/6 | 4 | 11.5 |
| F7: free-recovery-pilot | `7e3b3ef` | 5/6 | 2 | 8.0 |
| F8: free-confirmation | `b57a59b` | 13/26 | 6 | 11.8 |
| F9: free-evidence-pilot | `2f5c454` | 4/7 | 9 | 16.0 |
| F10: free-guided-pilot | `2e293ac` | 2/6 | 5 | 14.2 |
| F11: free-semantics-pilot | `c727d10` | 4/6 | 6 | 11.7 |
| F12: free-native-context | `5d68937` | 3/6 | 4 | 10.7 |
| F13: free-preconditions-pilot | `a4307a3` | 1/3 | 5 | 11.8 |
| F14: free-single-verdict | `da8d4b1` | 2/3 | 2 | 9.3 |
| F15: free-focused-goals | `570ace5` | 3/3 | 3 | 10.7 |
| Frozen free-final-confirmation | `570ace5` | 23/26 | 4 | 9.4 |

The table is generated from saved records and takes precedence over rough
intermediate prose estimates: F2 median is 10.7 seconds and F11 used six
catalog requests. F4 includes two invalid fixture startup runs (the incorrect
`require` for `buff-menu`); F5 includes invalid current-buffer oracles. Those
raw measurements remain unchanged and are unsuitable for model comparisons.
Before F9, `planner_calls` includes catalog extensions; from F9 onward the
harness records initial planning and extensions separately. Total `chat_calls`
and `extension_calls` remain explicit. Portable records are in
`quality/free-measurements.json`; conversations remain in ignored raw logs.

## Lessons from free execution

- A bounded native action catalog plus runtime literal generation is feasible.
  A token generated only after opening a panel can be read from the visible UI,
  proposed by tool-free chat, and entered by TypeSafe. Buffer Menu selection
  can use its actual mode bindings and displayed rows without evaluating Lisp.
- Choice labels must describe actual execution. A command description such as
  "Create Alpha" cannot imply arguments to `switch-to-buffer`; literal input
  labels cannot imply substitution of a visible runtime value. Keys act at the
  current cursor, not at the item named in a suggested purpose.
- Larger catalogs alone do not produce reliable exploration. The decision
  model still needs appropriate goals, cursor evidence, and a way to stop when
  assertions are satisfied. It sometimes chooses a destructive or wrong-target
  action despite available navigation choices and explicit general guidance.
- Initial goals remain a constraint. Focused targets improve some interactions,
  but missing requirements or obsolete milestones can still misdirect work.
  This experiment does not dynamically revise goals or assertions.
- One scoped verdict is preferable to competing readiness gates. Additional
  probabilistic prerequisites sometimes vetoed correct completed work and drove
  the agent past its goal. Advisory progress helps, but is not proof of execution.
- Native bindings must come from the selected UI buffer, including minibuffers,
  rather than the evaluator's incidental current buffer. Controller result
  serialization must also ignore ambient print limits. Both are general fixes.
- Zero tool fallback is enforced in this loop: it fails when budgets or choices
  are exhausted. It is therefore not an independent quality achievement.
  Catalog requests, correctness, false passes, and runtime must be reported
  separately. All debugging conversations and failed experiments are retained.


## Frozen free confirmation and recommendation

`quality/runs/free-final-confirmation/` ran all thirteen workflows twice:
**23/26 correct**, **zero false passes**, four catalog requests, and zero chat
execution fallbacks. The original eleven workflows were **19/22 correct**,
median **9.4 seconds**, with no catalog requests. The new exploration workflows
were **4/4 correct**, median **8.2 seconds**, each requiring one catalog request.
All four requested extensions completed the unknown runtime input or native
selection task without Elisp execution. The overall median was 9.4 seconds.

Failures were one checkbox run that toggled the wrong row and both partial-name
Fido runs that judged the setup's final gamma-buffer assertion before completing
creation of all three buffers and enabling Fido. In the latter cases the UI was
still at an intermediate alpha-buffer setup state. Explicit general instructions
about prerequisites and recoverable navigation did not prevent these premature
Fail verdicts. The second checkbox run succeeded; both subtree runs succeeded.
There were no timeouts or fixture/oracle failures in this confirmation.

The preserved ordered solution is more reliable on the same original suite:
22/22 versus 19/22. The lower free-mode median includes early failures and cannot
be treated as a comparable speed win. Exploration is demonstrated on two small
fixtures, not established across arbitrary unfamiliar interfaces. Keep free
mode disabled by default and retain the ordered branch. Further progress likely
needs a more reliable representation of prerequisite completion and goal
readiness; enlarging catalogs or adding another conflicting probabilistic gate
has not solved that problem. Avoid adding task-specific cursor guards or scripted
execution to make these measurements pass.

Validation: 78/78 focused regression tests passed, including native Emacs probes
and a new test that skipping guidance cannot execute an action or pass an
assertion. Compilation and Python syntax checks passed. Doc and regexp lint
are clean; package lint retains the existing deprecated `cl` warning for the
compatibility shim used by the sibling development `llm` dispatcher. No sibling
`llm` files were changed. Private staged credentials are removed after the run;
raw conversations remain available locally for inspection.


# Prerequisite backbone experiments

## Metrics and baseline

Maximize agreement with independent scenario postconditions and keep false passes
at zero. Measure original workflows and exploration separately, elapsed time,
decision calls, and planning-only catalog requests. Preserve raw conversations.
The frozen free baseline (`b6c470d`, implementation `570ace5`) is 19/22 correct
on original workflows, 4/4 exploration, median 9.4 seconds overall, no false
passes. Ordered execution remains preserved at `43ae4da` (22/22 original).

## B1: typed prerequisite evidence before assertion eligibility

Hypothesis: a small ordered backbone of actual prerequisites prevents premature
terminal judgments while retaining free navigation, prompt replies, recovery,
and catalog expansion. The planner emits typed requirements separately from
suggested routes and original checks. Known buffer selections, mode states, and
actual command/key/input events have generic controller evidence; other positive
prerequisite outcomes can be acknowledged by the decision model. These do not
rewrite assertions or evaluate generated predicates. A skip advances route
guidance only. Assertion Verify/Fail is absent until prerequisites are complete.
There is no second boolean gate competing with a terminal verdict.

Requirements use new action events in their chronological phase; earlier commands
cannot retroactively satisfy a later prerequisite. An invocation is evidence that
a command was issued, not that its result succeeded. Outcomes still need frame
facts or the original assertion. Unknown runtime text continues to come from
schema-constrained chat proposals without tools or Elisp. Initial plans must
include an explicit requirements list, including an empty list when appropriate.

Prediction: fix both premature Fido setup failures; aim for at least 21/22 on the
original suite with zero false passes and retain 4/4 exploration. The checkbox
wrong-target problem may need separate grounding after this experiment. First
repeat the checkbox and both Fido workflows twice, then broader confirmation.


B1 startup correction: the first two `backbone-pilot` measurements failed before
execution because the parser looked up a string field with `assoc` while native
JSON decoding uses symbol keys. The planner did supply requirements. Stop that
invalid pilot, retain its raw logs, add string/symbol-key regression coverage,
and amend B1 before repeating as `backbone-pilot-fixed`. These are controller
startup failures, not model correctness results.


B1 corrected pilot (`backbone-pilot-fixed`): **5/6 correct**, all four Fido
runs correct, zero false passes, one catalog request, median 16.6 seconds.
The remaining checkbox failure was introduced by exact-event input accounting:
the planner supplied one full-text requirement but suggested typing individual
lines and RET. The controller could not credit that composition, requested a
full literal later, and the agent inserted duplicate text rather than repairing.

## B2: input contracts permit composition and offer their literals

Hypothesis: prerequisite evidence should describe required work, not require a
particular typing granularity. Offer safe literal input requirements as choices
alongside route suggestions. A literal input contract can also complete when
actual typing occurred in that prerequisite phase and the current exported,
untransformed buffer text (or minibuffer input) contains the exact required
literal. No hidden text, generated predicate, or oracle drives completion.
Retain original assertions to catch extra text or incorrect outcomes. This is a
general distinction between entering content and typing it in one event.
Prediction: retain the four corrected Fido runs and fix the composition defect;
repeat the same six-run pilot before the full suite.


B2 pilot (`backbone-composed-pilot`): **6/6 correct**, zero false passes, zero
catalog requests, median **17.7 seconds**. Both checkbox and four Fido runs
passed. The corresponding six cases in the earlier frozen free baseline were
3/6 correct. This is a targeted improvement; planning cost is higher and this
sample cannot establish broader reliability. Freeze the same implementation for
`backbone-confirmation`: all thirteen workflows twice, original and exploration
results reported separately.


B2 broader run (`backbone-confirmation`) stopped after three completed cases:
1/3 correct. Two failures were malformed prerequisite contracts: mode-enabled
used the display label "Visual Line" and a key prerequisite used "M - <".
The executor could never observe those identities and exhausted recovery choices.
These failures count as incorrect model/controller outcomes; retain their logs.
They reveal missing defensive validation, not a need for task-specific behavior.

## B3: validate prerequisite identities against the native inventory

Hypothesis: validate prerequisite command/mode names and key bindings just as
execution choices are validated. Reject display labels and non-native key
sequences before execution, feeding the concrete defect into the existing initial
plan repair. Runtime chat extensions cannot repair immutable prerequisites.
Prediction: fix both impossible-evidence failures while retaining B2's six
correct targeted workflows. Repeat visual wrapping, Org TODO, and both novel
UI workflows twice before freezing a full comparison.


B3 pilot (`backbone-native-pilot`): **5/8 correct**, median 16.8 seconds.
Visual wrapping and Org TODO passed twice. The panel passed once; the second
run completed the UI but its M-x-launched command was never credited because
only direct commands and key aliases were recognized. Both Buffer Menu runs
failed an invented intermediate assertion that list-buffers selects its window;
real Emacs only displays it. These are valid failures, not oracle defects.

## B4: native invocation events and original assertions only

Hypothesis: completion evidence must recognize real commands independently of
launch route, and intermediate readiness must not manufacture test assertions.
Record native interactive command names with monotonic sequence IDs, including
M-x-selected commands while their own prompts remain active. Consume only new
events in the current prerequisite phase; retain action metadata for ordinary
key aliases. The observer records names, never arguments or hidden input.
A native Emacs regression probe confirms the M-x invocation path.

Prerequisite-only stages may have checks=[] and advance from their requirements.
The overall plan must still contain original assertions. Keep checks for only
results the original test explicitly asks to verify; use positive prerequisite
evidence for necessary intermediate readiness. Do not turn preferred search
strings, positioning keys or invented runtime names into mandatory work.
Free navigation and tool-free catalog expansion remain available.

Prediction: retain the visual/Org successes and recover both exploration
workflows. Repeat the eight-run B3 pilot before a full frozen confirmation.


B4 pilot (`backbone-native-events-pilot`): **7/8 correct**, median **17.4 seconds**,
zero false passes. Both token runs passed; M-x/native invocation evidence works.
One Buffer Menu run passed and the other exhausted its catalog budget because
its immutable requirements included the planner's chosen `buffer-menu-open`
route and refresh key `g`, neither requested by the test. This is the original
brittleness reintroduced as a prerequisite, despite the planning instructions.

## B5: requirements must cite original work, not generated routes

Hypothesis: every prerequisite needs a quote from the original setup/test.
Known command/key/buffer/mode identity contracts require that identifier to be
named in the quote. Otherwise use positive observed evidence of the requested
work; inferred native functions, navigation and replies remain route choices.
This excludes fabricated mandatory route keys while retaining explicitly named
keys, commands, buffers and modes. Source validation is scoped to the original
test, excluding native help and feedback from rejected drafts. Whitespace
normalization permits multiline source formatting without accepting new words.
Native event consumption also preserves sequence order within a frame batch.
Prediction: retain B4's seven successes and recover the route-bound menu failure.
Run a repeated mixed pilot, then freeze all thirteen workflows twice.


B5 startup correction: `backbone-source-pilot` failed before execution in all
eight cases because the local validator required source quotes but the provider
schema still omitted that property and forbade additional fields. The provider
correctly omitted it. Preserve these invalid measurements, add a regression
inspecting the actual free-planner response schema, and amend B5 before repeating
as `backbone-source-pilot-fixed`. Do not attribute these failures to model quality.


B5 corrected schema pilot (`backbone-source-pilot-fixed`): **2/8 correct**.
Both panel runs passed. The quote-copying validation rejected wrapped source
clauses: Emacs `[[:space:]]` does not collapse newline characters, despite the
intended normalization. Both menu plans also attempted a selected-buffer contract
for a native UI buffer name absent from the original text. Keep these results;
they do not establish performance of a functioning source-link representation.

## B6: enum source line IDs instead of copied quotations

Hypothesis: source attribution should be represented as stable IDs constrained
by the provider schema, not copied free text. Generate IDs for original nonempty
setup/test lines, preserving physical line numbers. Each requirement cites one
or more IDs from that enum; resolve them locally and verify named identity
contracts against the cited original lines. Native help and repair feedback have
no IDs. This removes quote/line-wrapping errors, shortens planner output, and
keeps source validation independent of generated routes. IDs establish origin,
not full semantic correctness; the initial plan audit and original assertions
remain necessary.
Prediction: retain source grounding while recovering the six source-format or
route-binding failures. Repeat the eight-run B5 mixed pilot before freezing the
broader suite. No task-specific paths, condition checks or scripting are added.


B6 pilot (`backbone-source-ids-pilot`): **2/8 correct**. Both Fido runs passed.
The source enum works, but exact-source-name restrictions also rejected inferred
native UI states such as selecting *Buffer List*. A setup mode requirement could
be present without its route spelling out the mode command, and a legacy ordered
route validator rejected it. One panel run reached Access granted; the observed
reply prerequisite received majority support (0.65) but margin confidence 0.30,
so it continued past completion and stopped. The question reused terminal
assertion instructions even when that stage had no assertion.

## B7: inferred UI states, native capabilities and focused progress judgment

Hypothesis: source attribution should constrain mandatory operations, not forbid
native UI evidence. Keep exact source naming for command/key contracts; allow
inferred selected-buffer/mode facts tied to the cited work and validated native
identities. Add command/mode requirements as direct native action alternatives,
just as literal input contracts provide typing alternatives. Free plans may
cover setup modes through these capabilities rather than a scripted route.
Give observed-prerequisite judging its own instruction scope, using actual
recorded typing/confirmation and resulting UI; do not mix it with a locked or
absent assertion. Keep confidence thresholds unchanged. Prediction: recover the
six inferred-state or ambiguous-progress failures without weakening original
checks. Repeat the mixed pilot, then freeze the full comparison.


B7 pilot (`backbone-capabilities-pilot`): **5/8 correct**. Both Fido and both
Buffer Menu runs passed. One checkbox plan failed initial behavior audit despite
routes being optional. Both panel runs completed the UI but their observed
progress was too ambiguous for the decision verdict to accept before stopping.

## B8: rare tool-free progress review, preserving decision execution

Hypothesis: a regular chat model can resolve semantic completion ambiguity or
suggest recovery when TypeSafe proposes stopping, without taking execution
control. At most one review per test; log and measure it separately from catalog
expansion and chat execution fallback. A review may acknowledge ONLY the current
observed prerequisite with concrete frame/history evidence, propose native-validated
user action choices, or confirm the stop. It cannot override native identity/event
facts, pass assertions, change checks, or execute tools/Elisp. TypeSafe resumes
control and still judges all original assertions. Initial free-plan behavior
audit rejects incompatible mandatory contracts rather than recoverable optional
route suggestions; the ordered audit remains unchanged.
Prediction: resolve the two completed-panel stops and optional-route audit
failure while preserving the five successes. Repeat the mixed pilot, then freeze
all thirteen workflows twice; report review frequency and latency explicitly.


B8 pilot (backbone-reviewed-pilot): **7/8 correct**, median **16.2 seconds**,
one progress review, zero false passes. All four original and both token runs
passed. One menu run passed; the other reached its selection but had an impossible
exact selected-buffer requirement named request-input. The review correctly
could not override a hard native identity contract. The one review did not rescue
that failure; do not attribute the overall improvement solely to review.

## B9: typed dynamic buffer patterns and known exact identities

Hypothesis: unknown names need a declarative runtime predicate, not a static
placeholder or a semantic judgment of an opaque identity. Add fixed
selected-buffer-prefix/suffix evidence types, evaluated against the exported
selected buffer name after prompt completion. Pattern literals must be stated in
the cited source. Exact identities must be known from the original specification
or native help (which legitimately names UI buffers such as *Buffer List*).
Reject invented placeholder names before execution. This is generic buffer
identity grounding, not a fixture-specific exception or generated predicate.
Prediction: retain B8's seven successes and fix the static-placeholder menu
failure; measure review use separately. Repeat the mixed pilot, then freeze the
full original/exploration comparison with no further prompt changes.


B9 pilot (backbone-buffer-pattern-pilot): **6/8 correct**, median **21.9 seconds**.
One checkbox draft was rejected solely for an optional C-S-p route not present
in the native inventory. One menu run typed a generated buffer name into the
read-only table, dispatching its characters as commands, then exhausted catalog
expansion without invoking its still-unused progress review. Keep these failures.

## B10: input-channel applicability and recoverable optional routes

Hypothesis: literal input choices require a writable buffer or active isearch,
not a read-only command interface. Export those UI facts and gate buffer-input;
native command/key choices remain available. Free-route candidates absent from
the native inventory are logged and dropped, while mandatory contracts and the
ordered executor remain strict. A catalog-budget stop can use its bounded
progress review before terminating, just like an explicit stuck/fail signal.
These changes address actual UI applicability and failure handling, not fixture
names, row counts or scripted target selection.
Prediction: recover B9's two failures without extra chat execution; repeat the
mixed pilot, then freeze all thirteen workflows twice and report every outcome.


B10 frozen comparison (backbone-final-confirmation): **20/26 correct**:
18/22 original, 2/4 exploration, overall median **12.7 seconds**. The original
free baseline remains better (23/26). Failures include both Ido runs blocked by
input kind/context mismatches, a valid Org checkbox method rejected because its
function ID was not literally spelled in the prose, query-replace recovery keys
assigned to the buffer despite an active one-key reader, and both token runs
that stopped. Preserve the full comparison; do not report targeted pilots as
general reliability.

## B11: route ranking, semantic native methods and one input schema

Hypothesis: action confidence and assertion confidence serve different purposes.
A low ranking margin among useful, applicable actions is not proof that the
catalog lacks an operation. Execute the highest-ranked valid action by default,
keeping assertion/progress thresholds unchanged; explicit extend/stuck signals
still request bounded help. Translate native command methods from ordinary
language through semantic audit and native inventory validation rather than
requiring their exact function spelling in prose. Keys remain tied to explicit
source bindings; arbitrary mandatory route helpers are rejected by the audit.

Use one public input kind plus its channel, normalizing to internal buffer or
minibuffer input. This removes redundant schema choices that generated unusable
buffer-input/context=minibuffer proposals. Current one-event recovery keys bind
to an active key reader even when the model labels its context as buffer. All
proposal validation, writable/search-channel gating and immutable original
assertions remain in place. Prediction: recover the six frozen failures, with
fewer unnecessary catalog requests. Freeze a fresh full comparison after the
mixed regression pilot; keep all results even if the hypothesis fails.

### B11 pilot diagnosis

The retained ranking pilot exposes errors in mandatory planner contracts, not
just missing choices. In the first Ido run, Emacs selected the requested buffer
but an `alpha` input requirement was assigned to buffer typing rather than the
minibuffer. In the first token run, the planner made "the token read from the
panel" an exact buffer-input contract. The actual token was entered correctly
and the UI showed Access granted; the controller correctly refused to credit
a different literal. A tool-free review also could not acknowledge this typed
contract, by design. Lower action thresholds allowed longer unproductive
sequences in query-replace rather than restoring progress.

These are architectural costs of treating generated intermediate requirements
as mandatory truth. Source attribution prevents unrelated invented work, but
line IDs do not prove the correct operation, input channel or literal. Native
invocation evidence proves issuance, not successful effects. Bounded semantic
review helps observation ambiguity but cannot safely repair arbitrary mandatory
contracts while leaving their meaning immutable. Keep the ordered solution as
the reliable option and the earlier free branch as the stronger exploration
baseline unless the final comparison shows otherwise.

B11 mixed pilot (`backbone-ranking-pilot`, unchanged `d2d8562`): **4/10
correct**, median **30.3 seconds**, five catalog extensions, three progress
reviews, zero tool-chat fallbacks and zero false passes. The same five workflows
ran twice. This is a regression, not a successful quality fix. The frozen full
comparison is retained separately so that targeted pilots are not mistaken for
comparable final reliability.

## Retained backbone experiment measurements

Counts include correct expected-negative judgments. Medians include failed
attempts and planning/repair time; a fast early failure is not successful speed.
Pilots have different case selections, so only frozen full runs support the
main approach comparison. Every emitted record is exported in
`quality/backbone-measurements.json`; unmeasured interrupted attempts are not
assigned a synthetic result. Raw `llm-log` and agent conversations remain in
ignored `quality/runs/<label>/`.

| Run | Correct / measured | Median seconds | Extensions | Reviews |
| --- | ---: | ---: | ---: | ---: |
| backbone-buffer-pattern-pilot | 6/8 | 21.9 | 6 | 0 |
| backbone-capabilities-pilot | 5/8 | 12.4 | 6 | 0 |
| backbone-composed-pilot | 6/6 | 17.7 | 0 | 0 |
| backbone-confirmation | 1/3 | 21.4 | 4 | 0 |
| backbone-final-confirmation | 20/26 | 12.7 | 13 | 7 |
| backbone-input-channels-pilot | 7/8 | 15.0 | 5 | 1 |
| backbone-native-events-pilot | 7/8 | 17.4 | 4 | 0 |
| backbone-native-pilot | 5/8 | 16.8 | 4 | 0 |
| backbone-pilot | 0/2 | 14.9 | 0 | 0 |
| backbone-pilot-fixed | 5/6 | 16.6 | 1 | 0 |
| backbone-ranking-pilot | 4/10 | 30.3 | 5 | 3 |
| backbone-reviewed-pilot | 7/8 | 16.2 | 5 | 1 |
| backbone-source-ids-pilot | 2/8 | 11.8 | 3 | 0 |
| backbone-source-pilot | 0/8 | 7.8 | 0 | 0 |
| backbone-source-pilot-fixed | 2/8 | 11.5 | 2 | 0 |

`backbone-pilot` and `backbone-source-pilot` are invalid startup measurements
(parser/schema bugs), not model reliability. `backbone-confirmation` was stopped
after three measurements; a fourth attempt was interrupted and not counted.
Counters before B8 have no progress-review path. Git revisions and actual
source hashes are retained independently, including amended startup corrections.

### Lessons from interacting with Emacs

- Input is a UI channel, not just text: minibuffers, single-key readers, writable
  buffers, isearch and read-only command tables require different operations.
- A native invocation event helps recognize M-x and remapped keys but proves
  only that a command was issued. Success still requires visible outcome checks.
- Unknown runtime identities need observed values or grounded patterns. Literal
  placeholders are not executable descriptions of values.
- Source line enums make attribution inspectable; they do not establish that a
  generated requirement faithfully implements the cited instruction.
- Optional routes should remain replaceable. Mandatory generated routes, literal
  channel errors and over-specified intermediate states can block real success.
- Semantic chat review can resolve ambiguous positive progress, but silently
  relaxing arbitrary contracts would hide specification errors. Preserve both
  original assertions and failed traces.
- Low confidence among competing actions differs from a low-confidence judgment;
  lowering the action threshold alone increased loops in these measurements.
- Zero chat execution fallback is enforced by this architecture, not proof of
  reliability or absence of chat cost: planning, expansion and review still use
  chat calls and must be included in latency and quality metrics.

Timing limits: these are sequential batches with two repetitions per workflow,
not simultaneous randomized A/B trials. Provider service latency and planner
variation can change between batches. The B11 checkbox successes illustrate
this: 16.2 and 42.5 seconds in the pilot versus 66.2 seconds in the first full
run, with a second initial planning request and 40.7 seconds of planner time in
that run. Retained per-provider call counts and durations distinguish execution
loops and repair from aggregate wall time. Treat timing differences as observed
batch performance, not a controlled estimate of an architectural speedup.

B11 full-run diagnosis (first pass): case 2 stopped during initial planning with
`llm-request-timeout`; case 4 stopped with `LLM request timed out`. These are
provider/request failures, not established planning-contract errors. Both Fido
failures have concrete contract defects: `alpha` and `gam` were required as
buffer-input even though the operations and UI correctly used the minibuffer.
The first reached alpha-buf; the second showed gam in the active completion
prompt. Review recognized that evidence but could not override a typed native
contract, so both stopped. This reproduces a general channel distinction across
Ido and Fido rather than a fixture-specific issue.

The first B11 dynamic menu run exhausted all 60 decisions (130.9 seconds).
Buffer List was visible in another window while scratch remained selected;
late low-confidence choices repeatedly sent RET/newline into scratch instead
of selecting the menu window. Those edits changed the exported frame, so the
unchanged-state repeat suppression could not detect the semantic lack of
progress. The run used two extensions, no review, and 82.8 seconds of decision
time. An action budget bounds damage and latency, but is not a general progress
proof; lowering action confidence removed an earlier recovery trigger.

Preservation check: `experiment/decision-quality` at `43ae4da` has the exact
`llm-test.el` bytes measured in `final-confirmation`. The earlier free batch
measured `570ace5`; preserved branch `experiment/free-decision-agent` at
`b6c470d` differs in three docstrings only. Both branch references were checked
and left unchanged. B11 measurements use implementation `d2d8562` and its
retained source hash; final reporting changes do not alter that implementation.

## Frozen final comparison and recommendation

B11 (`backbone-ranking-confirmation`, `d2d8562`) finished **9/26 correct**,
median **31.4 seconds**, nine catalog extensions, seven progress reviews, zero
chat execution fallbacks and zero false passes. Ten attempts ended in planner
or decision request timeouts. The non-timeout subset is 9/16 correct; that is
a descriptive subset, not an unbiased replacement benchmark. The complete
batch is unsuitable for a clean model-quality or timing comparison. Preserve
all failures and the per-call timing data rather than rerunning only failures
or silently treating provider errors as skips.

| Frozen implementation | Original correct | Exploration correct | Median all attempts |
| --- | ---: | ---: | ---: |
| Ordered (`final-confirmation`) | 22/22 | Not measured | 16.6 s |
| Earlier free (`free-final-confirmation`) | 19/22 | 4/4 | 9.4 s |
| Backbone B10 (`backbone-final-confirmation`) | 18/22 | 2/4 | 12.7 s |
| Backbone B11 (`backbone-ranking-confirmation`) | 9/22 | 0/4 | 31.4 s |

All frozen batches had zero observed false passes and zero execution fallback
tool calls. Only the original 22 attempts form a shared ordered/free comparison;
ordered exploration was not measured. Sample sizes are small. Provider latency
and ten B11 timeout failures confound its timing and success comparison.

B11 non-timeout regressions include wrong input channels, runtime placeholder
contracts, loss of menu-window focus, and applying Org operations to the wrong
heading or checkbox. The second subtree run reversed its requested move before
demoting; the second checkbox run checked Tickets instead of Passport. These
are visible execution errors that the assertions correctly rejected.

Recommendation: **do not promote this backbone variant**. Keep ordered mode
for known workflows and the preserved earlier free experiment for exploration.
The hypothesis did not solve the quality problem. Native event telemetry,
channel applicability and source attribution provide inspectable evidence, but
making planner-generated intermediate contracts mandatory adds another source
of brittle truth. A future experiment should separate grounded immutable test
assertions from revisable navigation/input guidance, rather than adding more
mandatory generated milestones or progressively relaxing their evidence. No
fixture names, scripted target selection, hidden-oracle feedback or generated
Elisp predicates were added to the controller. Free mode stays opt-in.

Validation: 94/94 focused unit tests pass, compilation is clean, and doc/regexp
linters are clean. Package lint retains the known deprecated `cl` shim warning
needed by the upstream head tool dispatcher. The raw agent/LLM logs, frozen
sources and portable measurements remain available for inspection.

## B11 rerun after reported Wi-Fi problems

The user reported that the earlier connection was poor and requested a fresh
B11 batch. Run `backbone-b11-wifi-rerun` repeats all thirteen workflows twice,
not just earlier failures. Implementation, prompts and harness are unchanged
from B11 (`d2d8562`; report-only HEAD `5d6c8fb`); this was checked against the
earlier frozen source bytes. Providers, model, temperature, routing, budgets
and oracle behavior are unchanged. The locally loaded llm HEAD is `238ee26`.
The real-provider metric remains independent correctness, with expected-negative
judgments counted as correct; timings include every planning, decision, catalog
and review request. Raw agent/LLM conversations and source snapshots are kept.

Hypothesis: improved connectivity should substantially reduce the previous ten
request-timeout failures and wall time. It does not by itself establish that
input contracts or navigation quality improved. No code or prompt changes will
be made during the rerun; preserve the earlier batch rather than overwrite it.

### Connectivity rerun result and quota block

The runner emitted 26 records, but only the first **11 original workflows**
completed before OpenRouter refused further planning/catalog calls: the staged
planner key reached its **$10 monthly limit**. The remaining 15 records are
quota-blocked, including the partially executed first exploration workflow.
The batch finished before the attempted stop could interrupt it; preserve every
record and label quota failures explicitly rather than report 8/26 as agent
quality. Exploration and the second original-workflow repetition remain
uncompleted for this comparison. No key limit, credential, model or prompt was
changed to work around the quota.

| Matched B11 attempts: first original-workflow pass | Correct | Median | Request timeouts | False passes |
| --- | ---: | ---: | ---: | ---: |
| Earlier connectivity-affected batch | 7/11 | 32.9 s | 2 | 0 |
| Fresh unchanged connectivity rerun | 8/11 | 11.9 s | 0 | 1 |

This supports the user's observation that connectivity affected the earlier
timings and availability. It is not a controlled proof that every old failure
was network-caused: native contract and execution failures still occur, with
two Fido failures and a new false pass. The new original-workflow pass used two
catalog expansions, four progress reviews and zero tool execution fallback
calls. Median timing includes every completed attempt, including failures.
The source hash is unchanged from `d2d8562`; raw debug logs are retained at
`quality/runs/backbone-b11-wifi-rerun/`.

The false pass is case 7 (Org tags/deadline). The correct tags and date were set,
but `workurgent` was also appended to the heading title. The agent judged its
remaining checks true; the independent oracle correctly rejected the changed
heading. Case 9 still required `(buffer-input "alpha")` although the native
input happened in the minibuffer and the target buffer was selected. Case 10
still required `(buffer-input "gam")`; repeated completion input became
`gamgamgagagamgam`, and C-k invoked `icomplete-fido-kill`, opening a nested
Kill buffer prompt instead of clearing the text. This is actual mode-dependent
key behavior, not a timeout. Review proposed C-g recovery but the run failed.

A complete fair rerun needs an available authorized Gemma planner quota. Do not
replace Gemma or raise a paid key limit automatically to finish it. Keep this
partial result separate from the earlier complete B11 batch and retain the
earlier branch recommendation pending a complete comparison. This rerun
changed only reports/measurements, not the implementation or scenario specs.
