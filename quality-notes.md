# Emacs decision-agent quality experiments

## Metrics

Optimize independent task correctness first, then fallback rate and elapsed
time. A correct positive run requires both an agent pass and the independent
postcondition. A correct negative run requires an agent failure after the
requested action actually completes. We also count planner/chat calls and
decision calls. A fast false pass is a failure.

Target: all six varied tasks correct, no false passes, at most 5% chat fallbacks,
and a median under 20 seconds including the initial Gemma plan. Confirm promising
changes with repeated runs; this is a local sample, not a reliability guarantee.

## Method

Each run starts a fresh Emacs daemon. Gemma 4 26B A4B plans; TypeSafe `jev-latest`
chooses actions. `quality/run.el` runs the actual YAML agent and checks independent
postconditions afterward. These checks are never shown to the models and never
drive their actions. Both agent traces and `llm-log` conversations are retained.
Credentials are staged outside the repository and are excluded from logs.
The runner uses `llm-models-add` to advertise Gemma's structured output support;
the current development model table again lacks the specific Gemma entry.

Tasks: visual wrapping without newlines; Ido buffer creation and two partial-name
switches; Org TODO transition preserving another task; Org subtree reordering
and demotion; checkbox statistics; and a deliberately false TODO assertion.

## Results

| Experiment | Commit | Correct | Fallbacks | Median seconds | Decision calls |
|---|---|---|---|---|---|
| 0: current catalog agent | `534b814` | 3/6 | 3/6 | 16.6 | 99 total |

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

## Lessons

Pending measurements.
