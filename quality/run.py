#!/usr/bin/env python3
"""Run real-provider scenarios and retain measurements and conversations."""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import time
import shutil
import hashlib

ROOT = Path(__file__).resolve().parents[1]
CASES = [("visual-line-tests.yaml", 1), ("ido-tests.yaml", 1)] + [
    ("org-task-tests.yaml", index) for index in range(1, 5)
] + [("org-task-tests.yaml", 5), ("interactive-editing-tests.yaml", 1),
     ("fido-mode-tests.yaml", 1), ("fido-mode-tests.yaml", 2),
     ("basic-editing-tests.yaml", 2),
     ("../quality-scenarios/exploration.yaml", 1),
     ("../quality-scenarios/exploration.yaml", 2),
     ("../quality-scenarios/ekg-insertion.yaml", 1),
     ("../quality-scenarios/ekg-insertion.yaml", 2),
     ("../quality-scenarios/ekg-insertion.yaml", 3)]

parser = argparse.ArgumentParser(__doc__)
parser.add_argument("label")
parser.add_argument("--repeats", type=int, default=1)
parser.add_argument("--case", type=int, action="append", help="Case number, 1..16")
parser.add_argument("--reasoning", action="store_true")
parser.add_argument("--free", action="store_true", help="Free decision actions")
parser.add_argument("--guard-actions", action="store_true",
                    help="Independently check free action proposals")
parser.add_argument("--routing", choices=["throughput", "latency"],
                    default="throughput")
parser.add_argument("--model", default="google/gemma-4-31b-it")
parser.add_argument("--credentials", required=True, type=Path)
parser.add_argument("--llm-directory", required=True, type=Path)
parser.add_argument("--ekg-directory", type=Path, help="Optional EKG checkout for task-view scenarios")
parser.add_argument("--output", type=Path, default=ROOT / "quality" / "runs")
args = parser.parse_args()
selected_cases = args.case or list(range(1, 17 if args.ekg_directory else 14))
if any(n < 1 or n > 16 for n in selected_cases):
    parser.error("Case numbers must be between 1 and 16")
if any(n > 13 for n in selected_cases) and not args.ekg_directory:
    parser.error("EKG cases require --ekg-directory")
out = args.output / args.label
out.mkdir(parents=True, exist_ok=True)
snapshot = out / "source"
snapshot.mkdir(exist_ok=True)
shutil.copy2(ROOT / "llm-test.el", snapshot / "llm-test.el")
shutil.copy2(ROOT / "quality" / "run.el", snapshot / "run.el")
shutil.copy2(ROOT / "quality" / "fixtures.el", snapshot / "fixtures.el")
shutil.copy2(ROOT / "quality" / "ekg-fixtures.el", snapshot / "ekg-fixtures.el")
shutil.copytree(ROOT / "quality" / "scenarios", snapshot / "quality-scenarios",
                dirs_exist_ok=True)
shutil.copytree(ROOT / "testscripts", snapshot / "testscripts", dirs_exist_ok=True)
source_hash = hashlib.sha256((snapshot / "llm-test.el").read_bytes()).hexdigest()
emacs_version = subprocess.check_output(["emacs", "--version"], text=True).splitlines()[0]
revision = subprocess.check_output(["git", "rev-parse", "--short", "HEAD"],
                                   cwd=ROOT, text=True).strip()
packages = (sorted((ROOT / ".eldev").glob("*/packages/*/"))
            + sorted((args.llm_directory / ".eldev").glob("*/packages/*/")))
if args.ekg_directory:
    packages += sorted((args.ekg_directory / ".eldev").glob("*/packages/*/"))
command = ["emacs", "-Q", "--batch", "--eval", "(setq load-prefer-newer t)"]
for directory in ([snapshot, args.llm_directory.resolve()]
                  + ([args.ekg_directory.resolve()] if args.ekg_directory else [])
                  + packages):
    if directory.parent.name == "packages" and directory.name.startswith(("llm-", "llm-test-")):
        continue
    command += ["-L", str(directory)]
command += ["-l", str(snapshot / "run.el")]
for repeat in range(1, args.repeats + 1):
    for number, (filename, index) in enumerate(CASES, 1):
        if number not in selected_cases:
            continue
        prefix = out / f"{repeat}-{number}"
        env = os.environ.copy()
        env.update(LLM_TEST_QUALITY_CREDENTIALS=str(args.credentials.resolve()),
                   LLM_TEST_QUALITY_MODEL=args.model,
                   LLM_TEST_QUALITY_ROUTING=args.routing,
                   LLM_TEST_QUALITY_SCENARIO=str(snapshot / "testscripts" / filename),
                   LLM_TEST_QUALITY_INDEX=str(index),
                   LLM_TEST_QUALITY_PROCESS=str(prefix) + ".process.json",
                   LLM_TEST_QUALITY_AGENT_LOG=str(prefix) + ".agent.log",
                   LLM_TEST_QUALITY_INNER_LLM_LOG=str(prefix) + ".inner.llm.log",
                   LLM_TEST_QUALITY_LLM_LOG=str(prefix) + ".llm.log")
        if args.ekg_directory:
            env["LLM_TEST_QUALITY_EKG_DIRECTORY"] = str(args.ekg_directory.resolve())
        if args.free:
            env["LLM_TEST_QUALITY_FREE"] = "true"
        if args.guard_actions:
            env["LLM_TEST_QUALITY_GUARD_ACTIONS"] = "true"
        if args.reasoning:
            env["LLM_TEST_QUALITY_REASONING"] = "true"
        started = time.monotonic()
        with open(str(prefix) + ".stdout.log", "w") as log:
            try:
                result = subprocess.run(command, cwd=ROOT, env=env, stdout=log,
                                        stderr=subprocess.STDOUT,
                                        timeout=240 if number == 16 else 150)
                exit_code = result.returncode
            except subprocess.TimeoutExpired:
                exit_code = 124
        trace = Path(str(prefix) + ".stdout.log").read_text()
        if exit_code == 124:
            process_file = Path(str(prefix) + ".process.json")
            if process_file.exists():
                info = json.loads(process_file.read_text())
                socket = str(Path(info["socket_dir"]) / info["server_name"])
                subprocess.run(["emacsclient", "--socket-name", socket,
                                "--eval", "(kill-emacs)"],
                               capture_output=True, timeout=10)
        matches = re.findall(r"^QUALITY_RESULT (.*)$", trace, re.MULTILINE)
        record = json.loads(matches[-1]) if matches else {
            "correct": False, "error": "No measurement", "exit_code": exit_code,
            "seconds": time.monotonic() - started,
        }
        record.update(repeat=repeat, case=number, scenario=filename,
                      revision=revision, source_hash=source_hash,
                      model=args.model, reasoning=args.reasoning, routing=args.routing,
                      free=args.free,
                      guard_actions=args.guard_actions,
                      emacs_version=emacs_version)
        logs = re.findall(r"^llm-test debug log: (.*)$", trace, re.MULTILINE)
        if logs:
            source = Path(logs[-1])
            target = Path(str(prefix) + ".agent.log")
            if source.exists():
                source.replace(target)
                record["agent_log"] = str(target.relative_to(ROOT))
        agent_log = Path(str(prefix) + ".agent.log")
        if agent_log.exists():
            record["agent_log"] = str(agent_log.relative_to(ROOT))
        with open(out / "results.jsonl", "a") as stream:
            stream.write(json.dumps(record) + "\n")
        print(json.dumps(record), flush=True)
