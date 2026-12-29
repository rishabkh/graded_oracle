"""Stage 4 Initiator loop: sample seeds -> call the model -> grade -> log.

Standalone by design: no Formal Disco, no Fixer, no agenda. Run the
stages in order, cheapest first:

  venv/bin/python initiator/run.py check-contract    # no API, no solver
  venv/bin/python initiator/run.py check-exemplars   # solver, no API (needs hwtools)
  venv/bin/python initiator/run.py one               # ONE API call, prints raw output, no grading
  venv/bin/python initiator/run.py grade-one         # one API call + grade (needs both)
  venv/bin/python initiator/run.py pilot --n 10      # the loop (asserts exemplar pool first)

Model: claude-opus-5-5 (claude-opus-5 before 8 Oct 2026; every row
records which). Temperature is not a parameter on this model
(the API rejects it); diversity comes from seed rotation + adaptive
thinking, and the log records model + effort instead. Server-side
refusal fallbacks are deliberately NOT enabled: a corpus row must record
which model wrote it, so a refusal is logged and discarded, never
silently rerouted to another model.
"""
import argparse
import contextlib
import hashlib
import itertools
import json
import os
import random
import re
import sys
import threading
import time
import traceback
from dataclasses import asdict
from datetime import datetime, timezone
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))   # graded_oracle root -> `oracle` package
sys.path.insert(0, str(HERE))

from prompts import (IDEA_SYSTEM, IDEA_TEMPLATE,     # noqa: E402
                     IMPLEMENT_TEMPLATE, NO_SIZE_SEED, NO_TRAIT_SEED,
                     REPAIR_TEMPLATE, SIZE_SECTION, SYSTEM_PROMPT,
                     TRAIT_SECTION, USER_TEMPLATE, prompt_version)
from schema import TRIPLE_SCHEMA                   # noqa: E402

import asking                                                # noqa: E402
import llm_client                                            # noqa: E402
import distill_log                                           # noqa: E402
from fact_format import unreadable_facts                     # noqa: E402
import freeze_check                                          # noqa: E402
from oracle import (NecessityVerdict,                        # noqa: E402
                    grade_triple_generated, ran_out_of_time)
from oracle.contract import parse_generator_output           # noqa: E402
# RESET_NAMES is kept here for callers of run.RESET_NAMES
from reset_reads import (RESET_NAMES, describe,       # noqa: E402,F401
                         reset_names, reset_reads)

MODEL = "claude-opus-5-5"
EFFORT = "high"
# 128000 is the model's own limit (9 Oct 2026; it was 32000): bigger
# designs need long answers, thinking counts towards the limit, and an
# answer cut off is paid for and lost. Only what an answer uses is paid
# for. A locally served 32k model has no room for it: prompt plus budget
# is then over the limit and every call is refused, so lower it with
# INITIATOR_MAX_TOKENS when generating on the cluster.
MAX_TOKENS = int(os.getenv("INITIATOR_MAX_TOKENS", "128000"))
# Bigger designs (9 Oct 2026): 300 s per proof run (was 120); the pdr
# second opinion and the sanity check keep 120 s; conditions unreached in
# 20 steps get a deeper look first (oracle/depth.py).
GRADE_KWARGS = dict(timeout_s=300, pdr_timeout_s=120, cover_depth="auto")
# A design whose verdict came from the checker's time limit is checked once
# more with this many seconds, as the extender has done since 21 Oct 2026
# (distractor.necessity_check). 16 Nov 2026, Rishab: "alright let's do it":
# 46 of the 300 starting designs of the 15 Nov pilot were lost to the 300 s
# limit, and the extender's second check saved 11 of the 27 steps it ran
# on. Only the main limit grows. 0 is off, as before; the pilot's
# --recheck-timeout-s sets it.
RECHECK_TIMEOUT_S = 0
# what the second check adds to a judged design, kept on its log row
RECHECK_KEYS = ("first_result", "rechecked", "recheck_timeout_s",
                "recheck_wall_s")
LOG_PATH = HERE / "logs" / "attempts.jsonl"
# One design trait per design since 21 Oct 2026 (handshake, asynchronous
# reset, named states, a register loaded from an input, or plain style);
# the file's notes say where its weights came from.
TRAITS_PATH = HERE / "design_traits.txt"


class Spinner:
    """Braille-dot spinner with colour and a mm:ss clock. Silent when
    stderr is not a TTY (logs and pipes stay clean). Copied rather than
    imported so each worker stays standalone."""
    FRAMES = "⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏"
    CYAN, DIM, RESET = "\033[36m", "\033[2m", "\033[0m"

    def __init__(self, label):
        """`label` is text, or a function giving the current text (9 Oct
        2026: a status line that changes while it spins)."""
        self.label = label
        self._stop = threading.Event()
        self._thread = None
        self._lock = threading.Lock()

    def text(self):
        if not callable(self.label):
            return self.label
        try:
            return self.label()
        except Exception:                 # a display must never stop a run
            return "working (status unavailable)"

    def say(self, text):
        """Print a line without the spinner running through it."""
        with self._lock:
            if self._thread:
                sys.stderr.write("\r\033[K")
                sys.stderr.flush()
            print(text, flush=True)

    def _spin(self):
        start = time.monotonic()
        for frame in itertools.cycle(self.FRAMES):
            if self._stop.is_set():
                break
            elapsed = int(time.monotonic() - start)
            clock = f"{elapsed // 60:02d}:{elapsed % 60:02d}"
            import shutil as _sh
            width = _sh.get_terminal_size().columns
            label = self.text()[:max(10, width - 12)]
            with self._lock:
                sys.stderr.write(f"\r{self.CYAN}{frame}{self.RESET} {label} "
                                 f"{self.DIM}{clock}{self.RESET}\033[K")
                sys.stderr.flush()
            self._stop.wait(0.08)
        with self._lock:
            sys.stderr.write("\r\033[K")
            sys.stderr.flush()

    def __enter__(self):
        if sys.stderr.isatty():
            self._thread = threading.Thread(target=self._spin, daemon=True)
            self._thread.start()
        return self

    def __exit__(self, *exc):
        self._stop.set()
        if self._thread:
            self._thread.join()


def _pool(path):
    """One seed per line. A repeated line is how a pool is weighted, and
    lines starting with # carry the provenance of the weights."""
    return [s.strip() for s in path.read_text().splitlines()
            if s.strip() and not s.startswith("#")]


def load_pools(constructs_path=None, even=False, patterns_path=None,
               exemplars_path=None, readmes_path=None):
    """`constructs_path` swaps in another kinds file (the catalog run's
    picked kinds); the default is our 32. `even` keeps each distinct
    style, pattern and scope line once: the files weight lines by
    repeating them, and their own notes say the weights came from
    counting the evaluation sets (written 20 Sep 2026, before the rule
    against shaping training data on the tests). `patterns_path` and
    `exemplars_path` swap in another rule-type file and another worked
    example pool (14 Dec 2026), and `readmes_path` another file of themes
    (29 Dec 2026). A rule-type file given here keeps its
    repeated lines even with `even`: its weights come from our own pilot,
    not from the tests."""
    exemplars = json.loads(Path(exemplars_path or HERE / "exemplars.json")
                           .read_text())
    constructs = [s.strip() for s in
                  Path(constructs_path or HERE / "constructs.txt")
                  .read_text().splitlines()
                  if s.strip()]
    readmes = [json.loads(line) for line in
               Path(readmes_path or HERE / "readmes.jsonl")
               .read_text().splitlines() if line.strip()]
    styles = _pool(HERE / "styles.txt")
    patterns = _pool(Path(patterns_path or HERE / "patterns.txt"))
    scopes = _pool(HERE / "scopes.txt")
    if even:
        styles, scopes = (list(dict.fromkeys(x)) for x in (styles, scopes))
        if patterns_path is None:
            patterns = list(dict.fromkeys(patterns))
    return exemplars, constructs, readmes, styles, patterns, scopes


def load_traits(path=None):
    """The design traits, weighted by repeated lines. Kept apart from
    load_pools so its six pools stay as they were, and never flattened by
    `even`, which is for weights counted on the evaluation sets: these
    were not (the file's header says where each came from; 22 Oct 2026,
    review finding: one is Rishab's choice, not a real-design count)."""
    return _pool(Path(path or TRAITS_PATH))


_BLOCK_START = re.compile(r"\b(always\w*|initial|assign|module)\b")


def _property_is_conditional(verilog):
    """Does any assertion actually depend on something? Either guarded by
    an `if` in the block it sits in, or written as an implication
    (`!armed || ...`, or a ternary) anywhere in the assert statement. 9 Oct
    2026: it looked only 3 lines up and at the assert's first line, which
    bigger designs, with longer guarded blocks and wrapped asserts, beat."""
    lines = verilog.splitlines()
    for i, line in enumerate(lines):
        if not re.search(r"\bassert\b", line):
            continue
        stmt, j = line, i
        while ";" not in stmt and j + 1 < len(lines):
            j += 1
            stmt += " " + lines[j]
        if "||" in stmt or "?" in stmt:
            return True
        k = i
        while k > 0 and not _BLOCK_START.search(lines[k]):
            k -= 1
        if re.search(r"\bif\s*\(", " ".join(lines[k:i + 1])):
            return True
    return False


def scope_gate(scope, triple):
    """An armed property that is never armed is vacuously true, and an arm
    register the property ignores is decoration. Two conditions for a
    scoped seed: the arm register is declared as an antecedent, so the
    oracle's cover run proves the armed state reachable, and the property
    is actually conditional on something. Returns a reason to reject, or
    None."""
    if scope.lower().startswith("globally"):
        return None
    if not (triple.get("antecedents") or []):
        return ("scope is armed but antecedents is empty - the arm "
                "register must be listed so the cover run can prove the "
                "property is ever required")
    verilog = triple.get("verilog")
    if verilog and not _property_is_conditional(verilog):
        return ("scope is armed but every assertion is unconditional - the "
                "arm register is decoration, not a scope")
    return None


# --- two more checks before the checker (22 Oct 2026, review findings) ----
# Like scope_gate, each turns a design away with a verdict of its own and a
# reason that a repair question passes on.
#
# reset_gate. In a cycle where an asynchronous reset is held, our checker
# (yosys, which sby runs with async2sync) shows every register at its reset
# value; EBMC 6.0, which scores the trained model, shows the value the
# register held and resets it at the next clock edge. A property, guard or
# fact that names the reset can then be true for one and false for the
# other: the reviewer's probe, property `(rst_n || a == 0) && b <= 4` with
# facts `a == b` and `a <= 4`, is NECESSARY for ours and REFUTED by EBMC.
# Six asynchronous-reset designs whose property and facts leave the reset
# alone got the same verdicts from both (22 Oct 2026; the test file
# tests/test_generator_reset_and_fact_gates.py checks two of them). Until
# 23 Oct 2026 the rule covered every reset, as the prompt then stated it,
# so it also turned away a synchronous design whose property's guard tests
# the reset (`if (pv && !rst) assert ...`). Both checkers read a
# synchronous reset the same way, so since 23 Oct 2026 (Rishab chose) the
# rule and the prompt cover asynchronous resets only. Measured that day on
# the 917 stored designs (665 of September, 252 of 9 Oct): the old rule
# turned away 30 (11 and 19), all for a synchronous reset in the
# property's guard, and the new one turns away none.
# 23 Oct 2026, review findings: the statement reader moved to
# reset_reads.py, which the extender and the fixer now ask too, and it now
# follows a reset through what copies it in the same cycle (`wire in_reset
# = !rst_n` passed this check, and that design was NECESSARY for ours and
# REFUTED by EBMC) and reads an assertion with a label (`p0: assert ...`,
# which it skipped whole).
#
# facts_gate. EBMC reads a fact only as a plain same-cycle expression
# (fact_format.py says which forms it cannot read); c0_144 reached the
# corpus with `occ == $countones(valid)`.

# FREEZES (8 Nov 2026): the freeze check, when the run switches it on
GATE_VERDICTS = ("SCOPE_UNARMED", "READS_RESET", "FACTS_NOT_PLAIN", "FREEZES")


def _strings(value):
    return [x for x in value if isinstance(x, str)] \
        if isinstance(value, list) else []


def _short(text, n=100):
    text = " ".join(text.split())
    return text if len(text) <= n else text[:n - 3] + "..."


def reset_gate(triple):
    """The property (the assertion and what it sits under), the
    antecedents and the invariants must not read an asynchronous reset,
    directly or through a signal that carries one (22 Oct 2026, review
    finding; asynchronous resets only since 23 Oct 2026: see the note
    above; reset_reads.py says what counts). Returns a reason to reject,
    or None."""
    verilog = triple.get("verilog")
    verilog = verilog if isinstance(verilog, str) else ""
    clock = triple.get("clock")
    clock = clock if isinstance(clock, str) and clock else "clk"
    names = reset_names(verilog, clock)
    reads = reset_reads(verilog, clock, _strings(triple.get("invariants")),
                        _strings(triple.get("antecedents")), names=names)
    if not reads:
        return None
    read, places = describe(reads, names, what="property")
    return (f"the reset input {', '.join(read)} is read by "
            + "; ".join(places)
            + " - the property, its guard and the facts must describe "
            "normal operation and never name an asynchronous reset (one in "
            "an always block's sensitivity list), or a signal that carries "
            "one: checkers disagree about what an asynchronous reset does "
            "within a cycle, so such a design can be proven by one checker "
            "and refuted by another")


def facts_gate(triple):
    """Every fact must be one EBMC 6.0 can read (fact_format.py; 22 Oct
    2026, review finding). Returns a reason naming each fact that is not,
    or None."""
    bad = unreadable_facts(_strings(triple.get("invariants")))
    if not bad:
        return None
    listed = "; ".join(f"`{_short(fact)}` ({', '.join(problems)})"
                       for fact, problems in bad)
    return ("facts that are not plain same-cycle expressions: " + listed
            + " - write each fact as a boolean expression over the design's "
            "signals in one cycle, with no system function: a count of set "
            "bits is a sum (v[0] + v[1] + v[2]), a relation across cycles "
            "is written between the registers that carry the value, and a "
            "signal inside a sub-module is read through a wire of the top "
            "module")


def endpoint_model(list_models=None):
    """What the server is really serving. Both the base model and the
    fine-tune answer to the alias "llm", so a yield number is unreadable
    without this. Returns None if the endpoint cannot be asked."""
    try:
        if list_models is None:
            from openai import OpenAI
            client = OpenAI(
                base_url=os.environ["OPENROUTER_BASE_URL"],
                api_key=os.environ.get("OPENROUTER_API_KEY", "none"))
            listing = client.models.list()
        else:
            listing = list_models()
        first = (getattr(listing, "data", None) or [None])[0]
        if first is None:
            return None
        return getattr(first, "root", None) or getattr(first, "id", None)
    except Exception:
        return None


def check_contract():
    """Preflight 0.1: unknown cti_* fields must not trip a violation."""
    out = parse_generator_output(
        '{"verilog": "module m (input wire clk); always @(*) assert (1); endmodule",'
        ' "top_module": "m", "cti_state": [{"signal": "x", "value": "1"}],'
        ' "cti_explanation": "t"}')
    print(f"contract ok: parsed top_module={out.prop.top_module!r}, "
          "cti_* fields ignored without violation")


def assert_exemplar_pool(exemplars, proof_root=None):
    """Preflight 0.2: every exemplar must grade NECESSARY, or the run
    would teach the model to imitate a broken example. With `proof_root`,
    each exemplar's proofs are kept in <proof_root>/<name>."""
    for name, ex in exemplars.items():
        kw = dict(GRADE_KWARGS)
        if proof_root is not None:
            kw["workdir_root"] = Path(proof_root) / name
        with Spinner(f"grading exemplar {name}"):
            r = grade_triple_generated(json.dumps(ex), **kw)
        assert r.verdict is NecessityVerdict.NECESSARY, \
            f"exemplar {name}: {r.verdict.name} - {r.reason}"
        print(f"exemplar {name}: NECESSARY")
    print(f"exemplar pool ok ({len(exemplars)})")


def build_user_msg(readme, construct, style, pattern, scope, exemplar,
                   scale=None, trait=None):
    """The size seed and the design trait each get a section before the
    pattern seed, only when drawn: without them the message is exactly the
    old one."""
    msg = USER_TEMPLATE.format(
        readme=readme["readme"], construct=construct, style=style,
        pattern=pattern, scope=scope, exemplar=json.dumps(exemplar, indent=2))
    extra = ""
    if scale:
        extra += SIZE_SECTION.format(scale=scale)
    if trait:
        extra += TRAIT_SECTION.format(trait=trait)
    marker = "## Property pattern seed"
    return msg.replace(marker, extra + marker, 1) if extra else msg


IDEA_SCHEMA = {"type": "object", "properties": {"idea": {"type": "string"}},
               "required": ["idea"], "additionalProperties": False}


def call_model(user_msg, model=None, system=None, schema=None):
    """One API call (Anthropic direct, OpenRouter or OpenAI, per LLM_PROVIDER).
    Returns (raw_json_text or None, usage, stop). The default is the
    generator's own question: SYSTEM_PROMPT and the triple schema."""
    return llm_client.call_claude(
        model=model or MODEL, max_tokens=MAX_TOKENS,
        system=system or SYSTEM_PROMPT, user=user_msg,
        schema=schema or TRIPLE_SCHEMA, effort=EFFORT)


def _messages(system, user):
    return [{"role": "system", "content": system},
            {"role": "user", "content": user}]


def default_distill(log_path):
    """Training examples sit next to the run log they came from."""
    log = Path(log_path or LOG_PATH)
    return log.with_name("distill_" + log.name)


def seed_arguments(record, extras):
    """The inputs of one generator question, Formal Disco style: the README
    by name and full text, and every seed that shaped the question."""
    return {"repo": extras["readme"]["repo"],
            "readme": extras["readme"]["readme"],
            "construct": record["construct"], "scale": record.get("scale"),
            "trait": record.get("trait"),
            "pattern": record["pattern"], "scope": record["scope"],
            "style": record["style"], "exemplar_id": record["exemplar_id"]}


def _meta(record):
    keys = ("run_id", "attempt", "model", "effort", "prompt_version",
            "constructs_file", "seed_weights", "batch")
    return {k: record[k] for k in keys if k in record}


def calls_path(log_path):
    """Every API call of a run, next to its run log (llm_client.call_log)."""
    log = Path(log_path or LOG_PATH)
    return log.with_name("calls_" + log.name)


def proofs_dir(log_path):
    """Kept proof folders, next to the run log (9 Oct 2026, keep
    everything): <log stem>_proofs/. They travel with the log."""
    log = Path(log_path or LOG_PATH)
    return log.with_name(f"{log.stem}_proofs")


def design_proofs(log_path, record):
    """One design's proof folder: its path relative to the log's folder
    (what rows record, so it works on any machine) and its real path. Each
    check of the design gets a round inside it: r0, then r1, r2 per
    repair."""
    log = Path(log_path or LOG_PATH)
    rel = f"{proofs_dir(log).name}/{record['run_id']}_a{record['attempt']:03d}"
    return rel, log.parent / rel


def timed_out(j):
    """The checker ran out of time: a repair cannot fix that."""
    return j.get("verdict") == "INCONCLUSIVE" or \
        "TIMEOUT" in (j.get("reason") or "")


def dump(record, path=None):
    path = Path(path or LOG_PATH)
    path.parent.mkdir(exist_ok=True)
    try:
        line = json.dumps(record, default=str)
        with path.open("a") as f:
            f.write(line + "\n")
    except Exception as exc:
        # Never lose the artifact to a serialisation bug.
        print(f"LOG WRITE FAILED ({exc}); raw_json follows:", file=sys.stderr)
        print(record.get("raw_json"), file=sys.stderr)


class BalancedSampler:
    """Deal from a shuffled bag without replacement, reshuffling when the
    bag empties. Over N draws every item appears floor(N/len) or
    ceil(N/len) times — no zero-hit seeds, no triple-hits, so seed
    coverage is not a noise source in the diversity measurement."""

    def __init__(self, items, rng=None):
        """`rng`, a random.Random of the sampler's own, makes its deal
        depend on its seed alone; without one it draws from the shared
        random state, as before."""
        self.items = list(items)
        self.rng = rng
        self._bag = []

    def draw(self):
        if not self._bag:
            self._bag = (self.rng or random).sample(self.items,
                                                    len(self.items))
        return self._bag.pop()

    def draw2(self):
        a = self.draw()
        b = self.draw()
        while b == a:   # only possible across a reshuffle boundary
            b = self.draw()
        return [a, b]


def pool_rng(seed, pool):
    """Each pool's own random.Random under `seed` (None: no seed, the
    shared random state as before). One per pool, so a pool of another
    size, such as another example pool, never changes what the others
    deal: two runs with the same seed are paired try by try."""
    return None if seed is None else random.Random(f"{seed}:{pool}")


def make_samplers(exemplars, constructs, readmes, styles, patterns, scopes,
                  seed=None):
    return (BalancedSampler(readmes, pool_rng(seed, "readmes")),
            BalancedSampler(constructs, pool_rng(seed, "constructs")),
            BalancedSampler(styles, pool_rng(seed, "styles")),
            BalancedSampler(patterns, pool_rng(seed, "patterns")),
            BalancedSampler(scopes, pool_rng(seed, "scopes")),
            BalancedSampler(list(exemplars.items()),
                            pool_rng(seed, "exemplars")))


# Every fixed text the initiator can send: the rules, the question, its
# size and trait sections, the repair note and the two-step texts.
QUESTION_TEXTS = ("SYSTEM_PROMPT", "USER_TEMPLATE", "SIZE_SECTION",
                  "TRAIT_SECTION", "REPAIR_TEMPLATE", "IDEA_SYSTEM",
                  "IDEA_TEMPLATE", "IMPLEMENT_TEMPLATE", "NO_SIZE_SEED",
                  "NO_TRAIT_SEED")


def question_sha():
    """A fingerprint of the question: sha1 of the texts in QUESTION_TEXTS
    as this module sends them, joined by newlines, first 12 characters
    (14 Dec 2026). Two rows with the same fingerprint were asked in the
    same words, so two runs can be compared try by try; any edit to what
    is sent changes it. The seeds and files are recorded separately."""
    text = "\n".join(globals()[name] for name in QUESTION_TEXTS)
    return hashlib.sha1(text.encode()).hexdigest()[:12]


def sample_seeds(readme_s, construct_s, style_s, pattern_s, scope_s,
                 exemplar_s):
    readme = readme_s.draw()
    construct = construct_s.draw()
    style = style_s.draw()
    pattern = pattern_s.draw()
    scope = scope_s.draw()
    ex_id, exemplar = exemplar_s.draw()
    return readme, construct, style, pattern, scope, ex_id, exemplar


def plan_attempts(n, *, cmd, grade, model, constructs_path, scales_path,
                  even_seeds, traits_path=None, seed=None, patterns_path=None,
                  exemplars_path=None, readmes_path=None):
    """Draw every attempt's seeds and build its question, before any call.
    Returns (exemplars, run_id, [(record, user_msg, scope)]). With `seed`,
    every pool deals from its own random.Random (pool_rng): the same seed
    deals the same kinds, rule types, scopes, styles, traits, sizes and
    themes, whatever the example pool."""
    exemplars, constructs, readmes, styles, patterns, scopes = load_pools(
        constructs_path, even=even_seeds, patterns_path=patterns_path,
        exemplars_path=exemplars_path, readmes_path=readmes_path)
    scale_s = (BalancedSampler(_pool(Path(scales_path)),
                               pool_rng(seed, "scales"))
               if scales_path else None)
    trait_s = BalancedSampler(load_traits(traits_path),
                              pool_rng(seed, "traits"))
    files = {"seed": seed,
             "patterns_file": Path(patterns_path or "patterns.txt").name,
             "exemplars_file": Path(exemplars_path or "exemplars.json").name,
             "traits_file": Path(traits_path or TRAITS_PATH).name,
             "scales_file": Path(scales_path).name if scales_path else None,
             "question_sha": question_sha()}
    if readmes_path:
        files["readmes_file"] = Path(readmes_path).name
    if asking.sha():                # a synthlab run changed the question
        files["asking"] = asking.sha()
    # One id per invocation: attempts from different runs (one, grade-one,
    # pilot, the 200) all append to the same file and stay separable.
    # e.g. "2026-08-14_15h30m42s" (local wall clock; cmd is its own field).
    run_id = datetime.now().strftime("%Y-%m-%d_%Hh%Mm%Ss")
    serving = (endpoint_model()
               if os.environ.get("OPENROUTER_BASE_URL") else None)
    print(f"run_id: {run_id}"
          + (f"   serving: {serving}" if serving else ""))
    samplers = make_samplers(exemplars, constructs, readmes, styles,
                             patterns, scopes, seed=seed)
    plans = []
    for i in range(n):
        (readme, construct, style, pattern, scope, ex_id,
         exemplar) = sample_seeds(*samplers)
        scale = scale_s.draw() if scale_s else None
        trait = trait_s.draw()
        record = {
            "run_id": run_id,
            "cmd": cmd,
            "attempt": i,
            "graded": grade,
            "timestamp": datetime.now(timezone.utc).isoformat(),
            "model": llm_client.model_label(model), "effort": EFFORT,
            "served_model": serving,
            "temperature": "n/a: removed from the API on this model; "
                           "effort + seed rotation are the diversity knobs",
            "prompt_version": prompt_version(),
            "readme_id": readme["repo"], "construct": construct,
            "style": style, "pattern": pattern, "scope": scope,
            "trait": trait, "exemplar_id": ex_id, **files,
        }
        if constructs_path:
            record["constructs_file"] = Path(constructs_path).name
        if scale:
            record["scale"] = scale
        if even_seeds:
            record["seed_weights"] = "even"
        plans.append((record, build_user_msg(readme, construct, style,
                                             pattern, scope, exemplar, scale,
                                             trait),
                      scope, {"readme": readme, "exemplar": exemplar}))
    return exemplars, run_id, plans


def judge(raw_json, stop, scope, grade=True, label="", proof_root=None,
          spin=True):
    """The checker on one answer, the same on every path: no design
    (refused, cut off, unreadable), then the gates in order (scope, reset,
    plain facts; the last two since 22 Oct 2026), then the oracle.
    Returns verdict, reason, result and grading time (verdict None when
    grading is off). `proof_root` is where this check's proofs are kept."""
    out = {"verdict": None, "reason": None, "result": None,
           "grade_wall_s": None}
    if raw_json is None:
        out["verdict"] = {"refusal": "REFUSED",
                          "length": "TRUNCATED"}.get(stop, "UNPARSEABLE")
        return out
    triple = json.loads(raw_json)
    for verdict, reason in (("SCOPE_UNARMED", scope_gate(scope, triple)),
                            ("READS_RESET", reset_gate(triple)),
                            ("FACTS_NOT_PLAIN", facts_gate(triple))):
        if reason:
            return dict(out, verdict=verdict, reason=reason)
    if not grade:
        return out
    # seconds, before the proof takes minutes: a receiver that says ready
    # only after it sees valid must not freeze the design (8 Nov 2026,
    # freeze_check.py), when the run switches the check on. What it saw goes
    # in the log for every design, so a log can tell "nothing froze" from
    # "the check never ran"; with the check off the log is as before
    seen = {}
    if freeze_check.gate(seen, triple.get("verilog") or "",
                         triple.get("top_module") or "",
                         triple.get("clock") or "clk"):
        return dict(out, verdict="FREEZES", reason=seen["error"],
                    freeze_check=seen["freeze_check"])
    kept = ({"freeze_check": seen["freeze_check"]}
            if "freeze_check" in seen else {})
    t0 = time.monotonic()
    kw = dict(GRADE_KWARGS)
    if proof_root is not None:
        kw["workdir_root"] = proof_root
    # a run with one status line for everything turns this spinner off
    with (Spinner(f"{label} oracle grading") if spin
          else contextlib.nullcontext()):
        result = grade_triple_generated(raw_json, **kw)
    out = {"verdict": result.verdict.name, "reason": result.reason,
           "result": asdict(result),
           "grade_wall_s": round(time.monotonic() - t0, 2), **kept}
    if not RECHECK_TIMEOUT_S or not ran_out_of_time(result):
        return out
    # the time limit decided it: once more, never twice, with the longer
    # limit, the proofs in a "recheck" folder beside the first ones; the
    # second verdict stands and the first check is kept whole
    t0 = time.monotonic()
    kw["timeout_s"] = RECHECK_TIMEOUT_S
    if proof_root is not None:
        kw["workdir_root"] = Path(proof_root) / "recheck"
    with (Spinner(f"{label} checking again with a {RECHECK_TIMEOUT_S} s "
                  "limit") if spin else contextlib.nullcontext()):
        result = grade_triple_generated(raw_json, **kw)
    wall_s = round(time.monotonic() - t0, 2)
    return dict(out, verdict=result.verdict.name, reason=result.reason,
                result=asdict(result), grade_wall_s=wall_s,
                first_result={k: out[k] for k in ("verdict", "reason",
                                                  "grade_wall_s", "result")},
                rechecked=True, recheck_timeout_s=RECHECK_TIMEOUT_S,
                recheck_wall_s=wall_s)


def recheck_note(j):
    """What a status line adds for a design that was checked twice."""
    if not j.get("rechecked"):
        return ""
    return (f" (checked again with a {j['recheck_timeout_s']} s limit; the "
            f"first check said {j['first_result']['verdict']})")


def finish_attempt(i, record, raw_json, usage, stop, raw_text, *, grade,
                   show_raw, log_path, tally, distill_path=None, extras=None,
                   user_msg=None):
    """Everything after the model answered: the same for a direct call and
    a batch entry, so a batch design is judged exactly like any other.
    With a distill path, the answer is also saved as an `initiate`
    training example (distill_log.py)."""
    record["usage"] = usage
    if raw_json is not None:
        record["raw_json"] = raw_json
        if show_raw:
            print(json.dumps(json.loads(raw_json), indent=2))
    rel, root = design_proofs(log_path, record)
    record["proof_dir"] = rel
    j = judge(raw_json, stop, record["scope"], grade, label=f"[{i}]",
              proof_root=root / "r0")
    if "freeze_check" in j:
        record["freeze_check"] = j["freeze_check"]
    if raw_json is None:
        record["verdict"] = j["verdict"]
        record["raw_text"] = raw_text
        print(f"[{i}] {record['verdict']} - logged, continuing")
    elif j["verdict"] in GATE_VERDICTS:
        # turned away before the checker (scope, reset or plain facts)
        record["verdict"] = j["verdict"]
        record["reason"] = j["reason"]
        tally[j["verdict"]] = tally.get(j["verdict"], 0) + 1
        print(f"[{i}] {j['verdict']} - {j['reason'][:70]}")
    elif grade:
        record["grade_wall_s"] = j["grade_wall_s"]
        record["verdict"] = j["verdict"]
        record["reason"] = j["reason"]
        record["result"] = j["result"]
        record.update({k: j[k] for k in RECHECK_KEYS if k in j})
        tally[j["verdict"]] = tally.get(j["verdict"], 0) + 1
        print(f"[{i}] {j['verdict']:12s} ({record['grade_wall_s']}s) "
              f"- {j['reason'][:100]}" + recheck_note(j))
    dump(record, log_path)
    if distill_path and extras is not None and user_msg is not None:
        distill_log.record(distill_path, "initiate",
                           seed_arguments(record, extras),
                           raw_json if raw_json is not None else raw_text,
                           record.get("verdict"),
                           _messages(SYSTEM_PROMPT, user_msg),
                           reason=record.get("reason"),
                           proof_dir=f"{rel}/r0",
                           call={"usage": usage, "stop": stop,
                                 "batch_id": record.get("batch_id"),
                                 "custom_id": record.get("custom_id")},
                           **_meta(record))


def run_attempts(n, grade=True, show_raw=False, cmd="", constructs_path=None,
                 scales_path=None, log_path=None, model=None,
                 even_seeds=False, distill_path=None, traits_path=None,
                 seed=None, patterns_path=None, exemplars_path=None):
    """`constructs_path`, `scales_path` and `log_path` are the catalog run's
    (task 5): its own kinds, a size seed per attempt, and its own log, so
    its designs never enter the main corpus. `model` swaps the writer
    (Opus 5.5 is $4/$20 per million tokens against Opus 5's $5/$25);
    `even_seeds` draws each style, pattern and scope equally often.
    Unset, a run is as before, apart from the design trait every run has
    drawn since 21 Oct 2026."""
    model = model or MODEL
    exemplars, run_id, plans = plan_attempts(
        n, cmd=cmd, grade=grade, model=model, constructs_path=constructs_path,
        scales_path=scales_path, even_seeds=even_seeds,
        traits_path=traits_path, seed=seed, patterns_path=patterns_path,
        exemplars_path=exemplars_path)
    if grade:
        assert_exemplar_pool(exemplars, proof_root=proofs_dir(log_path)
                             / f"{run_id}_exemplars")
    tally = {}
    distill_path = distill_path or default_distill(log_path)
    with llm_client.call_log(calls_path(log_path)):
        _attempt_loop(plans, model, grade, show_raw, log_path, tally,
                      distill_path)
    if grade and tally:
        print("\nverdict distribution:", dict(sorted(tally.items())))


def _attempt_loop(plans, model, grade, show_raw, log_path, tally,
                  distill_path):
    for i, (record, user_msg, scope, extras) in enumerate(plans):
        try:
            with Spinner(f"[{i}] {llm_client.model_label(model)} writing a triple"):
                raw_json, usage, stop = call_model(user_msg, model=model)
        except Exception as exc:
            record["error"] = f"{type(exc).__name__}: {exc}"
            dump(record, log_path)
            print(f"[{i}] API error: {type(exc).__name__} - logged, continuing")
            time.sleep(5)
            continue
        finish_attempt(i, record, raw_json, usage, stop, llm_client.LAST_RAW,
                       grade=grade, show_raw=show_raw, log_path=log_path,
                       tally=tally, distill_path=distill_path, extras=extras,
                       user_msg=user_msg)


# --- batch mode (8 Oct 2026): the same questions through the Message
# Batches API at half price. Every question and its seeds are saved in a
# manifest BEFORE the batch is sent, so a crash can never lose paid work;
# answers are judged by finish_attempt, exactly like direct ones, and
# `collect` can be re-run safely: answers already logged are skipped.

def run_batch(n, grade=True, cmd="", constructs_path=None, scales_path=None,
              log_path=None, model=None, even_seeds=False, poll_s=60,
              distill_path=None, traits_path=None, seed=None,
              patterns_path=None, exemplars_path=None):
    model = model or MODEL
    exemplars, run_id, plans = plan_attempts(
        n, cmd=cmd, grade=grade, model=model, constructs_path=constructs_path,
        scales_path=scales_path, even_seeds=even_seeds,
        traits_path=traits_path, seed=seed, patterns_path=patterns_path,
        exemplars_path=exemplars_path)
    log = Path(log_path or LOG_PATH)
    if grade:
        assert_exemplar_pool(exemplars, proof_root=proofs_dir(log)
                             / f"{run_id}_exemplars")
    manifest = log.parent / f"batch_{run_id}.json"
    attempts = [{"custom_id": f"a{i:04d}", "record": record,
                 "user_msg": user_msg, "extras": extras}
                for i, (record, user_msg, _, extras) in enumerate(plans)]
    m = {"run_id": run_id, "log": str(log), "model": model, "grade": grade,
         "distill": str(distill_path or default_distill(log)),
         "max_tokens": MAX_TOKENS, "effort": EFFORT, "batch_id": None,
         "attempts": attempts}
    manifest.parent.mkdir(parents=True, exist_ok=True)
    manifest.write_text(json.dumps(m, indent=1))
    print(f"{len(attempts)} questions saved -> {manifest}")
    items = [(a["custom_id"], llm_client.request_kwargs(
        model=model, max_tokens=MAX_TOKENS, user=a["user_msg"],
        system=SYSTEM_PROMPT, schema=TRIPLE_SCHEMA, effort=EFFORT))
        for a in attempts]
    m["batch_id"] = llm_client.batch_submit(items)
    m["submitted"] = datetime.now(timezone.utc).isoformat()
    manifest.write_text(json.dumps(m, indent=1))
    print(f"batch {m['batch_id']} sent; if this stops, resume with:\n"
          f"  venv/bin/python initiator/run.py collect --manifest {manifest}")
    collect(manifest, poll_s=poll_s)


def collect(manifest, poll_s=60):
    """Wait for the batch to end, then judge and log every answer not
    already in the log."""
    manifest = Path(manifest)
    m = json.loads(manifest.read_text())
    if not m.get("batch_id"):
        sys.exit(f"{manifest.name} was never sent: no batch id, nothing paid")
    spinner = Spinner(f"waiting for batch {m['batch_id']}")
    with spinner:
        while True:
            status, counts = llm_client.batch_status(m["batch_id"])
            done = counts.get("succeeded", 0) + counts.get("errored", 0) + \
                counts.get("canceled", 0) + counts.get("expired", 0)
            spinner.label = (f"batch {m['batch_id']}: {status}, {done} of "
                             f"{len(m['attempts'])} answered (checks every "
                             f"{poll_s}s)")
            if status == "ended":
                break
            time.sleep(poll_s)
    print(f"batch {m['batch_id']} ended: {counts}", flush=True)
    log = Path(m["log"])
    done = set()
    if log.exists():
        for line in log.read_text().splitlines():
            try:
                r = json.loads(line)
            except json.JSONDecodeError:
                continue
            if r.get("batch_id") == m["batch_id"]:
                done.add(r.get("custom_id"))
    results = dict(llm_client.batch_results(m["batch_id"]))
    tally, spent = {}, {"input": 0, "output": 0}
    for i, a in enumerate(m["attempts"]):
        cid = a["custom_id"]
        if cid in done:
            continue
        record = dict(a["record"], batch=True, batch_id=m["batch_id"],
                      custom_id=cid)
        # a fifth item, Anthropic's reason for a refusal, since 26 Oct 2026
        stop, text, usage, raw, *reason = results.get(
            cid, ("error:no_result", None, {"input": 0, "output": 0}, None))
        spent["input"] += usage.get("input", 0)
        spent["output"] += usage.get("output", 0)
        llm_client.append_call(calls_path(log), {
            "started": m.get("submitted"), "provider": "anthropic",
            "model": m["model"], "batch": True, "batch_id": m["batch_id"],
            "custom_id": cid, "seconds": None,
            "request": llm_client.request_kwargs(
                model=m["model"], max_tokens=m["max_tokens"],
                user=a["user_msg"], system=SYSTEM_PROMPT,
                schema=TRIPLE_SCHEMA, effort=m["effort"]),
            "raw": raw, "stop": stop, "usage": usage,
            "refusal": reason[0] if reason else None})
        if stop.startswith("error"):
            record["usage"] = usage
            record["error"] = f"batch {stop}"
            dump(record, log)
            print(f"[{i}] {record['error']} - logged, continuing")
            continue
        finish_attempt(i, record, text, usage, stop, raw, grade=m["grade"],
                       distill_path=m.get("distill"), extras=a.get("extras"),
                       user_msg=a["user_msg"],
                       show_raw=False, log_path=log, tally=tally)
    if tally:
        print("\nverdict distribution:", dict(sorted(tally.items())))
    print(f"this collect: {spent['input']:,} in, {spent['output']:,} out = "
          f"${llm_client.dollars(m['model'], spent['input'], spent['output'], batch=True):.2f}"
          " at batch price")


# --- two-step and self-repairing generation (8 Oct 2026) --------------------
# Formal Disco's idea -> implement split and its self-repairing generator,
# on our contract. Per design, in order: (two-step only) the idea call; the
# design call; the checker; then up to `repairs` rounds that hand back what
# the checker found and ask for the complete corrected design. Each call is
# also saved as a training example in Formal Disco's shape (distill_log):
#   one-step, no repairs   initiate   the answer as given
#   one-step, repairs      generate   the ORIGINAL question -> the final design
#   two-step               idea       the idea as the model sent it, counted a
#                                     success only when its implementation
#                                     passed (Formal Disco's rule)
#                          implement  the idea -> the FIRST design, judged on
#                                     its own; fixes are repair examples
#                                     (Formal Disco's rule, 9 Oct 2026)
#   every repair round     repair     design + checker findings -> new design
# A check that ran out of time is never sent for repair (a repair cannot
# fix the checker's clock) and its example is saved as an error. Every
# check keeps its proof folder, one round per check (proofs_dir).
# Designs run in parallel threads, so with batch=True every call goes
# through llm_client's batch gate at half price; checking is limited to a
# few at a time so a returning batch cannot overload the machine and push
# checks past their time limit.

# 12000 since 9 Oct 2026 (was 4000): a 32-bit, 8-entry design already gave a
# 15,096-character counterexample, so bigger designs lost what broke
NOTES_CAP = 12000


class PipelineStatus:
    """What every design of a two-step or self-repair run is doing, for one
    status line (9 Oct 2026: these runs went silent while a batch was out,
    sometimes for many minutes). Batches out are read from the manifests
    the batch gate writes; spend from the records' usage."""
    def __init__(self, n, model, batch, manifest_dir):
        self.n, self.model, self.batch = n, model, batch
        self.manifest_dir = Path(manifest_dir) if manifest_dir else None
        self.started = datetime.now(timezone.utc)
        self.records = []
        self.spinner = None
        self._stage = {}
        self._lock = threading.Lock()
        self._batches = (float("-inf"), "")

    def set(self, i, stage):
        """stage: writing (waiting for the model), checking or done."""
        with self._lock:
            self._stage[i] = stage

    def say(self, text):
        (self.spinner.say if self.spinner else print)(text)

    def _batch_text(self, force=False):
        if not self.batch or self.manifest_dir is None:
            return ""
        now = time.monotonic()
        if not force and now - self._batches[0] < 2:
            return self._batches[1]
        out, oldest = 0, 0.0
        for f in self.manifest_dir.glob("batch_*.json"):
            try:
                m = json.loads(f.read_text())
                created = datetime.fromisoformat(m["created"])
            except (OSError, ValueError, KeyError, TypeError):
                continue
            if created < self.started or m.get("ended") or m.get("error"):
                continue
            out += 1
            oldest = max(oldest, (datetime.now(timezone.utc)
                                  - created).total_seconds())
        text = (f"{out} batch{'es' if out > 1 else ''} out for "
                f"{int(oldest) // 60}:{int(oldest) % 60:02d}" if out else "")
        self._batches = (now, text)
        return text

    def label(self, force=False):
        with self._lock:
            stages = [self._stage.get(i, "queued") for i in range(self.n)]
        count = lambda s: sum(x == s for x in stages)            # noqa: E731
        line = (f"{self.n} designs: {count('writing')} waiting for the "
                f"model, {count('checking')} being checked, {count('done')} "
                "done")
        if count("queued"):
            line += f", {count('queued')} not started"
        parts = [line]
        batches = self._batch_text(force)
        if batches:
            parts.append(batches)
        spent_in = sum((r.get("usage") or {}).get("input", 0)
                       for r in self.records)
        spent_out = sum((r.get("usage") or {}).get("output", 0)
                        for r in self.records)
        # at the price of the model actually called (8 Nov 2026: GPT-6.1
        # Sol's words were priced as Opus 5.5's, twice what was spent)
        cost = llm_client.dollars(llm_client.model_label(self.model),
                                  spent_in, spent_out, batch=self.batch)
        parts.append(f"${cost:.2f} so far")
        return " | ".join(parts)


def _full_log(run):
    """The whole proof log when it was kept, else the 40-line excerpt."""
    path = run.get("log_path")
    try:
        if path and Path(path).exists():
            return Path(path).read_text(errors="replace")
    except OSError:
        pass
    return run.get("log_excerpt") or ""


def checker_notes(verdict, reason, result):
    """What the checker found, for a repair question: the verdict and its
    reason, each leg's reason, the counterexample trace, and any error
    lines from the proof logs. A cover run's trace shows a condition being
    reached, not a failure, so it is left out (9 Oct 2026)."""
    parts = [f"Verdict: {verdict}", f"Reason: {reason or '(none given)'}"]
    for leg in ("with_invariants", "without_invariants"):
        info = (result or {}).get(leg) or {}
        if info.get("reason"):
            parts.append(f"{leg.replace('_', ' ')}: {info['reason']}")
        for run in info.get("runs") or []:
            if run.get("trace_text") and run.get("mode") != "cover":
                parts.append(f"Counterexample ({leg.replace('_', ' ')}):\n"
                             f"{run['trace_text']}")
            errors = [l.strip() for l in _full_log(run).splitlines()
                      if "ERROR" in l or "error:" in l]
            if errors:
                parts.append("Tool errors:\n" + "\n".join(errors[:6]))
    return "\n\n".join(parts)[:NOTES_CAP]


def _add(usage, more):
    usage["input"] += (more or {}).get("input", 0)
    usage["output"] += (more or {}).get("output", 0)


def _step(user_msg, model, system=None, schema=None):
    """One call plus what the client recorded about it: (answer, usage,
    stop, call info, raw text). The raw text is kept even when there is no
    usable answer (a refusal, a cut-off reply)."""
    before = llm_client.last_call()
    t0 = time.monotonic()
    raw, usage, stop = call_model(user_msg, model=model, system=system,
                                  schema=schema)
    after = llm_client.last_call()
    entry = after if after is not None and after is not before else None
    info = {"usage": usage, "stop": stop,
            "seconds": entry["seconds"] if entry and entry.get("seconds")
            is not None else round(time.monotonic() - t0, 2),
            "batch_id": (entry or {}).get("batch_id"),
            "custom_id": (entry or {}).get("custom_id")}
    return raw, usage, stop, info, (entry or {}).get("raw", raw)


def design_pipeline(i, record, user_msg, extras, *, mode, repairs, model,
                    grade, log_path, distill_path, slots, tally, lock,
                    status=None):
    stage = status.set if status else (lambda i, s: None)
    say = status.say if status else print
    usage = {"input": 0, "output": 0}
    record.update(mode=mode, usage=usage)
    stage(i, "writing")
    rel, root = design_proofs(log_path, record)
    record["proof_dir"] = rel
    # filled in as the design goes, so a crash keeps the rounds already done
    history = record["history"] = []
    seeds = seed_arguments(record, extras)
    meta = lambda: _meta(record)                               # noqa: E731
    if mode == "two-step":
        idea_user = IDEA_TEMPLATE.format(
            repo=extras["readme"]["repo"], readme=extras["readme"]["readme"],
            construct=record["construct"],
            scale=record.get("scale") or NO_SIZE_SEED,
            trait=record.get("trait") or NO_TRAIT_SEED,
            pattern=record["pattern"], scope=record["scope"],
            style=record["style"])
        raw, u, stop, idea_call, idea_raw = _step(
            idea_user, model, system=IDEA_SYSTEM, schema=IDEA_SCHEMA)
        _add(usage, u)
        record["idea_call"] = idea_call
        idea = json.loads(raw).get("idea") if raw else None
        if not idea:
            record["verdict"] = {"refusal": "REFUSED", "length": "TRUNCATED"
                                 }.get(stop, "UNPARSEABLE")
            record["failed_step"] = "idea"
            record["raw_text"] = idea_raw
            stage(i, "done")
            dump(record, log_path)
            distill_log.record(distill_path, "idea", seeds, idea_raw,
                               record["verdict"],
                               _messages(IDEA_SYSTEM, idea_user),
                               call=idea_call, chain_usage=usage, **meta())
            return record
        record["idea"] = idea
        first_kind, first_args = "implement", {
            "idea": idea, "exemplar_id": record["exemplar_id"]}
        first_user = IMPLEMENT_TEMPLATE.format(
            idea=idea, scale=record.get("scale") or NO_SIZE_SEED,
            trait=record.get("trait") or NO_TRAIT_SEED,
            exemplar=json.dumps(extras["exemplar"], indent=2))
    else:
        first_kind = "generate" if repairs else "initiate"
        first_args, first_user = seeds, user_msg

    current, u, stop, last_call, raw_text = _step(first_user, model)
    _add(usage, u)
    with slots:
        stage(i, "checking")
        j = judge(current, stop, record["scope"], grade, label=f"[{i}]",
                  proof_root=root / "r0", spin=status is None)
    stage(i, "writing")
    history.append(dict(j, design=current if current is not None else raw_text,
                        call=last_call, proof_dir=f"{rel}/r0"))
    # the first answer and its own result: Formal Disco's implement example
    first = {"answer": current if current is not None else raw_text,
             "verdict": j["verdict"], "reason": j["reason"], "call": last_call}
    attempt = 0
    while j["verdict"] != "NECESSARY" and current is not None \
            and attempt < repairs:
        if timed_out(j):
            record["repair_skipped"] = ("the checker ran out of time; a "
                                        "repair cannot fix that")
            break
        notes = checker_notes(j["verdict"], j["reason"], j["result"])
        pretty = json.dumps(json.loads(current), indent=2)
        repair_user = REPAIR_TEMPLATE.format(triple=pretty, notes=notes)
        try:
            new, u, stop, call, new_raw = _step(repair_user, model)
        except llm_client.SpendStop:
            record["repair_skipped"] = "the run's money was spent"
            break
        _add(usage, u)
        attempt += 1
        with slots:
            stage(i, "checking")
            jn = judge(new, stop, record["scope"], grade, label=f"[{i}]",
                       proof_root=root / f"r{attempt}", spin=status is None)
        stage(i, "writing")
        distill_log.record(distill_path, "repair",
                           {"triple": current, "notes": notes},
                           new if new is not None else new_raw, jn["verdict"],
                           _messages(SYSTEM_PROMPT, repair_user),
                           reason=jn["reason"], repair_round=attempt,
                           proof_dir=f"{rel}/r{attempt}", call=call, **meta())
        history.append(dict(jn, design=new if new is not None else new_raw,
                            call=call, proof_dir=f"{rel}/r{attempt}"))
        if new is None:
            break                       # nothing new to judge or repair
        current, j, last_call = new, jn, call

    record.update(verdict=j["verdict"], reason=j["reason"], result=j["result"],
                  grade_wall_s=j["grade_wall_s"], repair_attempts=attempt)
    if "freeze_check" in j:             # the final design's, as each round's
        record["freeze_check"] = j["freeze_check"]
    record.update({k: j[k] for k in RECHECK_KEYS if k in j})
    if current is not None:
        record["raw_json"] = current
    else:
        record["raw_text"] = raw_text
    dump(record, log_path)
    if first_kind == "generate":
        # the self-repairing generator: the question -> its final design
        distill_log.record(distill_path, "generate", first_args,
                           current if current is not None else raw_text,
                           j["verdict"], _messages(SYSTEM_PROMPT, first_user),
                           reason=j["reason"], repair_attempts=attempt,
                           proof_dir=rel, call=last_call, chain_usage=usage,
                           **meta())
    else:
        distill_log.record(distill_path, first_kind, first_args,
                           first["answer"], first["verdict"],
                           _messages(SYSTEM_PROMPT, first_user),
                           reason=first["reason"], repair_attempts=attempt,
                           proof_dir=f"{rel}/r0", call=first["call"],
                           chain_usage=usage, **meta())
    if mode == "two-step":
        # as the model sent it (JSON), counted good only if its first design
        # passed
        distill_log.record(distill_path, "idea", seeds, idea_raw,
                           first["verdict"], _messages(IDEA_SYSTEM, idea_user),
                           reason=first["reason"], proof_dir=f"{rel}/r0",
                           call=record["idea_call"], chain_usage=usage,
                           **meta())
    with lock:
        tally[j["verdict"]] = tally.get(j["verdict"], 0) + 1
    stage(i, "done")
    say(f"[{i}] {mode:9s} {str(j['verdict']):12s} after {attempt} "
        f"repair(s)" + (" (checker ran out of time)"
                        if record.get("repair_skipped") else "")
        + recheck_note(j))
    return record


def run_pipeline(n, *, mode="initiate", repairs=0, workers=8, batch=False,
                 grade_slots=None, flush_after=30.0, grade=True, cmd="",
                 constructs_path=None, scales_path=None, log_path=None,
                 model=None, even_seeds=False, distill_path=None,
                 traits_path=None, seed=None, patterns_path=None,
                 exemplars_path=None, readmes_path=None):
    from concurrent.futures import ThreadPoolExecutor
    if mode not in ("initiate", "two-step"):
        raise ValueError(f"mode must be initiate or two-step, not {mode!r}")
    model = model or MODEL
    exemplars, run_id, plans = plan_attempts(
        n, cmd=cmd, grade=grade, model=model, constructs_path=constructs_path,
        scales_path=scales_path, even_seeds=even_seeds,
        traits_path=traits_path, seed=seed, patterns_path=patterns_path,
        exemplars_path=exemplars_path)
    log = Path(log_path or LOG_PATH)
    if grade:
        assert_exemplar_pool(exemplars, proof_root=proofs_dir(log)
                             / f"{run_id}_exemplars")
    distill_path = distill_path or default_distill(log)
    slots = threading.BoundedSemaphore(
        grade_slots or max(1, (os.cpu_count() or 4) - 2))
    tally, lock = {}, threading.Lock()
    gate = contextlib.nullcontext()
    if batch:
        gate = llm_client.batch_gate(flush_after_s=flush_after, poll_s=60,
                                     manifest_dir=log.parent / "batches")
    for record, *_ in plans:
        record["repairs_allowed"] = repairs
        if batch:
            record["batch"] = True

    status = PipelineStatus(len(plans), model, batch,
                            log.parent / "batches" if batch else None)
    status.records = [record for record, *_ in plans]

    def one(item):
        i, (record, user_msg, scope, extras) = item
        try:
            return design_pipeline(
                i, record, user_msg, extras, mode=mode, repairs=repairs,
                model=model, grade=grade, log_path=log,
                distill_path=distill_path, slots=slots, tally=tally, lock=lock,
                status=status)
        except llm_client.SpendStop as stop:
            # nothing was asked, so this is no try and has no log line
            status.set(i, "done")
            status.say(f"[{i}] not asked: {stop}")
            return None
        except Exception as exc:
            # the rounds already done stay in record["history"]
            record["error"] = f"{type(exc).__name__}: {exc}"
            record["traceback"] = traceback.format_exc()
            dump(record, log)
            status.set(i, "done")
            status.say(f"[{i}] error: {record['error'][:120]} - logged, "
                       "continuing")
            return record

    with llm_client.call_log(calls_path(log)), gate:
        with Spinner(status.label) as spinner:
            status.spinner = spinner
            with ThreadPoolExecutor(max_workers=max(1, workers)) as ex:
                out = [r for r in ex.map(one, list(enumerate(plans)))
                       if r is not None]
        status.spinner = None
    if tally:
        print("\nverdict distribution:", dict(sorted(tally.items(),
                                                       key=lambda kv: str(kv[0]))))
    spent = {"input": sum(r["usage"]["input"] for r in out if r.get("usage")),
             "output": sum(r["usage"]["output"] for r in out if r.get("usage"))}
    called = llm_client.model_label(model)     # the model actually called
    print(f"tokens: {spent['input']:,} in, {spent['output']:,} out = $"
          f"{llm_client.dollars(called, spent['input'], spent['output'], batch=batch):.2f}"
          + (" at batch price" if batch else ""))
    return out

def main():
    p = argparse.ArgumentParser(description=__doc__)
    sub = p.add_subparsers(dest="cmd", required=True)
    sub.add_parser("check-contract")
    check_ex = sub.add_parser("check-exemplars")
    check_ex.add_argument("--exemplars", default=None,
                          help="example pool to check instead of "
                               "exemplars.json")
    sub.add_parser("one")
    sub.add_parser("grade-one")
    pilot = sub.add_parser("pilot")
    pilot.add_argument("--n", type=int, default=10)
    pilot.add_argument("--constructs", default=None,
                       help="kinds file to draw from instead of constructs.txt")
    pilot.add_argument("--scales", default=None,
                       help="size seeds, one drawn per attempt")
    pilot.add_argument("--log", default=None,
                       help="attempts log to write instead of logs/attempts.jsonl")
    pilot.add_argument("--batch", action="store_true",
                       help="send the questions as batches at half price")
    pilot.add_argument("--mode", choices=["initiate", "two-step"],
                       default="initiate",
                       help="initiate: one step (as before); two-step: an "
                            "idea call, then the design")
    pilot.add_argument("--repairs", type=int, default=0,
                       help="self-repair rounds after a rejected design")
    pilot.add_argument("--workers", type=int, default=8,
                       help="designs worked on at once (two-step/repairs)")
    pilot.add_argument("--grade-slots", type=int, default=None,
                       help="designs checked at once (default: cores - 2)")
    pilot.add_argument("--flush-after", type=float, default=30.0,
                       help="with --batch in the pipeline: send waiting "
                            "questions after this many quiet seconds")
    pilot.add_argument("--distill-log", default=None,
                       help="training examples file (default: next to --log)")
    pilot.add_argument("--even-seeds", action="store_true",
                       help="draw each style, pattern and scope equally "
                            "often (a --patterns file keeps its own weights)")
    pilot.add_argument("--seed", type=int, default=None,
                       help="each seed pool deals from its own random "
                            "state under this number: the same number deals "
                            "the same seeds try by try, whatever the "
                            "example pool (14 Dec 2026); unset, as before")
    pilot.add_argument("--patterns", default=None,
                       help="rule-type file to draw from instead of "
                            "patterns.txt; its repeated lines are kept")
    pilot.add_argument("--exemplars", default=None,
                       help="worked example pool instead of exemplars.json")
    pilot.add_argument("--readmes", default=None,
                       help="project themes instead of readmes.jsonl (with "
                            "--repairs or --mode two-step)")
    pilot.add_argument("--model", default=None,
                       help=f"model that writes the designs (default {MODEL})")
    pilot.add_argument("--freeze-check", action="store_true",
                       help="turn away a design that a receiver saying ready "
                            "only after it sees valid freezes for good "
                            "(freeze_check.py, 8 Nov 2026); off, as before")
    pilot.add_argument("--recheck-timeout-s", type=int, default=0,
                       metavar="S",
                       help="check a design that ran out of time once more "
                            "with this many seconds (the extender uses 900); "
                            "0, the default, is no second check, as before")
    pilot.add_argument("--traits", default=None,
                       help="design traits file to draw from instead of "
                            "design_traits.txt (8 Nov 2026: a trial that "
                            "wants more of one trait)")

    col = sub.add_parser("collect")
    col.add_argument("--manifest", required=True,
                     help="the batch_<run_id>.json a batch run wrote")

    args = p.parse_args()
    if args.cmd == "check-contract":
        check_contract()
    elif args.cmd == "check-exemplars":
        assert_exemplar_pool(load_pools(exemplars_path=args.exemplars)[0])
    elif args.cmd == "one":
        run_attempts(1, grade=False, show_raw=True, cmd="one")
    elif args.cmd == "grade-one":
        run_attempts(1, grade=True, show_raw=True, cmd="grade-one")
    elif args.cmd == "pilot":
        first_s = GRADE_KWARGS["timeout_s"]
        if args.recheck_timeout_s < 0 or \
                0 < args.recheck_timeout_s <= first_s:
            p.error("--recheck-timeout-s must be 0 (no second check) or "
                    f"longer than the first check's {first_s} s")
        global RECHECK_TIMEOUT_S
        RECHECK_TIMEOUT_S = args.recheck_timeout_s
        freeze_check.ON = args.freeze_check
        common = dict(grade=True, cmd="pilot", constructs_path=args.constructs,
                      scales_path=args.scales, log_path=args.log,
                      model=args.model, even_seeds=args.even_seeds,
                      distill_path=args.distill_log, traits_path=args.traits,
                      seed=args.seed, patterns_path=args.patterns,
                      exemplars_path=args.exemplars)
        if args.mode == "two-step" or args.repairs > 0:
            run_pipeline(args.n, mode=args.mode, repairs=args.repairs,
                         workers=args.workers, batch=args.batch,
                         grade_slots=args.grade_slots,
                         flush_after=args.flush_after,
                         readmes_path=args.readmes, **common)
        else:
            if args.readmes:
                p.error("--readmes needs --repairs or --mode two-step")
            run = run_batch if args.batch else run_attempts
            run(args.n, **common)
    elif args.cmd == "collect":
        collect(args.manifest)


if __name__ == "__main__":
    main()
