"""Stuck proofs from real bus blocks paired with ZipCPU's bus checkers
(24 Dec 2026, step 4a of the AFRA lessons plan; Rishab: "just start").

wb2axip's blocks ship with their author's proofs; most real bus blocks ship
with none. Here a real AXI-lite block with no proof of its own (Alex
Forencich's verilog-axi and verilog-i2c, ultraembedded's cores) gets ZipCPU's
AXI-lite bus checkers (faxil_slave.v and faxil_master.v from wb2axip,
exactly as shipped) on its bus ports, in a formal-only section added at the
end of its top module. The bus rules are then the checks to prove: a block
that keeps every rule passes. There are no helper facts to take out, so the
paired block is itself the stuck proof.

Each pairing is studied in four steps:
1. A run of 20 steps from reset (smtbmc, yices). A rule broken there means
   the pairing makes no sense (a wrong setting, a checker stricter than the
   block's idea of the bus, or a real bug): dropped, with the place.
2. Our 1-step check (training/one_step.py's settings): it must fail.
3. pdr alone, 600 s: it must not prove the block (the "hard" rule the
   wb2axip stuck proofs had).
4. For a kept pairing, the steps back our check needs with no facts
   (solving_rounds.look_back). Closing within 24 steps is a proof that the
   bus rules hold; otherwise only the 20 steps from reset back them.

The rows have the solving rounds' format (stuck files, checker files, the
config with files by name) and are for training ("use": "train"). There is
no author's answer, so no side test.

Two-clock blocks (axil_cdc, axil_dp_ram): without sby's multiclock option
every flip-flop steps on every step, so both clocks tick as one here.

Run (free, on the laptop, after hwtools):
  venv/bin/python real_blocks/bus_checker_pairings.py --only axil_register
  venv/bin/python real_blocks/bus_checker_pairings.py
      # writes extender/logs/stuck_proofs_from_bus_checker_pairings_2026-12-24.jsonl
      # a rerun skips the pairings already in that file
"""
from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
for _p in (ROOT, ROOT / "initiator", ROOT / "training", HERE):
    if str(_p) not in sys.path:
        sys.path.insert(0, str(_p))
import stuck_proofs as sp                                       # noqa: E402
import solving_rounds as sr                                     # noqa: E402
from one_step import TIMEOUT_S as ONE_STEP_TIMEOUT_S             # noqa: E402

RTL = ROOT.parent / "open_source_rtl_2026-10-28"
CHECKERS = RTL / "wb2axip" / "bench" / "formal"
CHECKERS_SOURCE = "ZipCPU's AXI-lite bus checkers from wb2axip at commit 2e8d3bc"
OUT = ROOT / "extender" / "logs" / "stuck_proofs_from_bus_checker_pairings_2026-12-24.jsonl"
WORK = ROOT / "runs" / "bus_checker_pairings_2026-12-24"
STEPS_FROM_RESET = 20
LGDEPTH = 4             # the width of the checkers' counts; 6 where many ports share one

# the AXI-lite signals in the checkers' port order: what a slave port does
# with each ("in": the block takes it in) and its width
SIGNALS = [("awvalid", "in", "1"), ("awready", "out", "1"), ("awaddr", "in", "addr"),
           ("awprot", "in", "3"), ("wvalid", "in", "1"), ("wready", "out", "1"),
           ("wdata", "in", "data"), ("wstrb", "in", "strb"), ("bvalid", "out", "1"),
           ("bready", "in", "1"), ("bresp", "out", "2"), ("arvalid", "in", "1"),
           ("arready", "out", "1"), ("araddr", "in", "addr"), ("arprot", "in", "3"),
           ("rvalid", "out", "1"), ("rready", "in", "1"), ("rdata", "out", "data"),
           ("rresp", "out", "2")]
TIED_OFF = {"awprot": "3'h0", "arprot": "3'h0"}     # an AXI-lite port may leave these out
# no limits on how long either side waits (0 = none); the checker assumes
# the reset at the start, and the block needs no 16-cycle reset of its own
CHECKER_SETTINGS = (".F_AXI_MAXWAIT(0), .F_AXI_MAXDELAY(0), .F_AXI_MAXRSTALL(0), "
                    ".F_OPT_ASSUME_RESET(1), .F_OPT_NO_RESET(1)")


# ---------------------------------------------------------------- pairings

def _axil(prefix, checker, data="DATA_WIDTH", addr="ADDR_WIDTH", **more):
    return {"checker": checker, "names": prefix + "_{sig}", "data": data, "addr": addr,
            **more}


_VA = {"repo": "verilog-axi", "folder": "verilog-axi/rtl", "clock": "clk", "reset_n": "!rst"}
_I2C = {"repo": "verilog-i2c", "folder": "verilog-i2c/rtl", "clock": "clk", "reset_n": "!rst"}
_UE = {"repo": "ultraembedded_cores", "clock": "clk_i", "reset_n": "!rst_i", "params": {}}
_UE_PORT = {"checker": "faxil_slave", "names": "cfg_{sig}_{io}", "data": "32", "addr": "32"}
_TWO_BY_TWO = [_axil("s_axil", "faxil_slave", count="S_COUNT"),
               _axil("m_axil", "faxil_master", count="M_COUNT")]
_ADAPTER = [_axil("s_axil", "faxil_slave", data="S_DATA_WIDTH"),
            _axil("m_axil", "faxil_master", data="M_DATA_WIDTH")]

# sizes cut down where a default made the proof needlessly big (narrow
# addresses, 4-word memories, 4-deep queues)
PAIRINGS = [
    dict(_VA, name="axil_register", top="axil_register", params={"ADDR_WIDTH": 8},
         ports=[_axil("s_axil", "faxil_slave"), _axil("m_axil", "faxil_master")],
         note="a register slice on each of the five channels (the default skid buffers)"),
    dict(_VA, name="axil_reg_if", top="axil_reg_if", params={"ADDR_WIDTH": 8},
         ports=[_axil("s_axil", "faxil_slave")],
         note="a bus to register-interface bridge; the register side (reg_*) is left free"),
    dict(_VA, name="axil_adapter_widening", top="axil_adapter",
         params={"ADDR_WIDTH": 8, "S_DATA_WIDTH": 16}, ports=_ADAPTER,
         note="a 16-bit slave port to a 32-bit master port"),
    dict(_VA, name="axil_adapter_narrowing", top="axil_adapter",
         params={"ADDR_WIDTH": 8, "M_DATA_WIDTH": 16}, ports=_ADAPTER,
         note="a 32-bit slave port to a 16-bit master port, each access split in "
              "two (the same block as axil_adapter_widening)"),
    dict(_VA, name="axil_interconnect_2x2", top="axil_interconnect",
         params={"S_COUNT": 2, "M_COUNT": 2}, lgdepth=6, ports=_TWO_BY_TWO,
         note="2 slave ports to 2 master ports, one access at a time"),
    dict(_VA, name="axil_crossbar_2x2", top="axil_crossbar",
         params={"S_COUNT": 2, "M_COUNT": 2}, lgdepth=6, ports=_TWO_BY_TWO,
         note="2 slave ports to 2 master ports, accesses side by side; an address "
              "no master has gets an error answer"),
    dict(_VA, name="axil_ram", top="axil_ram", params={"ADDR_WIDTH": 4},
         ports=[_axil("s_axil", "faxil_slave")], note="a 4-word memory"),
    dict(_VA, name="axil_dp_ram", top="axil_dp_ram", params={"ADDR_WIDTH": 4},
         clock="a_clk", reset_n="!a_rst",
         ports=[_axil("s_axil_a", "faxil_slave", clock="a_clk", reset_n="!a_rst"),
                _axil("s_axil_b", "faxil_slave", clock="b_clk", reset_n="!b_rst")],
         note="a 4-word memory with two bus ports; its two clocks tick as one here"),
    dict(_VA, name="axil_cdc", top="axil_cdc", params={"ADDR_WIDTH": 8},
         clock="s_clk", reset_n="!s_rst",
         ports=[_axil("s_axil", "faxil_slave", clock="s_clk", reset_n="!s_rst"),
                _axil("m_axil", "faxil_master", clock="m_clk", reset_n="!m_rst")],
         note="a clock-crossing bridge; its two clocks tick as one here"),
    dict(_I2C, name="i2c_master_axil", top="i2c_master_axil",
         params={"CMD_FIFO_DEPTH": 4, "WRITE_FIFO_DEPTH": 4, "READ_FIFO_DEPTH": 4},
         ports=[_axil("s_axil", "faxil_slave", data="32", addr="4")],
         note="an I2C master's registers on the bus, with 4-deep queues; the I2C "
              "pins are left free"),
    dict(_I2C, name="i2c_slave_axil_master", top="i2c_slave_axil_master",
         params={"ADDR_WIDTH": 8}, ports=[_axil("m_axil", "faxil_master")],
         note="an I2C slave that reads and writes the bus as its master; the I2C "
              "pins are left free"),
    dict(_UE, name="irq_ctrl", folder="ultraembedded_cores/irq_ctrl/src_v", top="irq_ctrl",
         ports=[_UE_PORT],
         note="an interrupt controller's registers on the bus; the interrupt lines "
              "are left free"),
    dict(_UE, name="spi_lite", folder="ultraembedded_cores/spilite_axi4l/src_v",
         top="spi_lite", ports=[_UE_PORT],
         note="an SPI controller's registers on the bus, with small queues; the SPI "
              "pins are left free"),
]


# ---------------------------------------------------------------- files

_PLACED = re.compile(r"^[ \t]*([A-Za-z_]\w*)\s*(?:#|[A-Za-z_]\w*\s*\()", re.M)
_INCLUDE = re.compile(r'`include\s+"([^"]+)"')
_PORT = re.compile(r"\b(input|output|inout)\b\s*(?:(?:wire|reg|logic)\b\s*)?"
                   r"(?:signed\b\s*)?(?:\[[^\]]*\]\s*)?([A-Za-z_]\w*)")


def _no_comments(text):
    """The text with its comments blanked (strings kept: an `include names
    its file in one)."""
    out = list(text)
    for kind, a, b in sp._spans(text):
        if kind == "comment":
            for k in range(a, b):
                if text[k] != "\n":
                    out[k] = " "
    return "".join(out)


def needed_files(top, folder):
    """(the module files, the included files) the top module needs, by
    name: its own file, the files of the modules it places (<module>.v in
    the same folder), theirs in turn, and every file they `include."""
    folder = Path(folder)
    modules, included, todo_ = set(), set(), [top]
    while todo_:
        name = todo_.pop()
        if f"{name}.v" in modules:
            continue
        modules.add(f"{name}.v")
        text = _no_comments((folder / f"{name}.v").read_text())
        included |= {f for f in _INCLUDE.findall(text) if (folder / f).exists()}
        todo_ += [m for m in _PLACED.findall(text)
                  if m != name and (folder / f"{m}.v").exists()]
    return sorted(modules), sorted(included)


def ports_of(text, module):
    """{port: "input" or "output"} of a module, from its declarations (one
    per line, or with the commas first)."""
    for name, a, b in sr._module_spans(text):
        if name == module:
            return {m.group(2): m.group(1) for m in _PORT.finditer(sp._mask(text[a:b]))}
    raise ValueError(f"no module {module}")


# ---------------------------------------------------------------- section

def _width(kind, group):
    data = group.get("data", "DATA_WIDTH")
    return {"addr": group.get("addr", "ADDR_WIDTH"), "data": data,
            "strb": f"({data}/8)"}.get(kind, kind)


def port_wiring(group, ports):
    """[(checker signal, what it connects to)] in the checkers' port order:
    the block's port by the group's name pattern ({sig}, and {io}: "i" for
    a port the block takes in, "o" for one it drives), that port's slice
    when `count` bus ports share it, or zero for a protection signal the
    block leaves out. A signal missing, or facing the wrong way, is a
    ValueError."""
    slave = group["checker"] == "faxil_slave"
    out = []
    for sig, way, kind in SIGNALS:
        takes_in = (way == "in") == slave
        name = group["names"].format(sig=sig, io="i" if takes_in else "o")
        if name not in ports:
            if sig in TIED_OFF:
                out.append((sig, TIED_OFF[sig]))
                continue
            raise ValueError(f"no port {name} for the bus signal {sig}")
        want = "input" if takes_in else "output"
        if ports[name] != want:
            raise ValueError(f"{name} is an {ports[name]}, but a {group['checker']} "
                             f"port needs an {want}")
        if group.get("count"):
            w = _width(kind, group)
            name += "[f_port]" if w == "1" else f"[f_port*{w} +: {w}]"
        out.append((sig, name))
    return out


def _tag(group):
    return group["names"].split("{")[0].rstrip("_")


def formal_section(pairing, ports):
    """The formal-only text added at the end of the top module: one checker
    per bus port, its three counts (reads, writes, write addresses waiting
    for an answer) on the module's own wires. Ports that several bus ports
    share get one checker each, in a loop named F_<PORT> (the counts of
    bus port 0 of s_axil: F_S_AXIL[0].rd_outstanding)."""
    lines = ["`ifdef FORMAL",
             "    // ZipCPU's AXI-lite bus checkers on this block's bus ports, added",
             "    // for the proof: the bus rules are the checks",
             f"    localparam F_AXIL_LGDEPTH = {pairing.get('lgdepth', LGDEPTH)};"]
    if any(g.get("count") for g in pairing["ports"]):
        lines.append("    genvar f_port;")
    for g in pairing["ports"]:
        tag, packed = _tag(g), bool(g.get("count"))
        ind = "        " if packed else "    "
        inst = "faxil" if packed else f"faxil_{tag}"
        wires = [c if packed else f"{inst}_{c}"
                 for c in ("rd_outstanding", "wr_outstanding", "awr_outstanding")]
        body = [f"{ind}wire [F_AXIL_LGDEPTH-1:0] {', '.join(wires)};",
                f"{ind}{g['checker']} #(.C_AXI_DATA_WIDTH({g.get('data', 'DATA_WIDTH')}), "
                f".C_AXI_ADDR_WIDTH({g.get('addr', 'ADDR_WIDTH')}),",
                f"{ind}    .F_LGDEPTH(F_AXIL_LGDEPTH), {CHECKER_SETTINGS}) {inst} (",
                f"{ind}    .i_clk({g.get('clock', pairing['clock'])}), "
                f".i_axi_reset_n({g.get('reset_n', pairing['reset_n'])}),"]
        body += [f"{ind}    .i_axi_{s}({e})," for s, e in port_wiring(g, ports)]
        body += [f"{ind}    .f_axi_rd_outstanding({wires[0]}), "
                 f".f_axi_wr_outstanding({wires[1]}),",
                 f"{ind}    .f_axi_awr_outstanding({wires[2]}));"]
        if packed:
            body = ([f"    generate for (f_port = 0; f_port < {g['count']}; "
                     f"f_port = f_port + 1) begin : F_{tag.upper()}"]
                    + body + ["    end endgenerate"])
        lines += body
    return "\n".join(lines + ["`endif"]) + "\n"


def with_section(text, top, section):
    """The file text with the section just before the top module's own
    `endmodule` (a file can hold more modules after it)."""
    for name, _, end in sr._module_spans(text):
        if name == top:
            return text[:end] + section + text[end:]
    raise ValueError(f"no module {top}")


def make_setup(pairing, out_dir, rtl_root=RTL, checker_dir=CHECKERS):
    """A proof setup laid out as wb2axip's: the block's files in rtl/ (the
    top one with the section), the checkers as shipped and the .sby in
    formal/. Tasks: from_reset (20 steps of bmc) and prf (a 1-step proof).
    Returns the .sby's path."""
    out_dir, folder = Path(out_dir), Path(rtl_root) / pairing["folder"]
    top = pairing["top"]
    modules, included = needed_files(top, folder)
    rtl, formal = out_dir / "rtl", out_dir / "formal"
    rtl.mkdir(parents=True, exist_ok=True)
    formal.mkdir(parents=True, exist_ok=True)
    for n in modules + included:
        text = (folder / n).read_text()
        if n == f"{top}.v":
            text = with_section(text, top, formal_section(pairing, ports_of(text, top)))
        (rtl / n).write_text(text)
    checkers = sorted({g["checker"] for g in pairing["ports"]})
    for c in checkers:
        shutil.copyfile(Path(checker_dir) / f"{c}.v", formal / f"{c}.v")
    chparams = "".join(f"chparam -set {k} {v} {top}\n"
                       for k, v in pairing.get("params", {}).items())
    sby = formal / f"{pairing['name']}.sby"
    sby.write_text(
        "[tasks]\nfrom_reset\nprf\n\n"
        f"[options]\nfrom_reset: mode bmc\nfrom_reset: depth {STEPS_FROM_RESET}\n"
        "prf: mode prove\nprf: depth 1\n\n"
        "[engines]\nsmtbmc yices\n\n"
        f"[script]\nread -formal {' '.join(modules + [f'{c}.v' for c in checkers])}\n"
        f"{chparams}prep -top {top}\n\n"
        "[files]\n" + "".join(f"../rtl/{n}\n" for n in modules + included)
        + "".join(f"{c}.v\n" for c in checkers))
    return sby


# ---------------------------------------------------------------- study

_AT_STEP = re.compile(r"failed assertion .* at \S+ step (\d+)\s*$")


def _step(run):
    """The step of the run's first failed check, from its printout's last
    lines, or None."""
    steps = [int(m.group(1)) for ln in run.get("tail") or [] for m in [_AT_STEP.search(ln)] if m]
    return min(steps) if steps else None


def decide_pairing(from_reset, stuck, pdr):
    """(keep, reasons): a usable stuck proof breaks no rule in the run from
    reset, our 1-step check fails on it, and pdr neither proves it alone
    nor finds a longer run from reset that breaks a rule (a pairing whose
    rules are false is no proof to finish)."""
    if pdr and pdr["verdict"] == "FAIL":
        n = _step(pdr)
        return False, ["pdr finds a run from reset that breaks a check"
                       + (f" at step {n}" if n is not None else "")
                       + (": " + ", ".join(pdr["failed_at"]) if pdr.get("failed_at") else "")]
    if from_reset["verdict"] == "FAIL":
        where = ", ".join(from_reset.get("failed_at") or [])
        return False, [f"a run of {STEPS_FROM_RESET} steps from reset breaks a check"
                       + (f": {where}" if where else "")]
    if from_reset["verdict"] != "PASS":
        return False, [f"the run of {STEPS_FROM_RESET} steps from reset gave "
                       f"{from_reset['verdict']}"]
    reasons = []
    if stuck["induction"] == "PASS":
        reasons.append("our 1-step check passes it with no facts")
    elif stuck["induction"] != "FAIL":
        reasons.append(f"our 1-step check gave {stuck['verdict']} on it")
    if pdr["verdict"] == "PASS":
        reasons.append("pdr proves it alone")
    return not reasons, reasons


def todo(pairings, rows, only):
    """The pairings not yet in the log (and named in `only`, when given)."""
    done = {r["block"] for r in rows}
    return [p for p in pairings if p["name"] not in done and (not only or p["name"] in only)]


def _commit(repo_dir):
    r = subprocess.run(["git", "-C", str(repo_dir), "log", "-1", "--format=%h"],
                       capture_output=True, text=True, timeout=60)
    return r.stdout.strip() or "an unknown commit"


def study_pairing(pairing, work, rtl_root=RTL, checker_dir=CHECKERS, timeout=600,
                  pdr_timeout=600, steps_back=None):
    """The four steps of the file's top note for one pairing; the row, in
    the solving rounds' format. steps_back(row, facts, work) is the count
    (solving_rounds.look_back unless given)."""
    t0 = time.monotonic()
    work = Path(work).resolve() / pairing["name"]
    shutil.rmtree(work, ignore_errors=True)
    sby = make_setup(pairing, work / "setup", rtl_root, checker_dir)
    s = sp._setup(sby, "prf")
    cfg, sby_dir = s["cfg"], s["sby_dir"]
    row = {"block": pairing["name"], "task": "prf", "sby": str(s["sby"]),
           "top": pairing["top"], "params": pairing.get("params", {}),
           "note": pairing["note"], "own_files": [n for n, _ in s["own"]],
           "checker_files": [n for n, _ in s["checker"]], "own_checks": len(s["checks"])}
    reset_cfg = sp.variant_config(sp.resolve(sby, "from_reset"), sby_dir)
    row["from_reset"] = sp.run_config(reset_cfg, work / "from_reset", timeout)
    stuck = pdr = None
    if row["from_reset"]["verdict"] == "PASS":
        with ThreadPoolExecutor(2) as ex:
            f_stuck = ex.submit(sp.run_config, sp.our_check_config(cfg, sby_dir),
                                work / "stuck_one_step", ONE_STEP_TIMEOUT_S * 1.5 + 10)
            f_pdr = ex.submit(sp.prover_alone, cfg, sby_dir, {}, work / "prover_alone_pdr",
                              pdr_timeout)
            stuck, pdr = f_stuck.result(), f_pdr.result()
    row["stuck_one_step"], row["prover_alone"] = stuck, pdr
    row["keep"], row["reasons"] = decide_pairing(row["from_reset"], stuck, pdr)
    row.update(stuck_files=dict(s["texts"]),
               checker_texts={n: p.read_text() for n, p in s["checker"]},
               config_local=sp.variant_config(cfg, sby_dir, local=True),
               author_helpers_side_test_only=[], closing_depth=None, no_author_proof=True)
    row["steps_back_no_facts"] = ((steps_back or sr.look_back)(row, [], work / "steps_back_no_facts")
                                  if row["keep"] else None)
    row.update(pool="train", use="train" if row["keep"] else None,
               source=f"{pairing['repo']} at commit {_commit(Path(rtl_root) / pairing['repo'])} "
                      f"(open_source_rtl_2026-10-28), paired with {CHECKERS_SOURCE}",
               seconds=round(time.monotonic() - t0, 1))
    return row


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--out", default=str(OUT))
    ap.add_argument("--work", default=str(WORK))
    ap.add_argument("--timeout", type=int, default=600,
                    help="most seconds for the run from reset")
    ap.add_argument("--pdr-timeout", type=int, default=600)
    ap.add_argument("--only", default="", help="comma-separated pairing names")
    args = ap.parse_args(argv)
    if shutil.which("sby") is None:
        sys.exit("sby not found: run hwtools first")
    from run import Spinner                                     # noqa: E402

    only = {b for b in args.only.split(",") if b}
    done = ([json.loads(ln) for ln in open(args.out) if ln.strip()]
            if os.path.exists(args.out) else [])
    left = todo(PAIRINGS, done, only)
    print(f"{len(left)} pairings to study ({len(done)} already in {args.out})", flush=True)
    state = {"k": 0, "name": ""}
    kept = 0
    with Spinner(lambda: f"pairing {state['k']}/{len(left)} {state['name']}") as spin, \
            open(args.out, "a") as fh:
        for k, p in enumerate(left, 1):
            state.update(k=k, name=p["name"])
            try:
                row = study_pairing(p, args.work, timeout=args.timeout,
                                    pdr_timeout=args.pdr_timeout)
            except Exception as e:              # one bad pairing never stops the rest
                row = {"block": p["name"], "task": "prf", "keep": False, "pool": "train",
                       "use": None, "reasons": [f"tool error: {type(e).__name__}: {e}"]}
            fh.write(json.dumps(row) + "\n")
            fh.flush()
            kept += bool(row["keep"])
            closes = sr.steps_words(row.get("steps_back_no_facts"))
            spin.say(f"[{k}/{len(left)}] {p['name']}: "
                     + ("KEPT" if row["keep"] else "dropped: " + "; ".join(row["reasons"]))
                     + (f"; with no facts the proof closes {closes}" if closes else "")
                     + f" ({row.get('seconds', 0)} s)")
    print(f"kept {kept} of {len(left)} pairings for training; rows in {args.out}", flush=True)


if __name__ == "__main__":
    main()
