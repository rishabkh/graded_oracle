"""Orchestration: two sequenced sby runs combined by the decision table.

One sby invocation per mode — never a multi-task .sby file, whose OR'd
return codes would re-create the exact ambiguity this oracle exists to
eliminate. ERROR/TIMEOUT are non-verdicts; PROVEN is never granted
without completed, fully-accounted cover evidence.
"""
from __future__ import annotations

import shutil
import tempfile
from pathlib import Path

from .contract import ContractViolation, parse_generator_output
from .depth import suggest_cover_depth
from .inject import (InjectionError, inject_covers, inject_invariants,
                     strip_assertions)
from .parse import (parse_assert_failures, parse_cover_log,
                    parse_induction_status, tail)
from .same_design import CouldNotCheck, OutOfTime, design_problem
from .sby import DEFAULT_ENGINE, PDR_ENGINE, SbyOutcome, run_sby, sby_available
from .trace import summarize_vcd
from .types import (GradeResult, NecessityVerdict, PropertyInfo, RunEvidence,
                    Tier, TripleResult)

NA_NOTE = "vacuity_check: not_applicable (no antecedent)"
SANITY_NOTE = ("sanity_cover_unreached: instrument suspect — "
               "distrust the vacuity verdict for this design")
# sby runs base case and induction in parallel and reports the WORSE
# status, so a fast induction FAIL under a slow base case surfaces as
# rc=8. The engine's own status line preserves the definitive answer.
INDUCTION_FAIL_NOTE = (
    "induction_failed_before_timeout: induction returned FAIL before the "
    "base case finished — definitive 'did not prove' for necessity "
    "(CTI in evidence)")


def ran_out_of_time(result) -> bool:
    """Did this verdict of the checker come from its time limit? The proof
    with the facts ran out of time (NOT_PROVEN), or the proof without them
    did (INCONCLUSIVE). A false property, a proof that did not close, a
    tool failure or a format error did not. Nor did a proof whose
    induction step had already failed when the time ran out (the checker's
    induction_failed_before_timeout note): more time cannot make it close.

    The extender has asked this since 21 Oct 2026 before it checks a step
    again with a longer limit; the initiator asks it too since 16 Nov 2026,
    so the rule lives here, one copy for both."""
    leg = {"NOT_PROVEN": result.with_invariants,
           "INCONCLUSIVE": result.without_invariants}.get(result.verdict.name)
    if leg is None or leg.tier.name != "TIMEOUT":
        return False
    return not any(str(note).startswith("induction_failed_before_timeout")
                   for run in leg.runs for note in run.notes)


def _evidence(mode: str, out: SbyOutcome, depth: int, *,
              timeout_source: str | None = None) -> RunEvidence:
    ev = RunEvidence(
        mode=mode, rc=out.rc, depth=depth, engine=out.engine,
        duration_s=out.duration_s, workdir=out.workdir,
        log_excerpt=tail(out.log_text), trace_paths=out.trace_paths,
        timeout_source=timeout_source, log_path=out.log_path,
        failed_assert_lines=sorted(parse_assert_failures(out.log_text)))
    if out.trace_paths:
        # A .vcd cannot go in a prompt; render the trace as text. A
        # rendering failure is noted, never fatal — the .vcd path stays.
        # A cover trace shows the condition being reached, not a failure.
        try:
            ev.trace_text = summarize_vcd(
                out.trace_paths[0],
                final_label="cover reached" if mode == "cover" else "failure")
        except Exception as exc:
            ev.notes.append(f"trace summary unavailable: {exc}")
    return ev


def grade(verilog_file: Path | str, prop: PropertyInfo, *,
          depth: int = 20, timeout_s: int = 300,
          workdir_root: Path | None = None,
          keep_workdirs: bool = True,
          cover_depth: int | str | None = None,
          pdr_timeout_s: int | None = None) -> GradeResult:
    """`cover_depth` (an int, or "auto" to read it off the design with
    oracle.depth.suggest_cover_depth) lets the cover pass look further
    for conditions unreached in `depth` steps, before the pdr check; None
    keeps the old single pass. `pdr_timeout_s` limits the rc=4 pdr second
    opinion (which can only turn NOT_INDUCTIVE into FALSE), the sanity
    reachability check (a warning only) and the deeper cover look (which
    can only add "reached"); none of them can make a design pass. None
    means `timeout_s`."""
    result = _grade(Path(verilog_file), prop, depth, timeout_s,
                    Path(workdir_root) if workdir_root is not None
                    else Path(__file__).resolve().parent.parent / "runs",
                    cover_depth=cover_depth,
                    pdr_timeout_s=pdr_timeout_s or timeout_s)
    if not keep_workdirs:
        for ev in result.runs:
            shutil.rmtree(ev.workdir.parent, ignore_errors=True)
            ev.notes.append("workdir removed (keep_workdirs=False)")
    return result


def grade_generated(output_text: str, *,
                    depth: int = 20, timeout_s: int = 300,
                    workdir_root: Path | None = None,
                    keep_workdirs: bool = True,
                    cover_depth: int | str | None = None,
                    pdr_timeout_s: int | None = None) -> GradeResult:
    """Grade raw generator (LLM) output: one JSON object per attempt.

    Malformed output is a contract violation and grades ERROR — a
    non-verdict the loop can route — never an exception. sby is not
    invoked for output that fails the contract.
    """
    try:
        gen = parse_generator_output(output_text)
    except ContractViolation as exc:
        return GradeResult(Tier.ERROR,
                           f"generator output contract violation: {exc}")
    with tempfile.TemporaryDirectory() as td:
        sv = Path(td) / f"{gen.prop.top_module}.sv"
        sv.write_text(gen.verilog)
        return grade(sv, gen.prop, depth=depth, timeout_s=timeout_s,
                     workdir_root=workdir_root, keep_workdirs=keep_workdirs,
                     cover_depth=cover_depth, pdr_timeout_s=pdr_timeout_s)


def grade_triple_generated(output_text: str, *,
                           depth: int = 20, timeout_s: int = 300,
                           workdir_root: Path | None = None,
                           keep_workdirs: bool = True,
                           cover_depth: int | str | None = None,
                           pdr_timeout_s: int | None = None) -> TripleResult:
    """Necessity-check raw generator output (see grade_generated)."""
    try:
        gen = parse_generator_output(output_text)
    except ContractViolation as exc:
        err = GradeResult(Tier.ERROR,
                          f"generator output contract violation: {exc}")
        return TripleResult(NecessityVerdict.NOT_PROVEN, err.reason,
                            with_invariants=err)
    with tempfile.TemporaryDirectory() as td:
        sv = Path(td) / f"{gen.prop.top_module}.sv"
        sv.write_text(gen.verilog)
        return grade_triple(sv, gen.prop, depth=depth, timeout_s=timeout_s,
                            workdir_root=workdir_root,
                            keep_workdirs=keep_workdirs,
                            cover_depth=cover_depth,
                            pdr_timeout_s=pdr_timeout_s)


def grade_triple(verilog_file: Path | str, prop: PropertyInfo, *,
                 depth: int = 20, timeout_s: int = 300,
                 workdir_root: Path | None = None,
                 keep_workdirs: bool = True,
                 cover_depth: int | str | None = None,
                 pdr_timeout_s: int | None = None) -> TripleResult:
    """The necessity criterion: grade twice, with and without invariants.

    A triple is Stage-4-worthy only if the strengthening is load-bearing:
    PROVEN with the invariants injected AND NOT_INDUCTIVE with them
    stripped. PROVEN both ways means the invariant was decorative — the
    plumbing worked but the premise wasn't tested.

    The without-run strips the antecedents too: its only job is "does
    induction close unaided", so the cover stage would be wasted compute.
    """
    kwargs = dict(depth=depth, timeout_s=timeout_s,
                  keep_workdirs=keep_workdirs, cover_depth=cover_depth,
                  pdr_timeout_s=pdr_timeout_s)
    # each leg in its own folder, so a kept proof says which leg it was
    # (both legs' files share one name)
    root = (Path(workdir_root) if workdir_root is not None
            else Path(__file__).resolve().parent.parent / "runs")
    if not prop.invariants:
        return TripleResult(NecessityVerdict.NO_INVARIANTS,
                            "no invariants supplied — nothing to test "
                            "necessity of")

    verilog_file = Path(verilog_file)
    if not verilog_file.is_file():
        err = GradeResult(Tier.ERROR,
                          f"verilog file not found: {verilog_file}")
        return TripleResult(NecessityVerdict.NOT_PROVEN, err.reason,
                            with_invariants=err)
    try:
        inj = inject_invariants(verilog_file.read_text(), prop.top_module,
                                prop.invariants)
    except InjectionError as exc:
        err = GradeResult(Tier.ERROR, f"invariant injection failed: {exc}")
        return TripleResult(NecessityVerdict.NOT_PROVEN, err.reason,
                            with_invariants=err)

    with tempfile.TemporaryDirectory() as td:
        strengthened = Path(td) / verilog_file.name
        strengthened.write_text(inj.text)
        with_res = grade(strengthened, prop, workdir_root=root / "with",
                         **kwargs)

    if with_res.tier is Tier.FALSE:
        # Attribution: WHICH assertion failed decides the repair route.
        # The invariant lines are ours (inj.line_map); everything else
        # in the strengthened copy is the generator's.
        failed = {line for ev in with_res.runs
                  for line in ev.failed_assert_lines}
        failed_invs = [inj.line_map[l][1] for l in sorted(failed)
                       if l in inj.line_map]
        failed_other = sorted(failed - set(inj.line_map))
        if failed_invs and not failed_other:
            detail = (f"falsified invariant(s): {', '.join(failed_invs)} - "
                      "fix or drop the invariant; the property was not "
                      "shown false")
        elif failed_other and not failed_invs:
            detail = ("the property itself is false (assert at line "
                      f"{', '.join(map(str, failed_other))}) - rewrite the "
                      "property, leave the invariants alone")
        elif failed_invs and failed_other:
            detail = (f"both falsified: invariant(s) {', '.join(failed_invs)} "
                      f"AND property assert(s) at line "
                      f"{', '.join(map(str, failed_other))}")
        else:
            detail = "failing assertion not attributable from the log"
        return TripleResult(
            NecessityVerdict.NOT_PROVEN,
            f"with-invariants grade is FALSE: {detail}",
            with_invariants=with_res)

    if with_res.tier is not Tier.PROVEN:
        return TripleResult(
            NecessityVerdict.NOT_PROVEN,
            f"with-invariants grade is {with_res.tier.name}, not PROVEN"
            + (f": {with_res.reason}" if with_res.tier is Tier.ERROR else ""),
            with_invariants=with_res)

    prop_without = PropertyInfo(top_module=prop.top_module, clock=prop.clock)
    without_res = grade(verilog_file, prop_without,
                        workdir_root=root / "without", **kwargs)
    if prop.antecedents:
        for ev in without_res.runs:
            if ev.mode == "prove":
                ev.notes.append(
                    "antecedent(s) deliberately stripped for the "
                    "without-run — vacuity was checked on the with-run")
                break

    if without_res.tier is Tier.NOT_INDUCTIVE:
        return TripleResult(
            NecessityVerdict.NECESSARY,
            "strengthening is load-bearing: PROVEN with invariants, "
            "NOT_INDUCTIVE without",
            with_invariants=with_res, without_invariants=without_res)
    if without_res.tier is Tier.PROVEN:
        return TripleResult(
            NecessityVerdict.DECORATIVE,
            "invariants are decorative: the property proves without them",
            with_invariants=with_res, without_invariants=without_res)
    if without_res.tier is Tier.TIMEOUT and any(
            n.startswith("induction_failed_before_timeout")
            for ev in without_res.runs for n in ev.notes):
        # Necessity needs only "did not prove", and induction FAIL is
        # exactly that. The property's truth is already established by
        # the with-run's PROVEN (base case + induction + covers), so the
        # unfinished base case here costs nothing.
        return TripleResult(
            NecessityVerdict.NECESSARY,
            "strengthening is load-bearing: PROVEN with invariants; "
            "without them induction failed before the base case timed "
            "out (CTI in evidence)",
            with_invariants=with_res, without_invariants=without_res)
    return TripleResult(
        NecessityVerdict.INCONCLUSIVE,
        f"without-invariants grade is {without_res.tier.name} - necessity "
        "not established",
        with_invariants=with_res, without_invariants=without_res)


def _grade(verilog_file: Path, prop: PropertyInfo, depth: int,
           timeout_s: int, root: Path, *, cover_depth=None,
           pdr_timeout_s: int | None = None) -> GradeResult:
    pdr_timeout_s = pdr_timeout_s or timeout_s
    runs: list[RunEvidence] = []
    if not sby_available():
        return GradeResult(Tier.ERROR,
                           "sby not found on PATH (activate hwtools)", runs)
    if not verilog_file.is_file():
        return GradeResult(Tier.ERROR,
                           f"verilog file not found: {verilog_file}", runs)

    prove = run_sby(verilog_file.stem, verilog_file, prop.top_module,
                    "prove", depth, timeout_s, root)

    if prove.rc is None:
        ev = _evidence("prove", prove, depth, timeout_source="outer_guard")
        if parse_induction_status(prove.log_text) == "FAIL":
            ev.notes.append(INDUCTION_FAIL_NOTE)
        runs.append(ev)
        return GradeResult(Tier.TIMEOUT,
                           "prove run killed by outer guard "
                           "(sby itself hung)", runs)
    if prove.rc == 8:
        ev = _evidence("prove", prove, depth, timeout_source="sby")
        if parse_induction_status(prove.log_text) == "FAIL":
            ev.notes.append(INDUCTION_FAIL_NOTE)
        runs.append(ev)
        return GradeResult(Tier.TIMEOUT,
                           f"prove run hit sby timeout ({timeout_s}s)", runs)
    if prove.rc in (0, 2, 4):
        # 28 Dec 2026: a verdict only counts for the design as written. The
        # tool settles a signal set from two places by picking one, with a
        # warning this pipeline used to ignore.
        try:
            why = design_problem(verilog_file.read_text(), prop.top_module,
                                 timeout_s=timeout_s)
        except CouldNotCheck as exc:
            if prove.rc != 2:
                runs.append(_evidence("prove", prove, depth))
                return GradeResult(
                    Tier.TIMEOUT if isinstance(exc, OutOfTime)
                    else Tier.ERROR,
                    f"same-design check gave no answer: {exc}", runs)
            why = None
        if why:
            runs.append(_evidence("prove", prove, depth))
            return GradeResult(Tier.ERROR, why, runs)
    if prove.rc == 2:
        runs.append(_evidence("prove", prove, depth))
        return GradeResult(Tier.FALSE,
                           "counterexample reachable from reset "
                           "(trace in evidence)", runs)
    if prove.rc not in (0, 4):
        runs.append(_evidence("prove", prove, depth))
        return GradeResult(Tier.ERROR,
                           f"judge did not run (prove rc={prove.rc})", runs)

    pass_tier = Tier.PROVEN if prove.rc == 0 else Tier.NOT_INDUCTIVE
    pass_reason = (
        f"proven by k-induction at depth {depth}"
        if prove.rc == 0 else
        f"no bug to depth {depth} but induction did not close "
        "with the supplied invariants (CTI trace in evidence)")

    prove_ev = _evidence("prove", prove, depth)
    runs.append(prove_ev)

    if prove.rc == 4:
        # Fix B: rc=4 conflates true-but-not-inductive with false-with-a-
        # deep-counterexample. PDR (unbounded, no depth guess) separates
        # them; a false property must never reach the Fixer, because its
        # repair traces would contaminate the training corpus.
        pdr = run_sby(f"{verilog_file.stem}_pdr2nd", verilog_file,
                      prop.top_module, "prove", depth, pdr_timeout_s, root,
                      engine=PDR_ENGINE)
        pdr_ev = _evidence("prove", pdr, depth)
        runs.append(pdr_ev)
        if pdr.rc == 2:
            pdr_ev.notes.append(
                "pdr_second_opinion: property refuted — counterexample "
                f"deeper than depth {depth} (witness in evidence)")
            return GradeResult(Tier.FALSE,
                               "property is false: abc pdr found a "
                               f"counterexample deeper than depth {depth} "
                               "— do not route to Fixer", runs)
        if pdr.rc == 0:
            pdr_ev.notes.append(
                "pdr_second_opinion: property proven true (unbounded) by "
                "abc pdr — induction failure is a strengthening gap, "
                "not falsity")
        else:
            pdr_ev.notes.append(
                f"pdr_second_opinion: inconclusive (rc={pdr.rc}) - "
                "NOT_INDUCTIVE retained; safe error direction is yield, "
                "not contamination")

    if not prop.antecedents:
        prove_ev.notes.append(NA_NOTE)
        return GradeResult(pass_tier,
                           f"{pass_reason}; vacuity check not applicable "
                           "(no antecedent)", runs)

    source = verilog_file.read_text()
    try:
        inj = inject_covers(source, prop.top_module,
                            prop.clock, prop.antecedents, prop.sanity_covers)
    except InjectionError as exc:
        return GradeResult(Tier.ERROR, f"cover injection failed: {exc}", runs)

    with tempfile.TemporaryDirectory() as td:
        inj_path = Path(td) / verilog_file.name
        inj_path.write_text(inj.text)
        cover = run_sby(verilog_file.stem, inj_path, prop.top_module,
                        "cover", depth, timeout_s, root)

    if cover.rc is None:
        runs.append(_evidence("cover", cover, depth,
                              timeout_source="outer_guard"))
        return GradeResult(Tier.TIMEOUT,
                           "cover run killed by outer guard — no verdict "
                           "without completed vacuity evidence", runs)
    if cover.rc == 8:
        runs.append(_evidence("cover", cover, depth, timeout_source="sby"))
        return GradeResult(Tier.TIMEOUT,
                           f"cover run hit sby timeout ({timeout_s}s) - no "
                           "verdict without completed vacuity evidence", runs)
    if cover.rc not in (0, 2):  # rc=2 just means some cover unreached
        runs.append(_evidence("cover", cover, depth))
        return GradeResult(Tier.ERROR,
                           f"cover run failed to run (rc={cover.rc})", runs)

    cover_ev = _evidence("cover", cover, depth)
    runs.append(cover_ev)
    reached_lines, unreached_lines = parse_cover_log(cover.log_text)
    first_reached, first_unreached = set(reached_lines), set(unreached_lines)

    deep = (suggest_cover_depth(source, prop.antecedents + prop.sanity_covers,
                                depth)
            if cover_depth == "auto" else cover_depth)
    if unreached_lines and isinstance(deep, int) and deep > depth:
        # Bigger designs (8 Oct 2026): a 64-slot buffer cannot fill in
        # `depth` steps. Look again, further, before the pdr check, whose
        # bit-level search runs out of time on big storage. Only "reached"
        # is taken from this pass; anything else falls through to pdr as
        # before, so this can add evidence but never decide against a
        # design.
        with tempfile.TemporaryDirectory() as td:
            inj_path = Path(td) / verilog_file.name
            inj_path.write_text(inj.text)
            deep_out = run_sby(f"{verilog_file.stem}_deep", inj_path,
                               prop.top_module, "cover", deep, pdr_timeout_s,
                               root)
        deep_ev = _evidence("cover", deep_out, deep,
                            timeout_source=("outer_guard" if deep_out.rc is None
                                            else "sby" if deep_out.rc == 8
                                            else None))
        runs.append(deep_ev)
        if deep_out.rc in (0, 2):
            deep_reached, _ = parse_cover_log(deep_out.log_text)
            newly = unreached_lines & deep_reached
            reached_lines |= newly
            unreached_lines -= newly
            deep_ev.notes.append(
                f"deep_cover: looked to depth {deep}; reached "
                f"{len(newly)} condition(s) unreached at depth {depth}")
        else:
            deep_ev.notes.append(
                f"deep_cover: the depth-{deep} look did not finish "
                f"(rc={deep_out.rc}) - unreached conditions go to the pdr "
                "check as before")

    unreached_antecedents: list[str] = []
    missing_antecedents: list[str] = []
    unreached_sanities: list[str] = []
    sanity_suspect = False
    # each cover run's evidence says what IT found; the decision below
    # uses everything found
    # (a deeper look that did not finish found nothing, and says so)
    deep_evs = [ev for ev in runs[runs.index(cover_ev) + 1:]
                if ev.mode == "cover" and ev.rc in (0, 2)]
    for lineno, (kind, expr) in inj.line_map.items():
        for dev in deep_evs:
            if lineno in reached_lines:
                dev.reached_covers.append(expr)
            elif lineno in unreached_lines:
                dev.unreached_covers.append(expr)
        if lineno in first_reached:
            cover_ev.reached_covers.append(expr)
        elif lineno in first_unreached:
            cover_ev.unreached_covers.append(expr)
        if lineno in reached_lines:
            continue
        if lineno in unreached_lines:
            if kind == "antecedent":
                unreached_antecedents.append(expr)
            else:
                unreached_sanities.append(expr)
        else:
            if kind == "antecedent":
                missing_antecedents.append(expr)
            else:
                sanity_suspect = True   # missing from the log: no escalation
                                        # can rescue instrument integrity

    # A sanity cover unreached at depth D gets the same PDR escalation as
    # an antecedent would: "unreached in 20 cycles" is a depth guess, and a
    # warning channel that fires on depth guesses cries wolf. Escalation
    # decides only whether the WARNING fires — sanity never touches tiers.
    for s in unreached_sanities:
        stripped = strip_assertions(source)
        # the property's own cover, not a model's fact: no fact rule
        neg = inject_invariants(stripped, prop.top_module, [f"!({s})"],
                                check=False)
        with tempfile.TemporaryDirectory() as td:
            sanity_path = Path(td) / verilog_file.name
            sanity_path.write_text(neg.text)
            pdr = run_sby(f"{verilog_file.stem}_sanity", sanity_path,
                          prop.top_module, "prove", depth, pdr_timeout_s,
                          root, engine=PDR_ENGINE)
        pdr_ev = _evidence("prove", pdr, depth)
        runs.append(pdr_ev)
        if pdr.rc == 2:
            pdr_ev.notes.append(
                f"sanity_reachability: cover '{s}' reachable beyond depth "
                f"{depth} (witness in evidence) - warning cleared")
        elif pdr.rc == 0:
            pdr_ev.notes.append(
                f"sanity_reachability: cover '{s}' proven unreachable for "
                "all time by abc pdr")
            sanity_suspect = True
        else:
            pdr_ev.notes.append(
                f"sanity_reachability: undecided (rc={pdr.rc}) for cover "
                f"'{s}' - warning retained")
            sanity_suspect = True

    if sanity_suspect:
        cover_ev.notes.append(SANITY_NOTE)

    if missing_antecedents:
        return GradeResult(
            Tier.ERROR,
            "cover result missing from log for antecedent(s): "
            f"{', '.join(missing_antecedents)} - instrument integrity "
            "failure, no verdict without complete evidence", runs)

    # Fix A: "unreached at depth D" is not "unreachable". The bounded
    # cover run is only a cheap first pass; the verdict comes from an
    # unbounded PDR proof of assert(!A) on a copy with all other
    # assertions stripped (so a failure elsewhere cannot masquerade as a
    # reachability witness). No depth guess anywhere in a VACUOUS verdict.
    deep_reachable: list[str] = []
    for ante in unreached_antecedents:
        stripped = strip_assertions(source)
        neg = inject_invariants(stripped, prop.top_module, [f"!({ante})"],
                                check=False)
        with tempfile.TemporaryDirectory() as td:
            unreach_path = Path(td) / verilog_file.name
            unreach_path.write_text(neg.text)
            pdr = run_sby(f"{verilog_file.stem}_unreach", unreach_path,
                          prop.top_module, "prove", depth, timeout_s, root,
                          engine=PDR_ENGINE)
        pdr_ev = _evidence("prove", pdr, depth)
        runs.append(pdr_ev)
        if pdr.rc == 0:
            pdr_ev.notes.append(
                f"pdr_unreachability: antecedent '{ante}' proven "
                "unreachable for all time")
            return GradeResult(
                Tier.VACUOUS,
                f"antecedent '{ante}' proven unreachable for all time by "
                "abc pdr — the property proves nothing", runs)
        if pdr.rc == 2:
            pdr_ev.notes.append(
                f"pdr_unreachability: antecedent '{ante}' reachable beyond "
                f"depth {depth} (witness trace in evidence)")
            deep_reachable.append(ante)
            continue
        if pdr.rc == 8 or pdr.rc is None:
            pdr_ev.timeout_source = "sby" if pdr.rc == 8 else "outer_guard"
            return GradeResult(
                Tier.TIMEOUT,
                f"vacuity undecided: antecedent '{ante}' unreached at depth "
                f"{depth} and the pdr unreachability check did not finish "
                "— no verdict without complete evidence", runs)
        return GradeResult(
            Tier.ERROR,
            f"pdr unreachability check failed to run (rc={pdr.rc}) for "
            f"antecedent '{ante}'", runs)

    if deep_reachable:
        return GradeResult(
            pass_tier,
            f"{pass_reason}; all antecedent(s) reachable "
            f"({', '.join(deep_reachable)} beyond depth {depth}, via pdr "
            "witness)", runs)
    return GradeResult(pass_tier,
                       f"{pass_reason}; all antecedent(s) reachable", runs)
