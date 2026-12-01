# Emacs decision-agent quality experiments

## Metrics and eligibility

Optimize independent task correctness first, then total elapsed time and repair
cost. A correct positive run requires an agent pass and independent postconditions.
A correct negative run requires agent failure after the requested action has
completed. An agent pass that disagrees with the oracle is a false pass. Only
`correct: true` counts as correct; stopped or exhausted-budget runs remain
quality failures. The oracles are never shown to either model or used to select
actions.

Quality conclusions below use complete batches with no observed transport
timeouts, authentication failures or exhausted provider quota. A disrupted batch
is retained in the audit data and excluded as a whole; its surviving subset is
not substituted into the quality benchmark. Reruns include every workflow,
not just failed cases. Medians include all attempts in an eligible batch, including
model/controller failures and expected-negative tests. No short infrastructure
rejection is reported as agent speed.

Target: all thirteen workflows correct, no false passes, almost no chat execution
fallback, and median total time below twenty seconds. Two repetitions provide
a local diagnostic sample, not a statistical reliability guarantee.

## Method

Current experiment: unchanged B11 prerequisite-backbone implementation
`d2d8562`, measured through report-only HEAD `33835ac`. The implementation,
quality harness and fixtures were compared byte-for-byte with the frozen B11
source before starting. No prompt, scenario, model, budget or controller changes
were made during this rerun.

Planner: OpenRouter `google/gemma-4-31b-it`, temperature zero, reasoning disabled,
throughput routing. Decision provider: TypeSafe `jev-latest`. Local Emacs: GNU
Emacs 29.4. The llm library HEAD used for this rerun is `aab3997`.
The harness uses the public model-metadata API to advertise Gemma structured
output support; local validation remains mandatory.

Each attempt starts a fresh Emacs and generates a fresh plan with real providers.
No plan cache or scripted provider is used. Decision choices include suggested
user actions, current native UI bindings and tool-free catalog proposals.
Prerequisite contracts gate original assertion judgments. A bounded tool-free
progress review may acknowledge observed positive progress or propose recovery,
but cannot complete typed native contracts or pass original assertions.
No Elisp execution tool is supplied to a planner, repair chat or decision model.

Eleven original workflows cover visual wrapping without hard newlines, Ido
completion, Org TODO editing, subtree ordering and demotion, checkbox statistics,
a deliberately false TODO assertion, tags and deadline, query-replace, two Fido
completion workflows, and undo. Two exploration workflows cover a panel with
a runtime token and native Buffer Menu selection of a generated buffer. Each
workflow runs twice, for twenty-six attempts.

Primary run: `backbone-b11-clean-confirmation`. Raw agent conversations,
`llm-log`, independent results and frozen sources are retained under
`quality/runs/backbone-b11-clean-confirmation/`. Credentials are staged outside
the repository and removed after execution. Portable data lives in
`quality/backbone-measurements.json`; records from earlier batches remain
separate and carry their eligibility classification. The previous full notebook
is preserved in [the historical archive](quality/quality-notes-history.md) and
is not used for the current conclusions.

## B11 unchanged full rerun

Hypothesis: the fixed B11 implementation can be evaluated fairly once provider
requests complete normally. Input-channel contracts, native targeting and
assertion fidelity must still succeed through the actual UI; successful network
requests do not establish those properties. The code is already committed,
and this run changes reports only.

All twenty-six attempts completed, and the raw agent, stdout and LLM logs were
scanned for transport timeouts, connection errors, authentication failures and
quota exhaustion. No infrastructure-error matches were found. All expected
(repetition, workflow) pairs are present, and every recorded implementation
hash matches the unchanged B11 source. This complete batch is eligible.

| Scope | Correct | Median total time | False passes |
| --- | ---: | ---: | ---: |
| All workflows | 18/26 | 13.3 s | 0 |
| Original workflows | 17/22 | 13.3 s | 0 |
| Exploration workflows | 1/4 | 25.8 s | 0 |

There were 27 initial planning/repair requests, 5 catalog expansion requests,
7 progress-review requests and 454 decision calls. Chat execution fallback
was zero. In this architecture that is enforced by the available tools; it
is not evidence that chat planning or repair was unnecessary. Total latency
includes every call, UI action and failure in the eligible batch.

### Per-workflow results

| Workflow | Correct | Median seconds |
| --- | ---: | ---: |
| Visual line wrapping | 2/2 | 7.3 |
| Ido switching | 2/2 | 15.2 |
| Org TODO edit | 2/2 | 10.6 |
| Org subtree order and demotion | 2/2 | 15.4 |
| Org checkbox and cookie | 2/2 | 11.9 |
| Deliberately false TODO assertion | 2/2 | 13.6 |
| Org tags and deadline | 1/2 | 15.7 |
| Query-replace | 2/2 | 14.7 |
| Fido partial completion | 0/2 | 17.9 |
| Fido TAB completion | 0/2 | 18.3 |
| Undo | 2/2 | 7.3 |
| Runtime-token panel | 1/2 | 8.8 |
| Dynamic Buffer Menu selection | 0/2 | 42.7 |

### Failure analysis from this eligible batch

- Both Fido partial-name runs reached the expected buffer (the independent
  oracle was true) but stopped on a generated `buffer-input "alpha"` contract.
  The input had actually occurred in the minibuffer. The completion evidence
  therefore could not satisfy the controller's wrong typed channel.
- Both Fido TAB runs similarly blocked on `buffer-input "gam"` while the text
  was in the completion minibuffer. A review recognized the visible input but
  could not acknowledge a typed native contract. This is a model/controller
  contract error, and all four attempts remain quality failures.
- The second Org tags/deadline run applied the correct tags, then stopped on
  `buffer-input "work urgent"`. The tags had been entered through the actual
  minibuffer. Its review recognized the tags on the unchanged title, but the
  incorrect input contract prevented progress to the deadline operation.
  This run stopped; it did not report a false pass.
- The first token-panel plan made RET mandatory while citing a source line that
  did not explicitly name RET. The source-attribution validator rejected it.
  The second attempt completed successfully. Rejecting an invented mandatory
  route is defensible, but reliance on a perfect initial contract remains a
  quality cost. Neither rejection was a provider failure.
- Both menu runs exhausted sixty action decisions with scratch still selected
  and Buffer List visible in a different window. Actions kept operating in the
  selected buffer rather than moving focus to the menu. Their actual medians
  were 42.7 seconds, with no transport failures. The bound stopped the loop but
  did not supply semantic recovery.

## Lessons

1. Literal input needs the correct native UI channel. Mandatory generated
   channel contracts can block a successful interaction, even when the visible
   evidence and independent postcondition agree that the requested work occurred.
2. Source IDs make attribution inspectable, but they do not prove that the
   planner translated a requested operation faithfully. Route guidance and
   original task assertions need different levels of authority.
3. Seeing a target interface in another window is not operating in it. Focus
   must be established before context-dependent bindings can be useful.
4. A tool-free progress review can identify evidence, but cannot repair typed
   native contracts under the current immutable-contract rule. That preserves
   the rule while leaving recoverable UI interactions stuck.
5. Current successes include both deliberately false assertions being rejected
   after their requested transition. Zero observed false passes is encouraging
   but does not compensate for eight unsuccessful interactions in this sample.
6. Speed and quality must be reported separately. The overall latency target
   was met, while correctness and exploration targets were not. No observed
   infrastructure errors explain these eight quality failures.

## Current conclusion

B11 is still an opt-in prototype: the clean run is fast overall, but 18/26
correct and 1/4 exploration do not meet the reliability goal. Do not promote
this variant on these measurements. The next architectural experiment should
keep original assertions authoritative while allowing navigation and input
guidance to be revised from native UI evidence. Adding mandatory generated
intermediate contracts requires planner precision that this batch did not show.

The ordered and earlier free branches remain preserved. Their historical
measurements are not pooled into this fresh benchmark, and no comparative
speedup claim is made without rerunning those baselines under the same conditions.
No fixture-specific command sequence, hidden-oracle feedback or generated
Elisp predicate was added. This run changed only documentation and metrics.

## A1: replaceable generated guidance

Branch `experiment/adaptive-decision-guidance` preserves B11 at `bac6b0b`.
Hypothesis: retaining original assertions and source-named command/key evidence
while making generated channels and intermediate states advisory will remove
the contract deadlocks. A work-only goal still requires evidence that its
original requested work occurred, not completion of every guessed state.
The planner is told to preserve original ordering, literal constraints and
negative assertions. Derived source-attribution defects are logged as guidance
warnings; unsafe operations and actual native action validation remain strict.

The first pilot repeats Fido partial completion, Fido TAB completion, Org
tags/deadline, the runtime-token panel, and the deliberately false TODO test
twice. B11's clean matched baseline was 4/10 correct. Prediction: at least 8/10
correct, zero false passes and zero execution fallback, with median under 20 s.
Window focus is intentionally unchanged in A1 so its effect can be tested
separately. Full-suite measurements follow the focused pilot. Only complete
batches without observed transport/quota failures support quality conclusions.

A1 (`adaptive-guidance-pilot`, `945b2c4`): 6/10 correct, median 16.8 s,
with two false passes. Both Fido workflows and both tags/deadline runs passed,
but both negative assertions were judged before the requested TODO transition.
Both token attempts failed; the planner proposed literal newline input as
minibuffer confirmation, corrupting the otherwise correctly discovered token.
Keep this failed pilot and do not promote the advisory change alone.

## A1b: original work readiness is distinct from assertion truth

Hypothesis: request an original-work Boolean alongside action and assertion
choices in the same TypeSafe call. Pass/fail choices are honored only when
actual original operations have completion evidence; the requested assertion
may still be false. This is not validation of generated requirements and does
not make incidental route choices mandatory. Explicit command/key contracts
retain their native evidence gate. A regression supplies a premature Verify
with unfinished work and proves the action executes first.
Restore the general distinction that literal input is data: minibuffer RET
is a key action, not an inserted newline. Prediction: retain the six recovered
Fido/tag successes and make both negative and runtime-token attempts correct,
for at least 8/10 with zero false passes. Repeat the same pilot with frozen
source before testing window focus.

A1b retained pilot: original-work readiness rejected both deliberately false
assertions only after their requested TODO transitions, but exposed incorrect
temporal paraphrases in the Fido plans. Their original early-prompt checks were
grouped with later completion, and the current-state paraphrase was judged
false after the prompt had correctly closed. Keep this as a quality failure;
provider requests completed normally.

## A1c: original temporal assertions stay authoritative

Hypothesis: preserve the difference between an earlier transient observation
and a final postcondition. Planner guidance should split explicitly checked
phases, and decision judgments must use the original temporal meaning over
paraphrased checks. Recorded earlier frames may prove earlier events; they may
never prove a post-edit assertion from pre-edit state. This general rule applies
to completion, prompts, search and asynchronous UI, without fixture-specific
instructions. Original work and actual named operations still gate judgments.
Repeat the same ten-attempt pilot; target at least 8/10, no false passes. Window
focus remains deferred until this variant has been measured independently.

A1b (`c2abf03`) and A1c (`297a360`) are retained failures. Both corrected the
negative controls without false passes, but verbal temporal instructions alone
did not fix the generated Fido grouping. Their final buffer selections were
correct while early-prompt paraphrases were judged at the wrong point.

## A1d: source-associated assertions define the operation boundary

Hypothesis: every planned assertion cites its original line IDs, and the
controller displays those words directly. An earlier assertion waits only for
source-named operations before that assertion, so a later RET cannot lock an
earlier active-minibuffer check. Original work readiness also refers to this
source boundary. Original assertions and explicit operation evidence remain
mandatory; generated channels and states remain advisory. Unknown assertion
source IDs are rejected, while route warnings remain recoverable.
Prediction: at least 8/10 in the repeated contract pilot, no false passes. This
is a general temporal ordering rule, not a Fido-specific sequence or oracle
feedback. Window focus is still measured separately afterward.

## A1e: Boolean work decisions use the current original scope

A1d exposed a false stop at an actually opened prompt: the work answer was
0.67 but the gate required 0.8. A Boolean confidence is probability of true,
not an action-ranking margin. Use the standard >0.5 decision boundary while
retaining assertion confidence and native invocation evidence. Supply the
original setup and test prefix through the current source-associated assertion
directly to the work question; later operations must not influence readiness
for an earlier check. This is general temporal scope, not provider- or
fixture-specific scoring. Repeat the same pilot and preserve negative controls.

## A2: explicit visible-window focus

Hypothesis: a choice that names a visible window and its displayed buffer
allows the decision model to establish focus before invoking interface-specific
commands. Candidates come only from the current exported frame, are unavailable
during minibuffer/key-reader/search input, and revalidate the target buffer
before selecting the window. No hidden buffers are opened or selected. This
is the same kind of operation as clicking a visible window; native command
validation and original-work/assertion judgments remain unchanged.
A local regression checks real selection and rejection after layout changes.
Prediction: both dynamic Buffer Menu attempts correct without scripted row
selection or oracle feedback. Then freeze all thirteen workflows twice.

A1e (`d3baa65`, `adaptive-scoped-work-pilot`): 10/10 correct, median 13.5 s,
zero false passes. This reached the contract pilot target. A2 (`23fb407`,
`adaptive-window-focus-pilot`): both menu attempts correct, median 9.2 s.
The frozen `adaptive-final-confirmation` completed 25/26 correct, median
13.6 s. One subtree-edit run stopped after repeated wrong-level recovery;
its second repetition passed. Keep the failure; no claim of perfect reliability.

## A3: focused EKG insertion through the actual application

Use an optional EKG checkout and fresh temporary SQLite database. The first
scenario creates a task in an empty view; the second starts with a parent and
two children and creates a top-level sibling after their subtree. Startup
fixtures use EKG's real API; all tested actions run through real-provider UI
execution. Independent postconditions check persistent root titles/order, TODO
state, unchanged children, inactive minibuffer and no insertion overlay. They
are not passed to the agent. No fixed insertion-key count is prescribed.
Hypothesis: source-aware checks, native active maps, channel applicability and
visible focus will support both flows. Run each twice before the complete
asynchronous create/plan/append workflow. EKG dependencies and fixture startup
are validated separately; startup failure is not model-quality evidence.
The EKG checkout used here is `93387bb`; it is read-only and unmodified.

The first EKG pilot is retained but is not an eligible quality comparison:
the empty-view assertion expected an obsolete literal message. The current
checkout renders an empty notes view with a No current note header. Correct
the scenario to check selection and emptiness, matching real behavior. The
nonempty attempts also exposed omitted visible hierarchy guides: EKG uses
line-prefix text properties, which the frame exporter did not include.

## A3b: faithful visible prefixes and actual action effects

Capture string line-prefix/wrap-prefix decorations in exported visual rows and
mark such display as transformed, preserving the stored buffer text. A local
regression validates visible indentation and unchanged raw text. This uses
generic Emacs rendering properties, not EKG's private hierarchy fields.
Action selection must compare the actual binding/effect and current target with
its suggested purpose before acting or confirming a placement. Guessed cursor
navigation is not proof that an active widget selection moved. Repeat both
corrected EKG scenarios twice with real providers and persistent-state oracles.
Prediction: both flows succeed without a fixed key script.

A3b kept all four failures: both empty-view tasks were correctly saved but
work readiness stayed uncertain, and both nonempty creations used the wrong
slot. The frame now faithfully exposes hierarchy indentation. No infrastructure
errors occurred; these are quality findings, not provider failures.

## A3c: review original work and validate visible acceptance

A bounded review can acknowledge original positive work when its Boolean
judgment is uncertain, after every named invocation contract has been satisfied.
The proof is bound to the same original source scope and visible observation;
it cannot pass an assertion, survive changed UI, or unlock a later original
operation. The decision model still judges each unchanged original assertion.

Expose the currently overriding UI map as selection-active and its public
controls. A Boolean in the same request checks whether visible placement or
minibuffer input is appropriate to accept. If a proposed RET would accept an
incorrect preview/input, choose again from actual adjustment/cancel controls,
with confirmation excluded. This is a generic input/selection precondition,
not a hard-coded insertion path or EKG-private state. A regression proves a
premature RET is replaced by typing and only then confirmation. Repeat both
focused EKG scenarios twice; target 4/4, no false passes.

A3c batch is retained but ineligible for quality/timing conclusions: one
Emacs startup failed before a measurement. Its owned orphan daemon was stopped.
The fixture seeded three tasks rapidly, while native ID generation documents
approximately one per second; honor that API contract during fixture startup
without overriding the generator. The exact failed startup cause was not
recoverable, so this is not claimed as a confirmed diagnosis of that failure.

## A3d: reconsider unsupported stops without passing assertions

An evidence-only review may request reconsideration when the original work is
complete and no further UI changes are needed. This proposes another judgment
of the same immutable assertion; it neither passes it nor executes an action.
Previously the review API had only recovery-with-actions, completion of pending
work, or stop, leaving no valid response for a supported outcome with an
uncertain terminal decision. Work acknowledgement stays scoped to the original
source prefix and unchanged observation. Repeat the corrected complete EKG
batch after fixture startup, with no model/provider changes.

A3d retained batch: 2/4 correct. One other task was saved correctly but its
review made an out-of-scope completion claim, and one placement loop exceeded
the decision provider context limit. The context-limit error is an architecture
failure, not a connection or monthly-quota error.

## A3e: interaction-scoped choices and bounded visual history

An active overriding selection map scopes body commands/keys to its public
controls, cancellation/help and visible focus. Literal body typing is disabled
there; minibuffer and search data channels remain distinct. This prevents
ordinary buffer-cursor movement from being presented as widget placement.
Keep all action, judgment and input/status-transition records, but only the
eight latest ordinary visual snapshots in model context. Full snapshots remain
in debug logs; closed prompt/input evidence remains in the transition ledger.
A reviewer completion claim outside an observed-work scope is downgraded to
non-binding reconsideration, never permission to pass or bypass an invocation.
Regression coverage checks active-control filtering and event preservation.
Repeat the complete focused EKG batch with no change to its assertions or
persistent-state oracles, then rerun the core suite.

Permission downgrade is explicitly non-binding: when a review claims completion
without an observed-work scope, the controller only requests another assertion
judgment and never advances a native contract. Original execution evidence and
assertions remain unchanged. The bounded context retains all actions/judgments
and compact input/status transitions; obsolete cursor snapshots cannot consume
the model's context indefinitely.

## A3f: accept the current UI phase, not a future prompt

The compact history is correctly wired to the free loop. The A3e repetitions
were variable: one batch was 2/4 (including a context-limit error), then an
unchanged-code batch was 4/4. Keep both; this is not evidence of stability yet.
For confirmation, judge the current minibuffer reply or selection separately.
Accepting a selection may open a later title prompt, so missing future input
must not veto a correct current placement. Prediction: a fresh focused batch
passes 4/4 without a long placement loop. Assertions and oracles stay unchanged.

## A4: real asynchronous create, plan and append

Expose a fixed three-second observation wait outside active input/selection
phases, retaining wait events while permitting unchanged UI during a real job.
Include visible window headers in compact observations. The optional EKG
integration scenario creates its parent through the UI, invokes its real
planning agent with Gemma, waits, then appends a sibling after whatever plan
was actually produced. There are no seeded subtasks in this case. Configure
both required application planning providers; save inner conversations
separately. Independent database checks require actual saved TODO children and
correct root ordering. Prediction: focused insertion remains correct and the
full integration succeeds twice without tool-chat fallback. Inner application
calls are distinct from the outer controller's planner/review counters.

## A5: separate assertion evidence from next-action preferences

A3f remained 2/4: one correct saved task stopped on an uncertain final check;
one accepted a wrong level at Boolean confidence 0.51, then wandered. A4's
first async attempt created a real plan but exhausted its action budget after
misplacing the celebration. Preserve these as controller quality failures.
Ask independent Boolean questions for direct support and direct contradiction
of the current immutable assertion. Only strong support without contradiction,
or strong contradiction without support, yields a verdict. Original-work and
native invocation gates still apply; unknown/conflicting evidence does not
pass. Require the same 0.8 evidence boundary before accepting a prompt or
selection, instead of treating a bare majority as ready. Prediction: final
checks stop less often and wrong placements are not accepted. Test the negative
control, Fido, tags/deadline, runtime token and both focused EKG flows twice.

## A6: planned waits belong to asynchronous goals

A4 completed 0/2: one misplaced its sibling after genuine plan creation; the
other hit the harness deadline. These are not transport or monthly-limit
failures. The ubiquitous wait choice also slowed unrelated A5 editing flows.
Make wait a validated free-plan/catalog operation (fixed value 3) offered only
by asynchronous goal proposals, rather than injecting it into every UI state.
A regression verifies repeated waits survive unchanged frames without repeating
work. Prediction: ordinary operations recover their earlier latency, while
asynchronous planning retains an explicit observation option. Frozen A5 runs
remain unchanged and finish before comparison with the new policy.

## A7: precise judgment scope and early bounded route review

A6's first five core checks passed in 10-24 seconds, but a correct empty-view
creation again stopped on 'no insertion placeholder remains'. Its Boolean
support was 0.72 with contradiction 0.13 after earlier checks passed; historical
previews and the larger goal can confuse a narrowly worded judgment. Include
the exact assertion and authoritative source directly in each evidence question,
keeping the conservative threshold unchanged. After twelve non-wait UI actions
without completing a goal/assertion, allow the existing bounded tool-free
review to propose native recovery before the whole budget is consumed. No new
assertion or invocation bypass is permitted. Save action logs continuously,
including deadline failures. Prediction: focused checks pass reliably and long
hierarchy routes recover sooner. Confirm with a complete frozen suite and the
real asynchronous integration, without changing either during execution.

## A8: bound visual history by size as well as count

The retained A5 placement loop exceeded the provider context limit even though
history kept only eight snapshots. Its last successful decision context was
96,696 characters; a Help buffer or verbose generated plan makes eight frames
large. A3e's failed context was 94,480 characters. This is an architecture
failure, not network/quota disruption. Allocate at most 8,000 characters to
past snapshots as well as the eight-frame count, preserving the current frame
and every action, input/status transition and judgment. Full frames remain in
debug logs. A regression uses oversized snapshots and verifies event evidence
survives. Prediction: complete EKG batches avoid context-limit errors without
weakening checks or querying hidden application state.

## A9: calibrate evidence and bind prompt acceptance to the actual field

A7's first nine attempts included a wrong subtree edit, a query-replace reply
mix-up, and a correct Fido outcome that stopped on a final check. The stricter
0.8 boundary introduced false stops; a conservative score is not automatically
better task reliability. Test a 0.7 boundary against the unchanged negative
control and independent postconditions. Include the actual current prompt,
literal input, cursor offset and matching candidate purpose directly in its
acceptance question, so a later reply cannot veto the current field. Make the
review instructions explicitly demand corrective native proposals for wrong
placement/edit state, and avoid reviewing a ready assertion merely because
its route was long. Prediction: recover prior core reliability and improve
insertion with no false passes. This is a general policy calibration, not a
fixture-specific key sequence or hidden-state predicate.

## A10: optional independent action check using TypeSafe

A9's first subtree attempt still edited the wrong item. Before executing a
chosen free action, a second TypeSafe question can check that ONE proposal's
actual binding, selected UI, current cursor row and prompt against original
work. This uses no chat tool, no hidden application state and no fixed key
script. A declined proposal never executes and is suppressed only in that
unchanged frame; after three declines, the existing bounded review can propose
recovery. Keep this optional while measuring the added latency. Regression:
a wrong-target edit is rejected, navigation executes, then the edit is offered
and accepted on the right target. Prediction: wrong-row mutations fall, with
less than five seconds median added decision time and no false passes. Run
the same known-failure/negative/EKG pilot with --guard-actions before adopting.

## A11: advisory progress checks, immutable original assertions

The field-scope pilot kept a deeper planner failure: it sometimes labeled
'input says TODO' as a test assertion, while the same source line also requires
marking DONE. The original-work gate then correctly refused a premature pass,
but the invented intermediate check blocked the next goal. Query-replace has
the same issue when preparing one field is confused with verifying the full
operation. Add a provider-enforced check-role enum: assertion for observations
actually requested by the original spec, progress for inferred preparation
facts. Progress is advice; positive work-only goals still require observed
completion, and every original assertion keeps its source and judgment gate.
This does not remove the deliberately false TODO check. A regression verifies
that typing progresses, the edit actually runs, then the original false check
fails. Prediction: the same difficult core/EKG pilot succeeds without deadlocks
on invented checks. Action checks remain optional, not adopted from A10's weak
pilot. Evaluate this schema policy with ordinary decisions first.

## A12: assertion phases and a shared planned-action catalog

A11's first batch half completed 5/8, including both focused EKG insertions,
but the subtree edit and the asynchronous test still stopped. Inspection found
that free planning uses its own prompt constant: the role/wait explanations
added to the common prompt were overridden. Correct the actual free prompt.
Use one work goal per ORIGINAL assertion phase; changing an editing target
alone must not split a final assertion across partial goals. Make all planned
operations available throughout free execution, with their actual occurrence
counts. This lets decisions complete missing original work even when an early
route boundary is wrong. Assertions, temporal source scopes, typed invocation
contracts and actual input contexts remain binding. Prediction: remove partial
goal deadlocks without introducing false passes. First repeat the known-failure,
negative and EKG pilot without the optional independent action checker.
